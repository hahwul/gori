require "digest/sha256"
require "./types"
require "./evidence"
require "../../miner/inject"
require "../../media_type"
require "../../proxy/codec/http1"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Active
      # Active NGINX alias-traversal probe. A classic NGINX misconfiguration serves a static
      # directory with an off-by-one `location` prefix:
      #
      #     location /static { alias /var/www/app/static/; }   # NOTE: no trailing slash on `location`
      #
      # Because the `location` prefix lacks a trailing slash, a URI like `/static../` is still a
      # prefix match and resolves to `/var/www/app/static/../` — one directory ABOVE the alias
      # root — letting an attacker read files outside the intended tree (Orange Tsai, BlackHat
      # USA 2018; PortSwigger BApp "NGINX Alias Traversal").
      #
      # For one in-scope flow whose captured response was a successful (2xx) NON-HTML asset, this
      # re-fetches THE SAME resource through the alias boundary: `/static/main.css` is re-requested
      # as `/static../static/main.css`. On a correctly-configured server that path 404s — the `..`
      # is part of a literal segment `static..`, not a collapsed `../`, so no `location` matches and
      # nothing is served. On the vulnerable config it resolves right back to the very same file and
      # returns byte-identical content. That byte-for-byte match against the CAPTURED baseline is
      # the signal, so a normal 404/redirect/different-page can't produce a false positive.
      #
      # A host that answers EVERY path alike matches too: a tracking pixel, a `{"status":"ok"}`
      # health API. So a match is confirmed by a CONTROL, the same path with a name after the `..`
      # that no `location` prefix can turn into a parent directory (`/static..gorinx/static/x.gif`).
      # It must not return the capture. The control is sent only after a fold matched (`stop_after?`).
      #
      # Gated hard to stay quiet and low-FP:
      #   * GET by default — the confirmation compares response BODIES, and HEAD returns none (a
      #     safe, idempotent re-read of a resource the browser already fetched). An explicit opt-in
      #     (Options#allow_unsafe: manual per-flow scan / AGGRESSIVE) widens to other body-bearing
      #     methods; HEAD stays out regardless.
      #   * 2xx captured status — there must be a real served resource to re-fetch.
      #   * Non-HTML content type — a SPA / framework catch-all returns the SAME index.html for
      #     ANY path, so an HTML baseline could byte-match the traversal path WITHOUT any alias
      #     bug. Alias directives serve static file trees (css/js/images/fonts/…) anyway, so
      #     restricting to non-HTML kills that dominant false positive at negligible coverage cost.
      #   * A path shaped `/<seg>/<more>` — we need a leading location segment to fold `..` after,
      #     plus a real resource under it to re-fetch.
      #
      # The fold has to land on the `location` prefix EXACTLY, so which prefix a config used
      # decides which probe finds it — and a one-segment guess only ever tested `location /assets`.
      # `location /assets/js`, `location /media/uploads`, `location /files/docs` are just as
      # ordinary, and against those the single probe asked a question the server was always going
      # to answer "404" to: not a clean result, a question never asked. So the deeper boundary is
      # probed too, as a FOLLOW-UP request, when the path has a segment to spare
      # (`/assets/js/app.js` → `/assets../assets/js/app.js` AND `/assets/js../assets/js/app.js`).
      # Two boundaries is where it stops: `alias` roots three levels down are rare enough not to
      # be worth a third request on every static asset in a browse, and the confirmation below is
      # per-probe anyway, so an extra leg can only add coverage, never a false positive.
      class NginxAliasTraversal < Rule
        CONTROL_SUFFIX = "..gorinx"

        def info : RuleInfo
          RuleInfo.new("nginx_alias_traversal", "NGINX alias traversal",
            "Re-fetches a static asset through a folded `..` (/static../static/…) and flags a byte-identical hit.",
            Category::ACTIVE)
        end

        # The dedup key WITHOUT rebuilding the probe — same gates as `plan`, same key (nil in
        # exactly the same cases). Both funnel through `gate`, so the two paths cannot drift.
        # The key is rule + host:PORT + METHOD + PATH (no query — alias resolution is per-path,
        # not per-value), so the same host on another port/service is a distinct surface.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          endpoint_key(detail, g[0], g[1])
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path_key = g
          # Rebuild from the ORIGIN-FORM target (query kept, so we re-fetch the exact resource);
          # `traversal_targets` re-derives the same leading segment `gate` validated, plus the deeper one.
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          origin_target = Active.origin_form(target)
          targets = traversal_targets(origin_target)
          return nil if targets.empty?
          primary = rebuild_target(detail.request_head, detail.request_body, targets[0])
          followups = (targets[1..] << control_target(targets.last)).map do |t|
            rebuild_target(detail.request_head, detail.request_body, t)
          end
          # The Param carries the captured body's digest, so `stop_after?` (which sees no detail)
          # can tell whether a fold matched.
          base = decoded_body(detail.response_head, detail.response_body)
          Plan.new(primary, [Param.new("path", "body", base ? digest(base) : "")],
            endpoint_key(detail, method_up, path_key), followups: followups)
        end

        # Before the control when no fold returned the capture: there is nothing to confirm.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false if results.size < plan.followups.size # a fold leg is still to come
          base = plan.params.first?.try(&.canary) || ""
          results.none? { |r| served_digest(r) == base }
        end

        # One probe per candidate boundary, interpreted independently: the FIRST leg whose body is
        # byte-identical to the capture is the boundary that resolved back to the file, and the
        # rest are ordinary 404s. Reported once — the finding is "this path is reachable through a
        # folded `..`", not "…through N of them" — with the winning target named in the evidence so
        # the operator can replay the exact request. Results arrive primary-first in the order
        # `plan` built them, which is the order `traversal_targets` returns, then the control.
        def detections_all(plan : Plan, results : Array(Repeater::Result),
                           detail : Store::FlowDetail) : Array(Detection)
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          origin_target = Active.origin_form(target)
          targets = traversal_targets(origin_target)
          base = decoded_body(detail.response_head, detail.response_body)
          return [] of Detection if base.nil? || base.empty?
          # No usable control answer means the match could be a host that serves this to any path.
          control = results[targets.size]?
          return [] of Detection unless control && Evidence.complete?(control)
          return [] of Detection if confirmed?(control, base)
          results.first(targets.size).each_with_index do |result, i|
            tt = targets[i]? || next
            next unless confirmed?(result, base)
            return [Detection.new("nginx_alias_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
              "NGINX alias traversal (path normalization)", Store::Severity::High,
              "#{path_only(origin_target)} also served via #{tt} (byte-identical) — `location` prefix lacks a trailing slash",
              detail.row.id, leg: i)]
          end
          [] of Detection
        rescue
          [] of Detection
        end

        # One probe leg's verdict: a 2xx whose decoded body is byte-identical to the captured one.
        # A normal server answers the folded path with 404 (literal `static..` segment) or a
        # redirect, so neither can match. A catch-all can, which is what the control is for.
        private def confirmed?(result : Repeater::Result, base : Bytes) : Bool
          served_digest(result) == digest(base)
        end

        # The digest of a 2xx leg's decoded body; nil for a failed, refused or empty one.
        private def served_digest(result : Repeater::Result) : String?
          return nil unless result.ok?
          return nil unless (200..299).includes?(probe_status(result))
          body = decoded_body(result.head, result.body)
          body && !body.empty? ? digest(body) : nil
        end

        private def digest(body : Bytes) : String
          Digest::SHA256.hexdigest(body)
        end

        # Two folds at most (see the class comment), so a static-asset-heavy browse spends at most
        # one extra request per distinct path. The control follows only a match.
        def requests_per_flow : Range(Int32, Int32)
          1..3
        end

        # Single-response fallback for the base-class contract; `detections_all` above is what the
        # analyzer actually calls. One response has no control, so it never reports.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The shared gate both `plan` and `dedup_key` funnel through, returning
        # {method_upcase, path-without-query} or nil. Cheap: only the start line + FlowRow fields
        # (status / content_type), no header re-parse.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          # Body-differential: need a body to byte-compare, so HEAD is always out. By default GET
          # only; opts.allow_unsafe (manual per-flow scan / AGGRESSIVE) widens to any body-bearing
          # method — a static asset gated behind POST/etc. can still leak via the alias boundary.
          return nil unless diff_method_allowed?(method_up, opts)
          status = detail.row.status
          return nil unless status && (200..299).includes?(status)
          ct = detail.row.content_type
          # Non-HTML only — a SPA/framework catch-all returns the same index.html for any path and
          # would byte-match the traversal probe with no alias bug. nil type → treat as ineligible.
          return nil unless ct && !Gori::MediaType.html_document?(ct)
          path = path_only(Active.origin_form(target))
          return nil unless first_segment(path) # path must be /<seg>/<more>
          {method_up, path}
        end

        # The leading path segment to fold `..` after, or nil unless the path is `/<seg>/<more>`:
        # a non-empty first segment AND at least one character under it (the resource to re-fetch).
        # A `.`/`..`/`..`-bearing segment is rejected (degenerate / already-traversing traffic).
        private def first_segment(path : String) : String?
          return nil unless path.starts_with?('/')
          rest = path[1..]
          slash = rest.index('/')
          return nil unless slash && slash > 0
          seg = rest[0...slash]
          return nil if rest[(slash + 1)..].empty?
          return nil if seg == "." || seg == ".." || seg.includes?("..")
          seg
        end

        # The candidate `location` boundaries to fold `..` after, outermost first: `/a/b/c.png`
        # → [`/a../a/b/c.png`, `/a/b../a/b/c.png`]. Any query is preserved so the SAME resource is
        # re-fetched. Empty when the path doesn't qualify (mirrors `first_segment`); the deeper
        # entry is only added when a segment remains UNDER it, so the probe always re-requests a
        # real resource rather than a directory.
        private def traversal_targets(origin_target : String) : Array(String)
          # NOT named `out`: that is a Crystal keyword (C-binding output params), and using it as
          # a local parses fine until the first `return … unless`, whose error then points at the
          # NEXT method.
          targets = [] of String
          qi = origin_target.index('?')
          path = qi ? origin_target[0...qi] : origin_target
          query = qi ? origin_target[qi..] : ""
          seg = first_segment(path)
          return targets unless seg
          targets << "/#{seg}..#{path}#{query}"
          if second = second_prefix(path)
            targets << "#{second}..#{path}#{query}"
          end
          targets
        end

        # The control for the DEEPEST fold: `/a/b../a/b/c.png` → `/a/b..gorinx/a/b/c.png`. Under a
        # vulnerable `location` it names a directory that does not exist; under a catch-all on
        # any prefix of the path it is answered like everything else.
        private def control_target(fold : String) : String
          fold.sub("../", "#{CONTROL_SUFFIX}/")
        end

        # `/a/b/c.png` → `/a/b`, the two-segment `location` prefix — nil unless a THIRD segment
        # carries the resource under it, and nil on the same degenerate dot segments
        # `first_segment` rejects (a `..` already in the traffic is not a boundary we introduced).
        private def second_prefix(path : String) : String?
          first = first_segment(path) || return nil
          rest = path[(first.size + 2)..]
          slash = rest.index('/')
          return nil unless slash && slash > 0
          seg = rest[0...slash]
          return nil if rest[(slash + 1)..].empty?
          return nil if seg == "." || seg == ".." || seg.includes?("..")
          "/#{first}/#{seg}"
        end
      end
    end
  end
end
