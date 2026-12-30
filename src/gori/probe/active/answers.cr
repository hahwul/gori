require "./evidence"
require "./insertion_points"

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
        MAX_KEPT = 32
        MAX_BODY = 512 * 1024

        # Whether the last answer was one already known.
        getter? replayed = false

        @unanswered = [] of String

        def initialize
          @kept = {} of Bytes => Known
          @again = {} of Bytes => Known
        end

        # A rule's first probe got no answer.
        def unanswered(rule : Rule, plan : Plan) : Nil
          @unanswered << plan.dedup_key if rule.origin_wide?
        end

        # When the flow was given up the origin was away, and a question about it is not this flow's: the
        # next one asks again.
        def give_back(seen : Set(String)?, turn : Breaker::Turn) : Nil
          seen.try(&.subtract(@unanswered)) if turn.over?
        end

        # The answer to `request` where it is known and may be `shared`, else what the block gets for it.
        def fetch(request : Bytes, shared : Bool = true, & : -> Repeater::Result) : Repeater::Result
          @replayed = false
          known = @kept[request]?
          return replay(known) if shared && known && known.fresh?
          result = yield
          return result unless Evidence.answered?(result) && (result.body.try(&.size) || 0) <= MAX_BODY
          if shared
            @kept[request] = Known.new(result) if known || @kept.size < MAX_KEPT
          elsif known
            @again[request] = Known.new(result)
          end
          result
        end

        # The last answer but the first to `request`, which is asked again to see what the page does by
        # itself. Two answers say that to every check alike.
        def another(request : Bytes, & : -> Repeater::Result) : Repeater::Result
          known = @again[request]?
          return replay(known) if known && known.fresh?
          fetch(request, shared: false) { yield }
        end

        private def replay(known : Known) : Repeater::Result
          @replayed = true
          known.result
        end

        private record Known, result : Repeater::Result, at : Time::Instant = Time.instant do
          def fresh? : Bool
            at.elapsed < FRESH
          end
        end
      end
    end
  end
end
