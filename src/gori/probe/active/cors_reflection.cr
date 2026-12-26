require "./types"
require "../../static_asset"
require "./look_alike"
require "../../url"
require "../../media_type"
require "../passive/cacheable_api"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active CORS origin-reflection probe. Passive analysis can only judge the origins the
      # browser actually sent; it CANNOT prove a server trusts an origin an attacker owns. This
      # rule re-sends one safe-method request per endpoint with an `Origin` of its own, the second
      # leg only when the first was refused (the leg table is `legs`):
      #
      #   1. `https://gori-cors-probe.example`, a foreign origin: echoed means ANY origin is
      #      trusted (`cors_arbitrary_origin`);
      #   2. a look-alike domain (`LookAlike`) built around the name the allowlist is anchored on:
      #      the cross-origin `Origin` the capture sent when the captured response echoed it (an
      #      API on one host trusting its front end on another), else the target's own host.
      #      Echoed means a prefix, substring or undotted-suffix check an attacker can register a
      #      name past (`cors_lookalike_origin`).
      #
      # `null` is judged once per host by `CorsNullOrigin` below, not once per path.
      #
      # Each answer is judged the way a browser's CORS check reads it, as the passive `Cors` rule
      # does: exactly one Access-Control-Allow-Origin equal to the origin THIS leg sent, and
      # exactly one Access-Control-Allow-Credentials whose value is the case-sensitive `true`.
      #   * on a 2xx with a response body or an exposed non-safelisted header: High, a
      #     credentialed read by another site;
      #   * on a 4xx or 5xx (a CORS layer that answers before an expired session is checked):
      #     Medium, with evidence that the authenticated response was not observed;
      #   * an echo without credentials, `*`, or a failed send: no finding, and no further leg,
      #     since the server does not gate on the origin in a way a later origin could change.
      # The run stops at any of these. A 3xx is refused and the next leg goes out: its body is
      # never readable and the echo may be the edge's.
      #
      # The probe drops `If-None-Match` and `If-Modified-Since`: a capture that revalidated a
      # cached page would otherwise get a 304 for every leg, and an attacker's page has no cached
      # entry for the victim.
      #
      # Refused: an echo of a different origin than the leg sent (a fixed allowlisted value), two
      # ACAO fields (a proxy beside the app; the browser refuses both), `TRUE`, a 3xx.
      #
      # Known misses: an allowlist a look-alike name cannot pass (an unescaped regex dot, a
      # subdomain takeover), a front-end origin the capture never sent, a reflection only for an
      # `http:` origin or another port, an IPv6-literal anchor (leg 2 is skipped: no name can embed
      # it), and an endpoint that answers CORS only on a preflight. Known false positive: an
      # endpoint whose 2xx carries no data worth reading.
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
            "Probes whether the server trusts a foreign, then a look-alike Origin with " \
            "Allow-Credentials: true, sending the second only when the first was refused.",
            Category::CORS)
        end

        # A synthetic origin that is obviously not a legitimate allowlisted one. `.example` is a
        # reserved TLD (RFC 2606) that never resolves — the value is only ever a header, never
        # dialed. If the server reflects THIS, it reflects anything.
        PROBE_ORIGIN = "https://gori-cors-probe.example"

        CORS_HEADERS = /\AAccess-Control-(?:Allow|Expose)-/i

        # The validators a revalidating browser sends; the probe must get the full answer.
        DROPPED = Set{"origin", "if-none-match", "if-modified-since"}

        # How one leg's answer reads. Every value but Refused ends the run.
        enum Answer
          Refused
          Failed
          Uncredentialed # `*`, or an echo without credentials
          Credentialed   # a 2xx echo with credentials
          ErrorEcho      # a 4xx/5xx echo with credentials
        end

        record Leg, origin : String, code : String, title : String, evidence : String

        # The dedup key WITHOUT rebuilding the probe request — same gates as `plan` (safe method,
        # response already did CORS), same key. nil exactly when `plan` returns nil.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          # Request headers are never needed here (the key is method + target only), so parse
          # just the start-line. The RESPONSE head parse below IS required and stays.
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          return nil unless asked?(detail, method.upcase, opts)
          rhead = detail.response_head
          return nil unless rhead
          resp = Proxy::Codec::Http1.parse_response_head(rhead)
          gate_key(detail, resp, method.upcase, target)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil if req.malformed?
          return nil unless asked?(detail, req.method.upcase, opts)
          rhead = detail.response_head
          return nil unless rhead
          resp = Proxy::Codec::Http1.parse_response_head(rhead)
          key = gate_key(detail, resp, req.method.upcase, req.target) || return nil
          sent = legs(detail).map { |leg| Param.new("header", "Origin", leg.origin) }
          requests = sent.map do |param|
            rebuild_with_headers(detail.request_head, detail.request_body, DROPPED, ["Origin: #{param.canary}"])
          end
          Plan.new(requests[0], sent, key, requests[1..])
        end

        # The dedup key of a flow worth probing, else nil: an endpoint that demonstrably does CORS,
        # or the origin's first private JSON answer (`seeds_origin?`).
        private def gate_key(detail : Store::FlowDetail, resp : Proxy::Codec::RawResponse,
                             method_upcase : String, target : String) : String?
          return nil if !judgeable?(resp.status) || answered?(detail, resp) || public_file?(detail)
          return key_string(detail, method_upcase, target) if does_cors?(resp.headers)
          endpoint_key(detail, method_upcase, "*") if seeds_origin?(detail, resp)
        end

        # Starlette's `CORSMiddleware` with `allow_origins=["*"]` and credentials adds no header at
        # all until an Origin arrives, then echoes any origin to a request with a cookie. The
        # middleware covers the app, so one endpoint per origin is asked.
        protected def seeds_origin?(detail : Store::FlowDetail, resp : Proxy::Codec::RawResponse) : Bool
          (200..299).includes?(resp.status) && Gori::MediaType.json?(detail.row.content_type) && app_cookie?(detail)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..2
        end

        # Whether the capture already answers what this rule would ask: an endpoint that gave a real
        # Origin a `*` grants no credentials to any origin.
        private def answered?(detail : Store::FlowDetail, resp : Proxy::Codec::RawResponse) : Bool
          return false unless resp.headers.get?("Access-Control-Allow-Origin").try(&.strip) == "*"
          !!Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.get?("Origin")
        end

        # A font, image, stylesheet or script a CDN shares with every origin holds nothing to steal,
        # whatever its policy says. A script fetched with the application's own cookie may be written
        # for that user.
        private def public_file?(detail : Store::FlowDetail) : Bool
          return false unless static_file?(detail)
          !StaticAsset.extension(detail.row.target).in?("js", "mjs") || !app_cookie?(detail)
        end

        private def app_cookie?(detail : Store::FlowDetail) : Bool
          Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.get_all("Cookie")
            .any? { |line| Passive::CacheableApi.app_cookie?(line.to_slice) }
        end

        # A capture answered by a redirect would be replayed into the same redirect, which no leg
        # can judge. Planning it spends requests for nothing, and for the per-host null check it
        # would spend the host's one probe. A 304 is replayed without its validators.
        private def judgeable?(status : Int32) : Bool
          status == 304 || !(300..399).includes?(status)
        end

        # In sending order.
        protected def legs(detail : Store::FlowDetail) : Array(Leg)
          legs = [Leg.new(PROBE_ORIGIN, "cors_arbitrary_origin", "CORS reflects an arbitrary origin with credentials",
            "any origin trusted: a foreign probe origin was echoed")]
          scheme, host, port = anchor(detail)
          if name = LookAlike.host(host, "gori-cors")
            origin = "#{scheme}://#{Url.authority(scheme, name, port)}"
            legs << Leg.new(origin, "cors_lookalike_origin", "CORS trusts a look-alike origin with credentials",
              "allowlist matched an origin that only contains #{host}: #{origin}")
          end
          legs
        end

        # {scheme, host, port} the look-alike is built around: the capture's own cross-origin
        # `Origin` when the captured response echoed it, else the target.
        private def anchor(detail : Store::FlowDetail) : {String, String, Int32}
          row = detail.row
          target = {row.scheme, row.host.downcase, row.port}
          sent = Proxy::Codec::Http1.parse_request_head(detail.request_head).headers.get_all("Origin")
          rhead = detail.response_head || return target
          echoed = single(Proxy::Codec::Http1.parse_response_head(rhead), "Access-Control-Allow-Origin")
          return target unless sent.size == 1 && (origin = sent[0].strip) == echoed
          scheme = origin.partition("://")[0].downcase
          auth = Active.url_authority(origin) || return target
          return target unless scheme.in?("http", "https")
          {scheme, auth[0], auth[1] || (scheme == "https" ? 443 : 80)}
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
          # nginx drops an `add_header` whose value is empty, so `Access-Control-Allow-Origin
          # $http_origin` is missing from an answer to no Origin while its siblings are there.
          return true if headers.any? { |h| CORS_HEADERS.matches?(h.name) }
          headers.lists?("Vary", "origin")
        end

        # The single key expression both `plan` and `dedup_key` use, so they can't drift.
        # Dedup path: origin-form target with the query stripped and the ids folded (a CORS policy is
        # per-endpoint, not per-query-value or per-record), so one probe per (host, method, route).
        protected def key_string(detail : Store::FlowDetail, method_upcase : String, target : String) : String
          endpoint_key(detail, method_upcase, fold_ids(path_only(Active.origin_form(target))))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          table = legs(detail)
          results.each_with_index do |result, i|
            sent = plan.params[i]?.try(&.canary) || break
            answer = judge(result, sent)
            next if answer.refused?
            leg = table.find(&.origin.==(sent)) || break
            row = detail.row
            if answer.credentialed?
              if method = preflight(detail)
                break unless preflight_grants?(result, method)
                return [Detection.new(leg.code, Category::CORS, row.host, row.url, leg.title, Store::Severity::Medium,
                  "#{leg.evidence} (on the preflight of a #{method}: its own answer was not observed)", row.id, leg: i)]
              end
              break unless readable_data?(result)
              return [Detection.new(leg.code, Category::CORS, row.host, row.url, leg.title, Store::Severity::High,
                leg.evidence, row.id, leg: i)]
            elsif answer.error_echo?
              return [Detection.new(leg.code, Category::CORS, row.host, row.url, leg.title, Store::Severity::Medium,
                "#{leg.evidence} (on an HTTP #{probe_status(result)} answer: the authenticated response was not observed)",
                row.id, leg: i)]
            end
            break
          end
          [] of Detection
        rescue
          [] of Detection
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          sent = plan.params[results.size - 1]?.try(&.canary) || return true
          !judge(results.last, sent).refused?
        end

        private def judge(result : Repeater::Result, sent : String) : Answer
          return Answer::Failed unless result.ok?
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          return Answer::Refused if (300..399).includes?(resp.status)
          acao = single(resp, "Access-Control-Allow-Origin")
          return Answer::Uncredentialed if acao == "*"
          return Answer::Refused unless acao == sent
          return Answer::Uncredentialed unless single(resp, "Access-Control-Allow-Credentials") == "true"
          (200..299).includes?(resp.status) ? Answer::Credentialed : Answer::ErrorEcho
        rescue
          Answer::Failed
        end

        # A preflight is sent again as it is: it changes nothing.
        private def asked?(detail : Store::FlowDetail, method_upcase : String, opts : Options) : Bool
          method_allowed?(method_upcase, opts) || (method_upcase == "OPTIONS" && preflights? && !preflight(detail).nil?)
        end

        protected def preflights? : Bool
          true
        end

        # The method the captured request asks leave for, when it is a preflight of one no other rule
        # would send: an endpoint that takes only writes shows its policy nowhere else.
        private def preflight(detail : Store::FlowDetail) : String?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil unless req.method.upcase == "OPTIONS"
          method = req.headers.get?("Access-Control-Request-Method").try(&.strip) || return nil
          method if method.in?("POST", "PUT", "PATCH", "DELETE")
        end

        # A POST needs no leave (Fetch §4.8), the others are to be listed. With credentials `*` is a
        # method of that name.
        private def preflight_grants?(result : Repeater::Result, method : String) : Bool
          return true if method == "POST"
          Proxy::Codec::Http1.parse_response_head(result.head).headers.get_all("Access-Control-Allow-Methods")
            .any?(&.split(',').any? { |name| name.strip == method })
        end

        # An empty 2xx with no CORS-exposed custom headers carries no user data to steal. The
        # safelisted response headers are readable without this policy and Set-Cookie is never
        # readable to script, even when named in Access-Control-Expose-Headers.
        private def readable_data?(result : Repeater::Result) : Bool
          return true if result.body.try { |body| !body.empty? }
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          safe = Set{"cache-control", "content-language", "content-length", "content-type",
                     "expires", "last-modified", "pragma", "set-cookie", "set-cookie2"}
          resp.headers.get_all("Access-Control-Expose-Headers").any? do |value|
            value.split(',').any? { |name| n = name.strip.downcase; !n.empty? && n != "*" && !safe.includes?(n) }
          end
        rescue
          true
        end

        private def single(resp : Proxy::Codec::RawResponse, name : String) : String?
          values = resp.headers.get_all(name)
          values.first.strip if values.size == 1
        end
      end

      # The `null` origin, judged by `CorsReflection`'s leg rules but sent once per host: a CORS
      # policy that trusts `null` is a framework setting, not a per-path one, so one request per
      # host answers it. Seeded by the first endpoint of the host that does CORS; an endpoint
      # whose own policy differs from that one is a known miss. Recorded under the passive
      # rule's `cors_null_origin`, which asserts the same thing: the server answers `null` with
      # credentials, which any page can send from a sandboxed iframe.
      class CorsNullOrigin < CorsReflection
        def info : RuleInfo
          RuleInfo.new("cors_null_active", "CORS null origin (active)",
            "Once per host, re-sends a request to an endpoint that does CORS with Origin: null and flags an " \
            "answer that trusts it with Allow-Credentials: true.",
            Category::CORS)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..1
        end

        # One probe per host: an endpoint that shows no CORS must not spend it, nor may a preflight.
        protected def preflights? : Bool
          false
        end

        protected def seeds_origin?(detail : Store::FlowDetail, resp : Proxy::Codec::RawResponse) : Bool
          false
        end

        protected def legs(detail : Store::FlowDetail) : Array(Leg)
          [Leg.new("null", "cors_null_origin", "CORS allows the null origin", "null origin trusted with credentials")]
        end

        protected def key_string(detail : Store::FlowDetail, method_upcase : String, target : String) : String
          "#{info.id}|#{detail.row.host}:#{detail.row.port}"
        end
      end
    end
  end
end
