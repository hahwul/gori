require "./types"
require "./evidence"
require "./differential"
require "./path_normalization_bypass"
require "../../miner/inject"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active access-control bypass via HTTP METHOD manipulation (sibling of ForbiddenBypass /
      # PathNormalizationBypass — those forge client-IP headers / mangle the path; this one varies
      # the method). A gateway ACL is often keyed on the exact method token or one verb: it denies
      # `GET /admin` but a case-insensitive backend still serves `gET /admin`, or a front-end that
      # never inspects a method-override header lets the backend re-dispatch the request to the
      # denied method. Passive analysis cannot tell such a control apart from any 401/403.
      #
      # For one in-scope flow whose captured response was 401/403 it re-sends the SAME resource:
      #   * default (safe): a CASE VARIANT of the captured method (`gET`), which a case-sensitive
      #     method ACL misses while a case-insensitive server routes it as the original — safe (same
      #     read semantics) and low-FP (a served case variant is a genuine ACL/server mismatch,
      #     never a HEAD-answers-200 coincidence);
      #   * under allow_unsafe: alternate WIRE methods (POST/PUT — state-mutating, opt-in), and the
      #     real method-override probe — an allowed wire verb carrying `X-HTTP-Method-Override:
      #     <the denied method>`, which a backend that honors the override serves as the denied
      #     method though the front-end saw an allowed one. The same wire verb without the header
      #     is its control: where that is served too, the header did nothing.
      # A plain POST/PUT that is served is only a Low lead. It is a different operation, and one
      # that is often public by design next to a denied GET (`GET /session` is 401, `POST /session`
      # is the login).
      # A CONTROL (the request exactly as captured, sent LAST) makes any 2xx flip attributable: a
      # transient/rate-limited 403 that cleared answers 2xx there too and the finding is suppressed
      # (the ForbiddenBypass / PathNormalizationBypass discipline). A 200 with no body served
      # nothing (a script's `switch` over the methods it knows), unlike a 204, which is how an API
      # answers the DELETE or PUT it carried out, and one that an unknown path gets
      # too is a catch-all page: each served leg is repeated on a path that does not exist. One
      # grouped Detection per host, naming which legs worked.
      class ForbiddenMethodBypass < Rule
        # Method-override headers a backend may honor over the wire method the front-end ACL saw.
        OVERRIDE_HEADERS = %w[X-HTTP-Method-Override X-HTTP-Method X-Method-Override]
        OVERRIDE_DROP    = OVERRIDE_HEADERS.map(&.downcase).to_set

        def info : RuleInfo
          RuleInfo.new("forbidden_method_bypass", "Access-control bypass (HTTP method)",
            "Re-requests a denied (401/403) resource with a method case variant, and — under unsafe " \
            "— alternate methods and method-override headers, flagging a 2xx bypass.",
            Category::ACTIVE)
        end

        # case leg (safe); + POST/PUT + override leg (allow_unsafe). The control and each leg on an
        # unknown path go out only when a leg was served.
        def requests_per_flow : Range(Int32, Int32)
          1..10
        end

        # After the legs when none was served, after the control when the gate is open, and after
        # the unknown path of the last served leg, where a not-found page that answers 2xx is asked
        # for once more (`steady_soft?`).
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          legs = plan.params.size
          return false if results.size < legs
          served = served_legs(plan, results)
          last = served.last? || return true
          return false if results.size == legs
          return !denied_status?(probe_status(results[legs])) if results.size == legs + 1
          return false unless results.size > legs + 1 + plan.params.index! { |p| p.name == last }
          soft_pages(plan, results).size != 1 || served.all? { |name| catch_all?(plan, results, name) }
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          key_string(detail, g[0], g[1], opts)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path = g
          _, raw, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          target = Active.origin_form(raw)
          legs = legs(detail, method_up, target, opts)
          return nil if legs.empty?
          params = legs.map { |(label, _)| Param.new("method", label, "") }
          requests = legs.map { |(_, bytes)| bytes }
          # The control is the request EXACTLY as captured: it lands at results[params.size].
          requests << rebuild_method(detail.request_head, detail.request_body, method_up, target)
          # Then each leg on an unknown path, from results[params.size + 1].
          unknown = "#{PathNormalizationBypass.unknown_path(path)}#{target[path.size..]}"
          controls = legs(detail, method_up, unknown, opts).map { |(_, bytes)| bytes }
          requests.concat(controls) << controls[0]
          Plan.new(requests.first, params, key_string(detail, method_up, path, opts), requests[1..])
        end

        # {label, request} per leg, on `target`.
        private def legs(detail : Store::FlowDetail, method_up : String, target : String, opts : Options) : Array({String, Bytes})
          head, body = detail.request_head, detail.request_body
          legs = [] of {String, Bytes}
          cv = case_variant(method_up)
          legs << {"case", rebuild_method(head, body, cv, target)} if cv != method_up
          if opts.allow_unsafe
            %w[POST PUT].each do |m|
              legs << {m, rebuild_method(head, body, m, target)} unless m == method_up
            end
            # The real method-override probe: an allowed wire verb carrying the DENIED method
            # in the override headers, so a backend that honors the override serves it.
            legs << {"override", rebuild_override(head, body, override_wire(method_up), method_up, target)}
          end
          legs
        end

        # results = [leg…, control, unknown path per leg…, the first of those again]. Flag when a leg
        # flipped the denied status to 2xx AND the control (captured request) is still denied.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          control = results[plan.params.size]?
          # No usable control ⇒ no attribution. Refuse rather than fall back to the captured status.
          return [] of Detection unless control && control.ok?
          # The captured request serves 2xx now too ⇒ the gate is simply open (a transient/rate-
          # limited 403 that cleared), and every leg "flip" below is that clearing, not a bypass.
          return [] of Detection unless denied_status?(probe_status(control))
          orig = detail.row.status
          hits = served_legs(plan, results)
          return [] of Detection unless steady_soft?(plan, results)
          hits.reject! { |name| catch_all?(plan, results, name) }
          hits.delete("override") unless override_attributable?(plan, results, hits, detail)
          return [] of Detection if hits.empty?
          # Only a leg that asked for the denied operation itself is a bypass of its gate.
          bypass = hits.find(&.in?("case", "override"))
          severity = bypass ? Store::Severity::Medium : Store::Severity::Low
          proof = plan.params.index { |p| p.name == (bypass || hits.first) } || 0
          [Detection.new("forbidden_method_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible access-control bypass via HTTP method", severity,
            "#{orig} → 2xx via #{hits.join(", ")}; control still denied"[0, 120], detail.row.id, leg: proof)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Names of the legs that answered 2xx with a body, or 204. The answer to a HEAD never has one.
        private def served_legs(plan : Plan, results : Array(Repeater::Result)) : Array(String)
          plan.params.each_with_index.compact_map do |param, i|
            r = results[i]?
            next unless r && r.ok? && (200..299).includes?(probe_status(r))
            next if refused_in_words?(r)
            param.name if probe_status(r) == 204 || (body = r.body) && !body.empty? || head_leg?(plan, i)
          end.to_a
        end

        # `Invalid request method`, from a script that answers everything with 200. Short, since a page
        # that serves the content may talk about methods as well.
        METHOD_REFUSAL = /(?:invalid|unsupported|unknown|not[ _-]?(?:allowed|supported))#{WORD_GAP}(?:\w+#{WORD_GAP}){0,2}method|method#{WORD_GAP}?(?:\w+#{WORD_GAP}){0,3}(?:not[ _-]?(?:allowed|supported)|invalid|unsupported)/i

        # Between two words of a sentence or an identifier (`METHOD_NOT_ALLOWED`), not between two
        # members of a JSON object: `{"auth_method":"basic","invalid":0}` refuses nothing.
        private WORD_GAP = /(?:[:.]?\s['"`]?|['"`]\s|[._-])/

        private def refused_in_words?(result : Repeater::Result) : Bool
          body = decoded_body(result.head, result.body) || return false
          body.size < 2048 && METHOD_REFUSAL.matches?(Utf8.text(body))
        end

        private def head_leg?(plan : Plan, i : Int32) : Bool
          request = i == 0 ? plan.request : plan.followups[i - 1]
          Proxy::Codec::Http1.parse_request_line(request)[0].compare("HEAD", case_insensitive: true) == 0
        end

        # Whether leg `name` got the page that the same request gets on an unknown path, or a
        # limiter answered there. Not sent, or cut short, it explains nothing.
        private def catch_all?(plan : Plan, results : Array(Repeater::Result), name : String) : Bool
          i = plan.params.index! { |p| p.name == name }
          unknown = results[plan.params.size + 1 + i]?
          return false unless unknown && Evidence.complete?(unknown)
          leg = page(results[i])
          !Evidence.answered?(unknown) || page(unknown).same?(leg) || soft_pages(plan, results).any?(&.same?(leg))
        end

        # The pages unknown paths got with a 2xx. One that differs from the next (a shop fills its
        # not-found page with random products) differs from the leg's as well, and proves nothing.
        private def soft_pages(plan : Plan, results : Array(Repeater::Result)) : Array(Differential::Page)
          results[(plan.params.size + 1)..].select { |r| Evidence.complete?(r) && (200..299).includes?(probe_status(r)) }.map { |r| page(r) }
        end

        private def steady_soft?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pages = soft_pages(plan, results)
          pages.all?(&.same?(pages[0]))
        end

        private def page(result : Repeater::Result) : Differential::Page
          Differential.page(probe_status(result), Differential.steady(decoded_body(result.head, result.body) || Bytes.empty))
        end

        # Was the override leg's wire verb refused when sent without the header?
        private def override_attributable?(plan : Plan, results : Array(Repeater::Result), hits : Array(String),
                                           detail : Store::FlowDetail) : Bool
          method, _, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          wire = override_wire(method.upcase)
          control = plan.params.index { |p| p.name == wire }.try { |i| results[i]? }
          !!control && control.ok? && !hits.includes?(wire)
        end

        # The verb the override leg goes out as: never the denied one, whose request it would repeat.
        private def override_wire(method_up : String) : String
          method_up == "POST" ? "PUT" : "POST"
        end

        # {METHOD, path-no-query} for an eligible-method 401/403, else nil.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless method_allowed?(method_up, opts)
          return nil unless denied_status?(detail.row.status)
          {method_up, path_only(Active.origin_form(target))}
        end

        private def denied_status?(status : Int32?) : Bool
          status == 401 || status == 403
        end

        # Flip the case of the first ASCII letter: "GET" -> "gET". A case-sensitive method ACL
        # misses it; a server that upper-cases the method still routes it as the original.
        private def case_variant(method_up : String) : String
          method_up.each_char_with_index do |c, i|
            next unless c.ascii_letter?
            flipped = c.ascii_uppercase? ? c.downcase : c.upcase
            return "#{method_up[0, i]}#{flipped}#{method_up[(i + 1)..]}"
          end
          method_up
        end

        # host:PORT + METHOD + path, plus an `|unsafe` tag when allow_unsafe adds legs, so the
        # ACTIVE↔unsafe backfill re-arm does not skip an already-seen surface before the wider set ran.
        private def key_string(detail : Store::FlowDetail, method_upcase : String, path : String, opts : Options) : String
          endpoint_key(detail, method_upcase, path, tag: opts.allow_unsafe ? "unsafe" : nil)
        end

        # Rebuild with a new request-line method and target (headers/body untouched).
        private def rebuild_method(head : Bytes, body : Bytes?, method_up : String, target : String) : Bytes
          rebuild(head, body) do |lines|
            rl = lines[0].split(' ')
            lines[0] = "#{method_up} #{target} #{rl[2]}" if rl.size == 3
          end
        end

        # Rebuild with `wire` on the request line and the override headers valued at `override_method`
        # (dropping any override copies the browser sent, so exactly one authoritative copy remains).
        private def rebuild_override(head : Bytes, body : Bytes?, wire : String, override_method : String,
                                     target : String) : Bytes
          rebuild(head, body) do |lines|
            drop_headers!(lines, OVERRIDE_DROP)
            rl = lines[0].split(' ')
            lines[0] = "#{wire} #{target} #{rl[2]}" if rl.size == 3
            OVERRIDE_HEADERS.each_with_index { |name, i| lines.insert(1 + i, "#{name}: #{override_method}") }
          end
        end
      end
    end
  end
end
