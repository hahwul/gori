require "log"
require "../../fuzz/engine"
require "../../host_overrides"
require "../../repeater/engine"
require "../../repeater/flow_request"
require "./types"
require "./wire_sender"

module Gori
  module Probe
    module Active
      # Notices an origin that has stopped answering, so that it does not take the whole scan's
      # time. A host's checks run one after another, and each waits its timeout out: one unanswered
      # endpoint cost four minutes, during which nothing else of that host was probed.
      #
      # Silence alone proves nothing. A filter that drops attack payloads is silent for several
      # checks in a row and answers the next one, and some endpoints hold every request open. So a
      # silent streak only raises the question, and the CAPTURED request settles it: a flow is
      # given up when that goes unanswered too, and its origin is put on hold when that happened
      # to SILENT_FLOWS flows in a row. A hold runs out by itself, and the next flow asks again.
      #
      # Such a filter still made one flow wait out twenty timeouts. Once it dropped DROPS requests of
      # an origin that answers the others, the next ones wait only for a multiple of the slowest
      # answer of their flow (`Turn#send`).
      #
      # Used by both send loops, `Active.analyze` and the live `Analyzer`. One breaker serves all
      # the hosts of a scan; `HostQueue` keeps the turns of one origin from overlapping.
      class Breaker
        alias Site = {String, String, Int32} # scheme, host, port

        SILENT_PROBES = 3
        SILENT_FLOWS  = 3
        HOLD          = 1.minute
        HOLD_MAX      = 10.minutes
        ORIGINS_MAX   = 1_000

        DROPS     = 3
        DROPS_AGE = 10.minutes # and how long after the last one that is believed
        PATIENCE  = 4          # times the slowest answer, but no less than MIN_WAIT
        MIN_WAIT  = 3.seconds  # a lost packet is sent again after one second, then after two

        # An origin whose last given-up flow has not been followed by an answer.
        private class Silence
          property flows = 0
          property hold : Time::Span = HOLD
          property held_until : Time::Instant? = nil
        end

        getter timeout : Time::Span

        def initialize(@timeout : Time::Span, @clock : Proc(Time::Instant) = -> { Time.instant },
                       @min_wait : Time::Span = MIN_WAIT)
          @silences = {} of String => Silence
          @drops = {} of String => {Int32, Time::Instant} # requests an origin dropped, and the last one
        end

        def self.site(row : Store::FlowRow) : Site
          {row.scheme, row.host.downcase, row.port}
        end

        # The address an override dials is part of it: correcting one makes this another origin.
        # So keep a `Site`, not this, for a flow that has to wait.
        def self.origin(site : Site, overrides : Gori::HostOverrides? = nil) : String
          scheme, host, port = site
          "#{scheme}://#{host}:#{port} #{overrides.try(&.connect_address(host))}"
        end

        def self.origin(row : Store::FlowRow, overrides : Gori::HostOverrides? = nil) : String
          origin(site(row), overrides)
        end

        def held?(origin : String) : Bool
          (till = @silences[origin]?.try(&.held_until)) ? @clock.call < till : false
        end

        # Has a flow of this origin been given up, with no answer since?
        def in_doubt?(origin : String) : Bool
          @silences.has_key?(origin)
        end

        # End every hold and start each count again. The origins stay in doubt, so the next flow of
        # each asks at once.
        def end_holds : Nil
          @silences.each_value do |silence|
            silence.held_until = nil
            silence.flows = 0
          end
        end

        def clear : Nil
          @silences.clear
          @drops.clear
        end

        # `detail`'s turn on `sender`. Asks at once when the origin is already in doubt.
        def turn(origin : String, detail : Store::FlowDetail, sender : Fuzz::Backend) : Turn
          turn = Turn.new(self, origin, detail, sender)
          turn.ask if in_doubt?(origin)
          turn
        end

        # Did this send wait for an answer that never came? A refused connection or a send the
        # scope blocked fails at once, and costs the scan nothing.
        def silent?(result : Repeater::Result, wait : Time::Span = @timeout) : Bool
          !result.ok? && result.duration_us >= wait.total_microseconds / 2
        end

        # How long to wait for an origin whose slowest answer took `slowest`, nil for the full timeout.
        protected def wait(origin : String, slowest : Time::Span) : Time::Span?
          count, last = @drops[origin]? || return
          return if count < DROPS || @clock.call - last > DROPS_AGE
          wait = slowest * PATIENCE
          # Whole seconds above the least one, so that a sender is not built anew for every answer.
          wait = wait > @min_wait ? wait.total_seconds.ceil.seconds : @min_wait
          wait if wait < @timeout
        end

        protected def dropped(origin : String) : Nil
          count = @drops.delete(origin).try(&.[0]) || 0
          @drops[origin] = {count + 1, @clock.call}
          @drops.shift if @drops.size > ORIGINS_MAX
        end

        def answered(origin : String) : Nil
          @silences.delete(origin)
        end

        # True when this put the origin on hold for the first time since it last answered.
        def unanswered(origin : String) : Bool
          @drops.delete(origin) # it was down, which says nothing about a filter
          silence = @silences[origin] ||= Silence.new
          @silences.shift if @silences.size > ORIGINS_MAX
          silence.flows += 1
          return false if silence.flows < SILENT_FLOWS
          silence.held_until = @clock.call + silence.hold
          silence.hold = {silence.hold * 2, HOLD_MAX}.min
          silence.flows == SILENT_FLOWS
        end

        # One flow's checks. `over?` once the flow is given up; the loop stops there.
        class Turn
          getter? over = false
          getter? paused = false # this turn is the one that put the origin on hold

          @silent = 0
          @slowest : Time::Span? = nil # nil until a request of this turn was answered
          @wait : Time::Span? = nil    # what the last one was given, nil for the full timeout

          def initialize(@breaker : Breaker, @origin : String, @detail : Store::FlowDetail,
                         @sender : Fuzz::Backend)
          end

          # `timed`: how long the answer takes is what the check reads, so it gets the full timeout, and
          # says nothing about the others: a `sleep` that worked is not how slow the host is.
          def send(request : Bytes, timed : Bool = false) : Repeater::Result
            sender = @sender
            @wait = wait = timed ? nil : @slowest.try { |slowest| @breaker.wait(@origin, slowest) }
            verbatim = Fuzz::Backend.all_verbatim(request)
            result = wait && sender.is_a?(WireSender) ? sender.send(request, verbatim, wait) : sender.send(request, verbatim)
            return result if timed
            if result.ok?
              took(result)
            elsif result.timed_out? && result.head.empty?
              @breaker.dropped(@origin)
            end
            result
          end

          private def took(result : Repeater::Result) : Nil
            span = {result.duration_us, @detail.row.duration_us || 0_i64}.max.microseconds
            @slowest = {@slowest || span, span}.max
          end

          # The result of a check's first probe. One `replayed` from an earlier check says nothing
          # about the origin now.
          def note(result : Repeater::Result, replayed : Bool = false) : Nil
            return if replayed
            if !@breaker.silent?(result, @wait || @breaker.timeout)
              @silent = 0
              @breaker.answered(@origin)
            elsif (@silent += 1) >= SILENT_PROBES
              ask
            end
          end

          protected def ask : Nil
            @silent = 0
            case captured_unanswered?
            when true
              @over = true
              @paused = @breaker.unanswered(@origin)
            when false
              @breaker.answered(@origin)
            end
          end

          # nil when it could not be asked: that settles nothing, so the flow goes on and the origin
          # stays as it was. A write is never asked, `allow_unsafe` or not. This is the request with
          # its real values, a slow origin may well act on it, and it is asked after every hold. It gets
          # the full timeout, and the time it takes is how slow the origin is.
          private def captured_unanswered? : Bool?
            return unless SAFE_METHODS.includes?(@detail.row.method.upcase)
            result = send(Repeater::FlowRequest.build(@detail).bytes, timed: true)
            took(result) if result.ok?
            @breaker.silent?(result)
          rescue ex
            ::Log.debug(exception: ex) { "probe: the captured request could not be re-sent" }
            nil
          end
        end
      end
    end
  end
end
