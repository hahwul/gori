require "./types"
require "./forbidden_bypass"
require "../../miner/inject"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active rate-limit bypass probe (429). Many rate limiters bucket by the CLAIMED client IP —
      # an X-Forwarded-For / X-Real-IP the app trusts instead of the socket peer — so an attacker
      # who forges that header gets a fresh bucket and sidesteps the limit (credential stuffing,
      # scraping, brute force). Passive analysis cannot tell a header-keyed limiter apart from any
      # other 429: re-sending the SAME request with a spoofed IP surfaces the header-controllable case.
      #
      # For one in-scope flow whose captured response was 429, it sends up to five requests:
      #   control  the same request, UNCHANGED
      #   probe    the same request + the client-IP spoofing header set (ForbiddenBypass's set)
      #   control  again
      #   probe    again with the same claimed IP, and if that is limited, with a fresh one
      # and flags a Medium bypass only when both controls are 429 and both probes were SERVED
      # (`served?`). The controls make the finding attributable: a window that elapsed since the
      # capture serves the first one, and the rule stops there.
      #
      # The first control goes out BEFORE the probe, and one served probe is not enough, because of
      # the ordinary limiter that admits one request per interval (nginx `limit_req` with no
      # `burst`) and ignores the header. Whatever is sent first takes the free slot, and what
      # follows is limited: a probe-then-control pair read that as a bypass every time. The second
      # probe asks twice because the two real cases answer differently: a limiter that EXEMPTS
      # loopback serves the same IP again, one that BUCKETS by the claimed IP may already have
      # spent that bucket and serves only a new one.
      #
      # Still Medium: a limiter that refills between adjacent requests twice in a row looks the
      # same, so this is a lead to confirm. Gated to safe methods (GET/HEAD) so an automatic probe
      # never mutates state. The IP-header list is ForbiddenBypass's (one source of truth for
      # "spoofable client-IP headers"); the two rules differ only in trigger status and success
      # condition.
      class RateLimitBypass < Rule
        def info : RuleInfo
          RuleInfo.new("ratelimit_bypass", "Rate-limit bypass (spoofed client IP)",
            "Re-sends a rate-limited (429) request with spoofed client-IP headers and flags a served response.",
            Category::ACTIVE)
        end

        # A second claimed IP, for a bucket the first probe has not touched.
        FRESH_VALUE = "127.0.0.2"

        # control, probe, control, probe again, probe from a fresh IP. A limit that cleared stops at
        # the first; one that ignores the headers stops at the second.
        def requests_per_flow : Range(Int32, Int32)
          1..5
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          return nil unless method_allowed?(method.upcase, opts)
          return nil unless detail.row.status == 429
          key_string(detail, method.upcase, target, opts.aggressive)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil if req.malformed?
          return nil unless method_allowed?(req.method.upcase, opts)
          return nil unless detail.row.status == 429
          probe, fresh = {ForbiddenBypass::BYPASS_VALUE, FRESH_VALUE}.map do |value|
            rebuild_with_headers(detail.request_head, detail.request_body,
              *ForbiddenBypass.bypass_edit(opts.aggressive, insert: true, value: value))
          end
          # CONTROL — the same rebuild without the forged values, so the two legs differ in exactly
          # one thing.
          control = rebuild_with_headers(detail.request_head, detail.request_body,
            *ForbiddenBypass.bypass_edit(opts.aggressive, insert: false))
          Plan.new(control, [] of Param, key_string(detail, req.method.upcase, req.target, opts.aggressive),
            [probe, control, probe, fresh])
        end

        # As soon as the last answer rules a bypass out, or the second probe has proved it.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          last = results.last? || return true
          case results.size
          when 1, 3 then !limited?(last)
          when 2    then !served?(plan, last)
          else           served?(plan, last)
          end
        end

        # results = [control, probe, control, probe again, fresh probe].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection if results.size < 4
          # No usable control ⇒ no attribution. Refuse rather than fall back to the captured status.
          return [] of Detection unless limited?(results[0]) && limited?(results[2])
          return [] of Detection unless served?(plan, results[1]) && results[3..].any? { |r| served?(plan, r) }
          status = probe_status(results[1])
          [Detection.new("ratelimit_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible rate-limit bypass via spoofed client-IP header", Store::Severity::Medium,
            "429 → #{status} with X-Forwarded-For=#{ForbiddenBypass::BYPASS_VALUE}; control without the headers still 429"[0, 120],
            detail.row.id, leg: 1)]
        rescue
          [] of Detection
        end

        # The request got past the limiter: a success, a redirect, or the application's own verdict on
        # it (a wrong password, an unknown id), which is what guessing behind a limiter is after. A
        # proxy that dislikes the forged headers says 400 as well, so that one has to come as JSON. A
        # 403 or a 5xx stays ambiguous: the limiter, or a WAF, may have changed its answer. So does a
        # 404 where the probe names another host as well: that host may have no such page.
        private def served?(plan : Plan, result : Repeater::Result) : Bool
          return false unless result.ok?
          case status = probe_status(result)
          when 200..399, 401, 422 then true
          when 400                then response_content_type(result).includes?("json")
          when 404                then !other_host?(plan)
          else                         false
          end
        end

        private def other_host?(plan : Plan) : Bool
          Proxy::Codec::Http1.parse_request_head(plan.followups[0]).headers.has?("X-Forwarded-Host")
        end

        private def limited?(result : Repeater::Result) : Bool
          result.ok? && probe_status(result) == 429
        end

        # Single-response fallback: the control leg makes this rule's finding attributable, so one
        # response alone yields nothing. The analyzer always calls detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Query is stripped (a rate limiter is per-endpoint, not per-query-value); host:PORT so the
        # same host on another service is a distinct surface. The aggressive tag keeps the ACTIVE↔
        # AGGRESSIVE backfill from skipping an already-seen surface before the wider header set ran.
        private def key_string(detail : Store::FlowDetail, method_upcase : String, target : String,
                               aggressive : Bool) : String
          tag = aggressive ? "aggr" : "base"
          endpoint_key(detail, method_upcase, path_only(Active.origin_form(target)), tag: tag)
        end
      end
    end
  end
end
