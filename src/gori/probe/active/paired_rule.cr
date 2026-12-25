require "./types"
require "./evidence"
require "./insertion_points"
require "./differential"

module Gori
  module Probe
    module Active
      # A rule that asks each question as a pair: a probe whose answer must be UNLIKE the captured
      # page when the server evaluates it, and one whose answer must be LIKE it. This is the request
      # order and the judgement `sqli_boolean_based`, `nosql_operator_injection` and
      # `backslash_powered` share:
      #
      #   [captured, unlike per pair, captured, like per pair, captured + cache buster ×3,
      #    (unlike, like, unlike, like) per pair]
      #
      # Most parameters reach no interpreter, and their unlike leg is the captured page. So the
      # unlike legs go first, and what cannot change the verdict is not sent: nothing after them when
      # none differs, no like leg for one that does not, and no repeat for a pair that is not a
      # candidate or whose first repeat failed.
      #
      # On a page that words itself anew every time the status and the error message still tell
      # (`Differential.baseline`).
      #
      # A page that varies by itself can hand one leg the odd render, so a candidate must hold: the
      # captured request still gets its page under a URL no cache has seen
      # (`Differential::Baseline#held?`), the pair shows the same difference twice more, and all
      # three unlike legs got one answer. Two pairs were not enough: a page with a second variant on
      # one render in five (a promotion, an error) passed one parameter in a hundred.
      #
      # An unlike leg always goes before its like leg: a rate limiter or WAF that trips mid-sequence
      # can then only spoil the LATER leg, which declines, instead of forging the difference.
      #
      # A rule can put GATES before the pairs, requests that trip the interpreter behind some of them.
      # A pair whose gate got the captured page is not asked, nor is a gate with no pair behind it.
      abstract class PairedRule < Rule
        CONTROLS = 3
        REPEATS  = 2

        # Statuses a limiter or an overloaded gateway answers with. On an unlike leg they are no
        # answer to its question.
        TRANSIENT_STATUSES = {408, 429, 503, 504}

        # An answer as a page, without the probe's own echo.
        private abstract def page(plan : Plan, result : Repeater::Result) : Differential::Page

        # How many gates `plan` has, and which of them stands before pair `index`.
        private def gates(plan : Plan) : Int32
          0
        end

        private def gate(plan : Plan, index : Int32) : Int32?
          nil
        end

        # Whether an unlike leg's status says that nothing was evaluated.
        private def no_answer?(status : Int32) : Bool
          TRANSIENT_STATUSES.includes?(status)
        end

        # `pairs` are the (unlike, like) requests of every pair; `repeats` the same questions, spelled
        # so that no cache answers them, REPEATS pairs in a row for each.
        protected def paired_followups(detail : Store::FlowDetail, pairs : Array({Bytes, Bytes}),
                                       repeats : Array({Bytes, Bytes}), gates = [] of Bytes) : Array(Bytes)
          captured = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          gates + pairs.map(&.[0]) + [captured] + pairs.map(&.[1]) + Array.new(CONTROLS) { uncached(captured) } +
            repeats.flat_map(&.to_a)
        end

        # The most requests `pairs` pairs cost, for `requests_per_flow`.
        protected def self.most(pairs : Int32, gates : Int32 = 0) : Int32
          2 + gates + CONTROLS + (2 + 2 * REPEATS) * pairs
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pairs = pair_count(plan) || return true
          gates = gates(plan)
          # Asked after every request, and a page costs milliseconds to read, so first whether this
          # is a point to decide at.
          case results.size - gates
          when 1 - gates     then !Evidence.complete?(results[0])
          when 1 + pairs     then (0...pairs).none? { |i| moved?(plan, results, unlike_leg(plan, i)) }
          when 2 + pairs     then baseline(plan, results).nil?
          when 2 + 2 * pairs then (0...pairs).none? { |i| difference(plan, results, i) }
          when 2 + 2 * pairs + CONTROLS
            (0...pairs).none? { |i| held?(plan, results, i) }
          else
            false
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          pairs = pair_count(plan) || return true
          at = results.size - gates(plan)
          return (0...pairs).none? { |i| gate(plan, i) == results.size - 1 } if at < 1
          return barred?(plan, results, at - 1) if at <= pairs
          like = at - 2 - pairs
          return false if like < 0
          return !moved?(plan, results, unlike_leg(plan, like)) if like < pairs
          repeat = at - 2 - 2 * pairs - CONTROLS
          return false if repeat < 0
          pair, leg = repeat.divmod(2 * REPEATS)
          # The like leg of a repeat follows its unlike leg.
          return !moved?(plan, results, results.size - 1) if leg.odd?
          !held?(plan, results, pair) || (1..leg // 2).any? { |round| difference(plan, results, pair, round).nil? }
        end

        # The pairs that showed the difference every time, with everything around them steady.
        protected def confirmed(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          pairs = pair_count(plan) || return [] of Int32
          base = baseline(plan, results)
          return [] of Int32 unless base
          (0...pairs).select do |i|
            next false unless held?(plan, results, i)
            first = difference(plan, results, i) || next false
            (1..REPEATS).all? do |round|
              again = difference(plan, results, i, round) || next false
              base.one_answer?(first, again)
            end
          end
        end

        # Where the unlike leg of pair `index` sits.
        protected def unlike_leg(plan : Plan, index : Int32) : Int32
          1 + gates(plan) + index
        end

        private def pair_count(plan : Plan) : Int32?
          legs = plan.followups.size - gates(plan) - 1 - CONTROLS
          each = 2 + 2 * REPEATS
          legs > 0 && legs.divisible_by?(each) ? legs // each : nil
        end

        # {unlike, like} of pair `index`: the first time in round 0, then its repeats.
        private def legs(plan : Plan, index : Int32, round : Int32) : {Int32, Int32}
          pairs = pair_count(plan) || 0
          gates = gates(plan)
          return {unlike_leg(plan, index), 2 + gates + pairs + index} if round == 0
          at = 2 + gates + 2 * pairs + CONTROLS + 2 * REPEATS * index + 2 * (round - 1)
          {at, at + 1}
        end

        # Whether the gate of pair `index` says that no interpreter saw it, that a limiter is counting,
        # or nothing at all until the timeout, which is what the pair would then wait for too.
        private def barred?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          gate = gate(plan, index) || return false
          result = results[1 + gate]? || return false
          return true if result.timed_out?
          return false unless Evidence.complete?(result)
          return true if probe_status(result) == 429
          !Differential::Baseline.moved?(page(plan, results[0]), page(plan, result))
        end

        # Did the unlike leg at `at` get another page?
        private def moved?(plan : Plan, results : Array(Repeater::Result), at : Int32) : Bool
          other = unlike_page(plan, results[at]?) || return false
          Differential::Baseline.moved?(page(plan, results[0]), other)
        end

        private def unlike_page(plan : Plan, result : Repeater::Result?) : Differential::Page?
          return nil unless result && Evidence.complete?(result) && !no_answer?(probe_status(result))
          page(plan, result)
        end

        # The unlike page of pair `index`, when its two legs answered as an evaluated pair does.
        private def difference(plan : Plan, results : Array(Repeater::Result), index : Int32, round : Int32 = 0) : Differential::Page?
          unlike, like = legs(plan, index, round)
          other = unlike_page(plan, results[unlike]?) || return nil
          same = results[like]?
          return nil unless same && Evidence.complete?(same)
          base = baseline(plan, results) || return nil
          other if base.oracle?(page(plan, same), other)
        end

        # Whether pair `index` is a candidate that the controls speak for.
        private def held?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          pairs = pair_count(plan) || return false
          unlike = difference(plan, results, index) || return false
          controls = results[2 + gates(plan) + 2 * pairs, CONTROLS]? || return false
          return false unless controls.size == CONTROLS && controls.all? { |r| Evidence.answered?(r) }
          base = baseline(plan, results) || return false
          base.held?(controls.map { |r| page(plan, r) }, unlike)
        end

        private def baseline(plan : Plan, results : Array(Repeater::Result)) : Differential::Baseline?
          a, b = results[0]?, results[1 + gates(plan) + (pair_count(plan) || return nil)]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          Differential.baseline(page(plan, a), page(plan, b))
        end
      end
    end
  end
end
