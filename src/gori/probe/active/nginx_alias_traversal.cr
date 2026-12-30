require "digest/sha256"
require "./types"
require "./evidence"
require "./breaker"
require "./recent"
require "../../ascii_bytes"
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
      #
      # A fold can only name the file when the aliased directory has the prefix's own name
      # (`location /static { alias /srv/app/static/; }`). For any other name the directory is asked
      # for instead: `/static..` is then `/srv/app/staticfiles/..`, a directory, and nginx sends
      # `301 /static../`. `/static..gorinx` controls it, because an app that appends a slash to every
      # path answers both. The files below a directory share its `location`, so a directory is
      # asked once per file extension, not once per file.
      class NginxAliasTraversal < Rule
        CONTROL_SUFFIX = "..gorinx"

        # The body of nginx's own redirect. A Windows server drops trailing dots, so it redirects
        # `/static..` too, and there the directory is only `/static`.
        NGINX_PAGE = /<center>(?:nginx|openresty|tengine|angie)\b/i

        def info : RuleInfo
          RuleInfo.new("nginx_alias_traversal", "NGINX alias traversal",
            "Re-fetches a static asset through a folded `..` (/static../static/…) and flags a byte-identical hit, " \
            "or nginx redirecting /static.. as a directory.",
            Category::ACTIVE)
        end

        # The dedup key WITHOUT rebuilding the probe — same gates as `plan`, same key (nil in
        # exactly the same cases). Both funnel through `gate`, so the two paths cannot drift.
        # The key is rule + host:PORT + METHOD + the deepest probed prefix + the file extension, so
        # the same host on another port/service is a distinct surface. An alias covers every file
        # below its prefix; only a regex `location` may take the files of one extension away.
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
          dirs = directory_targets(targets)
          sent = targets + dirs + [control_target(targets.last), "#{dirs.last.rchop("..")}#{CONTROL_SUFFIX}"]
          primary, *followups = sent.map { |t| rebuild_target(detail.request_head, detail.request_body, t) }
          # The Param carries what the captured body looks like, so `stop_after?` (which sees no detail)
          # can tell whether a fold matched.
          Plan.new(primary, [Param.new("path", "body", likeness(detail) || "")],
            endpoint_key(detail, method_up, path_key), followups: followups)
        end

        # Before the controls when no leg answered like an alias, and before the second one when it
        # has nothing to confirm.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          legs = plan.followups.size - 1
          return false if results.size < legs # a leg is still to come
          folds = legs // 2
          base = plan.params.first?.try(&.canary) || ""
          redirected = (folds...legs).any? { |i| nginx_redirect?(results[i]) }
          return !redirected if results.size > legs
          !redirected && results.first(folds).none? { |r| serves?(r, base) }
        end

        # A directory this origin has no `location` for, asked behind another file of it.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          folds = (plan.followups.size - 1) // 2
          results.size.in?(folds...folds * 2) && REFUSED.includes?(directory(detail, results.size - folds))
        end

        # Origin and directory.
        REFUSED = Remembered({String, String}).new

        private def directory(detail : Store::FlowDetail, at : Int32) : {String, String}
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          {Breaker.origin(detail.row), directory_targets(traversal_targets(Active.origin_form(target)))[at]}
        end

        # One probe per candidate boundary, interpreted independently: the FIRST leg whose body is
        # byte-identical to the capture is the boundary that resolved back to the file, and the
        # rest are ordinary 404s. Reported once — the finding is "this path is reachable through a
        # folded `..`", not "…through N of them" — with the winning target named in the evidence so
        # the operator can replay the exact request. Results arrive primary-first in the order
        # `plan` built them: the folds `traversal_targets` returns, the directories, the control of
        # the folds, the control of the directories.
        def detections_all(plan : Plan, results : Array(Repeater::Result),
                           detail : Store::FlowDetail) : Array(Detection)
          _, target, _ = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          origin_target = Active.origin_form(target)
          targets = traversal_targets(origin_target)
          targets.each_index do |i|
            REFUSED << directory(detail, i) if results[targets.size + i]?.try { |r| Evidence.answered?(r) && probe_status(r) == 404 }
          end
          base = likeness(detail) || return [] of Detection
          if i = folded_leg(results, targets.size, base)
            return [finding(detail, i,
              "#{path_only(origin_target)} also served via #{targets[i]} (byte-identical) — `location` prefix lacks a trailing slash")]
          end
          dirs = directory_targets(targets)
          if i = directory_leg(results, targets.size)
            dir = dirs[i - targets.size]
            return [finding(detail, i,
              "#{dir} redirected to #{dir}/ as a directory: `location` prefix lacks a trailing slash (nothing was read)")]
          end
          [] of Detection
        rescue
          [] of Detection
        end

        private def finding(detail : Store::FlowDetail, leg : Int32, evidence : String) : Detection
          Detection.new("nginx_alias_traversal", Category::ACTIVE, detail.row.host, detail.row.url,
            "NGINX alias traversal (path normalization)", Store::Severity::High, evidence, detail.row.id, leg: leg)
        end

        # The first fold that returned the capture, unless the control did too. No usable control
        # answer means the match could be a host that serves this to any path. Another page (an app
        # shell, a redirect home) is as good a refusal as a 404, since the match was byte for byte;
        # an error is not.
        private def folded_leg(results : Array(Repeater::Result), folds : Int32, base : String) : Int32?
          control = results[folds * 2]?
          return nil unless control && Evidence.answered?(control) && probe_status(control) < 500
          return nil if serves?(control, base)
          (0...folds).find { |i| serves?(results[i], base) }
        end

        # The first directory nginx redirected to itself, unless it does that to any name.
        private def directory_leg(results : Array(Repeater::Result), folds : Int32) : Int32?
          control = results[folds * 2 + 1]?
          return nil unless control && refused?(control)
          (folds...folds * 2).find { |i| nginx_redirect?(results[i]) }
        end

        # A control names nothing that exists, so what clears a redirect is a 4xx about the path. A
        # catch-all answers 2xx, a slash-appending app 3xx, a limiter or an outage says nothing.
        private def refused?(control : Repeater::Result) : Bool
          Evidence.answered?(control) && (400..499).includes?(probe_status(control))
        end

        # nginx's own `301` from a directory to the same path with a slash.
        private def nginx_redirect?(result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result) && probe_status(result) == 301
          location = Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("Location")
          return false unless location && location.ends_with?("../")
          body = decoded_body(result.head, result.body)
          !!body && NGINX_PAGE.matches?(String.new(body).scrub)
        end

        # One probe leg's verdict: a 2xx whose decoded body is byte-identical to the captured one.
        # A normal server answers the folded path with 404 (literal `static..` segment) or a
        # redirect, so neither can match. A catch-all can, which is what the control is for.
        private def serves?(result : Repeater::Result, base : String) : Bool
          return false unless result.ok? && (200..299).includes?(probe_status(result))
          digest, _, sizes = base.partition(':')
          if sizes.empty?
            body = decoded_body(result.head, result.body)
            return !!body && !body.empty? && digest(body) == digest
          end
          kept, whole = sizes.split(':').map(&.to_i)
          body = result.body
          !!body && body.size == whole && digest(body[0, kept]) == digest
        end

        # The digest of the captured body, nil without one. A scan reads a large image or font only in part
        # (`Store#get_flow_for_scan`): then of that part, with its size and that of the whole.
        private def likeness(detail : Store::FlowDetail) : String?
          head = detail.response_head || return nil
          body = decoded_body(head, detail.response_body)
          return nil if body.nil? || body.empty?
          raw = detail.response_body || return nil
          whole = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Content-Length").try(&.to_i?)
          return digest(body) if whole.nil? || whole <= raw.size || Proxy::Codec::ContentDecode.head_has_encoding?(head)
          "#{digest(raw)}:#{raw.size}:#{whole}"
        end

        private def digest(body : Bytes) : String
          Digest::SHA256.hexdigest(body)
        end

        # A fold and a directory for each of one or two prefixes. The controls follow only a match.
        def requests_per_flow : Range(Int32, Int32)
          2..6
        end

        # Single-response fallback for the base-class contract; `detections_all` above is what the
        # analyzer actually calls. One response has no control, so it never reports.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The shared gate both `plan` and `dedup_key` funnel through, returning
        # {method_upcase, prefix and extension} or nil. Cheap: only the start line + FlowRow fields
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
          seg = first_segment(path) || return nil # path must be /<seg>/<more>
          return nil if !file_headers?(detail.response_head) || other_server?(detail.response_head)
          ext = File.extname(path[(path.rindex!('/') + 1)..])
          {method_up, "#{second_prefix(path) || "/#{seg}"}/*#{ext}"}
        end

        # A server that names itself is the one a client talks to: nginx puts its own name over that of
        # what it proxies.
        OTHER_SERVERS = {"amazons3", "microsoft-iis", "kestrel", "github.com", "cloudflare-r2", "gse", "sffe",
                         "apache", "litespeed", "lighttpd"}

        private def other_server?(head : Bytes?) : Bool
          name = head.try { |h| Proxy::Codec::Http1.parse_response_head(h).headers.get?("Server") } || return false
          OTHER_SERVERS.includes?(name.partition('/')[0].strip.downcase)
        end

        # nginx sends the file's own date and tag with every file it reads from an alias, unless told
        # not to. An API answer has neither, and cost four requests per prefix.
        private def file_headers?(head : Bytes?) : Bool
          return false unless head
          AsciiBytes.contains_ci?(head, "\nlast-modified:".to_slice) || AsciiBytes.contains_ci?(head, "\netag:".to_slice)
        end

        # `/static..` for each fold of `traversal_targets`, in the same order.
        private def directory_targets(folds : Array(String)) : Array(String)
          folds.map { |fold| fold[0, fold.index!("../") + 2] }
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
