require "./types"
require "./csrf_answer"
require "../../miner/inject"
require "../../proxy/codec/http1"
require "./differential"
require "./nextjs_middleware_bypass"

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
      # Every variant is chosen to resolve to the ORIGINAL resource (`/admin`). One asks for `/admin/`,
      # which Express, a Java or a WSGI application takes for `/admin` behind a gate on that exact
      # path. It counts for less, since a bare trailing slash can be a page of its own: it needs an
      # unknown path that is not refused (`bypass_hits`). The longer ways to it (`/admin/.`,
      # `/admin//`) are left out.
      #
      # AGGRESSIVE also asks where the refusal was a redirect to a sign-in page. An expired session
      # makes that every page of the site, too many for a default scan.
      class PathNormalizationBypass < Rule
        def info : RuleInfo
          RuleInfo.new("path_normalization_bypass", "Access-control bypass (path normalization)",
            "Re-requests a denied (401/403) path through normalization tricks and flags a 2xx bypass that differs from the page an unknown path gets.",
            Category::ACTIVE)
        end

        # 8 variants (+2 under aggressive). A 2xx among them costs the canonical-path control, the
        # soft-404 control and, for a trick in front of the path, that trick's own soft-404 control;
        # then the first such variant and the canonical path twice more, and where an unknown path is
        # served too, that one twice.
        def requests_per_flow : Range(Int32, Int32)
          5..25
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
        # `trailing-slash` is here for the other way round: a gate on `/admin` alone stands in front
        # of `/admin/` when a prefix would not.
        PREFIX_TRICKS = {"..;", "leading-dot-slash", "leading-encoded-dot", "double-slash", "encoded-letter", "upper-case",
                         "trailing-slash"}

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
          # Then one per PREFIX_TRICKS, in the order of the variants, from results[params.size + 2]. The
          # unknown path may have tricks that this one has not (`/admin/-gori-nx` ends in no slash).
          own = variants(unknown, opts.aggressive).to_h
          vs.each { |(label, _)| requests << at.call(own[label]? || unknown) if PREFIX_TRICKS.includes?(label) }
          # Each variant again, of which one is sent (`needless?`), and the control: twice, since a pool
          # with one backend that lacks the rule serves a variant now and then by itself.
          pair = requests[0..params.size]
          requests.concat(pair).concat(pair)
          # Last, for an origin that serves something for the unknown path.
          2.times { requests << at.call(unknown) }
          Plan.new(requests.first, params, key_string(detail, method_up, path, opts), requests[1..])
        end

        # The controls explain a 2xx variant, so they are sent only when there is one, and each
        # next one only while a variant is still unexplained. The repeats end at the first that went
        # another way, and what follows them matters only to an origin that serves something for an
        # unknown path.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          variants = plan.params.size
          return false if results.size < variants
          first = bypass_hits(plan, results).first? || return true
          return false if results.size == variants
          return true unless denied?(plan, results[variants])
          repeats = results.size - repeats_at(plan)
          return false if repeats < 0
          return !repeats?(plan, results) if repeats == 0
          if repeats <= 2 * (variants + 1)
            step = repeats % (variants + 1)
            return true if step == 0 ? !denied?(plan, results.last) : step == first + 1 && !served?(results.last)
            return false if repeats < 2 * (variants + 1)
          end
          unknown_legs(plan, results).none? { |i| served?(results[i]) }
        end

        # A trick's own control is for a variant that used the trick and was served, and of the repeats
        # only that of the first such variant is.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          first_own = plan.params.size + 2
          first_repeat = repeats_at(plan)
          case at = results.size
          when first_own...first_repeat
            trick = tricks(plan)[at - first_own]
            !bypass_hits(plan, results).includes?(trick)
          when first_repeat...first_repeat + 2 * (plan.params.size + 1)
            step = (at - first_repeat) % (plan.params.size + 1)
            step < plan.params.size && bypass_hits(plan, results).first? != step
          else
            false
          end
        end

        # The variants in PREFIX_TRICKS, by index.
        private def tricks(plan : Plan) : Array(Int32)
          (0...plan.params.size).select { |i| PREFIX_TRICKS.includes?(plan.params[i].name) }
        end

        # The index of the first variant's repeat in `results`.
        private def repeats_at(plan : Plan) : Int32
          plan.params.size + 2 + tricks(plan).size
        end

        # Whether the variant is to go out again. A second DELETE finds nothing to delete, so a request
        # that changes something is repeated only where an unknown path is served too.
        private def repeats?(plan : Plan, results : Array(Repeater::Result)) : Bool
          method = Proxy::Codec::Http1.parse_request_line(plan.request)[0].upcase
          method_allowed?(method, Options::DEFAULT) || unknown_legs(plan, results).any? { |i| served?(results[i]) }
        end

        # The indexes of the answers to an unknown path that came so far.
        private def unknown_legs(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          repeats = repeats_at(plan)
          (plan.params.size + 1...results.size).reject { |i| repeats <= i < repeats + 2 * (plan.params.size + 1) }
        end

        # results = [variant…, control, soft-404 control, trick soft-404 controls…, variant…, control,
        # variant…, control, soft-404 control twice]. Flag when a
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
          # The canonical path must still be DENIED as it was captured. A 2xx means the gate is simply open (a transient 403 that cleared); a 429/503/404
          # says nothing about access control, so neither backs "canonical path still denied".
          return [] of Detection unless denied?(plan, control)
          orig = detail.row.status
          hits = bypass_hits(plan, results)
          return [] of Detection unless first = hits.first?
          return [] of Detection if repeats?(plan, results) && !repeated?(plan, results, first)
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

        # Shared gate for plan + dedup_key: {METHOD, path, `?query` or ""} for a safe-method 401/403 (or,
        # under aggressive, a redirect to sign in) with a non-root, non-degenerate path, else nil.
        private def gate(detail : Store::FlowDetail, opts : Options) : {String, String, String}?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          method_up = method.upcase
          return nil unless method_allowed?(method_up, opts)
          origin = Active.origin_form(target)
          path = path_only(origin)
          status = detail.row.status
          return nil unless status == 401 || status == 403 || (opts.aggressive && signs_in?(status, detail.response_head, path))
          return nil unless path.starts_with?('/') && path.size > 1
          return nil if path.includes?("..") # already-traversing / degenerate
          {method_up, path, origin[path.size..]}
        end

        private def signs_in?(status : Int32?, head : Bytes?, path : String) : Bool
          return false unless head && status && (300..399).includes?(status)
          location = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Location")
          !NextjsMiddlewareBypass.refusal?(status, location, path).nil?
        end

        # host:PORT + METHOD + path, plus an `|aggr` tag under aggressive opts: AGGRESSIVE adds a
        # variant (a wider probe SET, not just wider caps), so its key must differ from the ACTIVE key
        # or the ACTIVE↔AGGRESSIVE backfill re-arm would skip an already-seen surface and never send the
        # extra variant. Stays byte-identical to plan's key for the SAME opts (equivalence invariant).
        private def key_string(detail : Store::FlowDetail, method_upcase : String, path : String, opts : Options) : String
          # What sends a visitor off to sign in says nothing of the gate that a user meets there.
          tags = {"aggr" => opts.aggressive, "401" => detail.row.status == 401}.select { |_, set| set }.keys
          endpoint_key(detail, method_upcase, fold_ids(path), tag: tags.empty? ? nil : tags.join('|'))
        end

        # Indexes of the variants that answered 2xx with a page that no unknown path got.
        private def bypass_hits(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          soft_index = plan.params.size + 1
          return [] of Int32 if refused_control?(results[soft_index]?)
          unknown = unknown_legs(plan, results).select { |i| Evidence.complete?(results[i]) }
          return [] of Int32 unless steady_soft?(plan, results, unknown)
          # An origin that refuses the unknown path too says 403 for "no such key" (S3 behind a CDN), so
          # `/about/` is another page there and not the gated one.
          closed = results[soft_index]?.try { |r| denied?(plan, r) }
          own = tricks(plan)
          (0...plan.params.size).select do |i|
            next false unless (r = results[i]?) && served?(r)
            next false if closed && plan.params[i].name == "trailing-slash"
            next false if (trick = own.index(i)) && refused_control?(results[soft_index + 1 + trick]?)
            unknown.none? { |control| same_page?(plan, results, i, control) }
          end
        end

        # The not-found pages seen so far that came with a 2xx are one page. A shop that fills its own
        # with random products answers every path differently, so a difference proves nothing there.
        private def steady_soft?(plan : Plan, results : Array(Repeater::Result), unknown : Array(Int32)) : Bool
          first = unknown.find { |i| served?(results[i]) } || return true
          unknown.all? { |i| i == first || !served?(results[i]) || same_page?(plan, results, first, i) }
        end

        # Whether the variant got past the gate both times again, between two refusals: a page that no
        # unknown path got, though not the same one to the word (a log, a counter). A limiter that cuts
        # in on the way takes nothing back from the first round, except where an unknown path is served.
        private def repeated?(plan : Plan, results : Array(Repeater::Result), variant : Int32) : Bool
          unknown = unknown_legs(plan, results).select { |i| Evidence.complete?(results[i]) }
          {repeats_at(plan), repeats_at(plan) + plan.params.size + 1}.each do |at|
            again = results[at + variant]? || return false
            return unknown.none? { |i| served?(results[i]) } unless Evidence.answered?(again)
            return false if !served?(again) || unknown.any? { |i| same_page?(plan, results, at + variant, i) }
            control = results[at + plan.params.size]? || return false
            return unknown.none? { |i| served?(results[i]) } unless Evidence.answered?(control)
            return false unless denied?(plan, control)
          end
          true
        end

        private def served?(result : Repeater::Result) : Bool
          Evidence.complete?(result) && (200..299).includes?(probe_status(result)) && !failed?(result)
        end

        private def denied?(plan : Plan, control : Repeater::Result) : Bool
          return false unless Evidence.complete?(control)
          status = probe_status(control)
          status == 401 || status == 403 || signs_in?(status, control.head, path_of(plan.followups[plan.params.size - 1]))
        end

        # A limiter cut in before this control: what an unknown path gets was never seen.
        private def refused_control?(control : Repeater::Result?) : Bool
          !!control && Evidence.complete?(control) && !Evidence.answered?(control)
        end

        # Whether two answers are one page without the paths asked for. Both go from both pages, and so
        # does the gated path: a catch-all may link to it (`/app/main.js`).
        private def same_page?(plan : Plan, results : Array(Repeater::Result), a : Int32, b : Int32) : Bool
          paths = {a, b, plan.params.size}.map { |i| path_of(i == 0 ? plan.request : plan.followups[i - 1]) }
          page_without(results[a], paths).same?(page_without(results[b], paths))
        end

        # Deterministic normalization variants of `path` (each {short label, rewritten path}). Every
        # one survives a naive proxy ACL yet collapses to the ORIGINAL `path` on a lenient backend.
        # Aggressive adds the `;` path parameter and `/./`, which gets past next to nothing that
        # `/%2e/` does not (10 in all).
        private def variants(path : String, aggressive : Bool) : Array({String, String})
          base = [
            {"..;", "/x/..;#{path}"},               # /x/..;/admin -> /admin (Tomcat ;-param + ..)
            {"leading-encoded-dot", "/%2e#{path}"}, # /%2e/admin -> /admin
            {"double-slash", "/#{path}"},           # //admin -> /admin, where the backend merges slashes
            {"encoded-dot", "#{path}%2e"},          # /admin%2e -> /admin. (distinct literal, never /admin/)
            {"encoded-space", "#{path}%20"},        # /admin%20 -> trailing space stripped -> /admin
          ]
          # /%61dmin -> /admin: a gate that compares the raw path never sees its prefix.
          base << {"encoded-letter", "/%#{path[1].ord.to_s(16)}#{path[2..]}"} if path[1].ascii_alphanumeric?
          # /ADMIN -> /admin, on Express, IIS or a file system that ignores case, behind a gate that does not.
          upper = path.upcase
          upper = path.downcase if upper == path
          base << {"upper-case", upper} if upper != path
          base << {"trailing-slash", "#{path}/"} unless path.ends_with?('/')
          return base unless aggressive
          base << {"semicolon", "#{path};"}          # /admin; -> /admin (empty path param)
          base << {"leading-dot-slash", "/.#{path}"} # /./admin -> /admin
          base
        end
      end
    end
  end
end
