require "./pacing"

module Gori
  # What a run does about a target that rate-limits it (429, or 503 naming `Retry-After`): one
  # clock every sender of the run waits on. `Miner::LimitBackend` and `Fuzz::Engine` share it,
  # and a request-time macro's steps go through the gate of the run they belong to.
  #
  # Three things keep a limited run from losing its work, or its time:
  #
  #   * Patience. A limiter that lets forty requests a second through turns some request away in
  #     every one of its windows. While the target keeps letting something through, a limited
  #     request is worth sending again (`patient?`), however often the run has been told off.
  #   * A learned gap. Ten workers released at once trip a small burst allowance every time, and
  #     eight of their ten requests are wasted. So the run settles near the rate the target
  #     took, and speeds up again while it is not told off (`close_window`, `answered`).
  #   * A request the target refuses for what it says (a locked account) is told from one refused
  #     for the rate: the target goes on answering the others. It waits by itself, for slowing
  #     down does nothing for it (`testable?`).
  class LimitGate
    include Pacing

    # One request of the run, through all the sends it takes.
    class Turn
      # The window its last send left in, and how many sends had left before it.
      property window : Int32 = 0
      property left : Int64 = 0_i64
      # How often it was refused while the target answered others, which is all that counts
      # against `REFUSALS`.
      property refusals : Int32 = 0
      # Whether it was refused at all, whether that was ever put to the test, and whether the
      # last test found it to be a matter of its own (`test`).
      property? refused : Bool = false
      property? tested : Bool = false
      property? own : Bool = false
      # What the target had answered, and refused, when it last refused this one.
      property answers : Int64 = 0_i64
      property told_off : Int64 = 0_i64
      # Whether any test did, and whether the run gave it up to ask another one (`DOUBT`).
      property? suspect : Bool = false
      property? given_up : Bool = false
      # What it waits by itself before its next send.
      property pause : Time::Span? = nil
    end

    # Back-offs in a row without one answer before the run stops being patient. A client that is
    # locked out is not let back in by asking again.
    PATIENCE = 5

    # Refusals of ONE request the run waits out. A gateway that answers 429 to a payload it does
    # not like never lets that one through, whatever the rest of the run is told. Only those
    # count that came while others were answered (`served?`): behind a quota that is used up for
    # the next minute, every request is refused as often as it asks.
    REFUSALS = 8

    # Refusals found to be a request's own matter, with no request sent again and answered among
    # them, before the run takes every refusal for one: the target lets a request through or never
    # does. Each is then sent again `OWN_REFUSALS` times. Twice as many for a target that was seen
    # to limit the rate: it may let one in just after it refused another.
    OWN_MATTERS  = 3
    OWN_REFUSALS = 3

    # Requests refused at their first send, one after another, before the target is taken for shut
    # after all. Twice the longest stretch it was found to refuse for what they say (`admin`,
    # `admin1`, `admin2`), when that is more.
    SHUT = 10

    # The share of its patience the run has when it may be the request and not the target: one that a
    # test found to be so before, or, on a target that was never seen to limit the rate, the only
    # one refused since it closed. Nobody new is asked while such requests hold every connection, so
    # one is given up and the next one tells.
    DOUBT = 4

    # What each answer leaves of the learned gap: about 45 of them to go ten times as fast.
    SPEED_UP = 0.95

    # Set by the engine once it can close over its own stop flag.
    property stopped : Proc(Bool) = -> { false }

    # Takes the run's next rate slot, false when the run stopped. Every worker a back-off held is
    # released at the same instant, whatever slot it took before the wait: without another one
    # `--rate 2` answered a limiter with ten requests at once.
    property slot : Proc(Bool) = -> { true }

    # The stretch between two back-offs. Read as a request leaves and handed back with its
    # refusal (`limited`): everything sent before the target closed is told so at about the same
    # time, and that is one back-off, not one for each.
    getter window : Int32 = 0

    # Back-offs in a row since the target last answered, and when the first of them began.
    @dry = 0
    @shut_at : Time::Instant
    # When this window began, and what the target took in it. The first begins with the first send:
    # an engine can wait long for its operator's go.
    @since : Time::Instant? = nil
    @answers = 0
    # What the run sent so far, and what the target answered and refused of it.
    @left = 0_i64
    @answered = 0_i64
    @told_off = 0_i64
    # The request whose refusal is being put to the test, how many sends had left by then, and
    # when it goes out again itself.
    @tested : Turn? = nil
    @tested_at = 0_i64
    @tested_till : Time::Instant
    # Matters of one request in a row, and whether every refusal is taken for one (`OWN_MATTERS`).
    @own_matters = 0
    @by_content = false
    # First refusals in a row, and how many of them mean that the target is shut (`SHUT`).
    @first_refusals = 0
    @shut = SHUT
    # Whether the last request was given up as locked out.
    @gave_up = false
    # Whether a request was refused and later answered: this target does limit the rate.
    @waited_out = false
    # Whether a request was given up in doubt since the target last answered.
    @doubted = false
    # The one request the target refused since it closed, nil once there were more.
    @alone : Turn? = nil
    # Whether one of those answers was to a request the run is about, not to a macro's step.
    @alive = false
    # Whether the window before this one had one of those.
    getter? served : Bool = false
    # The gap between sends the target has taught this run, nil until it limits one.
    @gap : Time::Span? = nil
    @last_dispatch : Time::Instant # `Pacing#pace`, over `@gap`

    # `floor` is the least a back-off lasts, doubling while the target stays shut. `locked_out`
    # is what one lasts once the run is out of patience; nil waits no more, for a run that keeps
    # the refusals as its answers. `patience` is how long the target must have been shut before
    # it is, however many back-offs that took. `waits` false is a run that never waits at all.
    def initialize(@floor : Time::Span, @locked_out : Time::Span? = nil,
                   @patience : Time::Span = Time::Span.zero, @waits : Bool = true)
      @last_dispatch = @shut_at = @tested_till = Time.instant
    end

    def stopped? : Bool
      @stopped.call
    end

    # Wait out the back-off and then for a slot; false when the run stopped. Again when the
    # target closed while this one was waiting for its slot: that slot was one of a rate that did
    # not hold, and kept, it fell between two of the new ones. `slot` is for a request that has not
    # taken a rate slot of the run's yet: one it chose to send, rather than one dispatched to it.
    def enter(turn : Turn = Turn.new, slot : Bool = false) : Bool
      @since ||= Time.instant
      if pause = turn.pause
        turn.pause = nil
        slot = true
        return false unless wait_backoff
        nap(pause)
      end
      loop do
        slot ||= backing_off?
        return false unless wait_backoff
        window = @window
        return false unless (!slot || @slot.call) && pace(gap)
        if window == @window && !backing_off?
          turn.window = window
          turn.left = @left += 1
          return true
        end
        slot = true
      end
    end

    # The target answered this request of the run.
    def answered(turn : Turn = Turn.new) : Nil
      took(1)
      @alive = true
      @dry = 0
      @answered += 1
      stretch, @first_refusals = @first_refusals, 0
      if turn.refused?
        # Refused and then answered: that was the rate.
        tested(false)
        @waited_out = true
        by_rate
        @shut = SHUT
      else
        tested(true) if turn.left > @tested_at
        # Locked out until a request was given up, and the next one is let in: it was that one.
        if @gave_up
          @shut = {@shut, stretch * 2}.max
          by_content
        end
      end
      @gave_up = @doubted = false
    end

    # The target took `count` steps of a macro. They say what rate it takes, and nothing about
    # whether it lets the run's own requests through.
    def took(count : Int32) : Nil
      @answers += count
      @gap = @gap.try(&.*(SPEED_UP ** count))
    end

    # The target turned this request away, asking for a wait of `asked` when it named one
    # (`Pacing.asked_wait`). Holds every sender for it, unless it is the request's own matter.
    def limited(asked : Time::Span?, turn : Turn) : Nil
      return unless @waits
      first_refusal unless turn.refused?
      tested(false) if @tested && Time.instant >= @tested_till
      if own_matter?(turn)
        turn.refusals += 1
        turn.pause = own_pause(asked, turn)
      elsif waits_alone?(turn)
        turn.refusals += 1 if @tested && !@waited_out && @answered > turn.answers
        turn.pause = pause = own_pause(asked, turn)
        test(turn, pause) unless @tested
      else
        hold_for(turn, asked)
      end
      note_refusal(turn)
    end

    private def hold_for(turn : Turn, asked : Time::Span?) : Nil
      tested(false)
      turn.own = false
      return turn.given_up = @doubted = true if doubt?(turn)
      hold(asked, turn.window)
      @alone = @dry <= 1 || @alone.same?(turn) ? turn : nil
      turn.refusals += 1 if @served
    end

    private def note_refusal(turn : Turn) : Nil
      @told_off += 1
      turn.refused = true
      turn.answers = @answered
      turn.told_off = @told_off
    end

    # Holds every sender. A macro's step is always the run's matter: without it nothing is sent.
    def hold(asked : Time::Span?, window : Int32) : Nil
      return unless @waits
      close_window if window == @window
      return unless pause = fallback
      # A named wait is a floor, not the answer: a limiter counting in fractions of a second
      # rounds its own down to 0, and sending again at once only spent the run's patience. Never
      # nothing at all, so that what is sent next has been held and takes a rate slot.
      back_off({ {asked || pause, MAX_BACKOFF}.min, pause, 1.millisecond }.max)
    end

    # Whether a request the target has just turned away is worth sending again.
    def patient?(turn : Turn) : Bool
      if turn.given_up? || locked_out?
        @gave_up = true
        return false
      end
      patient?(turn.refusals - 1)
    end

    # The same for a sender that counts by itself how often it was sent again.
    def patient?(refusals : Int32) : Bool
      @waits && !locked_out? && refusals < (@by_content ? OWN_REFUSALS : REFUSALS)
    end

    private def first_refusal : Nil
      @first_refusals += 1
      @gave_up = false
      by_rate if @first_refusals >= @shut
    end

    # Whether the target is known to refuse this request for itself, and not the run for its rate.
    # One found to be so stays so while nothing is heard of the others.
    private def own_matter?(turn : Turn) : Bool
      @by_content || (turn.own? && @told_off == turn.told_off)
    end

    # A request refused once more is put to the test: nobody is held for it, and what the target
    # does with the next new request tells. A limiter refuses that one as well, for it comes even
    # later. (Held for each refusal, the run sent that same request first again and again.)
    #
    # Until then the others that are refused wait by themselves too: those that had left already,
    # and those that were refused before, tell nothing. One request is not tested again before
    # the target answered somebody.
    private def waits_alone?(turn : Turn) : Bool
      return turn.refused? || turn.left <= @tested_at if @tested
      turn.refused? && (!turn.tested? || @answered > turn.answers)
    end

    private def test(turn : Turn, pause : Time::Span) : Nil
      @tested = turn
      @tested_at = @left
      @tested_till = Time.instant + pause
      turn.tested = true
    end

    private def tested(own : Bool) : Nil
      return unless turn = @tested
      @tested = nil
      turn.own = own
      return unless own
      turn.suspect = true
      turn.refusals += 1
      @own_matters += 1
      by_content if @own_matters >= (@waited_out ? OWN_MATTERS * 2 : OWN_MATTERS)
    end

    # From here on a refusal says nothing about the rate, and the gap learned so far does not
    # either.
    private def by_content : Nil
      @by_content = true
      @gap = nil
    end

    private def by_rate : Nil
      @by_content = false
      @own_matters = 0
    end

    # What a request waits by itself. A target that also limits the rate may have closed just now,
    # which nobody is held for: so it waits longer each time, and as long as it was told to.
    private def own_pause(asked : Time::Span?, turn : Turn) : Time::Span
      return @floor if @by_content && !@waited_out
      pause = @waited_out ? @floor * (1 << turn.refusals.clamp(0, 3)) : @floor
      { {asked || pause, MAX_BACKOFF}.min, pause }.max
    end

    private def locked_out? : Bool
      shut_for?(@patience)
    end

    private def shut_for?(patience : Time::Span) : Bool
      @dry >= PATIENCE && Time.instant - @shut_at >= patience
    end

    private def doubt?(turn : Turn) : Bool
      return false if @doubted || !shut_for?(@patience / DOUBT)
      turn.suspect? || (!@waited_out && @alone.same?(turn))
    end

    private def backing_off? : Bool
      @backoff_until.try { |till| Time.instant < till } || false
    end

    # A run that no longer waits is not held to the rate of a target that no longer answers.
    private def gap : Time::Span?
      @gap unless @locked_out.nil? && locked_out?
    end

    # The target has just turned the run away. What it took since the last time, over how long,
    # is a rate it is known to accept; once a gap is in force, twice that is enough of a step.
    private def close_window : Nil
      now = Time.instant
      if @answers > 0
        taken = {(now - (@since || now)) / @answers, MAX_BACKOFF}.min
        @gap = {taken, @gap.try(&.*(2)) || taken}.min
      end
      @served = @alive
      @shut_at = now if @dry == 0
      @dry += 1
      @window += 1
      @since = now
      @answers = 0
      @alive = false
      @last_dispatch = now # the slots handed out so far are for a rate that did not hold
    end

    # The least the run waits now, nil when it does not. A target that was answering at a rate
    # the run has learned is most often a moment too early to ask again, so the first wait is
    # that moment: half a second for each of its refusals is most of what a limiter that takes a
    # hundred a second had to give.
    private def fallback : Time::Span?
      return @locked_out if @dry > PATIENCE && locked_out?
      return if @locked_out.nil? && locked_out?
      if @dry == 1 && (gap = @gap)
        return {gap * 2, @floor}.min
      end
      {@floor * (1 << (@dry - 1).clamp(0, 16)), MAX_BACKOFF}.min
    end
  end
end
