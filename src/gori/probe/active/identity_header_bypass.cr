require "./forbidden_bypass"
require "./nextjs_middleware_bypass"
require "../../sign_in"

module Gori
  module Probe
    module Active
      # An application behind a sign-in proxy (oauth2-proxy, Authelia, Authentik, an ALB, IAP, an nginx
      # `auth_request`) learns who the user is from a header the proxy sets. Reached without the proxy, or
      # through one that does not remove the client's own copy, it believes whoever sends that header.
      #
      # `forbidden_bypass` with the headers of those proxies in place of the client-IP ones, all naming
      # `admin`: one request where the answer stays a refusal, and that rule's controls where it does not (the
      # request without them is still refused, twice, and an unknown path does not get the same page).
      #
      # Where that is refused, the same once more with `_` in place of `-` in some names: a proxy that removes
      # `X-Forwarded-User` lets `X_Forwarded_User` pass, and WSGI, CGI and Rack read both as
      # `HTTP_X_FORWARDED_USER`. In one request with the other spelling, some of them make `admin,admin` of it. Not
      # to Envoy, which can be set to answer a request that has one with a 400.
      #
      # A redirect to a sign-in page counts as a refusal too. An expired session makes that every page of
      # a site, and what reads these headers stands in front of a whole section, so a redirect is asked
      # about once per first segment of the path, and a 401 or 403 once per first three. Not about the way out
      # or in, which redirects whoever asks.
      #
      # One name only, and one that most applications have: some create the user they are told about.
      class IdentityHeaderBypass < ForbiddenBypass
        USER = "admin"

        USER_HEADERS = %w[
          X-Forwarded-User X-Forwarded-Preferred-Username X-Auth-Request-User X-Auth-Request-Preferred-Username
          X-Remote-User Remote-User X-WEBAUTH-USER X-Authenticated-User X-Authentik-Username X-Auth-User
          X-Auth-Username X-User X-Username X-User-Name X-MS-CLIENT-PRINCIPAL-NAME X-Amzn-Oidc-Identity
        ]

        # The same behind a proxy that looks for the names above only.
        UNDERSCORED = {"X-Forwarded-User" => "X_Forwarded_User", "X-Remote-User" => "X_Remote_User", "Remote-User" => "Remote_User"}

        # Those that carry an address, `admin@` the site's own host.
        EMAIL_HEADERS = %w[X-Forwarded-Email X-Auth-Request-Email Remote-Email X-User-Email
          Cf-Access-Authenticated-User-Email Tailscale-User-Login]

        # What a proxy says of the groups of that user, `admin` as well.
        GROUP_HEADERS = %w[X-Forwarded-Groups X-Auth-Request-Groups Remote-Groups]

        GOOGLE_IAP = "X-Goog-Authenticated-User-Email"

        NAMES = (USER_HEADERS + UNDERSCORED.values + EMAIL_HEADERS + GROUP_HEADERS + [GOOGLE_IAP]).map(&.downcase).to_set

        def info : RuleInfo
          RuleInfo.new("identity_header_bypass", "Authentication bypass (identity headers)",
            "Re-sends a refused request (401/403 or a redirect to sign in) with the user headers a sign-in proxy sets " \
            "(X-Forwarded-User, X-Remote-User and others) and flags a 2xx that repeats.",
            Category::ACTIVE)
        end

        def requests_per_flow : Range(Int32, Int32)
          1..8
        end

        # `ForbiddenBypass`'s requests, with the other spelling behind the first one.
        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          plan = super || return nil
          return plan if envoy?(detail)
          Plan.new(plan.request, [Param.new("header", "respelled", "")], plan.dedup_key, [underscored(plan.request)] + plan.followups)
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return super if plan.params.empty?
          return !(let_in?(results[0]) || denied?(plan, results[0])) if results.size == 1
          super(*taken(plan, results))
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          return super if plan.params.empty?
          results.size == 1 ? let_in?(results[0]) : super(*taken(plan, results), detail)
        end

        def followup(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail, index : Int32) : Bytes?
          made = plan.followups[index]
          plan.params.empty? || index == 0 || let_in?(results[0]) ? made : underscored(made)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          return super if plan.params.empty?
          return [] of Detection if results.size < 2
          found = super(*taken(plan, results), detail)
          return found if let_in?(results[0])
          found.map { |hit| hit.copy_with(evidence: hit.evidence.try(&.sub("X-Forwarded-User/X-Remote-User", "X_Forwarded_User/X_Remote_User")), leg: 1) }
        end

        # The plan and the results of `ForbiddenBypass` for the spelling that got in.
        private def taken(plan : Plan, results : Array(Repeater::Result)) : {Plan, Array(Repeater::Result)}
          first = let_in?(results[0])
          {Plan.new(first ? plan.request : plan.followups[0], [] of Param, plan.dedup_key, plan.followups[1..]), [results[first ? 0 : 1]] + results[2..]}
        end

        private def underscored(request : Bytes) : Bytes
          rebuild(request, nil) do |lines|
            lines.map! do |line|
              name, colon, value = line.partition(':')
              (other = UNDERSCORED[name]?) ? "#{other}#{colon}#{value}" : line
            end
          end
        end

        private def captured_denied?(detail : Store::FlowDetail, target : String) : Bool
          status = detail.row.status || return false
          return true if denied_status?(status)
          path = path_only(Active.origin_form(target))
          return false if SignIn.page?(path) || WAY_OUT.matches?(path.scrub)
          (head = detail.response_head) && (300..399).includes?(status) ? signs_in?(status, head, {path}) : false
        end

        WAY_OUT = /(?:log|sign)[-_]?(?:out|off)(?:\.\w+)?\/?\z/i

        private def denied?(plan : Plan, result : Repeater::Result) : Bool
          status = probe_status(result)
          # The last control asks for a path of its own, and the redirect names that one.
          denied_status?(status) || ((300..399).includes?(status) && signs_in?(status, result.head, {path_of(plan.request), path_of(plan.followups.last)}))
        end

        # A sign-in form served in place of the redirect is one more refusal, and another redirect may be one.
        private def let_in?(result : Repeater::Result) : Bool
          super && (200..299).includes?(probe_status(result)) && !SignIn.password_field.matches?(decoded_text(result))
        end

        private def signs_in?(status : Int32, head : Bytes, paths : Enumerable(String)) : Bool
          location = Proxy::Codec::Http1.parse_response_head(head).headers.get?("Location")
          return true if paths.any? { |path| NextjsMiddlewareBypass.refusal?(status, location, path) }
          location ? SIGN_IN_HOST.matches?(location.scrub) : false
        end

        # A sign-in service on a host of its own is often at the root of it, and SAML and WS-Federation say so in
        # the query.
        SIGN_IN_HOST = /\A\s*(?:https?:)?\/\/(?:(?:login|signin|sso|auth|accounts|idp|adfs)[.-]|[^?#]*\?(?:[^#]*&)?(?:SAMLRequest=|wa=wsignin))/i

        private def edit(detail : Store::FlowDetail, opts : Options, insert : Bool) : {Set(String), Array(String)}
          return {NAMES, [] of String} unless insert
          email = "#{USER}@#{detail.row.host}"
          lines = USER_HEADERS.map { |name| "#{name}: #{USER}" }
          EMAIL_HEADERS.each { |name| lines << "#{name}: #{email}" }
          GROUP_HEADERS.each { |name| lines << "#{name}: #{USER}" }
          {NAMES, lines << "#{GOOGLE_IAP}: accounts.google.com:#{email}"}
        end

        private def envoy?(detail : Store::FlowDetail) : Bool
          headers = Proxy::Codec::Http1.parse_response_head(detail.response_head || return false).headers
          headers.get?("Server").to_s.downcase.includes?("envoy") || headers.any?(&.name.scrub.downcase.starts_with?("x-envoy-"))
        end

        private def finding(detail : Store::FlowDetail, status : Int32, control_status : Int32, everywhere : Bool) : Detection
          Detection.new("identity_header_bypass", Category::ACTIVE, detail.row.host, detail.row.url,
            "Authentication bypass via a spoofed identity header", everywhere ? Store::Severity::Low : Store::Severity::High,
            "#{detail.row.status} → #{status} with X-Forwarded-User/X-Remote-User=#{USER}#{", one page for every path" if everywhere}; " \
            "without the headers still #{control_status}"[0, 120], detail.row.id)
        end

        # `/en/account` is a section of `/en`.
        LANGUAGE = /\A[a-z]{2}(?:[-_][a-z]{2})?\z/i

        private def key_string(detail : Store::FlowDetail, method_upcase : String, target : String, aggressive : Bool) : String
          parts = fold_ids(path_only(Active.origin_form(target))).split('/', remove_empty: true)
          redirect = !denied_status?(detail.row.status)
          depth = redirect ? 1 : 3
          depth += 1 if parts.first?.try { |part| LANGUAGE.matches?(part.scrub) }
          endpoint_key(detail, method_upcase, "/#{parts.first(depth).join('/')}", tag: redirect ? "redirect" : nil)
        end
      end
    end
  end
end
