require "./types"
require "./insertion_points"
require "./paired_rule"
require "./boolean_sqli"
require "./forbidden_method_bypass"
require "../../utf8"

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
      # does not, with the guards of `PairedRule` (the `sqli_boolean_based` discipline).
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
      # In a write the `$ne` leg names every document but the captured one, and so changes or deletes
      # them all. PUT, PATCH and DELETE are asked only under AGGRESSIVE; a POST goes out under the
      # unsafe opt-in, since that is how a login is sent.
      #
      # The operator names are spelled encoded (`%24` on the wire, `$` in JSON), so no `$NAME`
      # token appears in this file or the probe bytes (see the verbatim note in active.cr).
      class NosqlOperatorInjection < PairedRule
        include QuotedFirst

        # An operator that gets what the quotes got was taken for a part of the value, as they were.
        private def quoted?(plan : Plan, index : Int32) : Bool
          true
        end

        MAX_PROBE_PARAMS            =  6
        MAX_PROBE_PARAMS_AGGRESSIVE = 10

        # Status codes that mean "blocked or broken", never "a different set of documents". 400 is
        # here because an input filter that knows one operator name and not the other refuses only
        # that leg, which reads exactly like the oracle; a query that ran answers 2xx/3xx/404.
        # 422 is a validator's 400, and 408 no answer at all.
        NOT_A_RESULT = Set{400, 403, 406, 408, 422, 429}

        WRITE_METHODS = Set{"PUT", "PATCH", "DELETE"}

        def info : RuleInfo
          RuleInfo.new("nosql_operator_injection", "NoSQL operator injection",
            "Rewrites each query, form or JSON parameter as an equal / not-equal query-operator pair; " \
            "flags a parameter whose equal leg matches the baseline while its not-equal leg diverges.",
            Category::ACTIVE)
        end

        # One request for the captured page and one per param that reaches no query (≤3 params by
        # default); `PairedRule` has what a candidate adds.
        def requests_per_flow : Range(Int32, Int32)
          2..PairedRule.most(MAX_PROBE_PARAMS, gates: MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = asked(detail, opts) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def aggressive_only?(detail : Store::FlowDetail) : Bool
          opts = Options.new(allow_unsafe: true)
          s, _ = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return false
          write?(detail, s)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = asked(detail, opts) || return nil
          pair = ->(slot : InsertionPoints::Slot, brackets : {String, String}) do
            {"ne", "eq"}.map { |op| with_operator(detail, s.path, [slot], op, brackets) }
          end
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) }
          Plan.new(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES), params,
            InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots),
            paired_followups(detail, slots.map { |slot| pair.call(slot, BRACKETS[0]) },
              slots.flat_map { |slot| BRACKETS[1..].map { |brackets| pair.call(slot, brackets) } }, ErrorBasedSqli.quotes(detail, slots)),
            shared: 1 + slots.size, again: 1 + slots.size)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          hits = confirmed(plan, results)
          return [] of Detection if hits.empty?
          names = hits.map { |i| "#{plan.params[i].location} param `#{plan.params[i].name}`" }
          [Detection.new("nosql_operator_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "NoSQL operator injection (operator differential)", Store::Severity::Medium,
            names.join(", ")[0, 120], detail.row.id, leg: unlike_leg(plan, hits.first))]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # What `plan` and `dedup_key` both start from.
        private def asked(detail : Store::FlowDetail, opts : Options) : {InsertionPoints::Surface, Array(InsertionPoints::Slot)}?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          return nil if !opts.aggressive && write?(detail, s)
          {s, slots}
        end

        # Whether the application takes the request for a PUT, PATCH or DELETE: by its method, or by
        # the override a form (`_method=delete`, Rails and Laravel) or a client library puts on a
        # POST. Frameworks read an override on a POST alone.
        private def write?(detail : Store::FlowDetail, s : InsertionPoints::Surface) : Bool
          return WRITE_METHODS.includes?(s.method) unless s.method == "POST"
          return true if s.slots.any? { |slot| slot.name == "_method" && WRITE_METHODS.includes?(slot.value.upcase) }
          head = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          ForbiddenMethodBypass::OVERRIDE_HEADERS.any? do |name|
            WRITE_METHODS.includes?(head.headers.get?(name).to_s.strip.upcase)
          end
        end

        private def no_answer?(status : Int32) : Bool
          NOT_A_RESULT.includes?(status) || status >= 500
        end

        private def page(plan : Plan, result : Repeater::Result) : Differential::Page
          text = decoded_text(result)
          shown = SILENT.fetch(text) { BooleanBlindSqli.without_quotes(text).gsub(ECHO, "") }
          Differential.answer(probe_status(result), result.head, shown)
        end

        private SILENT = Recent(String, String).new(8)

        # The operator in a link that repeats the query string (`?user[$ne]=x&page=2`).
        ECHO = Utf8.tolerant(/(?:\[|%5B|&#91;)(?:\$|%24|&#36;)(?:ne|eq)(?:\]|%5D|&#93;)/i)

        # The brackets around the operator as each round spells them, so that no cache answers a repeat.
        BRACKETS = [{"%5B%24", "%5D"}, {"%5b%24", "%5D"}, {"%5B%24", "%5d"}]

        # The request with `slots`, all JSON or none, turned into `name[$op]=value` (query/form) or
        # `"name":{"$op":value}` (JSON), every other byte the captured one.
        private def with_operator(detail : Store::FlowDetail, path : String, slots : Array(InsertionPoints::Slot),
                                  op : String, brackets : {String, String}) : Bytes
          if slots.first.loc.json?
            before = %({"\\u0024#{op}":)
            change = InsertionPoints::Change.new(wrap: {before, "}"})
            return Fuzz::ContentLength.sync(InsertionPoints.build(detail, slots.map { |slot| {slot, change} }), true)
          end
          reshaped(detail, path, slots, "#{brackets[0]}#{op}#{brackets[1]}", "", "") { false }
        end
      end
    end
  end
end
