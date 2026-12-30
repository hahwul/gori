require "./types"
require "./path_normalization_bypass"
require "./breaker"
require "./differential"
require "./evidence"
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
      # For one in-scope flow whose captured response was 401/403/404, it sends up to FIVE requests:
      #   probe    = `GET /` + X-Original-URL/X-Rewrite-URL naming the original (gated) path
      #   control  = plain `GET /` (no rewrite headers)
      #   control2 = plain `GET /` again
      #   the probe naming a path that does not exist, when the probe got another page
      #   probe and controls two times more, when that one got yet another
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
      # guess. A difference is then asked for twice more, the probe and the root: a root with two
      # faces can show one twice and hand the probe the other, and rarely goes on with it.
      #
      # The gated page often shares the site's layout with the root, so a root that repeats itself
      # exactly is compared by its shape, and only one that does not by the coarser SimHash.
      #
      # A firewall that answers these headers with a page of its own, and an application with one page for
      # everything it does not know, serve the same to a path that does not exist.
      #
      # On most sites the probe gets the root every time, for every refused path of a scan. So the root
      # that a control saw is kept, and a probe that got that very page needs no control of its own.
      # That can only clear a probe: against any other page a fresh control is asked.
      #
      # Still Medium/"possible". Gated to body-comparable methods (GET by default,
      # HEAD out; Options#allow_unsafe widens).
      class UrlRewriteBypass < Rule
        def info : RuleInfo
          RuleInfo.new("url_rewrite_bypass", "Access-control bypass (URL-rewrite headers)",
            "For a path that answered 401/403/404, requests / with X-Original-URL/X-Rewrite-URL naming it and flags a served 2xx that is not the plain root.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..9 # probe, a control once it was served, a second one (root-stability check), an unknown path, then two rounds more
        end

        # Where the answer for the unknown path is in `results`.
        UNKNOWN = 3
        # And the second answer to the probe.
        PROBE_AGAIN = 4

        # The page of each origin's plain root, as the last control that was sent got it. One per user: what
        # one of them gets at the root can be the very page that is kept from another.
        ROOTS     = {} of {String, UInt64} => Differential::Page
        ROOTS_MAX = 200

        # The first control, where the probe got the root as it is known (`stop_after?` ends there).
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          return false unless results.size == 1
          ROOTS[root_key(detail)]?.try(&.same_shape?(page(plan, results.first))) || false
        end

        private def root_key(detail : Store::FlowDetail) : {String, UInt64}
          lines = String.new(detail.request_head).scrub.lines.skip(1)
          {Breaker.origin(detail.row), lines.reject { |line| NO_IDENTITY.matches?(line) }.hash}
        end

        # The headers by which no server tells its sites or its users apart. Any other may be one that it
        # does (`X-Forwarded-User`), and one too many costs a control, not a finding.
        NO_IDENTITY = /\A(?:user-agent|accept(?:-[\w-]+)?|referer|if-[\w-]+|sec-(?:ch|fetch|gpc|purpose)[\w-]*|content-[\w-]+|connection|cache-control|pragma|priority|upgrade-insecure-requests|dnt|te|range)\s*:/i

        private def remember_root(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Nil
          control = results[1]? || return
          return unless served?(control)
          key = root_key(detail)
          ROOTS.delete(key)
          ROOTS[key] = page(plan, control)
          ROOTS.shift if ROOTS.size > ROOTS_MAX
        end

        # Stops at a probe that was not served, or one that matches the plain root: `detections_all`
        # has nothing left to compare in either case.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return true unless served?(results.first)
          case results.size
          when 1 then false
          when 2 then !Evidence.complete?(results[1]) || page(plan, results[1]).same_shape?(page(plan, results.first))
          when 4 then everywhere?(plan, results)
          else        !rewritten?(plan, results)
          end
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          endpoint_key(detail, g[0], fold_ids(g[1]))
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path, orig_full = g
          probe = rebuild_root(detail.request_head, detail.request_body, orig_full)
          control = rebuild_root(detail.request_head, detail.request_body, nil)
          Plan.new(probe, [Param.new("header", "X-Original-URL", orig_full)], endpoint_key(detail, method_up, fold_ids(path)),
            [control, control, rebuild_root(detail.request_head, detail.request_body, unknown(orig_full)),
             probe, control, control, probe, control])
        end

        private def unknown(target : String) : String
          path = path_only(target)
          "#{PathNormalizationBypass.unknown_path(path)}#{target[path.size..]}"
        end

        private def everywhere?(plan : Plan, results : Array(Repeater::Result)) : Bool
          unknown = results[UNKNOWN]? || return true
          return true unless Evidence.answered?(unknown)
          return false unless Evidence.complete?(unknown)
          named = plan.params.first.canary
          paths = {unknown(named), named, path_only(unknown(named)), path_only(named)}
          # The probe is asked again when this has let it pass once.
          return false if reworded?(unknown, results[0], results[PROBE_AGAIN]? || results[0], paths)
          got, probe, root = page(plan, unknown), page(plan, results.first), page(plan, results[1])
          # On a site whose layout outweighs what is on a page, each page is near every other.
          root.same_shape?(page(plan, results[2])) ? got.same_shape?(probe) : !got.same_shape?(root) && got.same?(probe)
        end

        # results = [probe, control, control, unknown path, probe, control, control, probe, control].
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          remember_root(plan, results, detail)
          return [] of Detection unless results.size == 9 && rewritten?(plan, results) && !everywhere?(plan, results)
          ps = probe_status(results.first)
          [Detection.new("url_rewrite_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible access-control bypass via URL-rewrite header", Store::Severity::Medium,
            "#{detail.row.status} → #{ps} via X-Original-URL/X-Rewrite-URL (differs from a root that answered the same each time)"[0, 120],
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

        # Every probe so far got a page that the root does not serve. A root that differs from itself
        # makes the difference meaningless, and so does a cut answer: a TRUNCATED one (origin closed
        # early, or the capture ceiling) is `ok?` but its body is short of what the origin framed.
        # The header ignored ⇒ the probe is just the plain-root response. A root that draws part of its
        # page at random is near itself most of the time and a little further off now and then, so a
        # probe is held against every root, and the two probes against each other.
        private def rewritten?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false unless results.all? { |r| Evidence.complete?(r) }
          rounds = results.each_with_index.reject { |(_, i)| i == UNKNOWN }.map(&.[0]).to_a
          probes, roots = rounds.each_with_index.partition { |(_, i)| i.divisible_by?(3) }
          return false unless probes.all? { |(r, _)| served?(r) }
          root, *others = plain = roots.map { |(r, _)| page(plan, r) }
          exact = others.all?(&.same_shape?(root))
          return false unless exact || others.all?(&.near?(root))
          served = probes.map { |(r, _)| page(plan, r) }
          return false unless served.all?(&.same?(served[0]))
          served.none? { |p| exact ? p.same_shape?(root) : plain.any? { |r| p.same?(r) } }
        end

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && (200..299).includes?(probe_status(result))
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

        # With `/` for the path the probe named: an ASP.NET root prints it back as its own address
        # (`/login?ReturnUrl=…`) and routes by the request line all the same.
        private def page(plan : Plan, result : Repeater::Result) : Differential::Page
          body = String.new(Differential.steady(decoded_body(result.head, result.body) || Bytes.empty))
          named = plan.params.first.canary
          {unknown(named), named, path_only(unknown(named)), path_only(named)}.each { |path| body = Differential.without_path(body, path, "/") }
          Differential.page(probe_status(result), body.to_slice)
        end
      end
    end
  end
end
