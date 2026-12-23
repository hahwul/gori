require "./types"
require "./differential"
require "../../miner/inject"
require "../../fuzz/content_length"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active access-control bypass probe via URL-REWRITE headers (`X-Original-URL` / `X-Rewrite-URL`).
      # Some app frameworks (classic ASP.NET, some Symfony/PHP setups) let a request to an ALLOWED path
      # (`/`) be internally re-routed to another path named in these headers — while the edge proxy
      # enforces its ACL on the literal request line (`/`). So `GET /` + `X-Original-URL: /admin` can
      # serve `/admin` past a proxy that would have blocked `GET /admin`. These path-rewrite headers
      # were DELIBERATELY excluded from ForbiddenBypass (which forges a single flat client-IP value);
      # this is their dedicated probe.
      #
      # For one in-scope flow whose captured response was 401/403/404, it sends THREE requests:
      #   probe    = `GET /` + X-Original-URL/X-Rewrite-URL naming the original (gated) path
      #   control  = plain `GET /` (no rewrite headers)
      #   control2 = plain `GET /` again
      # and flags Medium "possible bypass" when the probe is 2xx AND another page than the
      # control's (`Differential::Page`). `GET /` usually 200s regardless, so a bare "probe
      # 200" is meaningless — only a probe response that DIFFERS from the plain-root control shows
      # the rewrite header actually selected the gated resource.
      #
      # The SECOND control is what makes that difference trustworthy. With one control, any root
      # page whose content moves between two requests (a rotating ad slot) read as "differs from the control"
      # and fired a bypass finding on EVERY 401/403/404 path on the site. Sending the plain root
      # twice measures that jitter directly: if the two controls disagree, the root is not stable
      # enough for a comparison to mean anything and the rule declines to report rather than
      # guess. A stable root costs nothing and behaves exactly as before.
      #
      # Still Medium/"possible": the comparison is coarse, so a gated page that shares most of the
      # root's text is a miss. Gated to body-comparable methods (GET by default,
      # HEAD out; Options#allow_unsafe widens).
      class UrlRewriteBypass < Rule
        def info : RuleInfo
          RuleInfo.new("url_rewrite_bypass", "Access-control bypass (URL-rewrite headers)",
            "For a path that answered 401/403/404, requests / with X-Original-URL/X-Rewrite-URL naming it and flags a served 2xx.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..3 # probe, then a control once it was served, then a second one (root-stability check)
        end

        # Stops at a probe that was not served, or one that matches the plain root: `detections_all`
        # has nothing left to compare in either case.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          probe = results.first
          return true unless Evidence.complete?(probe) && (200..299).includes?(probe_status(probe))
          control = results[1]? || return false
          !Evidence.complete?(control) || page(control).same?(page(probe))
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          endpoint_key(detail, g[0], g[1])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path, orig_full = g
          probe = rebuild_root(detail.request_head, detail.request_body, orig_full)
          control = rebuild_root(detail.request_head, detail.request_body, nil)
          control2 = rebuild_root(detail.request_head, detail.request_body, nil)
          Plan.new(probe, [] of Param, endpoint_key(detail, method_up, path), [control, control2])
        end

        # results = [probe, control, control2].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          probe = results[0]?
          return [] of Detection unless probe && Evidence.complete?(probe)
          # A TRUNCATED probe (origin closed early, or the capture ceiling) is `ok?` but its body
          # is short of what the origin framed. The whole finding is "the probe body differs from
          # the root", and a truncation makes it differ for a reason that is not a bypass.
          ps = probe_status(probe)
          return [] of Detection unless (200..299).includes?(ps)
          roots = stable_root(results) || return [] of Detection
          # Header ignored ⇒ the probe is just the plain-root response ⇒ no bypass.
          served = page(probe)
          return [] of Detection if roots.any?(&.same?(served))
          [Detection.new("url_rewrite_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible access-control bypass via URL-rewrite header", Store::Severity::Medium,
            "#{detail.row.status} → #{ps} via X-Original-URL/X-Rewrite-URL (differs from a root that answered identically twice)"[0, 120],
            detail.row.id)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Shared gate for plan + dedup_key: {METHOD, path-no-query, full origin-form target} for a
        # body-comparable 401/403/404 with a non-root path, else nil.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless diff_method_allowed?(method_up, opts)
          status = detail.row.status
          return nil unless status == 401 || status == 403 || status == 404
          orig_full = Active.origin_form(target)
          path = path_only(orig_full)
          return nil unless path.starts_with?('/') && path.size > 1
          {method_up, path, orig_full}
        end

        # The two plain-root answers, when they are one page; nil when either is missing or cut
        # short, or when they differ. The whole finding is "the probe differs from the root", so a
        # root that differs from itself makes every difference meaningless.
        private def stable_root(results : Array(Repeater::Result)) : {Differential::Page, Differential::Page}?
          a = results[1]?
          b = results[2]?
          return nil unless a && b && Evidence.complete?(a) && Evidence.complete?(b)
          first, second = page(a), page(b)
          first.same?(second) ? {first, second} : nil
        end

        # Rebuild the request as `<method> / <version>`: drop any X-Original-URL/X-Rewrite-URL the
        # browser sent, then (for the PROBE, orig != nil) insert one authoritative copy of each naming
        # the gated path. Body untouched.
        private def rebuild_root(head : Bytes, body : Bytes?, orig : String?) : Bytes
          request = rebuild(head, body) do |lines|
            parts = lines[0].split(' ')
            method = parts.size == 3 ? parts[0] : "GET"
            version = parts.size == 3 ? parts[2] : "HTTP/1.1"
            lines[0] = "#{method} / #{version}"
            drop_headers!(lines, Set{"x-original-url", "x-rewrite-url"})
            if orig
              lines.insert(1, "X-Original-URL: #{orig}")
              lines.insert(2, "X-Rewrite-URL: #{orig}")
            end
          end
          Fuzz::ContentLength.sync(request, false)
        end

        private def page(result : Repeater::Result) : Differential::Page
          Differential.page(probe_status(result), Differential.steady(decoded_body(result.head, result.body) || Bytes.empty))
        end
      end
    end
  end
end
