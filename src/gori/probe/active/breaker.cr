require "log"
require "../../fuzz/engine"
require "../../host_overrides"
require "../../repeater/engine"
require "../../repeater/flow_request"
require "./types"

module Gori
  module Probe
    module Active
      # Notices an origin that has stopped answering, so that it does not take the whole scan's
      # time. The checks run one after another, and each waits its timeout out: one unanswered
      # endpoint cost four minutes, during which no other host was probed.
      #
      # Silence alone proves nothing. A filter that drops attack payloads is silent for several
      # checks in a row and answers the next one, and some endpoints hold every request open. So a
      # silent streak only raises the question, and the CAPTURED request settles it: a flow is
      # given up when that goes unanswered too, and its origin is put on hold when that happened
      # to SILENT_FLOWS flows in a row. A hold runs out by itself, and the next flow asks again.
      #
      # Used by both send loops, `Active.analyze` and the live `Analyzer`.
      class Breaker
        SILENT_PROBES = 3
        SILENT_FLOWS  = 3
        HOLD          = 1.minute
        HOLD_MAX      = 10.minutes
        ORIGINS_MAX   = 1_000

        # An origin whose last given-up flow has not been followed by an answer.
        private class Silence
          property flows = 0
          property hold : Time::Span = HOLD
          property held_until : Time::Instant? = nil
        end

        def initialize(@timeout : Time::Span, @clock : Proc(Time::Instant) = -> { Time.instant })
          @silences = {} of String => Silence
        end

        # The address an override dials is part of it: correcting one makes this another origin.
        def self.origin(row : Store::FlowRow, overrides : Gori::HostOverrides? = nil) : String
          "#{row.scheme}://#{row.host.downcase}:#{row.port} #{overrides.try(&.connect_address(row.host))}"
        end

        def held?(origin : String) : Bool
          (till = @silences[origin]?.try(&.held_until)) ? @clock.call < till : false
        end

        # Was the last flow of this origin given up?
        def in_doubt?(origin : String) : Bool
          @silences.has_key?(origin)
        end

        # End every hold, so the next flow of each held origin asks again.
        def end_holds : Nil
          @silences.each_value(&.held_until=(nil))
        end

        def clear : Nil
          @silences.clear
        end

        # `detail`'s turn on `sender`. Asks at once when the origin is already in doubt.
        def turn(origin : String, detail : Store::FlowDetail, sender : Fuzz::Backend, opts : Options) : Turn
          turn = Turn.new(self, origin, detail, sender, opts)
          turn.ask if in_doubt?(origin)
          turn
        end

        # Did this send wait for an answer that never came? A refused connection or a send the
        # scope blocked fails at once, and costs the scan nothing.
        def silent?(result : Repeater::Result) : Bool
          !result.ok? && result.duration_us >= @timeout.total_microseconds / 2
        end

        def answered(origin : String) : Nil
          @silences.delete(origin)
        end

        # True when this put the origin on hold for the first time since it last answered.
        def unanswered(origin : String) : Bool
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

          def initialize(@breaker : Breaker, @origin : String, @detail : Store::FlowDetail,
                         @sender : Fuzz::Backend, @opts : Options)
          end

          # The result of a check's first probe.
          def note(result : Repeater::Result) : Nil
            if !@breaker.silent?(result)
              @silent = 0
              @breaker.answered(@origin)
            elsif (@silent += 1) >= SILENT_PROBES
              ask
            end
          end

          protected def ask : Nil
            @silent = 0
            if captured_unanswered?
              @over = true
              @paused = @breaker.unanswered(@origin)
            else
              @breaker.answered(@origin)
            end
          end

          # A request that may not be sent again settles nothing, and the flow goes on.
          private def captured_unanswered? : Bool
            return false unless @opts.allow_unsafe || SAFE_METHODS.includes?(@detail.row.method.upcase)
            request = Repeater::FlowRequest.build(@detail).bytes
            @breaker.silent?(@sender.send(request, Fuzz::Backend.all_verbatim(request)))
          rescue ex
            ::Log.debug(exception: ex) { "probe: the captured request could not be re-sent" }
            false
          end
        end
      end
    end
  end
end
