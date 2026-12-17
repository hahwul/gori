require "./rule"
require "../../jwt"
require "../../jwt/crack"
require "../../cookie"

module Gori
  module Probe
    module Passive
      # An HMAC-signed session token whose key is a well-known default: the signature verifies
      # under one of SECRETS, so anyone can mint a token the server accepts. The hit is a
      # signature check, not a guess, so the precision work is all in WHICH tokens are tested.
      #
      # Sources, and only these: a response `Set-Cookie` value, a request `Cookie` value, and a
      # request `Authorization: Bearer` JWT. Never a body: the jwt.io sample token (signed with
      # `your-256-bit-secret`) sits on documentation pages and proves nothing about the host.
      #
      # A request-borne token proves nothing when the server rejected it, or when the operator
      # put it there, which is how a token forged with gori's own JWT and Cookie tools comes
      # back through the proxy. So a `Cookie` or `Authorization` token counts only on a flow
      # the proxy captured (`FlowSource::Kind::Proxy`, which a Repeater-sourced detail and a
      # row that predates the source column are not), that nobody edited at Intercept or
      # rewrote with Match&Replace, and that the server answered below 400. A `Set-Cookie`
      # token was minted by the server, so it needs only the edit gates, unless it repeats a
      # token the same request carried (a sliding session echoing the client's cookie): that
      # one is judged under the request gates.
      #
      # Engines, not re-derived crypto: `Jwt.crack` (HS256/384/512, gated first on the token's
      # own shape so it never raises) and `Cookie` (Flask, Django under both of its salts and the
      # algorithm its signature length names, Rack). The empty key stays in the list: an empty
      # HMAC key is a real misconfiguration, and neither engine matches an unsigned value with
      # it (a JWT with no signature segment or `alg:none` is refused before any HMAC; a cookie
      # signature is compared at its full width).
      #
      # Cost: tens of HMACs per DISTINCT token. A session token recurs on every request, so
      # verdicts are memoised per token hash in a bounded table; a repeat costs one hash and a
      # lookup. A token over MAX_TOKEN bytes is not signed at all, at most MAX_CANDIDATES values
      # are read per flow, and at most MAX_NEW_TOKENS unseen ones are verified; one left over is
      # verified on a later flow, since the ones before it are remembered by then. Measured
      # worst case, two unseen 2 KiB Django cookies (both salts, every secret): about 330 µs.
      # A Flask app that refreshes its session on every response mints a new token each time,
      # so the memo does not help there: about 45 µs a flow.
      #
      # Known misses: Express `s:` signed cookies and keygrip (no engine yet), a token issued
      # only in a JSON body, a token over MAX_TOKEN bytes, a JWT whose `alg` is spelled in lower
      # case, and a key that is not in SECRETS.
      class WeakSigningSecret < Rule
        def info : RuleInfo
          RuleInfo.new("weak_signing_secret", "Weak token signing secret",
            "Verifies HMAC-signed JWTs and Flask, Django and Rack session cookies against a short " \
            "list of well-known default secrets.",
            Category::HEADERS)
        end

        # One home. `Jwt::WEAK_SECRETS` is the JWT attack family's dictionary; the rest are the
        # placeholders framework docs, tutorials and READMEs ship.
        SECRETS = (Gori::Jwt::WEAK_SECRETS + [
          "your-384-bit-secret", "your-512-bit-secret", "keyboard cat", "shhhhh",
          "shhhhhhared-secret", "secret_key", "secret-key", "SECRET_KEY", "your-secret-key",
          "your_jwt_secret", "jwt_secret", "jwt-secret", "dev", "development", "supersecret",
          "super secret key", "change-me", "changeit", "change_me", "s3cr3t", "mysecret",
          "my-secret-key", "flask-secret", "you-will-never-guess", "hard to guess string",
          "secret-key-goes-here", "default",
        ]).uniq

        MAX_TOKEN      = 2048
        MAX_CANDIDATES =    8
        MAX_NEW_TOKENS =    2
        MEMO_CAP       =  256

        # A verified weak token: the finding code and the format/alg named in evidence.
        record Verdict, code : String, label : String

        # token hash → verdict (nil: no listed secret signs it). Insertion-ordered, so the oldest
        # entry goes first when the table is full. Never the token itself: this outlives the
        # flow, and the token is a live credential. The 64-bit seeded `String#hash` and not a
        # SHA-256: a digest of a 64 KiB jar cost ~200 µs a flow, and a collision among 256 live
        # entries is about 2^-48.
        @memo = {} of UInt64 => Verdict?

        def check(ctx : Context, acc : Array(Detection)) : Nil
          row = ctx.row
          return if row.rewritten?
          proven = request_proven?(ctx)
          found = request_tokens(ctx) if proven
          if !row.intercept_edited_response? && (resp = ctx.response)
            resp.headers.each do |h|
              next unless h.name.compare("Set-Cookie", case_insensitive: true) == 0 && candidate?(h.value)
              each_pair(h.value.split(';', 2)[0]) do |name, val|
                next unless proven || !echoed?(ctx, val)
                (found ||= [] of {String, String}) << {"Set-Cookie #{evidence_text(name, 40)}", val}
              end
            end
          end
          report(ctx, acc, found) if found
        end

        # A sliding session re-sets the cookie the client sent. Such a `Set-Cookie` proves only what
        # the request proves, so it is judged under the request gates, not as a minted token.
        private def echoed?(ctx : Context, token : String) : Bool
          ctx.req.headers.any? do |h|
            (h.name.compare("Cookie", case_insensitive: true) == 0 ||
              h.name.compare("Authorization", case_insensitive: true) == 0) && h.value.includes?(token)
          end
        end

        # {location, token} for every Bearer JWT and candidate Cookie value, or nil when none.
        private def request_tokens(ctx : Context) : Array({String, String})?
          found = nil
          ctx.req.headers.each do |h|
            if h.name.compare("Authorization", case_insensitive: true) == 0
              tok = h.value.strip.lchop?("Bearer ").try(&.strip)
              (found ||= [] of {String, String}) << {"Authorization", tok} if tok && jwt_shaped?(tok)
            elsif h.name.compare("Cookie", case_insensitive: true) == 0 && candidate?(h.value)
              each_pair(h.value) { |name, val| (found ||= [] of {String, String}) << {"Cookie #{evidence_text(name, 40)}", val} }
            end
          end
          found
        end

        private def report(ctx : Context, acc : Array(Detection), found : Array({String, String})) : Nil
          budget = MAX_NEW_TOKENS
          found.uniq.first(MAX_CANDIDATES).each do |(location, token)|
            next if token.bytesize > MAX_TOKEN
            key = token.hash
            verdict = if @memo.has_key?(key)
                        @memo[key]
                      else
                        next if budget <= 0
                        budget -= 1
                        remember(key, verify(token))
                      end
            next unless v = verdict
            title = v.code == "jwt_weak_secret" ? "JWT signed with a well-known secret" : "Session cookie signed with a well-known secret"
            acc << Detection.new(v.code, Category::HEADERS, ctx.host, ctx.url, title,
              Store::Severity::High, "#{location}: #{v.label}", ctx.fid)
          end
        end

        # Allocation-free admission for a header value: every token this rule can read holds a
        # JSON segment (`eyJ` / `.eJ`) or Rack's `--` separator.
        private def candidate?(value : String) : Bool
          value.includes?("eyJ") || value.includes?(".eJ") || value.includes?("--")
        end

        # The request reached the server from a real client and the server accepted it.
        private def request_proven?(ctx : Context) : Bool
          row = ctx.row
          return false unless row.source == FlowSource::Kind::Proxy && !row.intercept_edited_request?
          return false unless ctx.response && (status = row.status)
          100 <= status < 400
        end

        private def remember(key : UInt64, verdict : Verdict?) : Verdict?
          @memo.shift if @memo.size >= MEMO_CAP
          @memo[key] = verdict
        end

        private def each_pair(value : String, & : String, String ->) : Nil
          value.split(';') do |part|
            name, sep, val = part.partition('=')
            next if sep.empty?
            val = val.strip
            val = val[1...-1] if val.size >= 2 && val.starts_with?('"') && val.ends_with?('"')
            next unless val.bytesize <= MAX_TOKEN && (json_payload?(val) || val.includes?("--"))
            yield name.strip, val
          end
        end

        # --- verification ---------------------------------------------------------------

        private def verify(token : String) : Verdict?
          if jwt_shaped?(token) && (alg = Gori::Jwt.token_alg(token))
            return jwt(token, alg)
          end
          cookie(token)
        end

        # Three segments under a base64url JSON header. A Flask session has the same shape, so
        # the header's own `alg` decides which engine reads it (`verify`).
        private def jwt_shaped?(token : String) : Bool
          token.starts_with?("eyJ") && token.count('.') == 2
        end

        private def jwt(token : String, alg : String) : Verdict?
          return nil unless Gori::Jwt::HMAC_DIGEST.has_key?(alg)
          return nil if token.ends_with?('.')
          return nil unless Gori::Jwt.crack(token, SECRETS).secret
          Verdict.new("jwt_weak_secret", alg)
        rescue Gori::Jwt::ForgeError
          nil
        end

        # Structural gates before any HMAC: a signature of the width the format's digest has,
        # and a JSON payload segment (`eyJ`, or `.eJ` when zlib-compressed). `Cookie.detect` calls
        # anything with two dots "flask", and analytics cookies (`GA1.2.123.456`) ride every flow.
        private def cookie(value : String) : Verdict?
          case Gori::Cookie.detect(value)
          when "rack"
            Verdict.new("cookie_weak_secret", "Rack") if Gori::Cookie::Rack.crack(value, SECRETS)
          when "flask"
            return nil unless json_payload?(value) && value.rpartition('.')[2].size == 27
            Verdict.new("cookie_weak_secret", "Flask") if Gori::Cookie::Flask.crack(value, SECRETS)
          when "django"
            return nil unless json_payload?(value) && (algo = Gori::Cookie.detect_django_algo(value))
            {Gori::Cookie::Django::DEFAULT_SALT, Gori::Cookie::Django::SESSION_SALT}.each do |salt|
              if Gori::Cookie::Django.crack(value, SECRETS, salt, algo)
                return Verdict.new("cookie_weak_secret", "Django")
              end
            end
            nil
          end
        rescue Gori::Cookie::CookieError
          nil
        end

        private def json_payload?(value : String) : Bool
          value.starts_with?("eyJ") || value.starts_with?(".eJ")
        end
      end
    end
  end
end
