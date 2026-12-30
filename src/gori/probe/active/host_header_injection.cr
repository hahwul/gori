require "./types"
require "../../ascii_bytes"
require "../../media_type"
require "../../miner/inject"
require "../../proxy/codec/http1"
require "../../repeater/flow_request"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active Host-header injection probe (web-cache poisoning / password-reset poisoning). Many apps
      # build absolute URLs — reset links, canonical tags, redirects — from the incoming `Host` /
      # `X-Forwarded-Host` instead of a fixed configured host. If that reflected value lands in a
      # cacheable response, an attacker poisons the shared cache for every visitor; if it lands in a
      # password-reset email, the reset link points at the attacker.
      #
      # For one in-scope flow this re-sends ONE safe-method request carrying a synthetic
      # `X-Forwarded-Host: gori-host-probe.example` and flags Medium only when that reserved host comes
      # back as the AUTHORITY of an absolute URL in the response `Location` or body. A server that uses
      # a configured canonical host ignores the header and never reflects it.
      #
      # The probe carries a fresh query parameter (`FlowRequest.cache_buster`), because the flows this
      # rule picks are the cacheable ones. On the captured URL itself, a warm cache answers without
      # asking the origin (a miss), and a cold one STORES the probe's response, handing the next real
      # visitor links to the probe host. Under its own cache key neither can happen. A cache that
      # leaves the query out of its key still behaves as before.
      #
      # Gated to keep it quiet and low-FP: only flows whose captured response is host-reflection-prone
      # — either cacheable (a `public` / positive `max-age` Cache-Control, not `no-store`/`private`) or
      # already reflecting its OWN Host as a URL authority in Location/body. Confirmation requires the
      # probe host at an AUTHORITY position (Active.url_authority / a `//host` boundary scan), so a
      # bare mention or the `//probe@evil` userinfo trick does not fire. NOTE: this rule's dedup_key is
      # the heaviest of the set — its gate may scan the captured body — which the cacheable /
      # self-referential narrowing keeps rare.
      class HostHeaderInjection < Rule
        PROBE_HOST   = "gori-host-probe.example"
        PROBE_HEADER = "X-Forwarded-Host"

        def info : RuleInfo
          RuleInfo.new("host_header_injection", "Host header injection",
            "Sends a synthetic X-Forwarded-Host and flags it reflected as an absolute-URL authority.",
            Category::ACTIVE)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          endpoint_key(detail, g[0], Route.key(detail, g[1]))
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path = g
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          busted = rebuild_target(detail.request_head, detail.request_body, cache_busted(Active.origin_form(target)))
          request = rebuild_with_xfh(busted, nil)
          Plan.new(request, [] of Param, endpoint_key(detail, method_up, Route.key(detail, path)))
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          # A server that knows no such host says so, often with the address that was asked for.
          return [] of Detection if !result.ok? || (probe_status(result) >= 400 && probe_status(result) != detail.row.status)
          resp = Proxy::Codec::Http1.parse_response_head(result.head)
          loc = resp.headers.get?("Location")
          reflected = (loc && (a = Active.url_authority(loc)) && a[0] == PROBE_HOST) || body_reflects?(result)
          return [] of Detection unless reflected
          [Detection.new("host_header_injection", Category::ACTIVE, detail.row.host, detail.row.url,
            "Host header reflected (X-Forwarded-Host injection)", Store::Severity::Medium,
            "X-Forwarded-Host reflected as #{PROBE_HOST} in an absolute URL", detail.row.id)]
        rescue
          [] of Detection
        end

        # Shared gate for plan + dedup_key: {METHOD, path-no-query} for a safe-method flow whose
        # captured response is host-reflection-prone, else nil.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless method_allowed?(method_up, opts)
          return nil if target == "*" # OPTIONS *: no path or query to probe
          return nil unless host_reflection_prone?(detail)
          {method_up, path_only(Active.origin_form(target))}
        end

        # A redirect that already points at its own Host (the reset-link shape — any content type) OR
        # an HTML page that is cacheable / already reflects its own Host as an absolute-URL authority,
        # or a JSON or XML answer that already does.
        # The cacheable + body-scan checks are HTML-gated so the automatic scan does not fire an
        # X-Forwarded-Host probe at every cacheable static asset (JS/CSS/image/JSON), and the heavier
        # per-flow dedup body scan only runs for HTML.
        private def host_reflection_prone?(detail : Store::FlowDetail) : Bool
          rhead = detail.response_head || return false
          resp = Proxy::Codec::Http1.parse_response_head(rhead)
          host = detail.row.host.downcase
          loc = resp.headers.get?("Location")
          return true if loc && (a = Active.url_authority(loc)) && a[0] == host
          return authority_reflection?(decoded_text(rhead, detail.response_body), host) if data?(detail.row.content_type)
          return false unless html?(detail.row.content_type)
          return true if cacheable?(resp.headers.get?("Cache-Control").try(&.downcase))
          authority_reflection?(decoded_text(rhead, detail.response_body), host)
        end

        # JSON and XML, which carry links as well (HAL, a feed, a WSDL).
        private def data?(ct : String?) : Bool
          return false if ct.nil? || html?(ct)
          Gori::MediaType.json_document?(ct) || Gori::MediaType.markup?(ct)
        end

        private def html?(ct : String?) : Bool
          Gori::MediaType.html_document?(ct)
        end

        # `public` or a positive `max-age` or `s-maxage`, and not explicitly `no-store`/`private`.
        private def cacheable?(cc : String?) : Bool
          return false unless cc
          return false if cc.includes?("no-store") || cc.includes?("private")
          cc.includes?("public") || positive_age?(cc, "max-age=") || positive_age?(cc, "s-maxage=")
        end

        # Overflow-safe like the other three max-age readers in the probe engine
        # (security_headers.cr, cookies.cr, cacheable_api.cr all use `to_i64?`). The
        # hand-rolled Int32 accumulator this replaces raised OverflowError on any
        # delta-seconds past Int32::MAX — a 100-year `max-age=3153600000` is enough — and
        # `gate` is called from `Analyzer#active_estimate` with no rescue between it and
        # the TUI event loop, so one hostile Cache-Control header ended the process.
        # RFC 9111 §1.2.2 says to clamp an oversized delta-seconds, so a value we cannot
        # represent still counts as a positive max-age rather than silently reading false.
        private def positive_age?(cc : String, directive : String) : Bool
          idx = cc.index(directive) || return false
          digits = cc[(idx + directive.size)..].each_char.take_while(&.ascii_number?).join
          return false if digits.empty?
          # nil == more digits than Int64 holds, which is unambiguously a positive age.
          (digits.to_i64? || Int64::MAX) > 0
        end

        private def body_reflects?(result : Repeater::Result) : Bool
          authority_reflection?(decoded_text(result), PROBE_HOST)
        end

        private SLASHES = {"//", "\\/\\/", "\\u002f\\u002f"}

        # Does `token` appear as the AUTHORITY host of an absolute/scheme-relative URL in `text`? The
        # token must be immediately preceded by `//` (from `://host` or `//host`) and NOT be a userinfo
        # prefix (`token@realhost`) or the start of a longer hostname (`token.evil.com`). JSON may
        # escape the slashes, and PHP's `json_encode` does.
        # By byte offset: a char-offset `index` per hit walks from the start of a non-ASCII body,
        # and a hostile origin can echo the token thousands of times. Every byte compared is ASCII.
        private def authority_reflection?(text : String, token : String) : Bool
          bytes = text.to_slice
          start = 0
          while pos = AsciiBytes.index(bytes, token.to_slice, start)
            start = pos + token.bytesize
            if SLASHES.any? { |s| pos >= s.bytesize && AsciiBytes.starts_with_ci?(bytes[pos - s.bytesize, s.bytesize], s.to_slice) }
              after = bytes[pos + token.bytesize]?.try(&.unsafe_chr)
              unless after == '@' || (after && (after.ascii_alphanumeric? || after == '.' || after == '-'))
                return true
              end
            end
          end
          false
        end

        # Rebuild the request with a single authoritative `X-Forwarded-Host: <probe>` after the request
        # line: drop any the browser sent, normalize the request line to origin-form (probes go direct
        # to the origin). Body untouched — no Content-Length resync.
        private def rebuild_with_xfh(head : Bytes, body : Bytes?) : Bytes
          rebuild_with_headers(head, body, Set{"x-forwarded-host"}, ["#{PROBE_HEADER}: #{PROBE_HOST}"])
        end
      end
    end
  end
end
