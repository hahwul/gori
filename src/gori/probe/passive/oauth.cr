require "uri"
require "./rule"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Weak OAuth 2.0 / OpenID Connect exchanges, judged against RFC 9700 (OAuth 2.0
      # Security BCP). The authorization request is recognised by
      # `response_type` + `client_id` (both REQUIRED, RFC 6749 §4.1.1), in the query or — OIDC
      # Core §3.1.2.1 allows POST — a form-encoded body.
      #
      # The client type is not visible here (`client_secret` goes to the token endpoint) and RFC
      # 9700 only RECOMMENDS PKCE for confidential clients, so a missing PKCE alone is Info and
      # only "no PKCE, no state, no nonce" is escalated. A PAR (`request_uri`) or JAR (`request`)
      # request carries its real parameters elsewhere, so it is skipped rather than guessed at.
      # A successful token exchange identifies password grant use without reading credentials into evidence.
      class OAuthAuthorization < Rule
        def info : RuleInfo
          RuleInfo.new("oauth", "Weak OAuth/OIDC grants and authorization requests",
            "Flags successful password grants and authorization requests using the implicit grant, the PKCE plain method, " \
            "no PKCE, or no CSRF protection (no PKCE, state or nonce), per RFC 9700.",
            Category::HEADERS)
        end

        private FORM_CT = "x-www-form-urlencoded".to_slice

        def check(ctx : Context, acc : Array(Detection)) : Nil
          if password_grant?(ctx.oauth_token_grant)
            emit(acc, ctx, "oauth_password_grant", "OAuth password grant in use", Store::Severity::Medium,
              "grant_type=password")
          end

          return unless params = authorization_params(ctx)
          return unless response_type = response_type(params)
          types = response_type.tr(",", " ").split(' ', remove_empty: true) # Facebook: `token,signed_request`
          shown = params.has_key?("response_type") ? "response_type=#{response_type.scrub[0, 64]}" : "no response_type"

          if types.includes?("token")
            emit(acc, ctx, "oauth_implicit_flow", "OAuth implicit grant in use", weight(params),
              shown)
          end
          check_proof(ctx, acc, params, types, shown)
        end

        # Auth0's own names the store of the accounts.
        private def password_grant?(grant : String?) : Bool
          !grant.nil? && (grant == "password" || grant.ends_with?("/password-realm"))
        end

        # One that names none asks for a code (see `plain_request?`), and an empty name is no answer.
        private def response_type(params : URI::Params) : String?
          params.has_key?("response_type") ? value(params, "response_type") : "code"
        end

        private def check_proof(ctx : Context, acc : Array(Detection), params : URI::Params, types : Array(String), shown : String) : Nil
          if value(params, "code_challenge")
            method = value(params, "code_challenge_method")
            if method.nil? || method == "plain"
              emit(acc, ctx, "oauth_pkce_plain", "OAuth PKCE uses the plain method", Store::Severity::Low,
                method ? "code_challenge_method=plain" : "code_challenge_method absent (plain)")
            end
          elsif types.includes?("code")
            if value(params, "state") || value(params, "nonce")
              emit(acc, ctx, "oauth_no_pkce", "OAuth authorization request without PKCE", Store::Severity::Info,
                shown)
            else
              emit(acc, ctx, "oauth_no_csrf_protection", "OAuth authorization request without PKCE, state or nonce",
                weight(params), shown)
            end
          end
        end

        # Google's sign-in in a popup hands its answer to the window that opened it, and no callback URL gets one.
        private def weight(params : URI::Params) : Store::Severity
          to_opener = value(params, "redirect_uri").try { |uri| uri == "postmessage" || uri.starts_with?("storagerelay:") }
          to_opener ? Store::Severity::Info : Store::Severity::Medium
        end

        private def emit(acc, ctx, code : String, title : String, sev : Store::Severity, evidence : String) : Nil
          acc << Detection.new(code, Category::HEADERS, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end

        # The first non-empty value of `name`, so an empty `state=` counts as absent. `empty?`,
        # not `presence`: `presence` blanks a CRLF value too.
        private def value(params : URI::Params, name : String) : String?
          params.fetch_all(name).find { |v| !v.empty? }
        end

        # The authorization request's parameters, or nil when this is not one (no `client_id`)
        # or is a PAR/JAR request whose real parameters live elsewhere. A token request may repeat
        # `response_type`, but only it names a `grant_type`.
        private def authorization_params(ctx : Context) : URI::Params?
          return unless params = raw_params(ctx)
          return if value(params, "client_id").nil? || value(params, "grant_type")
          params unless value(params, "request_uri") || value(params, "request")
        end

        # The parameters of whichever of the query or a form-encoded POST body carries
        # `response_type`; nil when neither does. The guards ahead of each parse allocate
        # nothing — not even a downcased Content-Type, which every JSON POST would pay — because
        # this rule runs on every flow and almost none is a login.
        private def raw_params(ctx : Context) : URI::Params?
          target = ctx.req.target
          if (qi = target.byte_index('?')) && target.includes?("response_type")
            params = parse(target.byte_slice(qi + 1))
            # A query without client_id may be the half of a POST whose body holds the rest.
            return params if params.has_key?("response_type") && params.has_key?("client_id")
          elsif qi && plain_request?(target, qi, ctx)
            return parse(target.byte_slice(qi + 1))
          end
          return unless ctx.req.method == "POST" && (ct = ctx.req.headers.get?("Content-Type")) &&
                        AsciiBytes.contains_ci?(ct.to_slice, FORM_CT)
          return unless (body = ctx.request_body_text) && body.includes?("response_type")
          parse(body)
        end

        # GitHub, Slack and Facebook take a request that names no `response_type`, which is how a link written by hand
        # looks: `/login/oauth/authorize?client_id=…&scope=user`. One that was refused is none.
        private def plain_request?(target : String, query : Int32, ctx : Context) : Bool
          return false unless ctx.req.method == "GET" && target.includes?("client_id=")
          path = target.byte_slice(0, query).rstrip('/')
          return false unless path.ends_with?("/oauth/authorize") || path.ends_with?("/dialog/oauth") || path.ends_with?("/oauth/v2/authorize")
          (target.includes?("redirect_uri=") || target.includes?("scope=")) && !refused?(ctx)
        end

        # `Location: https://app.acme.test/cb?error=invalid_request`
        private def refused?(ctx : Context) : Bool
          return true if ctx.row.status.try(&.>=(400))
          ctx.response.try(&.headers.get?("Location")).try { |to| Utf8.subject(to).matches?(/[?&#]error=/) } || false
        end

        # `URI::Params.parse` also splits on `;`, which no authorization server does: an
        # unencoded `;state=x` inside another value would otherwise invent a parameter.
        private def parse(query : String) : URI::Params
          URI::Params.parse(query.gsub(';', "%3B"))
        end
      end
    end
  end
end
