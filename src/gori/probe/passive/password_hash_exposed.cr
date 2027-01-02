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
      #
      # Next.js puts the same row into a page: whatever a server component hands a client one is in
      # the page's own data (`__NEXT_DATA__`, `self.__next_f.push(…)`) or in the `text/x-component`
      # answer to a navigation. That data holds the page's text as well, so there a hash counts only
      # under a key that calls it a password.
      class PasswordHashExposed < Rule
        def info : RuleInfo
          RuleInfo.new("password_hash_exposed", "Password hash in response",
            "Flags a bcrypt, argon2, crypt(3), PBKDF2, scrypt or ASP.NET Identity password hash returned as a JSON value.",
            Category::INFOLEAK)
        end

        # A quoted value opening with a hash prefix. Two passes, not one alternation: each opens
        # on a literal PCRE can memchr for (`$`, `pbkdf2`/`scrypt`), where the single alternation
        # tried every `p` and `s` in the body and cost 40µs against 6µs over a 64 KiB JSON page.
        #
        # Spring Security and Django name the encoder in front of a hash that has a format of its own
        # (`{bcrypt}$2a$…`, `bcrypt_sha256$$2b$…`, `argon2$argon2id$…`), and React writes a value's
        # leading `$` twice.
        class_getter candidates : Array(Regex) do
          [
            /(?<="|"\{bcrypt\}|"\{argon2\}|"bcrypt_sha256\$|"argon2)\$\$?(?:2[aby]|argon2(?:id|i|d)|[156S]|wp\$2y)\$[^"\s]{8,300}(?=")/,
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
          Utf8.tolerant(/(?:ass[wW]ord|ASSWORD|asswd|[Pp]wd|["_]pass|["_]pw|serPw)(?:[_\-]?(?:[Hh]ash|HASH|[Dd]igest|[Mm]d5|MD5|[Ss]ha(?:1|256|512)?|SHA(?:1|256|512)?))?\\?"\s*:\s*\\?"([0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64}|[0-9a-f]{128}|[0-9A-F]{32}|[0-9A-F]{40}|[0-9A-F]{64}|[0-9A-F]{128}|[0-9a-f]{32,128}[.:$][0-9a-f]{16,128}|A[A-P][A-Za-z0-9+\/]{64}==)\\?"/)
        end
        # One of these is in every key above. The alternation leaves PCRE no byte to skip on, and
        # each of these has one: 7µs over a 54 KB page against 44µs.
        class_getter digest_gates : Array(Regex) { [/ass[wW]ord/, /ASSWORD/, /asswd/, /[Pp]wd/, /_pass/, /"pass"/, /_pw"/, /"pw"/, /serPw"/].map { |rx| Utf8.tolerant(rx) } }

        # The whole key: a field, not a page or a chunk whose name ends so (`ResetPassword`,
        # `boarding_pass`, `token_for_password`).
        class_getter password_key : Regex { /\A"(?:[a-z]{1,4}_)?(?:(?:user|admin|db|hashed|encrypted|old|new|current|account|login|member|customer|client|master)[_\-.]?){0,3}(?:password|passwd|pwd|pass|pw)(?:[_\-]?(?:hash|digest|md5|sha\d*))?"\z/i }
        # A manifest gives every name a digest. The groups are the key and the value next to one.
        class_getter digest_after : Regex { Utf8.tolerant(/\A"\s*,\s*"([^"\\]{1,64})"\s*:\s*"([0-9a-fA-F]{32,128})"/) }
        class_getter digest_before : Regex { Utf8.tolerant(/"([^"\\]{1,64})"\s*:\s*"([0-9a-fA-F]{32,128})"\s*,\s*"[^"\\]{1,64}"\s*:\s*"\z/) }
        class_getter secret_key : Regex { /salt|token|key|hash|secret|session|pass|pwd|md5|sha|nonce|sum/i }
        DIGESTS = {32 => "MD5-length digest", 40 => "SHA-1-length digest", 64 => "SHA-256-length digest", 68 => "ASP.NET Identity", 128 => "SHA-512-length digest"}

        class_getter json_key : Regex { Utf8.tolerant(/"((?:[^"\\]|\\.){1,64})"\s*:\s*\z/) }
        # Nuxt and SvelteKit write a page's data as a script, whose keys need no quotes.
        class_getter script_key : Regex { Utf8.tolerant(/[{,]\s*([A-Za-z_$][\w$]{0,63})\s*:\s*\z/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          # An error often repeats the row or the statement that it stumbled on.
          return if (resp = ctx.response).nil? || resp.status.in?(300..399)
          if ctx.json_answer? || Gori::MediaType.essence(ctx.content_type) == "text/event-stream"
            return unless text = ctx.body_text
            text = BodyLeaks.unescaped(text, inner: true) if ctx.sieve.may?(PasswordHashExposed.escaped_mark) && PasswordHashExposed.escaped_mark.matches?(text)
            check_formats(ctx, acc, text, page: false) || check_digests(ctx, acc, text)
          elsif text = next_data(ctx)
            check_formats(ctx, acc, text, page: true)
          end
        end

        # .NET writes the `+` in the Base64 of its own hashes so.
        class_getter escaped_mark : Regex { Utf8.tolerant(/\\u00(?:2[4bBfF]|3[dD])/) }

        # `callback({"password":…})`
        class_getter jsonp : Regex { Utf8.tolerant(/\A\s*+(?:\/\*\*\/)?\s*+[\w$.]{1,100}+\(\s*+[{\[]/) }

        # A page's data stands at its end, after the markup it was rendered from.
        private def next_data(ctx : Context) : String?
          return ctx.body_text if Gori::MediaType.essence(ctx.content_type) == "text/x-component"
          return ctx.body_text.try { |body| body if PasswordHashExposed.jsonp.matches?(body) } if ctx.js?
          return unless ctx.html? && (text = ctx.client_body_text)
          return text if ctx.sieve.may?(PasswordHashExposed.next_marker) && PasswordHashExposed.next_marker.matches?(text)
          page_state(text) if PasswordHashExposed.page_gate.matches?(text)
        end

        # The rows any page hands its own scripts: in a script, or in an attribute that holds JSON
        # (Inertia's `data-page`, a Vue component's `:user`). Its text is where a tutorial prints one, and
        # what it tells search engines repeats that.
        class_getter page_gate : Regex { Utf8.tolerant(/\$(?:2[aby]|argon2(?:id|i|d)|[56])\$/) }
        class_getter script_text : Regex { Utf8.tolerant(/<script\b(?![^<>]{0,1000}ld\+json)[^<>]{0,1000}+>((?:[^<]++|<(?!\/script\b))*+)/i) }
        class_getter json_attribute : Regex { Utf8.tolerant(/="([{\[][^"<>]{0,65000}+)"/) }

        private def page_state(text : String) : String
          String.build do |io|
            text.scan(PasswordHashExposed.script_text) { |m| io << m[1] << '\n' if PasswordHashExposed.page_gate.matches?(m[1]) }
            text.scan(PasswordHashExposed.json_attribute) do |m|
              io << m[1].gsub("&quot;", "\"").gsub("&amp;", "&") << '\n' if PasswordHashExposed.page_gate.matches?(m[1])
            end
          end
        end

        class_getter next_marker : Regex { Utf8.tolerant(/__next_(?:f|data__)\b/i) }

        # Can `pattern` match? Of a text that is not the body as it came the sieve knows nothing.
        private def may?(ctx : Context, pattern : Regex, text : String) : Bool
          !text.same?(ctx.body_text) || ctx.sieve.may?(pattern)
        end

        # Reports the first hash in a format of its own; true when there was one.
        private def check_formats(ctx : Context, acc : Array(Detection), text : String, *, page : Bool) : Bool
          asked = 0
          PasswordHashExposed.candidates.each do |candidate|
            next unless may?(ctx, candidate, text)
            text.scan(candidate) do |m|
              raw = m[0]
              # A string literal escapes the closing quote, JSON within JSON does, and PHP each `/`. No hash
              # has a backslash of its own.
              value = raw.delete('\\')
              value = value.sub("$$", "$") if page
              next unless family = family_of(value)
              next if sent_by_request?(ctx, raw, value)
              key = key_before(text, opening_quote(text, m.byte_begin(0)))
              next if page && !PasswordHashExposed.password_key.matches?(key)
              next unless page || ((asked += 1) <= MAX_ASKED && told?(text, m.byte_begin(0)))
              emit(ctx, acc, family, key)
              return true
            end
          end
          false
        end

        # Is the hash at `at` data, and not the example of a schema or of an article (`"content":"… \"$2b$10$…\" …"`)?
        # A string holds data where it is JSON itself, which is looked for as far as an article is long.
        private def told?(text : String, at : Int32) : Bool
          return false if JsonObjects.described.matches?(text)
          bytes = text.to_slice
          quote = bytes[0, at].rindex('"'.ord.to_u8)
          return true if quote.nil? || quote == 0 || bytes[quote - 1] != '\\'.ord
          floor = {at - ARTICLE, 0}.max
          while quote && quote > floor && bytes[quote - 1] == '\\'.ord
            quote = bytes[floor, quote - floor].rindex('"'.ord.to_u8).try(&.+(floor))
          end
          return false if quote.nil? || (quote > 0 && bytes[quote - 1] == '\\'.ord)
          PasswordHashExposed.json_inside.matches?(Utf8.text(bytes[quote + 1, {INSIDE_WINDOW, bytes.size - quote - 1}.min]))
        end

        ARTICLE       = 8192
        MAX_ASKED     =   64 # hashes of one body that nothing was said of
        INSIDE_WINDOW =   64
        class_getter json_inside : Regex { Utf8.tolerant(/\A(?:\s|\\[nrt])*+(?:\{(?:\s|\\[nrt])*+\\|\[(?:\s|\\[nrt])*+[{\\\[])/) }

        # The byte after the quote that opens the value: an encoder's name may stand between.
        private def opening_quote(text : String, at : Int32) : Int32
          text.to_slice[0, at].rindex('"'.ord.to_u8).try(&.+(1)) || at
        end

        private def check_digests(ctx : Context, acc : Array(Detection), text : String) : Nil
          check_salted_pair(ctx, acc, text)
          return unless PasswordHashExposed.digest_gates.any? { |gate| may?(ctx, gate, text) && gate.matches?(text) }
          asked = 0
          text.scan(PasswordHashExposed.keyed_digest) do |m|
            next if Secrets.masked.matches?(m[1]) || sent_by_request?(ctx, m[1], m[1])
            key = key_before(text, m.byte_begin(1))
            next if !PasswordHashExposed.password_key.matches?(key) || manifest?(text, m)
            next unless (asked += 1) <= MAX_ASKED && told?(text, m.byte_begin(1))
            return emit(ctx, acc, DIGESTS[m[1].size]? || "digest with its salt", key)
          end
        end

        # What `crypto.scrypt` and `crypto.pbkdf2` made, in the record of a user (passport-local-mongoose).
        class_getter salted_pair : Regex do
          salt, hash = %q("salt"\s*:\s*"[0-9a-f]{16,128}"), %q("hash"\s*:\s*"([0-9a-f]{64,1024})")
          Utf8.tolerant(/#{salt}\s*,\s*#{hash}|#{hash}\s*,\s*#{salt}/)
        end
        class_getter user_record : Regex { Utf8.tolerant(/"(?:email|user_?[Nn]ame|login)"\s*:\s*"/) }

        private def check_salted_pair(ctx : Context, acc : Array(Detection), text : String) : Nil
          return unless may?(ctx, PasswordHashExposed.salted_pair, text) && (m = PasswordHashExposed.salted_pair.match(text))
          return if !PasswordHashExposed.user_record.matches?(text) || sent_by_request?(ctx, m[1]? || m[2], m[1]? || m[2])
          emit(ctx, acc, "digest with its salt", %("hash"))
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
          # In a script's string literal every quote is escaped, this value's too.
          if quoted = head.ends_with?('\\')
            head = head.rchop('\\').gsub("\\\"", "\"")
          end
          # A script within a string is one that the page shows (`"md":"db.users.insert({password:\"$2b$…`).
          if m = PasswordHashExposed.json_key.match(head) || (PasswordHashExposed.script_key.match(head) unless quoted)
            return %("#{m[1]}")
          end
          # A key too long for the window still ends in its colon; only a bare element does not.
          head.rstrip.ends_with?(':') ? "a JSON value" : "a JSON array"
        end
      end
    end
  end
end
