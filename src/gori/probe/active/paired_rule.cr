require "./types"
require "./evidence"
require "./insertion_points"
require "./differential"

module Gori
  module Probe
    module Active
      # A rule that asks each question as a pair: a probe whose answer must be UNLIKE the captured
      # page when the server evaluates it, and one whose answer must be LIKE it. This is the request
      # order and the judgement `sqli_boolean_based` and `nosql_operator_injection` share:
      #
      #   [captured, captured, (unlike, like) per pair, captured + cache buster ×3, (unlike, like) per pair]
      #
      # What follows the first pairs is sent only when one of them is a candidate (`stop_after?`).
      # A page that varies by itself can hand one leg the odd render, so a candidate must hold
      # three more times: the captured request still gets its page under a URL no cache has seen
      # (`Differential::Baseline#held?`), the pair shows the same difference again, and both unlike
      # legs got one answer.
      #
      # The unlike leg goes first: a rate limiter or WAF that trips mid-sequence can then only spoil
      # the LATER leg, which declines, instead of forging the difference.
      abstract class PairedRule < Rule
        CONTROLS = 3

        # Leg `result` of pair `index` as a page without the probe's own echo; nil when its status
        # says that it is no answer to the question.
        private abstract def leg_page(result : Repeater::Result, index : Int32, unlike : Bool) : Differential::Page?

        # `first` and `again` are the (unlike, like) requests of every pair, in one order.
        protected def paired_followups(detail : Store::FlowDetail, first : Array(Bytes), again : Array(Bytes)) : Array(Bytes)
          captured = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          [captured] + first + Array.new(CONTROLS) { uncached(captured) } + again
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pairs = pair_count(plan) || return true
          controls = 2 + 2 * pairs
          again = results.size - controls - CONTROLS
          # Asked after every request, and a page costs milliseconds to read, so first whether this
          # is a point to decide at.
          return false unless results.size.in?(2, controls) || (again >= 0 && again.even?)
          base = baseline(results) || return true
          return false if results.size == 2
          return !candidate?(results, 0...pairs, base) if results.size == controls
          return !held?(results, controls, base) if again == 0
          !candidate?(results, again // 2...pairs, base)
        end

        # The pairs that showed the difference both times, with everything around them steady.
        protected def confirmed(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          none = [] of Int32
          base = baseline(results) || return none
          pairs = pair_count(plan) || return none
          return none unless held?(results, 2 + 2 * pairs, base)
          (0...pairs).select do |i|
            first = difference(results, 2 + 2 * i, i, base) || next false
            again = difference(results, 2 + 2 * pairs + CONTROLS + 2 * i, i, base) || next false
            base.one_answer?(first, again)
          end
        end

        # Where the unlike leg of pair `index` sits.
        protected def unlike_leg(index : Int32) : Int32
          2 + 2 * index
        end

        private def pair_count(plan : Plan) : Int32?
          legs = plan.followups.size - 1 - CONTROLS
          legs > 0 && legs.divisible_by?(4) ? legs // 4 : nil
        end

        private def candidate?(results : Array(Repeater::Result), pairs : Range(Int32, Int32), base : Differential::Baseline) : Bool
          pairs.any? { |i| !difference(results, 2 + 2 * i, i, base).nil? }
        end

        # The unlike leg's page when the pair at `at` shows the difference. A failed or truncated
        # leg makes the comparison unreliable, so it shows none.
        private def difference(results : Array(Repeater::Result), at : Int32, index : Int32,
                               base : Differential::Baseline) : Differential::Page?
          unlike, like = results[at]?, results[at + 1]?
          return nil unless unlike && like && Evidence.complete?(unlike) && Evidence.complete?(like)
          other = leg_page(unlike, index, true) || return nil
          same = leg_page(like, index, false) || return nil
          other if base.oracle?(same, other)
        end

        private def held?(results : Array(Repeater::Result), at : Int32, base : Differential::Baseline) : Bool
          controls = results[at, CONTROLS]? || return false
          return false unless controls.size == CONTROLS && controls.all? { |r| Evidence.answered?(r) }
          base.held?(controls.map { |r| captured_page(r) })
        end

        # nil to DECLINE the whole flow: a missing/failed/truncated baseline, or two baselines that
        # disagree, where every comparison would be a coin flip.
        private def baseline(results : Array(Repeater::Result)) : Differential::Baseline?
          a, b = results[0]?, results[1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          Differential.baseline(captured_page(a), captured_page(b))
        end

        private def captured_page(result : Repeater::Result) : Differential::Page
          Differential.answer(probe_status(result), result.head, decoded_text(result))
        end
      end
    end
  end
end
