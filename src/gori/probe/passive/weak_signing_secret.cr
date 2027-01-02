require "uri"
require "./rule"
require "./cookie_date"
require "./jwt"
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
      # request JWT in `Authorization` or a header `JwtWeaknesses.carrier` knows. Never a body: the jwt.io sample token (signed with
      # `your-256-bit-secret`) sits on documentation pages and proves nothing about the host.
      #
      # A request-borne token proves nothing when the server rejected it, or when the operator
      # put it there, which is how a token forged with gori's own JWT and Cookie tools comes
      # back through the proxy. So a `Cookie` or `Authorization` token counts only on a flow
      # the proxy captured (`FlowSource::Kind::Proxy`, which a Repeater-sourced detail and a
      # row that predates the source column are not), that nobody edited at Intercept or
      # rewrote with Match&Replace, and that the server answered below 400 without expiring
      # that cookie (an empty value, `Max-Age=0` or a past `Expires` is a rejection). A
      # `Set-Cookie` token was minted by the server, so it needs only the edit gates, unless it
      # repeats a token the same request carried anywhere (a sliding session echoing the
      # client's cookie, an SSO callback copying a query token), as sent or percent- or
      # form-encoded: that one is judged under the request gates. The containment test and the
      # expiry test run only after a hit, the expiry test reading only the Set-Cookie lines that
      # name the hit cookie, so the common flow never scans the request or parses a date.
      #
      # Engines, not re-derived crypto: `Jwt.crack` (HS256/384/512, gated first on the token's
      # own shape so it never raises) and `Cookie` (Flask, Django under both of its salts and the
      # algorithm its signature length names, Rack). The `s:` cookie of Express is one HMAC-SHA256,
      # made here, and `keyboard cat` comes from the README of express-session.
      # The empty key stays in the list: an empty HMAC key is a real misconfiguration, and neither
      # engine matches an unsigned value with it (a JWT with no signature segment or `alg:none` is
      # refused before any HMAC; a cookie signature is compared at its full width).
      #
      # Cost: tens of HMACs per DISTINCT token. A session token recurs on every request, so
      # verdicts are memoised per token hash in a bounded table; a repeat costs one hash and a
      # lookup. A token over MAX_TOKEN bytes is not signed at all, at most MAX_CANDIDATES values
      # are read per flow, and at most MAX_NEW_TOKENS unseen ones are verified, and as many more of
      # Express, whose cookies are often several and must not keep a JWT from its turn; one left over is
      # verified on a later flow, since the ones before it are remembered by then. Measured
      # worst case, two unseen 2 KiB Django cookies (both salts, every secret): about 330 µs.
      # A Flask app that refreshes its session on every response mints a new token each time,
      # so the memo does not help there: about 45 µs a flow.
      #
      # Known misses: keygrip (`koa.sess.sig`, no engine yet), a token issued
      # only in a JSON body, a token over MAX_TOKEN bytes, a JWT whose `alg` is spelled in lower
      # case, and a key that is not in SECRETS.
      class WeakSigningSecret < Rule
        def info : RuleInfo
          RuleInfo.new("weak_signing_secret", "Weak token signing secret",
            "Verifies HMAC-signed JWTs and Flask, Django, Rack and Express session cookies against a short " \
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
          "secret-key-goes-here", "default", "changethis", "secretKey", "mySecretKey", "my_secret_key",
          "your_secret_key", "your_jwt_secret_key", "your-jwt-secret", "my-secret", "my_secret", "supersecretkey",
          "super-secret", "super_secret", "jwtsecret", "jwtSecret", "JWT_SECRET", "TOP_SECRET", "topsecret", "thisismysecret",
          # The key FastAPI's security tutorial signs with.
          "09d25e094faa6ca2556c818166b7a9563b93f7099f6f0f4caa6cf63b88e8d3e7",
          # Apache Superset's shipped keys (CVE-2023-27524), Airflow's, and self-hosted Supabase's.
          "\u0002\u0001thisismyscretkey\u0001\u0002\\e\\y\\y\\h", "CHANGE_ME_TO_A_COMPLEX_RANDOM_SECRET",
          "thisISaSECRET_1234", "YOUR_OWN_RANDOM_GENERATED_SECRET_KEY", "TEST_NON_DEV_SECRET",
          "temporary_key", "super-secret-jwt-token-with-at-least-32-characters-long",
          "your-super-secret-jwt-token-with-at-least-32-characters-long",
          # The keys the Flask documentation has shown over the years.
          "_5#y2L\"F4Q8z\n\xec]/", "A0Zr98j/3yX R~XHH!jmN]LWX/,?RT",
          "192b9bdd22ab9ed4d12e236c78afcb9a393ec15f71bbf5dc987d54727823bcbf",
          # LibreChat's and Open WebUI's, and the ones of BezKoder's Spring and Node tutorials.
          "16f8c0ef4a5d391b26034086c628469d3f9f497f08163ab9b40137092f2909ef", "t0p-s3cr3t",
          "bezKoderSecretKey", "bezkoder-secret-key",
          # jwt.io's sample key since 2025, the one of the NestJS documentation, and RuoYi's.
          "a-string-secret-at-least-256-bits-long",
          "DO NOT USE THIS VALUE, INSTEAD CREATE A COMPLEX SECRET AND KEEP IT SAFE OUTSIDE OF THE SOURCE CODE.",
          "abcdefghijklmnopqrstuvwxyz",
          # What a scaffold or an assistant writes where the key should go, and Strapi's `.env.example`.
          "your-secret-key-change-in-production", "your-secret-key-change-this-in-production", "your-secret-key-here",
          "your_secret_key_here", "your-super-secret-key", "your-super-secret-key-change-in-production",
          "your-super-secret-key-change-this-in-production", "your-super-secret-jwt-key",
          "your-super-secret-jwt-key-change-in-production", "your-super-secret-jwt-key-change-this-in-production",
          "super-secret-key", "super_secret_key", "super-secret-jwt-key", "your-jwt-secret-key", "your_jwt_secret_here",
          "your-jwt-secret-here", "your_secret", "your-secret", "YOUR_SECRET_KEY", "YOUR_JWT_SECRET", "your-jwt-secret-change-in-production",
          "fallback-secret", "fallback_secret", "fallback-secret-key", "dev-secret", "dev_secret", "dev-secret-key",
          "dev-secret-change-in-production", "dev-secret-change-me", "jwt-secret-key", "jwt_secret_key", "JWT_SECRET_KEY",
          "my_jwt_secret", "my-jwt-secret", "mysecretkey", "mysupersecretkey", "my-super-secret-key", "thisismysecretkey",
          "thisisasecret", "verysecret", "very-secret", "secret123", "jwtPrivateKey", "test-secret", "insecure", "tobemodified",
        ]).uniq

        # Java libraries take the configured string for Base64 and sign with what it decodes to. The
        # last two are Nacos's shipped key and that of the usual Spring Security 6 tutorial.
        BASE64_KEYS = {"secret", "secretkey", "secretKey", "mySecretKey", "mysecret", "jwtsecret", "jwtSecret", "bezKoderSecretKey",
                       "abcdefghijklmnopqrstuvwxyz",
                       "SecretKey012345678901234567890123456789012345678901234567890123456789",
                       "404E635266556A586E3272357538782F413F4428472B4B6250645367566B5970"}

        # What a JWT is tried with; no other format decodes its key. Old jjwt drops the characters
        # behind the last full group of four, `java.util.Base64` decodes two or three of them.
        class_getter jwt_secrets : Array(String) do
          decoded = BASE64_KEYS.flat_map do |key|
            whole = key[0, key.size - key.size % 4]
            (key.size % 4 == 1 ? {whole} : {whole, key}).map { |text| String.new(Base64.decode(text)) }.to_a
          end
          (SECRETS + decoded).uniq
        end

        MAX_TOKEN      = 2048
        MAX_CANDIDATES =    8
        MAX_NEW_TOKENS =    2 # of each kind, so that the cookies of Express leave room for a JWT
        MEMO_CAP       =  256

        # A verified weak token: the finding code and the format/alg named in evidence.
        record Verdict, code : String, label : String

        # token hash → verdict (nil: no listed secret signs it). Insertion-ordered, so the oldest
        # entry goes first when the table is full. Never the token itself: this outlives the
        # flow, and the token is a live credential. The 64-bit seeded `String#hash` and not a
        # SHA-256: a digest of a 64 KiB jar cost ~200 µs a flow, and a collision among 256 live
        # entries is about 2^-48.
        @memo = {} of UInt64 => Verdict?

        # A token to verify: where it was read, the value, whether the request carried it, and
        # the name of the request cookie it came from.
        record Candidate, location : String, token : String, from_request : Bool, cookie : String? = nil do
          def express? : Bool
            WeakSigningSecret.express?(token)
          end
        end

        def self.express?(token : String) : Bool
          token.starts_with?("s%3A")
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless signed_in_head?(ctx)
          row = ctx.row
          return if row.rewritten?
          proven = request_proven?(ctx)
          found = request_tokens(ctx) if proven
          if !row.intercept_edited_response? && (resp = ctx.response)
            found = answer_tokens(ctx, resp, found)
          end
          report(ctx, acc, found, proven) if found
        end

        # `found` and a candidate for every Set-Cookie.
        private def answer_tokens(ctx : Context, resp : Proxy::Codec::RawResponse, found : Array(Candidate)?) : Array(Candidate)?
          enough = ctx.in_head?(EXPRESS) ? 2 * MAX_CANDIDATES : MAX_CANDIDATES
          resp.headers.each do |h|
            break if found && found.size >= enough
            next unless h.name.compare("Set-Cookie", case_insensitive: true) == 0 && candidate?(h.value)
            each_pair(h.value.split(';', 2)[0]) do |name, val|
              next if full?(found, val)
              found = add(found, Candidate.new("Set-Cookie #{evidence_text(name, 40)}", val, false, name))
            end
          end
          found
        end

        # MAX_CANDIDATES of the kind of `token` are held already.
        private def full?(found : Array(Candidate)?, token : String) : Bool
          return false unless found && found.size >= MAX_CANDIDATES
          express = WeakSigningSecret.express?(token)
          found.count(&.express?.==(express)) >= MAX_CANDIDATES
        end

        # `found` with `c` appended, unless it repeats one or enough are held.
        private def add(found : Array(Candidate)?, c : Candidate) : Array(Candidate)
          list = found || [] of Candidate
          list << c unless full?(list, c.token) || list.includes?(c)
          list
        end

        # A candidate for every Bearer JWT and candidate Cookie value, or nil when none.
        private def request_tokens(ctx : Context) : Array(Candidate)?
          found = nil
          ctx.req.headers.each do |h|
            if h.name.compare("Authorization", case_insensitive: true) == 0
              tok = bearer(h.value.strip)
              found = add(found, Candidate.new("Authorization", tok, true)) if jwt_shaped?(tok)
            elsif h.name.compare("Cookie", case_insensitive: true) == 0 && candidate?(h.value)
              each_pair(h.value) do |name, val|
                next if full?(found, val)
                found = add(found, Candidate.new("Cookie #{evidence_text(name, 40)}", val, true, name))
              end
            elsif h.value.includes?("eyJ") && (name = JwtWeaknesses.carrier(h.name))
              tok = bearer(h.value.strip)
              found = add(found, Candidate.new(name, tok, true)) if jwt_shaped?(tok)
            end
          end
          found
        end

        # `value` without its scheme. The scheme is case-insensitive, some stacks spell it `JWT`, and
        # some send the token alone or put the whole `Bearer …` in a cookie (FastAPI's tutorial).
        private def bearer(value : String) : String
          {"bearer ", "token ", "jwt ", "bearer%20"}.each do |scheme|
            return value.byte_slice(scheme.bytesize).strip if value.size > scheme.size && value[0, scheme.size].compare(scheme, case_insensitive: true) == 0
          end
          value
        end

        # The response clears cookie `name`, so the server rejected it: an empty value, `Max-Age`
        # of zero or less, or an `Expires` before the response's own Date (the capture time
        # without one). Asked only after a hit; only Set-Cookie lines naming the cookie are read.
        private def expired?(ctx : Context, name : String) : Bool
          resp = ctx.response || return false
          resp.headers.each do |h|
            next unless h.name.compare("Set-Cookie", case_insensitive: true) == 0
            pair, _, attrs = h.value.partition(';')
            set_name, _, value = pair.partition('=')
            next unless set_name.strip == name
            value = value.strip
            return true if value.empty? || value == %("")
            return true if expires?(attrs, ctx.answered_at)
          end
          false
        end

        private def expires?(attrs : String, now : Time) : Bool
          attrs.split(';').any? do |attr|
            key, _, value = attr.partition('=')
            case key.strip.downcase
            when "max-age" then (value.strip.to_i? || 1) <= 0
            when "expires" then CookieDate.parse(value).try(&.<(now)) || false
            else                false
            end
          end
        end

        # The request's head and body as sent and form-decoded: a `Set-Cookie` repeating a token
        # the request carried anywhere, in either spelling (a sliding session, an SSO callback
        # copying a query or form token), proves only what the request proves, so it is judged
        # under the request gates. Built only after a hit, at most once per flow.
        private def request_spellings(ctx : Context) : {String, String}
          raw = "#{String.new(ctx.detail.request_head)}\n#{ctx.request_body_text}"
          {raw, URI.decode_www_form(raw)}
        end

        # The named cookie is being cleared. A bearer token has no cookie name.
        private def cookie_expired?(ctx : Context, c : Candidate) : Bool
          name = c.cookie
          !name.nil? && expired?(ctx, name)
        end

        # An echo counts only when the request would: proven, and still live.
        private def echoed_rejected?(ctx : Context, c : Candidate, proven : Bool) : Bool
          !proven || cookie_expired?(ctx, c)
        end

        private def report(ctx : Context, acc : Array(Detection), found : Array(Candidate), proven : Bool) : Nil
          budget = StaticArray(Int32, 2).new(MAX_NEW_TOKENS)
          sent = nil
          found.each do |c|
            next if c.token.bytesize > MAX_TOKEN
            key, kind = c.token.hash, c.express? ? 1 : 0
            verdict = if @memo.has_key?(key)
                        @memo[key]
                      else
                        ctx.once! if budget[kind] <= 0 # the next flow with it tries the rest
                        next if budget[kind] <= 0
                        budget[kind] -= 1
                        remember(key, verify(c.token))
                      end
            next unless v = verdict
            if c.from_request
              next if cookie_expired?(ctx, c)
            elsif (sent ||= request_spellings(ctx)).any?(&.includes?(c.token))
              next if echoed_rejected?(ctx, c, proven)
            end
            title = v.code == "jwt_weak_secret" ? "JWT signed with a well-known secret" : "Session cookie signed with a well-known secret"
            acc << Detection.new(v.code, Category::HEADERS, ctx.host, ctx.url, title,
              Store::Severity::High, "#{c.location}: #{v.label}", ctx.fid)
          end
        end

        # Allocation-free admission for a header value: every token this rule can read holds a
        # JSON segment (`eyJ` / `.eJ`), Rack's `--` separator or the `s:` of Express.
        private def candidate?(value : String) : Bool
          value.includes?("eyJ") || value.includes?(".eJ") || value.includes?("--") || value.includes?(EXPRESS)
        end

        EXPRESS = "=s%3A"

        # `candidate?` for both heads at once.
        private def signed_in_head?(ctx : Context) : Bool
          ctx.jwt_in_head? || ctx.in_head?(".eJ") || ctx.in_head?("--") || ctx.in_head?(EXPRESS)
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
            next if val.bytesize > MAX_TOKEN + 16 # room for the quotes and the scheme
            val = val.strip
            val = val[1...-1] if val.size >= 2 && val.starts_with?('"') && val.ends_with?('"')
            val = bearer(val)
            next unless val.bytesize <= MAX_TOKEN && (json_payload?(val) || val.includes?("--") || WeakSigningSecret.express?(val))
            yield name.strip, val
          end
        end

        # --- verification ---------------------------------------------------------------

        private def verify(token : String) : Verdict?
          if jwt_shaped?(token) && (alg = Gori::Jwt.token_alg(token))
            return jwt(token, alg)
          end
          WeakSigningSecret.express?(token) ? express(token) : cookie(token)
        end

        # `s:<id>.<signature>`, percent-encoded: HMAC-SHA256 of the id, in Base64 without its `=`.
        private def express(token : String) : Verdict?
          id, _, signature = URI.decode(token.byte_slice(4)).rpartition('.')
          return nil if id.empty? || signature.bytesize != 43
          signed = Base64.decode(signature)
          return nil unless signed.size == 32
          key = SecretCrack::Hmac.open(OpenSSL::Algorithm::SHA256) do |hmac|
            Gori::Cookie.first_signing(SECRETS, signed, nil) { |secret| hmac.digest(secret.to_slice, id.to_slice) }
          end
          Verdict.new("cookie_weak_secret", "Express") if key
        rescue Base64::Error
          nil
        end

        # Three segments under a base64url JSON header. A Flask session has the same shape, so
        # the header's own `alg` decides which engine reads it (`verify`).
        private def jwt_shaped?(token : String) : Bool
          token.starts_with?("eyJ") && token.count('.') == 2
        end

        private def jwt(token : String, alg : String) : Verdict?
          return nil unless Gori::Jwt::HMAC_DIGEST.has_key?(alg)
          return nil if token.ends_with?('.')
          return nil unless Gori::Jwt.crack(token, WeakSigningSecret.jwt_secrets).secret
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
