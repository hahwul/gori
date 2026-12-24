require "./types"
require "../../miner/inject"
require "../../proxy/codec/http1"
require "./differential"

module Gori
  module Probe
    module Active
      # Active access-control bypass probe via PATH NORMALIZATION (sibling of ForbiddenBypass, which
      # forges client-IP headers; this one mangles the path). A gateway and its backend often disagree
      # on how a path normalizes: the proxy enforces the ACL on the literal `/admin` but the backend
      # collapses `/x/..;/admin`, `/./admin`, `/%2e/admin`, a trailing `%2e`/`%20`, … back to
      # `/admin` and serves it. Passive analysis cannot tell such a control apart from any 401/403.
      #
      # For one in-scope flow whose captured response was 401/403, it re-requests the SAME resource
      # through a small set of normalization tricks, plus a CONTROL request for the canonical path
      # exactly as captured, and flags a Medium "possible bypass" when a variant flips to 2xx AND
      # the control is still denied. The control is what makes the flip attributable: judging the
      # variants against the CAPTURED status alone could not tell "the proxy ACL disagrees with the
      # backend" from "the 403 was transient and had already cleared", so a rate-limited or flapping
      # endpoint produced a bypass finding for every variant at once. The control is sent LAST, so a
      # gate that opened on its own answers 2xx there too and the whole finding is suppressed.
      #
      # Still Medium: two adjacent requests cannot rule out backends that disagree, so this remains
      # a lead — just no longer one that fires on ordinary flapping. Gated to safe methods (GET/HEAD
      # — the confirmation is a status flip, which HEAD provides) and to originally-denied responses,
      # so a normally-served endpoint is never probed. A control that normalizes correctly answers
      # every variant with the same 401/403 and is never flagged.
      #
      # Every variant is chosen to resolve to the ORIGINAL resource (`/admin`), NOT to `/admin/`: a
      # bare trailing slash legitimately 200s on many servers, so tricks that canonicalize to `path/`
      # (`/admin/.`, `/admin/./`, `/admin//`) are deliberately EXCLUDED as a false-positive vector.
      class PathNormalizationBypass < Rule
        def info : RuleInfo
          RuleInfo.new("path_normalization_bypass", "Access-control bypass (path normalization)",
            "Re-requests a denied (401/403) path through normalization tricks and flags a 2xx bypass that differs from the page an unknown path gets.",
            Category::ACTIVE)
        end

        # 7 variants (+2 under aggressive). A 2xx among them costs the canonical-path control, the
        # soft-404 control and, for a trick in front of the path, that trick's own soft-404 control.
        def requests_per_flow : Range(Int32, Int32)
          6..17
        end

        # Appended to the denied path for the soft-404 control. No normalization folds it back to
        # the gated resource, so whatever answers it is what the server serves an unknown path.
        SOFT_404_SUFFIX = "-gori-nx"

        # `path` with that marker in its last segment. In front of a number: `/orders/5-gori-nx` is
        # order 5 to every handler that reads the digits and stops (Rails, `intval`, `parseInt`).
        def self.unknown_path(path : String) : String
          at = (path.rindex('/') || -1) + 1
          path[at]?.try(&.ascii_number?) ? "#{path[0...at]}gori-nx-#{path[at..]}" : "#{path}#{SOFT_404_SUFFIX}"
        end

        # The tricks that change how the path BEGINS. A gate on a prefix (`/api/*`) no longer matches
        # them, so a catch-all page answers `/./api/users` while `/api/users-gori-nx` is still
        # denied and cannot show it. Each gets a soft-404 control of its own, the same trick on the
        # unknown path. The other tricks keep the prefix, so the plain control stands for them.
        PREFIX_TRICKS = {"..;", "leading-dot-slash", "leading-encoded-dot", "double-slash", "encoded-letter", "upper-case"}

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          g = gate(detail, opts) || return nil
          key_string(detail, g[0], g[1], opts)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          g = gate(detail, opts) || return nil
          method_up, path, query = g
          vs = variants(path, opts.aggressive)
          # The captured query rides on every request, the controls included: a handler behind the
          # gate that needs `?id=7` answers 400 without it, which hides the bypass.
          at = ->(target : String) { rebuild_target(detail.request_head, detail.request_body, "#{target}#{query}") }
          requests = vs.map { |(_, np)| at.call(np) }
          params = vs.map { |(label, np)| Param.new("path", label, np) }
          # The control is the CANONICAL path, appended LAST so it is sent after every variant:
          # `params` keeps indexing results 0..n-1 and the control lands at results[params.size].
          requests << at.call(path)
          # The soft-404 control rides after it, at results[params.size + 1].
          unknown = PathNormalizationBypass.unknown_path(path)
          requests << at.call(unknown)
          # Then one per PREFIX_TRICKS, in the order of the variants, from results[params.size + 2].
          variants(unknown, opts.aggressive).each do |(label, np)|
            requests << at.call(np) if PREFIX_TRICKS.includes?(label)
          end
          Plan.new(requests.first, params, key_string(detail, method_up, path, opts), requests[1..])
        end

        # The controls explain a 2xx variant, so they are sent only when there is one, and each
        # next one only while a variant is still unexplained.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          variants = plan.params.size
          return false if results.size < variants
          hits = bypass_hits(plan, results)
          return true if hits.empty?
          return false if results.size == variants
          return true unless denied?(results[variants])
          # One sample of a not-found page that answers 200 does not say whether that page is the same
          # twice (`steady_soft?`), so the next control is asked for as well.
          results.size > variants + 1 && !(results.size == variants + 2 && served?(results.last)) &&
            hits.none? { |i| PREFIX_TRICKS.includes?(plan.params[i].name) }
        end

        # results = [variant…, control, soft-404 control, trick soft-404 controls…]. Flag when a
        # variant flipped the denied status to 2xx AND the canonical path is still denied, unless
        # that 2xx is the same answer an unknown path gets. An SPA or CDN catch-all serves its
        # `index.html` shell with 200 for any path its ACL does not name exactly, so `/admin%20`
        # reaches the shell, not `/admin`. A variant whose status matches the soft-404 control and
        # whose body is the same page (SimHash, so an echoed path does not hide it) is that shell; a
        # trick in PREFIX_TRICKS is also held against its own unknown path. A missing or incomplete
        # soft-404 control is no evidence of a catch-all, so it suppresses nothing. One grouped
        # Detection per host, listing which tricks worked.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          control = results[plan.params.size]?
          # No usable control ⇒ no attribution. Refuse rather than fall back to the captured status:
          # that fallback IS the false positive this leg exists to remove.
          return [] of Detection unless control
          # The canonical path must still be DENIED (401/403, as the sibling bypass rules require).
          # A 2xx means the gate is simply open (a transient 403 that cleared); a 429/503/404/3xx
          # says nothing about access control, so neither backs "canonical path still denied".
          return [] of Detection unless denied?(control)
          orig = detail.row.status
          hits = bypass_hits(plan, results)
          return [] of Detection unless first = hits.first?
          [Detection.new("path_normalization_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible access-control bypass via path normalization", Store::Severity::Medium,
            "#{orig} → 2xx via #{hits.join(", ") { |i| plan.params[i].name }}; canonical path still denied"[0, 120],
            detail.row.id, leg: first)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Shared gate for plan + dedup_key: {METHOD, path, `?query` or ""} for a safe-method 401/403 with a
        # non-root, non-degenerate path, else nil.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless method_allowed?(method_up, opts)
          status = detail.row.status
          return nil unless status == 401 || status == 403
          origin = Active.origin_form(target)
          path = path_only(origin)
          return nil unless path.starts_with?('/') && path.size > 1
          return nil if path.includes?("..") # already-traversing / degenerate
          {method_up, path, origin[path.size..]}
        end

        # host:PORT + METHOD + path, plus an `|aggr` tag under aggressive opts: AGGRESSIVE adds a
        # variant (a wider probe SET, not just wider caps), so its key must differ from the ACTIVE key
        # or the ACTIVE↔AGGRESSIVE backfill re-arm would skip an already-seen surface and never send the
        # extra variant. Stays byte-identical to plan's key for the SAME opts (equivalence invariant).
        private def key_string(detail : Store::FlowDetail, method_upcase : String, path : String, opts : Options) : String
          endpoint_key(detail, method_upcase, path, tag: opts.aggressive ? "aggr" : nil)
        end

        # Indexes of the variants that answered 2xx with something other than the soft-404 page.
        private def bypass_hits(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          soft_index = plan.params.size + 1
          return [] of Int32 if refused_control?(results[soft_index]?)
          soft_fp = control_page(plan, results, soft_index)
          return [] of Int32 unless steady_soft?(plan, results, soft_index)
          hits = [] of Int32
          plan.params.each_with_index do |param, i|
            r = results[i]?
            next unless r && served?(r)
            page = fingerprint(plan, results, i)
            next if soft_fp && page.same?(soft_fp)
            if PREFIX_TRICKS.includes?(param.name)
              own_index = soft_index + 1 + plan.params.first(i).count { |p| PREFIX_TRICKS.includes?(p.name) }
              next if refused_control?(results[own_index]?)
              own = control_page(plan, results, own_index)
              next if own && page.same?(own)
            end
            hits << i
          end
          hits
        end

        # The not-found pages seen so far that came with a 2xx are one page. A shop that fills its own
        # with random products answers every path differently, so a difference proves nothing there.
        private def steady_soft?(plan : Plan, results : Array(Repeater::Result), soft_index : Int32) : Bool
          first = nil
          (soft_index...results.size).each do |i|
            next unless served?(results[i])
            page = fingerprint(plan, results, i)
            return false if first && !page.same?(first)
            first ||= page
          end
          true
        end

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && (200..299).includes?(probe_status(result))
        end

        private def denied?(control : Repeater::Result) : Bool
          Evidence.complete?(control) && {401, 403}.includes?(probe_status(control))
        end

        # A limiter cut in before this control: what an unknown path gets was never seen.
        private def refused_control?(control : Repeater::Result?) : Bool
          !!control && Evidence.complete?(control) && !Evidence.answered?(control)
        end

        private def control_page(plan : Plan, results : Array(Repeater::Result), index : Int32) : Differential::Page?
          control = results[index]?
          control && Evidence.complete?(control) ? fingerprint(plan, results, index) : nil
        end

        # The page without the path it was asked for, as sent and as the server decoded it: a
        # not-found page prints it, so on a short one no two requests would get the same page. The
        # gated path goes from every page, since a catch-all may link to it (`/app/main.js`), and only
        # some of the tricks decode to it.
        private def fingerprint(plan : Plan, results : Array(Repeater::Result), index : Int32) : Differential::Page
          result = results[index]
          body = String.new(Differential.steady(decoded_body(result.head, result.body) || Bytes.empty))
          request = index == 0 ? plan.request : plan.followups[index - 1]
          own, gated = {request, plan.followups[plan.params.size - 1]}.map do |r|
            path_only(Proxy::Codec::Http1.parse_request_line(r)[1])
          end
          {own, URI.decode(own), gated}.each { |p| body = Differential.without_path(body, p) }
          Differential.page(probe_status(result), body.to_slice)
        end

        # Deterministic normalization variants of `path` (each {short label, rewritten path}). Every
        # one survives a naive proxy ACL yet collapses to the ORIGINAL `path` (never `path/`) on a
        # lenient backend — see the class comment for why `path/`-equivalents are excluded. Aggressive
        # adds the `;`-path-param and upper-case variants (9 in all).
        private def variants(path : String, aggressive : Bool) : Array({String, String})
          base = [
            {"..;", "/x/..;#{path}"},               # /x/..;/admin -> /admin (Tomcat ;-param + ..)
            {"leading-dot-slash", "/.#{path}"},     # /./admin -> /admin
            {"leading-encoded-dot", "/%2e#{path}"}, # /%2e/admin -> /admin
            {"double-slash", "/#{path}"},           # //admin -> /admin, where the backend merges slashes
            {"encoded-dot", "#{path}%2e"},          # /admin%2e -> /admin. (distinct literal, never /admin/)
            {"encoded-space", "#{path}%20"},        # /admin%20 -> trailing space stripped -> /admin
          ]
          # /%61dmin -> /admin: a gate that compares the raw path never sees its prefix.
          base << {"encoded-letter", "/%#{path[1].ord.to_s(16)}#{path[2..]}"} if path[1].ascii_alphanumeric?
          return base unless aggressive
          base << {"semicolon", "#{path};"} # /admin; -> /admin (empty path param)
          # /ADMIN -> /admin, on IIS or Express behind a case-sensitive gate
          base << {"upper-case", path.upcase} if path != path.upcase
          base
        end
      end
    end
  end
end
