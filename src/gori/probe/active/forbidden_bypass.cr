require "./types"
require "./csrf_answer"
require "./evidence"
require "./differential"
require "./path_normalization_bypass"
require "../../miner/inject"
require "../../proxy/codec/http1"

module Gori
  module Probe
    module Active
      # Active IP-header access-control bypass probe. Many gateways/apps gate a resource on the
      # *claimed* client IP (an allowlist, an "internal only" path, an admin panel), trusting a
      # proxy header like X-Forwarded-For instead of the real socket peer. Passive analysis can't
      # tell such a control apart from any other 403/401; re-sending the SAME request with a
      # spoofed loopback IP in those headers surfaces a candidate header-controllable gate.
      #
      # For one in-scope flow whose captured response was 401/403, it sends two kinds of request:
      #   probe   = the same request + the full IP-spoofing header set (all 127.0.0.1)
      #   control = the same request, UNCHANGED
      # one probe where the answer stays a refusal, and each more than once where it does not. It
      # flags a Medium "possible bypass" only when the probe is 2xx AND the control is still
      # denied. The control is what makes the finding attributable: comparing against the CAPTURED
      # status alone could not tell "the headers opened the gate" from "the 403 was transient and
      # had already cleared by the time we probed" — a rate-limited or flapping endpoint produced a
      # bypass finding with no bypass. The control is sent AFTER the probe, so a 403 that cleared on
      # its own answers 2xx there too and the finding is suppressed.
      #
      # Still Medium, not High: a few requests cannot rule out a load balancer whose backends
      # disagree, so this remains a lead to confirm — just no longer one that fires on ordinary
      # flapping. Gated to safe methods (GET/HEAD) so an automatic probe never mutates server state,
      # and to originally-denied responses so a normally-200 endpoint is never probed. A control
      # that correctly keys on the socket peer ignores the headers and still returns 401/403.
      #
      # Header set + loopback value follow https://www.hahwul.com/blog/2021/bypass-403/.
      class ForbiddenBypass < Rule
        def info : RuleInfo
          RuleInfo.new("forbidden_bypass", "Access-control bypass (IP headers)",
            "Re-sends a denied (401/403) request with spoofed client-IP headers and flags a 2xx bypass.",
            Category::ACTIVE)
        end

        # The value every spoofing header carries: loopback is the strongest "I am the server /
        # an internal client" claim an IP allowlist can be tricked by.
        BYPASS_VALUE = "127.0.0.1"

        # IP-spoofing request headers a client-IP gate may trust in place of the socket peer. Order
        # is stable so the built probe is deterministic across runs (dedup + reproducibility).
        BYPASS_HEADERS = %w[
          X-Forwarded-For
          X-Forwarded
          X-Forward-For
          X-Forwarded-By
          X-Real-IP
          X-Originating-IP
          X-Remote-IP
          X-Remote-Addr
          X-Client-IP
          X-Cluster-Client-IP
          Client-IP
          True-Client-IP
          X-True-IP
          X-ProxyUser-Ip
          X-Custom-IP-Authorization
        ]

        # Additional client-IP / host-claim headers used ONLY in AGGRESSIVE mode (opts.aggressive):
        # a wider set trades noise for coverage on an authorized target. Still sent in the SAME
        # single request (1 req/flow) — a wider set, not more requests. Every entry sensibly carries
        # BYPASS_VALUE (127.0.0.1) as a bare IP/host claim, so this rule's one flat value stays
        # valid — path-rewrite headers (X-Original-URL, …) belong to a different probe, not here.
        BYPASS_HEADERS_EXTRA = %w[
          X-Forwarded-Host
          X-Host
          X-Forwarded-Server
          CF-Connecting-IP
          Fastly-Client-IP
          X-Azure-ClientIP
          X-Azure-SocketIP
          X-Appengine-User-Ip
        ]

        # RFC 7239's own header, which names what the value is (`Forwarded: for=127.0.0.1`).
        FORWARDED = "Forwarded"

        # The aggressive superset (base + extra), in a stable order for deterministic probes.
        BYPASS_HEADERS_AGGRESSIVE = BYPASS_HEADERS + BYPASS_HEADERS_EXTRA

        # Downcased names, for dropping any the browser already sent (so we insert exactly one of
        # each and the forged value can't be diluted by a second header line). One set per header
        # list; the rebuild drops EXACTLY the set it is about to insert (never a header it won't).
        BYPASS_HEADER_SET            = [*BYPASS_HEADERS, FORWARDED].map(&.downcase).to_set
        BYPASS_HEADER_SET_AGGRESSIVE = [*BYPASS_HEADERS_AGGRESSIVE, FORWARDED].map(&.downcase).to_set

        # The dedup key WITHOUT rebuilding the probe — same gates as `plan` (eligible method,
        # response was 401/403), same key. nil exactly when `plan` returns nil. Both gates read
        # detail.row.status (not a header re-parse), so the two paths cannot drift.
        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          method, target, malformed = Proxy::Codec::Http1.parse_request_line(detail.request_head)
          return nil if malformed
          return nil unless method_allowed?(method.upcase, opts)
          return nil unless captured_denied?(detail, target)
          key_string(detail, method.upcase, target, opts.aggressive)
        end

        # probe (spoofed headers), then the control (the request UNCHANGED) once the probe was served,
        # both again, the spoofed headers on a path that does not exist, the probe for the third time, and
        # the control on another unknown path where that one got the same page (`gated_site?`).
        def requests_per_flow : Range(Int32, Int32)
          1..7
        end

        # The first leg that did not go as a bypass goes is a definite no.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          last = results.size - 1
          return !as_bypass?(plan, results.last, last) unless last == UNKNOWN_PATH
          everywhere?(plan, results) && (REDIRECTS.includes?(probe_status(results[0])) || !Evidence.answered?(results.last))
        end

        # The last control explains one page for every path.
        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          results.size == ANOTHER_PATH && !everywhere?(plan, results)
        end

        REDIRECTS = {301, 302, 303, 307, 308}

        # The legs that carry the headers. The controls are 1 and 2, so a pool of up to four backends that are
        # asked in turn does not give this by itself, whichever of them deny.
        PROBES = {0, 3, 5}
        # The legs about paths that do not exist, one with the headers and one without.
        UNKNOWN_PATH = 4
        ANOTHER_PATH = 6

        # Those are served or sent on, and the ones without the headers are denied.
        private def as_bypass?(plan : Plan, result : Repeater::Result, i : Int32) : Bool
          result.ok? && (PROBES.includes?(i) ? let_in?(result) : denied?(plan, result))
        end

        # The next four are what a sibling that forges other headers changes (`IdentityHeaderBypass`).
        # Whether the captured request was turned away.
        private def captured_denied?(detail : Store::FlowDetail, target : String) : Bool
          denied_status?(detail.row.status)
        end

        # Whether a request without the headers was.
        private def denied?(plan : Plan, result : Repeater::Result) : Bool
          denied_status?(probe_status(result))
        end

        private def let_in?(result : Repeater::Result) : Bool
          status = probe_status(result)
          (200..299).includes?(status) && !failed?(result) || REDIRECTS.includes?(status)
        end

        # What `rebuild_with_headers` drops and inserts.
        private def edit(detail : Store::FlowDetail, opts : Options, insert : Bool) : {Set(String), Array(String)}
          ForbiddenBypass.bypass_edit(opts.aggressive, insert: insert)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          req = Proxy::Codec::Http1.parse_request_head(detail.request_head)
          return nil if req.malformed?
          return nil unless method_allowed?(req.method.upcase, opts)
          return nil unless captured_denied?(detail, req.target)
          request = rebuild_with_headers(detail.request_head, detail.request_body, *edit(detail, opts, insert: true))
          # The control carries NO spoofing headers — but is otherwise rebuilt through the same
          # path (origin-form request line, browser-sent copies of those headers dropped), so the
          # two legs differ in exactly one thing: whether our forged values are present.
          control = rebuild_with_headers(detail.request_head, detail.request_body, *edit(detail, opts, insert: false))
          Plan.new(request, [] of Param, key_string(detail, req.method.upcase, req.target, opts.aggressive),
            [control, control, request, on_path(request) { |path| PathNormalizationBypass.unknown_path(path) },
             request, on_path(control) { |_| "/gori-nx" }])
        end

        # The probe on a path the application does not have. A firewall that answers odd client-IP
        # headers with a 200 challenge, or a tenant chosen by X-Forwarded-Host, does so there too.
        private def on_path(request : Bytes, & : String -> String) : Bytes
          rebuild(request, nil) do |lines|
            method, target, version = lines[0].split(' ', 3)
            path = path_only(target)
            lines[0] = "#{method} #{yield path}#{target[path.size..]} #{version}"
          end
        end

        # results = [probe, control, control, probe, probe on an unknown path, probe, control on another].
        # Flag only when the spoofed request succeeded each time AND the control — the same request without the
        # headers, sent right after — is still denied, twice in a row: one lucky pair is what a limiter that
        # answers 403, or a pool with one backend that denies, gives by itself. No usable control ⇒
        # no attribution. A page that the unknown path gets as well is a catch-all's, or a firewall's
        # challenge. Where the site is gated as a whole it may be the application's shell just as well,
        # and nothing here tells the two apart: that is a Low lead.
        #
        # A flip into a 3xx is a Low lead: behind the address list stands the application, which sends
        # its visitor to `/admin/` or to a login. Not one that every path gets, as a site sends a visitor to
        # its own name. Another 4xx is ambiguous and is not flagged.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless results.size > PROBES.last
          return [] of Detection unless results.each_with_index.all? { |r, i| i.in?(UNKNOWN_PATH, ANOTHER_PATH) || as_bypass?(plan, r, i) }
          everywhere = everywhere?(plan, results)
          status = probe_status(results[0])
          return [] of Detection if everywhere && (REDIRECTS.includes?(status) || !gated_site?(plan, results))
          [finding(detail, status, probe_status(results[1]), everywhere)]
        rescue
          [] of Detection
        end

        # `everywhere`: every path of the site gives the page that the headers opened.
        private def finding(detail : Store::FlowDetail, status : Int32, control_status : Int32, everywhere : Bool) : Detection
          Detection.new("forbidden_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Possible access-control bypass via spoofed client-IP header", everywhere || REDIRECTS.includes?(status) ? Store::Severity::Low : Store::Severity::Medium,
            "#{detail.row.status} → #{status} with X-Forwarded-For/X-Real-IP=#{BYPASS_VALUE}#{", one page for every path" if everywhere}; " \
            "control without the headers still #{control_status}"[0, 120], detail.row.id)
        end

        # Whether every path is denied without the headers, one at the root that does not exist too: an
        # internal application behind an address list answers all of them with its shell. (The sibling
        # of the gated path tells less, since `/admin*` may be one rule.)
        private def gated_site?(plan : Plan, results : Array(Repeater::Result)) : Bool
          Evidence.answered?(results[UNKNOWN_PATH]) && results[ANOTHER_PATH]?.try { |r| Evidence.complete?(r) && denied?(plan, r) } || false
        end

        private def everywhere?(plan : Plan, results : Array(Repeater::Result)) : Bool
          same_page?(plan, results[UNKNOWN_PATH], results[0])
        end

        # Whether the unknown path got what the gated one got. A limiter that cut in there hides it.
        private def same_page?(plan : Plan, unknown : Repeater::Result, probe : Repeater::Result) : Bool
          return false unless Evidence.complete?(unknown)
          return true unless Evidence.answered?(unknown)
          # Both paths go from both pages: a shell that loads `/admin/app.js` names the gated one
          # whatever was asked for.
          paths = {plan.followups[UNKNOWN_PATH - 1], plan.request}.map { |request| path_of(request).scrub }
          page_without(unknown, paths).same?(page_without(probe, paths)) && place(unknown) == place(probe)
        end

        # Where a redirect leads, without what tells the unknown path from the gated one: `/admin-gori-nx/` is
        # `/admin/` then, and another place than `/`. Of the query only what names a page counts (`?page=login`):
        # the rest is a return path in any spelling (`ReturnUrl=%2fadmin`, Base64) or another value each time
        # (`state=`).
        private def place(result : Repeater::Result) : String?
          location = Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("Location").try(&.scrub) || return nil
          target, _, route = location.gsub(ADDED, "").gsub(/(?<!:)\/{2,}+/, "/").partition('#')
          target, _, query = target.partition('?')
          route = route.starts_with?(/[\/!]/) ? route.partition('?')[0] : ""
          named = query.split('&').select { |pair| NAMES_PAGE.matches?(pair) }
          "#{target.rstrip('/')}?#{named.join('&')}##{route.rstrip('/')}".gsub(/[\w\-]{8,}+/) { |run| made_up?(run) ? "*" : run }
        end

        # What `PathNormalizationBypass.unknown_path` adds, as a site may write it: `admin+gori+nx`, `AdminGoriNx`.
        ADDED = begin
          gap = "(?:[\\-_+. ]|%20)"
          /#{gap}gori#{gap}?nx|gori#{gap}?nx#{gap}?/i
        end

        NAMES_PAGE = /\A(?:page|view|route|action|act|do|module|mod|controller|option|task|op|cmd|q)=[a-z][a-z_\-.\/]{0,63}\z/i

        # An id rather than words, which may have a number behind them (`error-404`, `dashboard-v2`).
        private def made_up?(run : String) : Bool
          return run.size >= 16 && run.matches?(/[A-Z]|\A[a-z]+\z/) unless run.matches?(/\d/)
          run.size > 40 || run.matches?(/\A[\da-f\-]+\z/i) || !run.matches?(/\A[a-z]+(?:[\-_][a-z]+)*[\-_]?v?\d{1,4}\z/i)
        end

        # Single-response fallback (module facade / a one-shot caller): the control leg is what
        # makes this rule's finding attributable, so one response alone yields nothing. The
        # analyzer always calls detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Only responses that DENIED access are worth probing: a normally-served (2xx) endpoint has
        # no gate to bypass, and 404/5xx aren't access-control denials. 401 (auth challenge) is
        # included alongside 403 because IP allowlists front some auth gateways with a 401.
        private def denied_status?(status : Int32?) : Bool
          status == 401 || status == 403
        end

        # The single key expression both `plan` and `dedup_key` use, so they can't drift. Query is
        # stripped (a client-IP gate is per-endpoint, not per-query-value) → one probe per
        # (host, method, path, header-set); host:PORT so the same host on another service is a
        # distinct surface. The aggressive tag is load-bearing: without it, a surface already
        # probed in ACTIVE mode never received the wider AGGRESSIVE IP-header set, because
        # both modes shared one key and the first win suppressed the second forever.
        private def key_string(detail : Store::FlowDetail, method_upcase : String, target : String,
                               aggressive : Bool) : String
          tag = aggressive ? "aggr" : "base"
          endpoint_key(detail, method_upcase, fold_ids(path_only(Active.origin_form(target))), tag: tag)
        end

        # The `rebuild_with_headers` edit for the IP-spoofing header set: drop any of those headers
        # the browser already sent (so exactly one authoritative copy of each remains), then insert
        # ours right after the request line. `aggressive` selects the wider header set. Shared with
        # RateLimitBypass, which sends the same set.
        #
        # `insert: false` builds the CONTROL: the same rebuild — same dropped headers, same
        # origin-form request line — but without our forged values, so the only difference between
        # the two legs is the thing under test. Dropping the browser's own copies on the control
        # too is deliberate: if the browser sent an X-Forwarded-For and we kept it only there, a
        # difference between the legs could come from ITS value rather than ours.
        # `value` is the claimed IP (RateLimitBypass also sends a second one).
        def self.bypass_edit(aggressive : Bool, insert : Bool, value : String = BYPASS_VALUE) : {Set(String), Array(String)}
          headers = aggressive ? BYPASS_HEADERS_AGGRESSIVE : BYPASS_HEADERS
          drop_set = aggressive ? BYPASS_HEADER_SET_AGGRESSIVE : BYPASS_HEADER_SET
          {drop_set, insert ? headers.map { |name| "#{name}: #{value}" } << "#{FORWARDED}: for=#{value}" : [] of String}
        end
      end
    end
  end
end
