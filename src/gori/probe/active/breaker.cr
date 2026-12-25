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
      # time. A host's checks run one after another, and each waits its timeout out: one unanswered
      # endpoint cost four minutes, during which nothing else of that host was probed.
      #
      # Silence alone proves nothing. A filter that drops attack payloads is silent for several
      # checks in a row and answers the next one, and some endpoints hold every request open. So a
      # silent streak only raises the question, and the CAPTURED request settles it: a flow is
      # given up when that goes unanswered too, and its origin is put on hold when that happened
      # to SILENT_FLOWS flows in a row. A hold runs out by itself, and the next flow asks again.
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

        # An origin whose last given-up flow has not been followed by an answer.
        private class Silence
          property flows = 0
          property hold : Time::Span = HOLD
          property held_until : Time::Instant? = nil
        end

        def initialize(@timeout : Time::Span, @clock : Proc(Time::Instant) = -> { Time.instant })
          @silences = {} of String => Silence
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
        end

        # `detail`'s turn on `sender`. Asks at once when the origin is already in doubt.
        def turn(origin : String, detail : Store::FlowDetail, sender : Fuzz::Backend) : Turn
          turn = Turn.new(self, origin, detail, sender)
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
                         @sender : Fuzz::Backend)
          end

          # The result of a check's first probe. One `replayed` from an earlier check says nothing
          # about the origin now.
          def note(result : Repeater::Result, replayed : Bool = false) : Nil
            return if replayed
            if !@breaker.silent?(result)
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
          # its real values, a slow origin may well act on it, and it is asked after every hold.
          private def captured_unanswered? : Bool?
            return unless SAFE_METHODS.includes?(@detail.row.method.upcase)
            request = Repeater::FlowRequest.build(@detail).bytes
            @breaker.silent?(@sender.send(request, Fuzz::Backend.all_verbatim(request)))
          rescue ex
            ::Log.debug(exception: ex) { "probe: the captured request could not be re-sent" }
            nil
          end
        end
      end
    end
  end
end
