require "uri"
require "./rule"
require "./secrets"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # A password hash returned in a JSON response (category "infoleak"). An API that serializes
      # the whole user row hands the client its `password` column; whoever reads the response can
      # crack it offline at their own pace. bcrypt and argon2 slow that down, they do not stop it.
      #
      # Two signals, both required:
      #   * a JSON STRING VALUE that is exactly one hash in a known modular format, at its exact
      #     length and alphabet, or a bare hex digest under a key that calls it a password: bcrypt, argon2, SHA-crypt (`$5$`/`$6$`), MD5-crypt (`$1$`), and
      #     phpass, Drupal, MySQL,
      #     the Django/Werkzeug PBKDF2 and scrypt encodings, ASP.NET Core Identity. PHP's `json_encode` escapes `/` as
      #     `\/`, so the escape is undone before the length is checked;
      #   * a 2xx JSON response, and the hash is not in the request body (an import, or an admin
      #     form that posted it back, is the operator's own bytes).
      #
      # Refused look-alikes: an HTML/Markdown page or tutorial showing an example hash (not JSON),
      # an `.htpasswd` served as text (that is `exposed_config`'s), a hash quoted inside a longer
      # sentence, and a string with the right prefix but the wrong length. Evidence names the hash
      # family and the JSON key, never the hash.
      class PasswordHashExposed < Rule
        def info : RuleInfo
          RuleInfo.new("password_hash_exposed", "Password hash in response",
            "Flags a bcrypt, argon2, crypt(3), PBKDF2, scrypt or ASP.NET Identity password hash returned as a JSON value.",
            Category::INFOLEAK)
        end

        # A quoted value opening with a hash prefix. Two passes, not one alternation: each opens
        # on a literal PCRE can memchr for (`$`, `pbkdf2`/`scrypt`), where the single alternation
        # tried every `p` and `s` in the body and cost 40µs against 6µs over a 64 KiB JSON page.
        class_getter candidates : Array(Regex) do
          [
            /(?<=")\$(?:2[aby]|argon2(?:id|i|d)|[156S]|wp\$2y)\$[^"\s]{8,300}(?=")/,
            /(?<=")\$[PH]\$[^"\s]{31}(?=")/,
            /(?<=")(?:pbkdf2[_:]sha(?:1|256|512)[$:]|scrypt:\d)[^"\s]{8,300}(?=")/,
            /(?<=")AQAAAA[EI]AA[^"\s]{75,110}(?=")/,
            /(?<=")\*[0-9A-F]{40}(?=")/,
          ].map { |rx| Utf8.tolerant(rx) }
        end

        B64C = "[.\\/A-Za-z0-9]"

        # {family, the exact format}. Anchored, so the whole value must be the hash.
        class_getter families : Array({String, Regex}) do
          [
            {"bcrypt", /\A\$2[aby]\$(?:0[4-9]|[12]\d|3[01])\$#{B64C}{53}\z/},
            {"argon2", /\A\$argon2(?:id|i|d)\$(?:v=\d+\$)?m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+\/]{11,}\$[A-Za-z0-9+\/]{16,}\z/},
            {"SHA-512 crypt", /\A\$6\$(?:rounds=\d+\$)?#{B64C}{1,16}\$#{B64C}{86}\z/},
            {"SHA-256 crypt", /\A\$5\$(?:rounds=\d+\$)?#{B64C}{1,16}\$#{B64C}{43}\z/},
            {"MD5 crypt", /\A\$1\$#{B64C}{1,8}\$#{B64C}{22}\z/},
            {"PBKDF2", /\Apbkdf2_sha(?:1|256|512)\$\d+\$[A-Za-z0-9]{1,128}\$[A-Za-z0-9+\/]{27,86}={0,2}\z/},
            {"PBKDF2", /\Apbkdf2:sha(?:1|256|512):\d+\$[A-Za-z0-9]{1,64}\$[0-9a-f]{40,128}\z/},
            # ASP.NET Core Identity: version 3 of its format with a 16-byte salt and a 32-byte key.
            {"ASP.NET Identity", /\AAQAAAA(?:EAACcQ|IAAYag)AAAAE[A-Za-z0-9+\/]{65}==\z/},
            # phpass (older WordPress, phpBB), WordPress 6.8, Drupal 7 to 10, and MySQL's own.
            {"phpass", /\A\$[PH]\$#{B64C}{31}\z/},
            {"bcrypt", /\A\$wp\$2y\$(?:0[4-9]|[12]\d|3[01])\$#{B64C}{53}\z/},
            {"Drupal SHA-512", /\A\$S\$#{B64C}{52}\z/},
            {"MySQL SHA-1", /\A\*[0-9A-F]{40}\z/},
            {"scrypt", /\Ascrypt:\d+:\d+:\d+\$[A-Za-z0-9]{1,64}\$[0-9a-f]{64,256}\z/},
          ]
        end

        # A bare digest has no format of its own, so its key must call it a password: `password`,
        # `passwordHash`, `user_pwd_md5`. Group 1 is the digest. The key is matched from its last
        # word on, which gives PCRE a literal; `key_before` reads the whole of it.
        class_getter keyed_digest : Regex do
          Utf8.tolerant(/(?:assword|ASSWORD|asswd|[Pp]wd|_pass)(?:[_\-]?(?:[Hh]ash|HASH|[Dd]igest|[Mm]d5|MD5|[Ss]ha(?:1|256|512)?|SHA(?:1|256|512)?))?"\s*:\s*"([0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64}|[0-9a-f]{128}|[0-9A-F]{32}|[0-9A-F]{40}|[0-9A-F]{64}|[0-9A-F]{128})"/)
        end
        # The whole key: a field, not a page or a chunk whose name ends so (`ResetPassword`,
        # `boarding_pass`, `token_for_password`).
        class_getter password_key : Regex { /\A"(?:[a-z]{1,4}_)?(?:(?:user|admin|db|hashed|encrypted|old|new|current|account|login|member|customer|client|master)[_\-.]?){0,3}(?:password|passwd|pwd|pass)(?:[_\-]?(?:hash|digest|md5|sha\d*))?"\z/i }
        # A manifest gives every name a digest. The groups are the key and the value next to one.
        class_getter digest_after : Regex { Utf8.tolerant(/\A"\s*,\s*"([^"\\]{1,64})"\s*:\s*"([0-9a-fA-F]{32,128})"/) }
        class_getter digest_before : Regex { Utf8.tolerant(/"([^"\\]{1,64})"\s*:\s*"([0-9a-fA-F]{32,128})"\s*,\s*"[^"\\]{1,64}"\s*:\s*"\z/) }
        class_getter secret_key : Regex { /salt|token|key|hash|secret|session|pass|pwd|md5|sha|nonce|sum/i }
        DIGESTS = {32 => "MD5-length digest", 40 => "SHA-1-length digest", 64 => "SHA-256-length digest", 128 => "SHA-512-length digest"}

        class_getter json_key : Regex { Utf8.tolerant(/"((?:[^"\\]|\\.){1,64})"\s*:\s*\z/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return unless Gori::MediaType.json_document?(ctx.content_type)
          return unless text = ctx.body_text
          PasswordHashExposed.candidates.each do |candidate|
            text.scan(candidate) do |m|
              raw = m[0]
              value = raw.gsub("\\/", "/")
              next unless family = family_of(value)
              next if sent_by_request?(ctx, raw, value)
              return emit(ctx, acc, family, key_before(text, m.byte_begin(0)))
            end
          end
          text.scan(PasswordHashExposed.keyed_digest) do |m|
            next if Secrets.masked.matches?(m[1]) || sent_by_request?(ctx, m[1], m[1])
            key = key_before(text, m.byte_begin(1))
            next if !PasswordHashExposed.password_key.matches?(key) || manifest?(text, m)
            return emit(ctx, acc, DIGESTS[m[1].size], key)
          end
        end

        private def manifest?(text : String, m : Regex::MatchData) : Bool
          from = {m.byte_begin(1) - MANIFEST_WINDOW, 0}.max
          before = PasswordHashExposed.digest_before.match(Utf8.text(text.to_slice[from, m.byte_begin(1) - from]))
          after = PasswordHashExposed.digest_after.match(Utf8.text(text.to_slice[m.byte_end(1), {MANIFEST_WINDOW, text.bytesize - m.byte_end(1)}.min]))
          {before, after}.any? { |near| near && near[2].size == m[1].size && !PasswordHashExposed.secret_key.matches?(near[1]) }
        end

        MANIFEST_WINDOW = 320

        private def emit(ctx : Context, acc : Array(Detection), family : String, key : String) : Nil
          acc << Detection.new("password_hash_exposed", Category::INFOLEAK, ctx.host, ctx.url,
            "Password hash returned in a response", Store::Severity::Medium,
            "#{family} in #{key}", ctx.fid)
        end

        # The request carried this hash, in any spelling a body gives it: as the response writes
        # it, with PHP's `\/` undone, or percent-encoded in a form post.
        private def sent_by_request?(ctx : Context, raw : String, value : String) : Bool
          body = ctx.request_body_text || return false
          body.includes?(raw) || body.includes?(value) || body.includes?(URI.encode_www_form(value))
        end

        private def family_of(value : String) : String?
          PasswordHashExposed.families.find { |(_, rx)| rx.matches?(value) }.try(&.[0])
        end

        # The JSON key the value belongs to, read from the bytes just before its opening quote.
        private def key_before(text : String, quote_end : Int32) : String
          from = {quote_end - 1 - 96, 0}.max
          head = text.byte_slice(from, quote_end - 1 - from)
          if m = PasswordHashExposed.json_key.match(head)
            return %("#{m[1]}")
          end
          # A key too long for the window still ends in its colon; only a bare element does not.
          head.rstrip.ends_with?(':') ? "a JSON value" : "a JSON array"
        end
      end
    end
  end
end
