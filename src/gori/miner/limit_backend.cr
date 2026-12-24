require "../fuzz/engine"
require "../pacing"
require "./types"

module Gori::Miner
  # A rate-limited answer (429, or 503 naming `Retry-After`) is the origin talking about the
  # CLIENT, not the candidate. Read as a response it is a Status diff on every probe: the bucket
  # bisects down to its names and each confirm round agrees, so a limiter that trips mid-run
  # reported the rest of the wordlist as Confirmed parameters (measured: 306 of 434, 1115
  # requests, `0 errors`). It becomes an errored send here, after the run-wide back-off it asked
  # for, so both retry loops re-send it and never judge it — the rule
  # `Discover::Engine#unless_limited` already holds.
  #
  # Two things keep a limited run from losing its names:
  #
  #   * Patience. `retries` counts sends that FAILED, and a limiter that lets forty requests a
  #     second through turns some probe away in every one of its windows: at one retry each, a
  #     third of a wordlist went untested on a target that was answering all along. While the
  #     target keeps letting something through, a limited probe is re-sent for free (`patient?`).
  #   * A learned gap. Ten workers released at once trip a small burst allowance every time, and
  #     eight of their ten requests are wasted. So the run settles near the rate the target
  #     took, and speeds up again while it is not told off (`close_window`, `answered`).
  #
  # A decorator for the reason `HookBackend` is one: calibration, bucket probes and confirm
  # rounds all leave through `@backend.send`, and all three share this one back-off clock.
  class LimitBackend < Fuzz::WrapperBackend
    include Gori::Pacing

    ERROR_PREFIX = "rate limited"

    # A stop ended the back-off wait: nothing was sent, so the names stay untested and uncounted.
    STOPPED_ERROR = "stopped while waiting out a rate limit"

    # Back-offs in a row without one answer before the run stops being patient. A client that is
    # locked out is not let back in by asking again; past this a limited probe is a failed one,
    # within `retries`.
    PATIENCE = 5

    # Refusals of ONE probe the run waits out. A gateway that answers 429 to a name it does not
    # like never lets that probe through, whatever the rest of the run is told.
    REFUSALS = 8

    # What each answer leaves of the learned gap: about 45 of them to go ten times as fast.
    SPEED_UP = 0.95

    # Set by the engine once it can close over its own stop flag.
    property stopped : Proc(Bool) = -> { false }

    # Takes the run's next rate slot, false when the run stopped. Every worker a back-off held is
    # released at the same instant, whatever slot it took before the wait: without another one
    # `--rate 2` answered a limiter with ten requests at once.
    property pace : Proc(Bool) = -> { true }

    # Back-offs in a row since the target last answered.
    @dry = 0
    # The stretch between two back-offs: which one this is, when it began, and what it answered.
    @window = 0
    @since : Time::Instant
    @answers = 0
    # The gap between sends the target has taught this run, nil until it limits one.
    @gap : Time::Span? = nil
    @last_dispatch : Time::Instant # `Pacing#pace`, over `@gap`

    def initialize(@inner : Fuzz::Backend, @config : Config)
      @since = @last_dispatch = Time.instant
    end

    def stopped? : Bool
      @stopped.call
    end

    def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Repeater::Result
      return Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, STOPPED_ERROR) unless admitted?
      window = @window
      raw = @inner.send(bytes, verbatim)
      unless raw.rate_limited?
        answered if raw.error.nil?
        return raw
      end
      # Everything sent before the target closed is told so at about the same time: that is one
      # back-off, not one for each.
      close_window if window == @window
      # A named wait is a floor, not the answer: a limiter counting in fractions of a second
      # rounds its own down to 0, and sending again at once only spent the run's patience. Never
      # nothing at all, so that what is sent next has been held and takes a rate slot.
      limited_wait(raw, fallback).try { |wait| back_off({wait, fallback, 1.millisecond}.max) }
      Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64,
        "#{ERROR_PREFIX} (HTTP #{raw.response.try(&.status)})")
    end

    # Whether `err` is a rate limit the run is still waiting out: worth sending again without
    # spending one of the probe's `retries`. `refusals` is how often this probe was sent again
    # for it already.
    def patient?(err : String?, refusals : Int32) : Bool
      @dry < PATIENCE && refusals < REFUSALS && !!err.try(&.starts_with?(ERROR_PREFIX))
    end

    # Wait out the back-off and then for a slot; false when the run stopped. Again when the
    # target closed while this one was waiting for its slot.
    private def admitted? : Bool
      loop do
        held = backing_off?
        return false unless wait_backoff && (!held || @pace.call) && pace(@gap)
        return true unless backing_off?
      end
    end

    private def backing_off? : Bool
      @backoff_until.try { |till| Time.instant < till } || false
    end

    private def answered : Nil
      @answers += 1
      @gap = @gap.try(&.*(SPEED_UP))
    end

    # The target has just turned the run away. What it took since the last time, over how long,
    # is a rate it is known to accept; once a gap is in force, twice that is enough of a step.
    private def close_window : Nil
      now = Time.instant
      if @answers > 0
        @dry = 0
        taken = {(now - @since) / @answers, MAX_BACKOFF}.min
        @gap = {taken, @gap.try(&.*(2)) || taken}.min
      end
      @dry += 1
      @window += 1
      @since = now
      @answers = 0
      @last_dispatch = now # the slots handed out so far are for a rate that did not hold
    end

    # The least the run waits, doubling while the target stays shut.
    private def fallback : Time::Span
      return @config.retry_pause if @dry > PATIENCE
      {@config.retry_pause * (1 << (@dry - 1).clamp(0, PATIENCE)), MAX_BACKOFF}.min
    end
  end
end
