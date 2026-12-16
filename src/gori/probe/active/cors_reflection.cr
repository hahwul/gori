require "./types"
require "./look_alike"
require "../../url"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active CORS origin-reflection probe. Passive analysis can only judge the origins the
      # browser actually sent; it CANNOT prove a server trusts an origin an attacker owns. This
      # rule re-sends one safe-method request with an `Origin` of its own, up to three times, each
      # leg only when the one before was refused (the leg table is `legs`):
      #
      #   1. `https://gori-cors-probe.example`, a foreign origin: echoed means ANY origin is
      #      trusted (`cors_arbitrary_origin`);
      #   2. the target's host inside a look-alike domain (`LookAlike`): echoed means a prefix,
      #      substring or undotted-suffix allowlist an attacker can register a name past
      #      (`cors_reflected_origin`, the passive rule's code for a credentialed cross-origin echo);
      #   3. `null`, which any page can send from a sandboxed iframe (`cors_null_origin`, the
      #      passive rule's code).
      #
      # A leg counts only when the browser would let a page read the answer: a 2xx with exactly
      # one Access-Control-Allow-Origin equal to the origin THIS leg sent, and exactly one
      # Access-Control-Allow-Credentials whose value is the case-sensitive `true`, as the passive
      # `Cors` rule reads them. All High: a credentialed read by another site.
      #
      # A leg that echoes its origin WITHOUT credentials ends the run as well: the server does not
      # gate on the origin at all, so no later origin can earn more. A failed send ends it too.
      #
      # Refused: an echo without credentials, `*`, an echo of a different origin than the leg sent
      # (a fixed allowlisted value), two ACAO fields (a proxy beside the app; the browser refuses
      # both), `TRUE`, a 3xx (its body is never readable and the echo may be the edge's), and a 4xx
      # or 5xx (it shows the policy, not an authenticated response anyone can read).
      #
      # Known misses: an allowlist a look-alike name cannot pass (an unescaped regex dot, a
      # subdomain takeover), a reflection only for an `http:` origin or another port, an endpoint
      # whose captured session has expired (the probe gets a 401), an IPv6-literal host (leg 2 is
      # skipped: no name can embed it), and an endpoint that answers CORS only on a preflight.
      # Known false positive: an endpoint whose 2xx carries no data worth reading.
      #
      # Gated hard to keep the scan light and low-FP: only endpoints that demonstrably DO CORS,
      # and only GET/HEAD (no state mutation).
      #
      # "Demonstrably does CORS" is Access-Control-Allow-Origin OR `Vary: Origin`, and the second
      # half is not optional. A server only emits ACAO when the REQUEST carried an Origin, and a
      # browser sends no Origin on a same-origin GET — which is most of what a proxied browse
      # captures for an API. Gating on ACAO alone therefore probed only the endpoints whose
      # capture had already been driven cross-origin, i.e. it mostly re-confirmed CORS that was
      # visible in the capture already, and skipped the reflecting endpoint nobody had happened
      # to drive from another origin. `Vary: Origin` is the standing advertisement of exactly the
      # behaviour this rule tests — the response DEPENDS on Origin — and every framework that
      # does dynamic CORS (rack-cors, django-cors-headers, Spring, Express cors) emits it whether
      # or not an Origin arrived. Widening the gate cannot manufacture a false positive:
      # a leg still fires only when its own probe origin comes back with credentials, so a gate
      # that opens too eagerly costs requests, not a finding.
      class CorsReflection < Rule
        def info : RuleInfo
          RuleInfo.new("cors_reflection", "CORS arbitrary origin",
            "Probes whether the server trusts a foreign, a look-alike or the null Origin with " \
            "Allow-Credentials: true, sending the next only when the last was refused.",
            Category::CORS)
        end

        # A synthetic origin that is obviously not a legitimate allowlisted one. `.example` is a
        # reserved TLD (RFC 2606) that never resolves — the value is only ever a header, never
        # dialed. If the server reflects THIS, it reflects anything.
        PROBE_ORIGIN = "https://gori-cors-probe.example"

        # The dedup key WITHOUT rebuilding the probe request — same gates as `plan` (safe method,
        # response already did CORS), same key. nil exactly when `plan` returns nil.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          # Request headers are never needed here (the key is method + target only), so parse
          # just the start-line. The RESPONSE head parse below IS required and stays.
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          return nil unless method_allowed?(method.upcase, opts)
          rhead = detail.response_head
          return nil unless rhead
          resp = Proxy::Codec::Http1.parse_response_head(rhead)
          return nil unless does_cors?(resp.headers)
          key_string(detail, method.upcase, target)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil if req.malformed?
          return nil unless method_allowed?(req.method.upcase, opts)
          # Only probe endpoints that demonstrably do CORS (ACAO, or a standing `Vary: Origin`).
          rhead = detail.response_head
          return nil unless rhead
          resp = Proxy::Codec::Http1.parse_response_head(rhead)
          return nil unless does_cors?(resp.headers)
          sent = legs(detail.row).map { |leg| Param.new("header", "Origin", leg.origin) }
          requests = sent.map { |param| rebuild_with_origin(detail.request_head, detail.request_body, param.canary) }
          Plan.new(requests[0], sent, key_string(detail, req.method.upcase, req.target), requests[1..])
        end

        def requests_per_flow : Range(Int32, Int32)
          1..3
        end

        record Leg, origin : String, code : String, title : String, evidence : String

        # In sending order. Titles of the passive rule's codes are the passive rule's own.
        private def legs(row : Store::FlowRow) : Array(Leg)
          legs = [Leg.new(PROBE_ORIGIN, "cors_arbitrary_origin", "CORS reflects an arbitrary origin with credentials",
            "any origin trusted: a foreign probe origin was echoed")]
          if host = LookAlike.host(row.host, "gori-cors")
            origin = "#{row.scheme}://#{Url.authority(row.scheme, host, row.port)}"
            legs << Leg.new(origin, "cors_reflected_origin", "CORS reflects a cross-origin request Origin with credentials",
              "allowlist matched an origin that only contains the host: #{origin}")
          end
          legs << Leg.new("null", "cors_null_origin", "CORS allows the null origin", "null origin trusted with credentials")
        end

        # The captured response proves this endpoint participates in CORS — see the gate note in
        # the class comment for why `Vary: Origin` counts alongside ACAO.
        #
        # `HeaderList#lists?` is the one home of the list-valued-field question, and Vary is
        # exactly that: a comma-joined token list a proxy may also split across several field
        # lines. It compares WHOLE members, so the ordinary `Vary: X-Origin-Hint` does not read
        # as a match — the token-vs-substring confusion `weak_csp?` had to be corrected for once
        # already — and it reads every line, where `get?` would return only the last.
        private def does_cors?(headers : Proxy::Codec::HeaderList) : Bool
          return true if headers.get?("Access-Control-Allow-Origin")
          headers.lists?("Vary", "origin")
        end

        # The single key expression both `plan` and `dedup_key` use, so they can't drift.
        private def key_string(detail : Store::FlowDetail, method_upcase : String, target : String) : String
          endpoint_key(detail, method_upcase, path_only(Active.origin_form(target)))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          table = legs(detail.row)
          results.each_with_index do |result, i|
            sent = plan.params[i]?.try(&.canary) || break
            next unless echoed(result, sent) == true
            leg = table.find(&.origin.==(sent)) || break
            return [Detection.new(leg.code, Category::CORS, detail.row.host, detail.row.url,
              leg.title, Store::Severity::High, leg.evidence, detail.row.id)]
          end
          [] of Detection
        rescue
          [] of Detection
        end

        # Stop at a hit, at an echo without credentials (nothing gates on the origin), and at a
        # failed send.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          last = results.last
          sent = plan.params[results.size - 1]?.try(&.canary)
          !last.ok? || sent.nil? || !echoed(last, sent).nil?
        end

        # nil when the answer does not echo `sent` the way a browser accepts it; else whether it
        # also allows credentials. Only a 2xx counts: a redirect's body is never readable, and an
        # error shows the policy rather than an authenticated response.
        private def echoed(result : Repeater::Result, sent : String) : Bool?
          return nil unless result.ok?
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          return nil unless (200..299).includes?(resp.status)
          return nil unless single(resp, "Access-Control-Allow-Origin") == sent
          single(resp, "Access-Control-Allow-Credentials") == "true"
        rescue
          nil
        end

        private def single(resp : Proxy::Codec::RawResponse, name : String) : String?
          values = resp.headers.get_all(name)
          values.first.strip if values.size == 1
        end

        # Rebuild the request with a single, authoritative `Origin: <probe>` header: drop any
        # existing Origin the browser sent, then insert ours right after the request line. The
        # body is untouched, so Content-Length stays valid (no resync needed).
        private def rebuild_with_origin(head : Bytes, body : Bytes?, origin : String) : Bytes
          rebuild_with_headers(head, body, Set{"origin"}, ["Origin: #{origin}"])
        end

        # Dedup path: origin-form target with the query stripped (a CORS policy is per-endpoint,
        # not per-query-value), so one probe per (host, method, path).
      end
    end
  end
end
