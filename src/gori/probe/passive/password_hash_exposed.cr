require "./rule"

module Gori
  module Probe
    module Passive
      # A password hash returned in a JSON response (category "infoleak"). An API that serializes
      # the whole user row hands the client its `password` column; whoever reads the response can
      # crack it offline at their own pace. bcrypt and argon2 slow that down, they do not stop it.
      #
      # Two signals, both required:
      #   * a JSON STRING VALUE that is exactly one hash in a known modular format, at its exact
      #     length and alphabet: bcrypt, argon2, SHA-crypt (`$5$`/`$6$`), MD5-crypt (`$1$`), and
      #     the Django/Werkzeug PBKDF2 and scrypt encodings. PHP's `json_encode` escapes `/` as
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
            "Flags a bcrypt, argon2, SHA-crypt or PBKDF2 password hash returned as a JSON value.",
            Category::INFOLEAK)
        end

        # A quoted value opening with a hash prefix. Two passes, not one alternation: each opens
        # on a literal PCRE can memchr for (`$`, `pbkdf2`/`scrypt`), where the single alternation
        # tried every `p` and `s` in the body and cost 40µs against 6µs over a 64 KiB JSON page.
        class_getter candidates : Array(Regex) do
          [
            /(?<=")\$(?:2[aby]|argon2(?:id|i|d)|[156])\$[^"\s]{8,300}(?=")/,
            /(?<=")(?:pbkdf2[_:]sha(?:1|256|512)[$:]|scrypt:\d)[^"\s]{8,300}(?=")/,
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
            {"scrypt", /\Ascrypt:\d+:\d+:\d+\$[A-Za-z0-9]{1,64}\$[0-9a-f]{64,256}\z/},
          ]
        end

        class_getter json_key : Regex { Utf8.tolerant(/"([\w.\-]{1,64})"\s*:\s*\z/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return unless ctx.ct_low.try(&.includes?("json"))
          return unless text = ctx.body_text
          PasswordHashExposed.candidates.each do |candidate|
            text.scan(candidate) do |m|
              raw = m[0]
              next unless family = family_of(raw.gsub("\\/", "/"))
              next if ctx.request_body_text.try(&.includes?(raw))
              acc << Detection.new("password_hash_exposed", Category::INFOLEAK, ctx.host, ctx.url,
                "Password hash returned in a response", Store::Severity::Medium,
                "#{family} in #{key_before(text, m.byte_begin(0))}", ctx.fid)
              return
            end
          end
        end

        private def family_of(value : String) : String?
          PasswordHashExposed.families.find { |(_, rx)| rx.matches?(value) }.try(&.[0])
        end

        # The JSON key the value belongs to, read from the bytes just before its opening quote.
        private def key_before(text : String, quote_end : Int32) : String
          from = {quote_end - 1 - 96, 0}.max
          head = text.byte_slice(from, quote_end - 1 - from)
          (m = PasswordHashExposed.json_key.match(head)) ? %("#{m[1]}") : "a JSON array"
        end
      end
    end
  end
end
