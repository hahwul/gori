require "./types"
require "./evidence"
require "./insertion_points"
require "./differential"

module Gori
  module Probe
    module Active
      # MongoDB-style operator injection. Express (`qs`), PHP and Rails parse `user[$ne]=x` into a
      # nested object, and a JSON body can carry one directly; an app that hands that value to a
      # document query as-is lets the caller swap equality for an operator (`$ne`, `$gt`, `$regex`),
      # the classic login and lookup bypass.
      #
      # Per parameter it renames the value into an operator pair whose ONLY difference is the
      # operator: `user[$eq]=alice` (the same query as `user=alice`) and `user[$ne]=alice` (every
      # document but that one). It flags when the `$eq` leg matches the baseline and the `$ne` leg
      # does not, behind a stable double baseline (the `sqli_boolean_based` discipline).
      #
      # The `$eq` leg is the control. What else could move the page when a key gains `[$ne]`: a
      # server that treats the bracketed name as an unknown or missing parameter, one that
      # stringifies the object (`[object Object]`, PHP `Array`), one that strips `$` keys, or one
      # that reflects the parameter name. Each of those answers `[$eq]` and `[$ne]` the same way, so
      # the `$eq` leg either diverges from the baseline too or the two legs agree, and the rule stays
      # silent. Only an operator actually evaluated makes `$eq` a no-op and `$ne` a different result.
      # A `$ne` leg answered 400/403/406/408/422/429 or 5xx is a filter or an error page, not a query
      # result, and is not read as the oracle.
      #
      # Medium, not High: the differential proves the operator is evaluated, not that evaluating
      # it is unintended. A REST layer that exposes query operators on a list endpoint by design
      # (Feathers, Strapi-style filters) produces the same oracle as a login that should not.
      #
      # The operator names are spelled encoded (`%24` on the wire, `$` in JSON), so no `$NAME`
      # token appears in this file or the probe bytes (see the verbatim note in active.cr).
      class NosqlOperatorInjection < Rule
        MAX_PROBE_PARAMS            =  3
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Status codes that mean "blocked or broken", never "a different set of documents". 400 is
        # here because an input filter that knows one operator name and not the other refuses only
        # that leg, which reads exactly like the oracle; a query that ran answers 2xx/3xx/404.
        # 422 is a validator's 400, and 408 no answer at all.
        NOT_A_RESULT = Set{400, 403, 406, 408, 422, 429}

        def info : RuleInfo
          RuleInfo.new("nosql_operator_injection", "NoSQL operator injection",
            "Rewrites each query, form or JSON parameter as an equal / not-equal query-operator pair; " \
            "flags a parameter whose equal leg matches the baseline while its not-equal leg diverges.",
            Category::ACTIVE)
        end

        # 2 baselines + a ($ne, $eq) pair per param (≤3 params by default), and the pairs once more
        # when one is a candidate.
        def requests_per_flow : Range(Int32, Int32)
          4..(2 + 4 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          2.times do
            slots.each do |slot|
              # `$ne` first: a rate limiter tripping mid-sequence can then only spoil the `$eq`
              # leg, which declines, instead of forging the oracle.
              followups << with_operator(detail, s.path, slot, "ne")
              followups << with_operator(detail, s.path, slot, "eq")
            end
          end
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) }
          Plan.new(baseline, params, InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots), followups)
        end

        # After the baselines when they disagree, after the first pairs when none is a candidate,
        # and between two confirming pairs once no candidate is left to confirm.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false if results.size < 2
          return baseline(results).nil? if results.size == 2
          pairs = plan.params.size
          sent = results.size - 2
          return false if sent < 2 * pairs || sent.odd?
          base = baseline(results) || return true
          (sent // 2 - pairs...pairs).none? { |i| oracle?(results, i, base) }
        end

        # [base, base2, (ne, eq) per param, the same pairs again]. The second pair is what tells
        # an evaluated operator from a page that happened to answer one leg differently.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = baseline(results) || return [] of Detection
          pairs = plan.params.size
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each_with_index do |param, i|
            next unless oracle?(results, i, base) && oracle?(results, pairs + i, base)
            hits << "#{param.location} param `#{param.name}`"
            leg ||= 2 + 2 * i
          end
          return [] of Detection if hits.empty?
          [Detection.new("nosql_operator_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "NoSQL operator injection (operator differential)", Store::Severity::Medium,
            hits.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # In pair `index` the `$eq` leg is the baseline page and the `$ne` leg a different,
        # non-error one.
        private def oracle?(results : Array(Repeater::Result), index : Int32, base : Differential::Baseline) : Bool
          ne, eq = results[2 + index * 2]?, results[3 + index * 2]?
          return false unless ne && eq && Evidence.complete?(ne) && Evidence.complete?(eq)
          return false if NOT_A_RESULT.includes?(probe_status(ne)) || probe_status(ne) >= 500
          base.oracle?(page(eq), page(ne))
        end

        # The request with `slot` turned into `name[$op]=value` (query/form) or
        # `"name":{"$op":value}` (JSON), every other byte the captured one.
        private def with_operator(detail : Store::FlowDetail, path : String, slot : InsertionPoints::Slot,
                                  op : String) : Bytes
          if slot.loc.json?
            opening = %({"\\u0024#{op}":)
            change = InsertionPoints::Change.new(wrap: {opening, "}"})
            return Fuzz::ContentLength.sync(InsertionPoints.build(detail, [{slot, change}]), true)
          end
          reshaped(detail, path, [slot], "%5B%24#{op}%5D", "", "") { false }
        end

        private def baseline(results : Array(Repeater::Result)) : Differential::Baseline?
          a, b = results[0]?, results[1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          Differential.baseline(page(a), page(b))
        end

        private def page(result : Repeater::Result) : Differential::Page
          Differential.page(probe_status(result), decoded_body(result.head, result.body) || Bytes.empty)
        end
      end
    end
  end
end
