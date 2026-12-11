require "./types"
require "./evidence"
require "./insertion_points"
require "../../json_spans"
require "../../fuzz/content_length"
require "../../discover/fingerprint"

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
      # A `$ne` leg answered 400/403/406/429 or 5xx is a filter or an error page, not a query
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
        SIMHASH_DISTANCE            =  3

        # Status codes that mean "blocked or broken", never "a different set of documents". 400 is
        # here because an input filter that knows one operator name and not the other refuses only
        # that leg, which reads exactly like the oracle; a query that ran answers 2xx/3xx/404.
        NOT_A_RESULT = Set{400, 403, 406, 429}

        def info : RuleInfo
          RuleInfo.new("nosql_operator_injection", "NoSQL operator injection",
            "Rewrites each query, form or JSON parameter as an equal / not-equal query-operator pair; " \
            "flags a parameter whose equal leg matches the baseline while its not-equal leg diverges.",
            Category::ACTIVE)
        end

        # 2 baselines + a ($ne, $eq) pair per param, ≤3 params by default.
        def requests_per_flow : Range(Int32, Int32)
          4..(2 + 2 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          params = [] of Param
          slots.each do |slot|
            # `$ne` first: a rate limiter tripping mid-sequence can then only spoil the `$eq`
            # leg, which declines, instead of forging the oracle.
            followups << with_operator(detail, s.path, slot, "ne")
            followups << with_operator(detail, s.path, slot, "eq")
            params << Param.new(slot.loc.label, slot.name, slot.raw_value)
          end
          Plan.new(baseline, params, InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots), followups)
        end

        # [base, base2, (ne, eq) per param].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          base = stable_baseline(results) || return [] of Detection
          per = legs_per_param(plan) || return [] of Detection
          hits = [] of String
          plan.params.each_with_index do |param, i|
            hits << "#{param.location} param `#{param.name}`" if oracle?(results[2 + i * per]?, results[3 + i * per]?, base)
          end
          return [] of Detection if hits.empty?
          [Detection.new("nosql_operator_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "NoSQL operator injection (operator differential)", Store::Severity::Medium,
            hits.join(", ")[0, 120], detail.row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The `$eq` leg is the baseline page and the `$ne` leg a different, non-error one.
        private def oracle?(ne : Repeater::Result?, eq : Repeater::Result?, base : {Int32, UInt64}) : Bool
          return false unless ne && eq && Evidence.complete?(ne) && Evidence.complete?(eq)
          ne_fp = fingerprint(ne)
          return false if NOT_A_RESULT.includes?(ne_fp[0]) || ne_fp[0] >= 500
          same?(fingerprint(eq), base) && !same?(ne_fp, base)
        end

        # The request with `slot` turned into `name[$op]=value` (query/form) or
        # `"name":{"$op":value}` (JSON), every other byte the captured one.
        private def with_operator(detail : Store::FlowDetail, path : String, slot : InsertionPoints::Slot,
                                  op : String) : Bytes
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          query = Active.origin_form(target).partition('?')[2]
          body = detail.request_body || Bytes.empty
          case slot.loc
          when .query?
            query = renamed(query, slot, op)
          when .form?
            body = renamed(String.new(body), slot, op).to_slice
          else
            body = wrapped_json(body, slot.name, op)
          end
          bytes = rebuild_query(detail.request_head, body, path, query)
          slot.loc.query? ? bytes : Fuzz::ContentLength.sync(bytes, true)
        end

        private def renamed(pairs : String, slot : InsertionPoints::Slot, op : String) : String
          list = pairs.split('&')
          list[slot.index] = "#{slot.raw_name}%5B%24#{op}%5D=#{slot.raw_value}"
          list.join('&')
        end

        # Every top-level string member named `name` wrapped as `{"$op":<value>}`, the value's
        # own bytes kept. A duplicated key is wrapped at every occurrence, as `InsertionPoints` does.
        private def wrapped_json(body : Bytes, name : String, op : String) : Bytes
          root = JsonSpans.root_object(body) || return body
          io = IO::Memory.new(body.size + 32)
          pos = 0
          root.members.each do |m|
            next unless m.key == name && m.string?(body)
            io.write(body[pos, m.value_start - pos])
            io << %({"\\u0024#{op}":)
            io.write(body[m.value_start, m.value_end - m.value_start])
            io << '}'
            pos = m.value_end
          end
          io.write(body[pos, body.size - pos])
          io.to_slice
        end

        private def stable_baseline(results : Array(Repeater::Result)) : {Int32, UInt64}?
          a, b = results[0]?, results[1]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          fa = fingerprint(a)
          same?(fa, fingerprint(b)) ? fa : nil
        end

        private def fingerprint(result : Repeater::Result) : {Int32, UInt64}
          {probe_status(result), Discover::Fingerprint.simhash(decoded_body(result.head, result.body) || Bytes.empty, skip_mixed_tokens: false)}
        end

        private def same?(a : {Int32, UInt64}, b : {Int32, UInt64}) : Bool
          a[0] == b[0] && Discover::Fingerprint.hamming(a[1], b[1]) <= SIMHASH_DISTANCE
        end
      end
    end
  end
end
