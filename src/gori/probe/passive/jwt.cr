require "json"
require "./rule"
require "./site"
require "../../jwt"

module Gori
  module Probe
    module Passive
      # What a captured JWT PLAINLY STATES about itself. `secret_in_url` already flags a
      # JWT-shaped value carried in the query string (a leak); this rule goes one level in and
      # decodes the tokens a flow actually authenticates with — `Authorization: Bearer …`, a
      # request `Cookie` value, and a response `Set-Cookie` value — reporting five things the
      # header/payload declare outright:
      #
      #   * `alg: "none"`      — an unsigned token in live use (High; unmistakable binary signal)
      #   * a non-standard alg — outside the JWA JWS registry, so the verifier's handling of it
      #                          is anyone's guess (Low)
      #   * no `exp` claim     — the token never expires on its own (Low)
      #   * sensitive claims   — role/permission/PII claim NAMES in the payload (Info)
      #   * `jku`/`x5u`/`jwk`  — key-resolution parameters in the HEADER: the token telling the
      #                          verifier which key to trust (Medium)
      #
      # Zero-request and DECODE-ONLY: passive analysis cannot verify a signature or recover a
      # secret, so nothing here asserts the server would *accept* a tampered token — that is the
      # manual/active `jwt_attacks` path (Workbench → JWT, `gori run jwt`, MCP `jwt_attacks`).
      #
      # Evidence is SAFE by construction: an alg name, claim names, and the carrying header /
      # cookie name — never the token, a claim VALUE, or the signature.
      #
      # Deliberately NOT flagged: a plain `HS256` token. Symmetric HMAC is the correct, dominant
      # configuration for a first-party API, and "HS256 where an asymmetric alg was expected" is
      # not passively knowable — flagging it would fire on nearly every host for no signal.
      class JwtWeaknesses < Rule
        def info : RuleInfo
          RuleInfo.new("jwt", "JWT weaknesses",
            "Decodes JWTs carried in Authorization, Cookie, Set-Cookie or a token header (x-access-token) and flags alg:none, non-standard algorithms, key-injection header parameters (jku/x5u/jwk), missing expiry, and sensitive claim names.",
            Category::HEADERS)
        end

        # Distinct tokens decoded per flow. A page can carry a handful (access + id + refresh);
        # past that it is a token blob, not an auth surface, and the issue groups by host anyway.
        MAX_TOKENS = 4

        # base64url of `{"` — the first two bytes of every JWT header, hence a necessary
        # condition for a token to be present. Used as the allocation-free prefilter.
        ANCHOR = "eyJ"

        # The JWS algorithms a verifier is expected to implement (RFC 7518 + RFC 8037, plus the
        # widely-shipped secp256k1 curve). Compared UPCASED. `none` is handled separately — it is
        # registered, but its whole meaning is "unsigned".
        KNOWN_ALGS = Set{"HS256", "HS384", "HS512", "RS256", "RS384", "RS512",
                         "ES256", "ES256K", "ES384", "ES512", "PS256", "PS384", "PS512",
                         "EDDSA", "ED25519", "ED448"}

        # Key-management algorithms of an ENCRYPTED token (RFC 7518 §4.1), compared upcased. A whole
        # JWE never reaches `check_alg`; NextAuth splits a long one over several cookies, and the
        # first piece has the header but not the five segments.
        JWE_ALGS = Set{"DIR", "RSA1_5", "RSA-OAEP", "RSA-OAEP-256", "RSA-OAEP-384", "RSA-OAEP-512",
                       "A128KW", "A192KW", "A256KW", "A128GCMKW", "A192GCMKW", "A256GCMKW",
                       "ECDH-ES", "ECDH-ES+A128KW", "ECDH-ES+A192KW", "ECDH-ES+A256KW"}

        # Request headers other than `Authorization` that applications send their token in, lower case
        # (`x-access-token` is the one most Node tutorials use).
        TOKEN_HEADERS = {"x-access-token", "x-auth-token", "x-jwt-token", "x-session-token",
                         "x-id-token", "x-token", "x-jwt", "jwt", "token",
                         "x-authorization", "x-auth", "x-user-token", "x-api-token"}

        # The name of the header in TOKEN_HEADERS that `name` is, or nil.
        def self.token_header(name : String) : String?
          TOKEN_HEADERS.find { |known| known.compare(name, case_insensitive: true) == 0 }
        end

        # Less common ones.
        MORE_TOKEN_HEADERS = {"auth-token", "access-token", "authtoken", "accesstoken", "authentication"}

        # The name of the header, `Authorization` aside, that a token was seen in.
        def self.carrier(name : String) : String?
          token_header(name) || MORE_TOKEN_HEADERS.find { |known| known.compare(name, case_insensitive: true) == 0 }
        end

        # Payload claim names worth surfacing when they ride inside a client-held token:
        # authorization decisions the client can read (and, if verification is weak, edit), and
        # personal data that shouldn't sit in browser storage / proxy logs. Ordered so the
        # evidence string is deterministic. Matched case-insensitively against top-level keys.
        # .NET names a claim by a URL (`http://schemas.microsoft.com/ws/2008/06/identity/claims/role`), whose
        # last part counts, and Keycloak keeps its roles under two names of its own.
        SENSITIVE_CLAIMS = ["role", "roles", "admin", "is_admin", "isadmin", "superuser", "realm_access", "resource_access",
                            "groups", "permissions", "privileges", "authorities",
                            "email", "email_address", "emailaddress", "phone", "phone_number", "mobile", "mobilephone",
                            "ssn", "birthdate", "address", "gender",
                            "issuperuser", "isstaff", "userrole", "userroles", "useremail", "cognitogroups", "hasura"]
        MAX_CLAIMS_READ = 200
        MAX_CLAIM_NAMES =   6 # cap the evidence list; the sample flow has the rest

        # JOSE header parameters that tell the verifier WHERE the signing key comes from, in a
        # fixed order so the evidence string is stable across flows and merges into one issue
        # group. Matched case-insensitively against top-level header keys (JOSE parameter names
        # are lowercase by registry, but a hand-rolled issuer is not bound by that).
        KEY_INJECTION_PARAMS = ["jku", "x5u", "jwk"]

        def check(ctx : Context, acc : Array(Detection)) : Nil
          seen = Set(String).new
          if ctx.jwt_in_head?
            each_token(ctx) do |location, token|
              next if seen.includes?(token)
              seen << token
              inspect_token(ctx, acc, location, token)
              break if seen.size >= MAX_TOKENS
            end
          end
          each_unsigned(ctx) do |location, token|
            next if seen.includes?(token) || header_object(token).try(&.["alg"]?).try(&.as_s?).try(&.upcase) != "NONE"
            check_alg(ctx, acc, location, "none", token)
            break
          end
        end

        # --- extraction ---------------------------------------------------------------------

        # Yields {location label, token} for every JWT-shaped value in the carrying headers.
        # `Jwt::SCAN_RE` (not `SecretInUrl.jwt_value`) is the extractor on purpose: it allows an
        # EMPTY third segment, which is exactly the shape an `alg:none` token has — the highest-
        # value case here would otherwise never match.
        #
        # This rule is not response-gated, so it runs on EVERY flow: the header list is walked
        # ONCE in place rather than through `get_all` (which allocates an Array per lookup even
        # when the header is absent), and each value is admitted only after an allocation-free
        # `eyJ` test — that is base64url for `{"`, which opens every JWT header, so a cookie jar
        # without one skips the split/scan entirely.
        private def each_token(ctx : Context, & : String, String ->) : Nil
          JwtWeaknesses.each_request_token(ctx.req.headers) { |location, token| yield location, token }
          return unless resp = ctx.response
          resp.headers.each do |h|
            next unless h.value.includes?(ANCHOR)
            next unless h.name.compare("Set-Cookie", case_insensitive: true) == 0
            # Only the first `name=value` segment is the cookie; the rest are attributes.
            JwtWeaknesses.each_cookie_pair(h.value.split(';', 2)[0]) { |name, val| JwtWeaknesses.scan(val) { |tok| yield "Set-Cookie #{name}", tok } }
          end
        end

        # The request's half of `each_token`.
        def self.each_request_token(headers : Proxy::Codec::HeaderList, & : String, String ->) : Nil
          headers.each do |h|
            next unless h.value.includes?(ANCHOR)
            if h.name.compare("Authorization", case_insensitive: true) == 0
              value = h.value.lchop?("Bearer ") || h.value.lchop?("bearer ") || h.value
              scan(value.strip) { |tok| yield "Authorization", tok }
            elsif h.name.compare("Cookie", case_insensitive: true) == 0
              each_cookie_pair(h.value) { |name, val| scan(val) { |tok| yield "Cookie #{name}", tok } }
            elsif name = carrier(h.name)
              scan(h.value.strip) { |tok| yield name, tok }
            end
          end
        end

        # A token whose third part is empty, with a character in front that is none of a token's: a run of
        # `eyJeyJ…` is then read once.
        class_getter unsigned : Regex { Utf8.tolerant(/(?<![A-Za-z0-9_\-])(?<![?&]request=)eyJ[A-Za-z0-9_\-]++\.eyJ[A-Za-z0-9_\-]++\.(?![A-Za-z0-9_\-])/) }

        # Without a signature it is worth a word wherever it goes: under a header no list has, in the URL, in the
        # JSON of a login. A page or a script shows the one of a guide.
        private def each_unsigned(ctx : Context, & : String, String ->) : Nil
          if ctx.jwt_in_head?
            {ctx.req.headers, ctx.response.try(&.headers)}.each do |headers|
              headers.try &.each do |h|
                next unless h.value.includes?(ANCHOR)
                Utf8.subject(h.value).scan(JwtWeaknesses.unsigned) { |m| yield evidence_text(h.name), m[0] }
              end
            end
            ctx.query_pairs.each do |(name, value)|
              # OpenID Connect lets a client ask for a login with a request object that nobody signed.
              next if !value.includes?(ANCHOR) || name == "request"
              value.scan(JwtWeaknesses.unsigned) { |m| yield "URL", m[0] }
            end
          end
          return unless ctx.response && Gori::MediaType.json_document?(ctx.content_type) && ctx.sieve.may?(JwtWeaknesses.unsigned)
          return if (text = ctx.body_text).nil? || (ctx.sieve.may?(JsonObjects.described) && JsonObjects.described.matches?(text))
          text.scan(JwtWeaknesses.unsigned_member) { |m| yield "response body", m[1] }
        end

        # The whole of a member: in the text of an article it is an example.
        class_getter unsigned_member : Regex { Utf8.tolerant(/(?<!"request":)(?<!"request": )"(?:Bearer )?(eyJ[A-Za-z0-9_\-]++\.eyJ[A-Za-z0-9_\-]++\.)"/) }

        protected def self.each_cookie_pair(value : String, & : String, String ->) : Nil
          value.split(';').each do |part|
            name, sep, val = part.partition('=')
            yield name.strip, val.strip unless sep.empty?
          end
        end

        # A header value can carry a non-UTF-8 byte (mojibake cookie jars are real), which would
        # make the PCRE scan raise and kill the whole flow's passive scan — scrub first. A JWT is
        # base64url, i.e. pure ASCII, so scrubbing can never hide a real token.
        protected def self.scan(value : String, & : String ->) : Nil
          return if value.empty? || !value.includes?(ANCHOR)
          value.scrub.scan(Gori::Jwt::SCAN_RE) { |m| yield m[0] }
        end

        # --- checks -------------------------------------------------------------------------

        private def inspect_token(ctx : Context, acc : Array(Detection), location : String, token : String) : Nil
          # Decode the header ONCE and share it: `alg` and the jku/x5u/jwk params both live in it,
          # and this is the always-on passive path (every flow, up to MAX_TOKENS per flow). The nil
          # guard is exactly the old `Gori::Jwt.token_alg(token).nil?` one — a header that isn't a
          # JSON object, or carries no string `alg`, is not a token we can say anything about.
          header = header_object(token)
          return if header.nil?
          # A JWE is out of scope for every check below: its `alg` names a KEY MANAGEMENT
          # algorithm (`RSA-OAEP`, `dir`, `ECDH-ES`), so `check_alg` read it as a signing alg
          # and reported every encrypted token as "signed with a non-standard algorithm", and
          # its second segment is a wrapped key, not claims.
          #
          # The gate is the full `Jwe.jwe?` predicate — FIVE segments and an `enc` — and not
          # `enc` alone. `enc` is a JOSE header parameter anyone can add: on the header test
          # by itself, a three-segment `{"alg":"none","enc":"A256GCM"}` JWS suppressed every
          # check here, including the High `jwt_alg_none`, which turns one attacker-addable
          # field into detection evasion. The dot count short-circuits before the parse, so
          # the ordinary three-segment token pays nothing.
          return if token.count('.') == 4 && Gori::Jwt::Jwe.jwe?(token)
          alg = header["alg"]?.try(&.as_s?)
          return if alg.nil?
          check_alg(ctx, acc, location, alg, token)
          check_claims(ctx, acc, location, token)
          check_header_params(ctx, acc, location, header, token)
        end

        private def check_alg(ctx : Context, acc : Array(Detection), location : String, alg : String, token : String) : Nil
          up = alg.upcase
          if up == "NONE"
            acc << det(ctx, "jwt_alg_none", Category::HEADERS,
              "JWT with alg:none (unsigned token in use)", names_nobody?(token) ? Store::Severity::Low : Store::Severity::High,
              "#{location}: alg=none")
          elsif !KNOWN_ALGS.includes?(up) && !JWE_ALGS.includes?(up)
            acc << det(ctx, "jwt_weak_alg", Category::HEADERS,
              "JWT signed with a non-standard algorithm", Store::Severity::Low,
              "#{location}: alg=#{safe_alg(alg)}")
          end
        end

        # The token of a visitor who has not signed in, by its own word: writing another gains nothing that this
        # one does not say. Any other name of a person or a right in it is one to change.
        private def names_nobody?(token : String) : Bool
          return false unless claims = payload_object(token)
          return false unless {"anon", "anonymous"}.any? { |name| claims[name]?.try(&.raw) == true } || claims["sub"]?.try(&.raw) == ""
          claims.all? { |name, value| JwtWeaknesses.about_token.matches?(Utf8.subject(name)) && value.as_h?.nil? && value.as_a?.nil? }
        end

        # Of the token and of the page it was made for. Any other claim may be a right, whatever it says now:
        # `"premium":false` is the one to change.
        class_getter about_token : Regex { /\A(?:anon(?:ymous)?|sub|iss|aud|exp|iat|nbf|nbt|jti|typ|kid|nonce|svc|bld|ffh|build|ts?|v|ver|version|lang|locale|country|campaign|magic|created_at|expires_in)\z/i }

        # The cookie of a form's anti-forgery token, or of a sign-in on its way, which knows no user yet.
        class_getter forgery : Regex { /\A(?:Set-)?Cookie .*[cx]srf/i }
        class_getter state : Regex { /\A(?:Set-)?Cookie (?:.*(?:oauth|oidc|sso|auth)[_\-.]?)?state\z/i }
        USER_CLAIMS = {"sub", "role", "roles", "email", "username", "user_id", "userId"}

        private def short_use?(location : String, claims : Hash(String, JSON::Any)) : Bool
          location = Utf8.subject(location)
          JwtWeaknesses.forgery.matches?(location) || (JwtWeaknesses.state.matches?(location) && USER_CLAIMS.none? { |name| claims.has_key?(name) })
        end

        private def check_claims(ctx : Context, acc : Array(Detection), location : String, token : String) : Nil
          return unless claims = payload_object(token)
          # Keycloak's own login state, which its cookie bounds. Adobe's tokens say how long they live.
          unless expires?(claims) || short_use?(location, claims) || location.ends_with?(" KC_RESTART") || (claims.has_key?("created_at") && claims.has_key?("expires_in"))
            acc << det(ctx, "jwt_no_expiry", Category::HEADERS,
              "JWT without an exp claim (never expires)", Store::Severity::Low, location)
          end
          names = sensitive_names(claims)
          return if names.empty?
          acc << det(ctx, "jwt_sensitive_claims", Category::INFOLEAK,
            "Sensitive claims in a JWT payload", Store::Severity::Info, names.join(", "))
        end

        # An `exp` of 0 or `null` is how some libraries say never. Netlify's token of a site is no user's.
        private def expires?(claims : Hash(String, JSON::Any)) : Bool
          return true if claims["iss"]?.try(&.raw) == "netlify" && claims.has_key?("site_id")
          claims.has_key?("exp") && !claims["exp"].raw.in?(nil, 0)
        end

        # `jku` and `x5u` point the verifier at a URL CARRIED IN THE TOKEN to fetch the signing
        # key (JWK Set / X.509 chain) from; `jwk` embeds the public key in the token outright. A
        # verifier that trusts any of them accepts a key the token's bearer chose, so an attacker
        # signs with their own key — or hosts their own JWKS, which additionally makes the
        # verifier fetch an attacker-named URL (SSRF) — and forges arbitrary valid tokens: a full
        # authentication bypass. Legitimate first-party tokens essentially never carry these, so
        # the mere presence is high-signal and low-FP.
        #
        # Medium, not High: consistent with this file's decode-only philosophy, a passive decode
        # cannot tell whether the verifier HONOURS the parameter — only that the token declares
        # it. Confirming it is the active/manual `jwt_attacks` path.
        #
        # `kid` is deliberately NOT flagged: it is present in the majority of real tokens and is
        # not itself a weakness — its injection risk lives entirely in how the server resolves
        # it (SQL/path lookup), which nothing in the token can reveal.
        private def check_header_params(ctx : Context, acc : Array(Detection), location : String,
                                        header : Hash(String, JSON::Any), token : String) : Nil
          keys = header.compact_map { |name, value| name.downcase if key_source?(name.downcase, value) }
          found = KEY_INJECTION_PARAMS.select { |name| keys.includes?(name) }
          return if found.empty?
          acc << det(ctx, "jwt_key_injection_header", Category::HEADERS,
            "JWT header carries a key-injection parameter (jku/x5u/jwk)", found == ["jku"] && issuers_own?(header, token) ? Store::Severity::Low : Store::Severity::Medium,
            "#{location}: header has #{found.join("/")}")
        end

        # The keys stand where the issuer says it is (`"jku":"https://uaa.acme.com/token_keys"` of Cloud Foundry): how the
        # token is made, whatever its reader makes of another address.
        private def issuers_own?(header : Hash(String, JSON::Any), token : String) : Bool
          keys = header.find { |name, _| name.compare("jku", case_insensitive: true) == 0 }.try(&.[1].as_s?)
          issuer = payload_object(token).try(&.["iss"]?).try(&.as_s?)
          host = Site.host(keys)
          !host.nil? && host == Site.host(issuer)
        end

        # A name with no address in it (`"x5u":"ims_na1-key-at-1.cer"` of Adobe) fetches nothing.
        private def key_source?(name : String, value : JSON::Any) : Bool
          return true unless name.in?("jku", "x5u") && (url = value.as_s?)
          url.includes?("://") || url.starts_with?('/')
        end

        # The role of a visitor who has not signed in.
        NOBODYS_ROLES = {"guest", "anon", "anonymous", "visitor", "role_guest", "role_anonymous"}

        # Top-level claim names that are in SENSITIVE_CLAIMS, in SENSITIVE_CLAIMS order (so the
        # evidence string is stable across flows and merges cleanly into one issue group).
        private def sensitive_names(claims : Hash(String, JSON::Any)) : Array(String)
          keys = claims.reject { |_, value| value.as_s?.try { |text| NOBODYS_ROLES.includes?(text.downcase) } }.keys
          # And those of the person it is about, a level down.
          {"user", "profile", "account"}.each { |name| claims[name]?.try(&.as_h?).try { |inner| keys.concat(inner.keys) } }
          keys = keys.first(MAX_CLAIMS_READ).map { |key| key.includes?("hasura.io") ? "hasura" : (key.starts_with?("http") ? key.rpartition('/')[2] : key).downcase }
          plain = keys.map(&.delete("_\\-:"))
          out = [] of String
          SENSITIVE_CLAIMS.each do |name|
            next unless at = keys.index(name) || plain.index(name.delete('_'))
            out << keys[at] unless out.includes?(keys[at])
            break if out.size >= MAX_CLAIM_NAMES
          end
          out
        end

        # The payload segment as a JSON object, or nil when it isn't one (a JWE, a nested token,
        # or plain garbage — all of which are outside what a passive decode can say anything about).
        private def payload_object(token : String) : Hash(String, JSON::Any)?
          seg = token.split('.')[1]?
          return nil if seg.nil? || seg.empty?
          # `RawJson.claims`: one number past Int64 (a u64 id) no longer hides every claim (#1169).
          Gori::RawJson.claims(String.new(Base64.decode(seg)))
        rescue
          nil
        end

        # The header segment as a JSON object, or nil when it isn't one — the same decode-or-nil
        # contract as `payload_object`, on segment [0]. `token_alg` already reads this segment,
        # but only for `alg`; the header params need the whole object.
        private def header_object(token : String) : Hash(String, JSON::Any)?
          seg = token.split('.')[0]?
          return nil if seg.nil? || seg.empty?
          # `RawJson.claims`, so an oversized number in the header cannot switch off every check
          # here — `jwt_alg_none` included (#1169).
          Gori::RawJson.claims(String.new(Base64.decode(seg)))
        rescue
          nil
        end

        # `alg` is attacker-controlled content going into stored evidence + the TUI: keep the
        # printable token characters only and cap the length.
        private def safe_alg(alg : String) : String
          cleaned = alg.scrub.gsub(/[^A-Za-z0-9_\-+.]/, "")
          cleaned = cleaned[0, 16] if cleaned.size > 16
          cleaned.empty? ? "?" : cleaned
        end

        private def det(ctx : Context, code : String, category : String, title : String,
                        sev : Store::Severity, evidence : String) : Detection
          Detection.new(code, category, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
