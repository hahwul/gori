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
      # An unlike leg goes before its like leg: a rate limiter or WAF that trips mid-sequence
      # can then only spoil the LATER leg, which declines, instead of forging the difference. Where the
      # first pair is asked the other way round (below), the captured request behind the unlike legs, the
      # controls and the repeats say the same, and the last like leg goes out twice (`steady?`).
      #
      # A rule can put GATES before the pairs, requests that trip the interpreter behind some of them.
      # A pair whose gate got the captured page is not asked, nor is a gate with no pair behind it.
      #
      # A gate also tells a parameter that is looked up somewhere from one that does nothing. For the
      # first kind the unlike leg settles nothing, since every other value gets another page, while the
      # like leg does: only an interpreter gives it the captured one. So behind a gate that got another
      # page the like leg goes first, and the captured request once more before it, until one like leg
      # got the captured page: the quotes alone may be refused where nothing reads the value. With gates
      # the order is
      #
      #   [captured, gates, captured, like per pair, unlike per pair, captured, like per pair, …]
      #
      # of which a pair's like leg goes out once, in either place. The captured request goes out again
      # behind the unlike legs whenever one of them differs: it shows a limiter that tripped, or an account
      # that is locked, before the rest is asked.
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

        # The gate whose answer says which leg of pair `index` goes first, whether or not the pair stands
        # behind it.
        private def teller(plan : Plan, index : Int32) : Int32?
          gate(plan, index)
        end

        # Whether gate number `gate` is asked: one that no pair stands behind says nothing.
        private def gate_asked?(plan : Plan, gate : Int32) : Bool
          (0...(pair_count(plan) || 0)).any? { |i| gate(plan, i) == gate }
        end

        # Whether an unlike leg's status says that nothing was evaluated.
        private def no_answer?(status : Int32) : Bool
          TRANSIENT_STATUSES.includes?(status)
        end

        # `pairs` are the (unlike, like) requests of every pair; `repeats` the same questions, spelled
        # so that no cache answers them, REPEATS pairs in a row for each, and with gates the last like leg
        # twice.
        protected def paired_followups(detail : Store::FlowDetail, pairs : Array({Bytes, Bytes}),
                                       repeats : Array({Bytes, Bytes}), gates = [] of Bytes) : Array(Bytes)
          captured = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          early = gates.empty? ? [] of Bytes : [captured] + pairs.map(&.[1])
          gates + early + pairs.map(&.[0]) + [captured] + pairs.map(&.[1]) + Array.new(CONTROLS) { uncached(captured) } +
            repeats.each_slice(REPEATS).flat_map { |pair| pair.flat_map(&.to_a) + (gates.empty? ? [] of Bytes : [pair.last[1]]) }.to_a
        end

        # The most requests `pairs` pairs cost, for `requests_per_flow`.
        protected def self.most(pairs : Int32, gates : Int32 = 0) : Int32
          once = gates > 0 ? 1 : 0
          2 + gates + once + CONTROLS + (2 + 2 * REPEATS + once) * pairs
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pairs = pair_count(plan) || return true
          # Asked after every request, and a page costs milliseconds to read, so first whether this
          # is a point to decide at.
          case results.size
          when 1                           then !Evidence.complete?(results[0])
          when unlike_leg(plan, 0) - pairs then early?(results, plan) && baseline(plan, results).nil?
          when unlike_leg(plan, pairs)     then (0...pairs).none? { |i| moved?(plan, results, unlike_leg(plan, i)) }
          when unlike_leg(plan, pairs) + 1 then turned?(plan, results)
          when controls_at(plan, pairs)    then (0...pairs).none? { |i| difference(plan, results, i) }
          when controls_at(plan, pairs) + CONTROLS
            (0...pairs).none? { |i| held?(plan, results, i) }
          else
            false
          end
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          pairs = pair_count(plan) || return true
          at, gates = results.size, gates(plan)
          return !gate_asked?(plan, at - 1) if at <= gates
          unlike = at - unlike_leg(plan, 0)
          return needless_early?(plan, results, unlike + pairs) if unlike < 0
          return needless_unlike?(plan, results, unlike) if unlike < pairs
          like = unlike - pairs - 1
          return false if like < 0
          return early?(results, plan, like) || !moved?(plan, results, unlike_leg(plan, like)) if like < pairs
          repeat = like - pairs - CONTROLS
          repeat >= 0 && needless_repeat?(plan, results, repeat)
        end

        private def needless_repeat?(plan : Plan, results : Array(Repeater::Result), repeat : Int32) : Bool
          pair, leg = repeat.divmod(repeats(plan))
          return true if leg == 0 && (0...pair).any? { |i| one_param?(plan, i, pair) && confirmed?(plan, results, i) }
          # The like leg of a repeat follows its unlike leg.
          return !moved?(plan, results, results.size - 1) if leg.odd?
          !held?(plan, results, pair) || (1..leg // 2).any? { |round| difference(plan, results, pair, round).nil? }
        end

        # Whether the captured request behind the unlike legs got no page to compare with, or another one
        # than it did before them.
        private def turned?(plan : Plan, results : Array(Repeater::Result)) : Bool
          late, base = results.last, baseline(plan, results)
          base.nil? || !Evidence.complete?(late) || !base.like?(page(plan, late))
        end

        # Of the requests between the gates and the unlike legs: the captured one (`index` -1) goes out
        # when a like leg does, and that of a pair whose gate got another page, unless one behind the same
        # gate has got the captured page already.
        private def needless_early?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          if index < 0
            tellers = (0...(pair_count(plan) || 0)).compact_map { |i| teller(plan, i) }.uniq!
            return tellers.none? { |gate| told?(plan, results, gate) }
          end
          gate = teller(plan, index) || return true
          return true if !early?(results, plan) || !told?(plan, results, gate) || barred?(plan, results, index)
          (0...index).any? { |i| teller(plan, i) == gate && early?(results, plan, i) && even?(plan, results, i) }
        end

        # After an early like leg that did not get the captured page, the unlike one can prove nothing.
        private def needless_unlike?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          early?(results, plan, index) ? !even?(plan, results, index) : barred?(plan, results, index)
        end

        # Whether the leg of pair `index` that was asked first got the captured page. On a long page another
        # one can be near it all the same, so the page that the gate got is none (`as_gate?`).
        private def even?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          result = results[first_leg(plan, results, index)]? || return false
          return false unless Evidence.complete?(result) && (base = baseline(plan, results))
          got = page(plan, result)
          base.like?(got) && !as_gate?(plan, results, index, base, got)
        end

        # Whether `got`, on a page that has one shape, has the one that the gate of pair `index` got
        # instead. Not for a pair without quotes: where they are taken out of the value, `7'"` and `7 AND 1=1`
        # are the same query, and may differ from the captured page by a word that goes with `7` alone.
        private def as_gate?(plan : Plan, results : Array(Repeater::Result), index : Int32,
                             base : Differential::Baseline, got : Differential::Page) : Bool
          base.exact && !got.same_shape?(base.page) && quoted?(plan, index) && gates_page?(plan, results, index, got)
        end

        # Whether `got` is the page that the gate of pair `index` got.
        private def gates_page?(plan : Plan, results : Array(Repeater::Result), index : Int32, got : Differential::Page) : Bool
          gate = teller(plan, index).try { |i| results[1 + i]? } || return false
          Evidence.answered?(gate) && got.same_shape?(page(plan, gate))
        end

        # Whether the legs of pair `index` are nothing without the quotes that they hold.
        private def quoted?(plan : Plan, index : Int32) : Bool
          false
        end

        # Whether `gate` got another page, by what the captured one does by itself once that is known.
        private def told?(plan : Plan, results : Array(Repeater::Result), gate : Int32) : Bool
          result = results[1 + gate]? || return false
          return false unless Evidence.answered?(result)
          base = baseline(plan, results) if early?(results, plan)
          base ? base.unlike?(page(plan, result)) : Differential::Baseline.moved?(page(plan, results[0]), page(plan, result))
        end

        # Whether the captured request, or the like leg of pair `index`, went out before the unlike legs.
        private def early?(results : Array(Repeater::Result), plan : Plan, index : Int32 = -1) : Bool
          return false if gates(plan) == 0
          !!results[early_like(plan, index)]?.try { |result| !Evidence.unsent?(result) }
        end

        private def early_like(plan : Plan, index : Int32) : Int32
          2 + gates(plan) + index
        end

        # The leg of pair `index` that was asked first.
        private def first_leg(plan : Plan, results : Array(Repeater::Result), index : Int32) : Int32
          early?(results, plan, index) ? early_like(plan, index) : unlike_leg(plan, index)
        end

        # The pairs that showed the difference every time, with everything around them steady.
        protected def confirmed(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          (0...(pair_count(plan) || 0)).select { |i| confirmed?(plan, results, i) }
        end

        private def confirmed?(plan : Plan, results : Array(Repeater::Result), index : Int32) : Bool
          base = baseline(plan, results)
          return false unless base && held?(plan, results, index)
          first = difference(plan, results, index) || return false
          return false unless steady?(plan, results, index, base, first)
          like = like_page(plan, results, index, 0)
          apart, one = base.apart?(like, first), true
          # Near the captured page is the default one too, that any value gets which is no number.
          return false if !apart && gates_page?(plan, results, index, like)
          (1..REPEATS).all? do |round|
            again = difference(plan, results, index, round) || next false
            page = like_page(plan, results, index, round)
            apart &&= base.apart?(page, again)
            one &&= like.same_shape?(page)
            (apart || one) && base.one_answer?(first, again)
          end
        end

        private def like_page(plan : Plan, results : Array(Repeater::Result), index : Int32, round : Int32) : Differential::Page
          page(plan, results[legs(plan, results, index, round)[1]])
        end

        # Whether two pairs ask about one parameter, which is reported once.
        private def one_param?(plan : Plan, pair : Int32, other : Int32) : Bool
          false
        end

        # Whether pair `index` got the captured page for its like leg twice in a row. What lets every other
        # request through, a limiter that counts the suspicious ones alone, answers all the pairs as an
        # injection does, and not this.
        private def steady?(plan : Plan, results : Array(Repeater::Result), index : Int32,
                            base : Differential::Baseline, unlike : Differential::Page) : Bool
          return true if gates(plan) == 0
          again = results[legs(plan, results, index, REPEATS)[1] + 1]? || return false
          Evidence.complete?(again) && base.oracle?(page(plan, again), unlike)
        end

        # How many requests repeat one pair.
        private def repeats(plan : Plan) : Int32
          2 * REPEATS + (gates(plan) > 0 ? 1 : 0)
        end

        # Where the unlike leg of pair `index` sits.
        protected def unlike_leg(plan : Plan, index : Int32) : Int32
          gates = gates(plan)
          1 + gates + (gates == 0 ? 0 : 1 + (pair_count(plan) || 0)) + index
        end

        private def controls_at(plan : Plan, pairs : Int32) : Int32
          unlike_leg(plan, 0) + 2 * pairs + 1
        end

        private def pair_count(plan : Plan) : Int32?
          gates = gates(plan)
          legs = plan.followups.size - gates - 1 - CONTROLS
          each = 2 + repeats(plan)
          legs, each = legs - 1, each + 1 if gates > 0
          legs > 0 && legs.divisible_by?(each) ? legs // each : nil
        end

        # {unlike, like} of pair `index`: the first time in round 0, then its repeats.
        private def legs(plan : Plan, results : Array(Repeater::Result), index : Int32, round : Int32) : {Int32, Int32}
          pairs = pair_count(plan) || 0
          unlike = unlike_leg(plan, index)
          return {unlike, early?(results, plan, index) ? early_like(plan, index) : unlike + pairs + 1} if round == 0
          at = controls_at(plan, pairs) + CONTROLS + repeats(plan) * index + 2 * (round - 1)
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

        # Did the unlike leg at `at` get another page, as far as the captured one is known by then?
        private def moved?(plan : Plan, results : Array(Repeater::Result), at : Int32) : Bool
          other = unlike_page(plan, results[at]?) || return false
          base = baseline(plan, results) || return Differential::Baseline.moved?(page(plan, results[0]), other)
          base.unlike?(other)
        end

        private def unlike_page(plan : Plan, result : Repeater::Result?) : Differential::Page?
          return nil unless result && Evidence.complete?(result) && !no_answer?(probe_status(result))
          page(plan, result)
        end

        # The unlike page of pair `index`, when its two legs answered as an evaluated pair does.
        private def difference(plan : Plan, results : Array(Repeater::Result), index : Int32, round : Int32 = 0) : Differential::Page?
          unlike, like = legs(plan, results, index, round)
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
          controls = results[controls_at(plan, pairs), CONTROLS]? || return false
          return false unless controls.size == CONTROLS && controls.all? { |r| Evidence.answered?(r) }
          base = baseline(plan, results) || return false
          base.held?(controls.map { |r| page(plan, r) }, unlike)
        end

        private def baseline(plan : Plan, results : Array(Repeater::Result)) : Differential::Baseline?
          pairs = pair_count(plan) || return nil
          a, b = results[0]?, results[early?(results, plan) ? early_like(plan, -1) : unlike_leg(plan, pairs)]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          Differential.baseline(page(plan, a), page(plan, b))
        end
      end

      # A paired rule with one pair per parameter, whose gates are the quotes of `error_based_sqli`: they
      # say which leg goes first, and are no reason not to ask a pair, since what reads a backslash or an
      # operator may well take a quote. They cost nothing where the SQL rules are on.
      module QuotedFirst
        private def gates(plan : Plan) : Int32
          plan.params.size
        end

        private def teller(plan : Plan, index : Int32) : Int32?
          index
        end

        private def gate_asked?(plan : Plan, gate : Int32) : Bool
          true
        end
      end
    end
  end
end
