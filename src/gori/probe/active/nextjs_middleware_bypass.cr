require "uri"
require "./types"
require "./evidence"
require "./path_normalization_bypass"
require "./csrf_answer"
require "../../proxy/codec/http1"
require "../../discover/fingerprint"
require "../../sign_in"

module Gori
  module Probe
    module Active
      # Next.js middleware bypass (CVE-2025-29927). Next.js marks the requests its own middleware
      # makes with `x-middleware-subrequest`, and before 12.3.5, 13.5.9, 14.2.25 and 15.2.3 it
      # trusted that header from outside too: a request naming the middleware there skips it, and
      # with it every redirect to a sign-in page or 401/403 it enforces.
      #
      # Planned only for a GET whose captured answer was a middleware-style refusal
      # (`refusal?`): a 401 or 403, or a 3xx to a sign-in path or carrying the request's own
      # path back in its query. No Next.js fingerprint is asked for, because a middleware
      # refusal is often the only thing the app answered and it carries none. Three requests:
      #   [0] the request as captured     — must reproduce the refusal (a 401 or 403 again, or a
      #                                     redirect to the same Location path), or nothing more
      #                                     is sent
      #   [1] the probe, `VALUE` below    — must be a 2xx whose body is not the refusal: it
      #                                     differs from [0]'s, and carries no password field (a
      #                                     sign-in page served in place of a redirect)
      #   [2] a control naming no middleware (a fresh token) — must still be refused as captured,
      #                                     which rules out a site any unknown header flips
      # The first three go out twice, but for [0]. Then, unless the page that was served is one of
      # Next.js by its scripts or its header:
      #   [5] the probe on an unknown path — must get another page, or a firewall that knows the header
      #                                     answers it with a page of its own and a 200
      # Fires High on all of them. The control goes AFTER the probe, as in `forbidden_bypass`: a
      # refusal that cleared on its own by the time of the probe answers the control too, and
      # the finding is suppressed. Known miss: a protected page that itself holds a password
      # field, such as a change-password form.
      #
      # The value. In the 12.1.6 to 13.5.6 packages `sandbox.js` skips the middleware when the
      # colon-separated list INCLUDES its name; in 14.2.24 and 15.2.2 when the name occurs at least
      # five times (`MAX_RECURSION_DEPTH = 5`). From 12.2 the name is `middleware` or
      # `src/middleware` (`MIDDLEWARE_LOCATION_REGEXP`); 12.0 to 12.1 named a pages middleware
      # `pages/_middleware`, which rests on the public write-ups and no running 12.1 build. Five of
      # each of the first two plus the third satisfies every one of those tests in one header,
      # proved live on 14.2.24 with the middleware at the root and under `src/`, against 14.2.25.
      # Known miss: a 12.0 nested middleware, whose name carries its directory
      # (`pages/admin/_middleware`).
      class NextjsMiddlewareBypass < Rule
        HEADER = "x-middleware-subrequest"
        VALUE  = (["middleware"] * 5 + ["src/middleware"] * 5 + ["pages/_middleware"]).join(':')

        # The captured copies of these would shape the probe and the control differently from [0].
        DROP = Set{HEADER, "x-middleware-subrequest-id", "if-none-match", "if-modified-since"}

        REDIRECTS = {301, 302, 303, 307, 308}

        SIMHASH_DISTANCE = 3

        def info : RuleInfo
          RuleInfo.new("nextjs_middleware_bypass", "Next.js middleware bypass (CVE-2025-29927)",
            "Re-sends a GET that middleware refused (401/403 or a sign-in redirect) with " \
            "x-middleware-subrequest naming the middleware; flags a 2xx while a random value is still refused.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..6
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          gate(detail).try { |(path, _)| endpoint_key(detail, "GET", fold_ids(path)) }
        end

        # The captured refusal rides in the one Param: its status as `location`, its Location
        # path as `canary`, so `stop_after?` (which sees no detail) can judge the refusals.
        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          path, refusal = gate(detail) || return nil
          head, body = detail.request_head, detail.request_body
          token = "gori#{Random::Secure.hex(8)}"
          probe = rebuild_with_headers(head, body, DROP, ["X-Middleware-Subrequest: #{VALUE}"])
          control = rebuild_with_headers(head, body, DROP, ["X-Middleware-Subrequest: #{token}"])
          # The probe goes first: a site that is not vulnerable refuses it, and that is one request.
          Plan.new(probe, [Param.new(refusal[0].to_s, HEADER, refusal[1] || "")], endpoint_key(detail, "GET", fold_ids(path)),
            [rebuild_with_headers(head, body, DROP, [] of String), control, probe, control, on_unknown_path(probe)])
        end

        # At the first leg that did not go as a bypass goes.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size > 5 || !as_bypass?(plan, results, results.size - 1)
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          results.size == 5 && by_nextjs?(results[0])
        end

        private def on_unknown_path(request : Bytes) : Bytes
          rebuild(request, nil) do |lines|
            method, target, version = lines[0].split(' ', 3)
            path = path_only(target)
            lines[0] = "#{method} #{PathNormalizationBypass.unknown_path(path)}#{target[path.size..]} #{version}"
          end
        end

        # What every page of Next.js loads or holds.
        PAGE = Utf8.tolerant(/\/_next\/static\/|__NEXT_DATA__|__next_f\b/)

        private def by_nextjs?(result : Repeater::Result) : Bool
          powered = Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("X-Powered-By")
          powered.try(&.scrub.includes?("Next.js")) || PAGE.matches?(decoded_text(result))
        end

        # Whether the header gets the same page on a path that the application does not have.
        private def everywhere?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false if by_nextjs?(results[0])
          unknown = results[5]? || return true
          return false unless Evidence.complete?(unknown)
          return true unless Evidence.answered?(unknown)
          paths = {plan.request, plan.followups[4]}.map { |request| path_of(request) }
          reworded = reworded?(unknown, results[0], results[3], paths)
          return !reworded unless reworded.nil?
          other, probe, again = {unknown, results[0], results[3]}.map { |result| page_without(result, paths) }
          # On a site whose layout outweighs what is on a page, each page is near every other.
          probe.same_shape?(again) ? other.same_shape?(probe) : other.same?(probe)
        end

        # [probe, refused, control, probe, control]: a probe is served, everything else refused. Twice,
        # since a pool with one backend that lets the request through gives one such pair by itself.
        private def as_bypass?(plan : Plan, results : Array(Repeater::Result), i : Int32) : Bool
          i.divisible_by?(3) ? served?(results[i], results[1]?) : refused_as_captured?(plan, results[i])
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return [] of Detection unless results.size >= 5 && (0...5).all? { |i| as_bypass?(plan, results, i) } && !everywhere?(plan, results)
          [Detection.new("nextjs_middleware_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Next.js middleware bypassed with x-middleware-subrequest", Store::Severity::High,
            "#{detail.row.status} → #{probe_status(results[0])} with x-middleware-subrequest; a random value is still refused",
            detail.row.id, leg: 0)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # Whether a captured answer is the refusal a middleware gives: 401, 403, or a redirect to a
        # sign-in path or back-carrying `path` in its query. {status, Location path} when it is.
        def self.refusal?(status : Int32?, location : String?, path : String) : {Int32, String?}?
          return nil unless status
          return {status, nil.as(String?)} if status == 401 || status == 403
          return nil unless REDIRECTS.includes?(status) && location
          to = location_path(location)
          return {status, to} if SignIn.path?(to) || carries_path?(location, path)
          nil
        end

        # The path of a Location or URL value: no scheme, authority, query or fragment.
        def self.location_path(value : String) : String
          v = value.strip
          if (auth = v.index("://")) || v.starts_with?("//")
            from = auth ? auth + 3 : 2
            v = (slash = v.index('/', from)) ? v[slash..] : "/"
          end
          cut = [v.index('?'), v.index('#')].compact.min?
          cut ? v[0, cut] : v
        end

        # A query value of the Location that, decoded, is the request's own path (or a URL to it).
        private def self.carries_path?(location : String, path : String) : Bool
          return false if path == "/"
          query = location.partition('?')[2].partition('#')[0]
          query.split('&').any? do |pair|
            v = URI.decode_www_form(pair.partition('=')[2])
            (v.starts_with?('/') || v.includes?("://")) && location_path(v) == path
          end
        end

        # {path, captured refusal} for a well-formed GET that middleware refused, else nil.
        private def gate(detail : Store::FlowDetail) : {String, {Int32, String?}}?
          head = detail.request_head
          return nil if Proxy::Codec::Http1.obfuscated_header?(head)
          req = Proxy::Codec::Http1.parse_request_head(head)
          return nil if req.malformed? || req.method != "GET"
          path = path_only(Active.origin_form(req.target))
          location = detail.response_head.try { |h| Proxy::Codec::Http1.parse_response_head(h).headers.get?("Location") }
          refusal = NextjsMiddlewareBypass.refusal?(detail.row.status, location, path) || return nil
          {path, refusal}
        end

        # The same refusal the capture showed: a 401 or 403 for a 401 or 403, a redirect to the
        # same Location path for a redirect.
        private def refused_as_captured?(plan : Plan, result : Repeater::Result) : Bool
          return false unless Evidence.complete?(result)
          captured = plan.params.first
          status = probe_status(result)
          return status == 401 || status == 403 unless REDIRECTS.includes?(captured.location.to_i)
          return false unless REDIRECTS.includes?(status)
          location = Proxy::Codec::Http1.parse_response_head(result.head).headers.get?("Location")
          !location.nil? && NextjsMiddlewareBypass.location_path(location) == captured.canary
        rescue
          false
        end

        # A whole 2xx that is neither the refusal page again nor a sign-in form served in place.
        private def served?(probe : Repeater::Result, base : Repeater::Result?) : Bool
          return false unless Evidence.complete?(probe) && (200..299).includes?(probe_status(probe)) && !failed?(probe)
          body = decoded_body(probe.head, probe.body) || Bytes.empty
          !(base && same_page?(body, decoded_body(base.head, base.body) || Bytes.empty)) &&
            !SignIn.password_field.matches?(String.new(body).scrub)
        end

        private def same_page?(a : Bytes, b : Bytes) : Bool
          ha = Discover::Fingerprint.simhash(a, skip_mixed_tokens: false)
          hb = Discover::Fingerprint.simhash(b, skip_mixed_tokens: false)
          Discover::Fingerprint.hamming(ha, hb) <= SIMHASH_DISTANCE
        end
      end
    end
  end
end
