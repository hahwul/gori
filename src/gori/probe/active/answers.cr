require "./evidence"

module Gori
  module Probe
    module Active
      # The answers of one flow's checks that a later check would ask for again. The rules that
      # compare pages each start from the captured request, and both SQL rules break a value with the
      # same quotes. `Plan#shared` says which requests of a plan may be answered from here, and
      # everything that has to be asked anew (a second baseline, a repeat) stays outside of it.
      class Answers
        # A page may have changed since.
        FRESH = 10.seconds

        # What is kept lives as long as the flow's checks run.
        MAX_KEPT = 16
        MAX_BODY = 512 * 1024

        def initialize
          @kept = {} of Bytes => {Repeater::Result, Time::Instant}
        end

        # The answer to `request` where it is known, else what the block gets for it.
        def fetch(request : Bytes, & : -> Repeater::Result) : Repeater::Result
          if (known = @kept[request]?) && known[1].elapsed < FRESH
            return known[0]
          end
          result = yield
          if @kept.size < MAX_KEPT && Evidence.answered?(result) && (result.body.try(&.size) || 0) <= MAX_BODY
            @kept[request] = {result, Time.instant}
          end
          result
        end
      end
    end
  end
end
