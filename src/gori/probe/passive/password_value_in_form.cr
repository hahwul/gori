require "html"
require "json"
require "uri"
require "./rule"
require "./auth_secret_in_response"
require "./cleartext_credentials"
require "./markup"
require "./secrets"
require "./secret_in_url"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # A page that fills a password field in for the visitor (category "infoleak"):
      # `<input type="password" name="smtp_pass" value="…">`. The browser shows dots, and the page's source,
      # any script on it and every cache on the way have the password. Settings pages do it with the
      # secrets of other systems (SMTP, LDAP, a payment provider), where one low account that can open the
      # page takes them all.
      #
      # Medium. Low when the request had just sent the same value: a form shown again after a mistake.
      #
      # A mask (`********`), a slot of a template and a label that stands in for a placeholder
      # (`value="Password"`) are no password. Evidence is the field's name.
      class PasswordValueInForm < Rule
        def info : RuleInfo
          RuleInfo.new("password_value_in_form", "Password printed in a form field",
            "Flags an <input type=\"password\"> whose value attribute holds a real value, readable in the page source.",
            Category::INFOLEAK)
        end

        # Bounded inside quotes and in how many there are: a page can open a quote and never close it.
        class_getter input : Regex { Utf8.tolerant(/<input(?=[\s\/])((?:[^"'<>]++|"[^"]{0,4096}+"|'[^']{0,4096}+'){1,128}+)>/i) }
        class_getter attribute : Regex { Utf8.tolerant(/([^\s"'<>\/=]++)(?:\s*+=\s*+(?:"([^"]*+)"|'([^']*+)'|([^\s"'<>]++)))?/) }
        class_getter kind : Regex { Utf8.tolerant(/type\s{0,8}=\s{0,8}["']?\s{0,8}password/i) }

        # The same sign all along: `********`, `* * * *`; and part of the value behind one: `••••1234`, `sk-...abcd`.
        class_getter one_sign : Regex { Utf8.tolerant(/\A(.)\1*+\z/) }
        class_getter mask : Regex { Utf8.tolerant(/\*{3}|[•●…]|\.{3}|x{4}/i) }
        # Written by a page's code, not by a user, or sealed by it (Jasypt's `ENC(…)`, Spring's `{cipher}…`).
        class_getter slot : Regex { Utf8.tolerant(/\{\{|\}\}|[$#@]\{|<[%?]|\[\[|\A(?:%%?[\w.]+%%?|enc(?:rypted)?[(\[].*[)\]]|@\(?[A-Za-z]\w*(?:\.\w+)+\)?|\$\w*(?:pass|pw)\w*|__\w+__|\{(?:aes|cipher)\}.*)\z/i) }
        # What a page says instead of a password, without spaces and signs.
        class_getter note : Regex { Utf8.tolerant(/\A(?:(?:password)?(?:is|not|no|un)?(?:changed?|modified|shown|hidden|masked|redacted|set|configured|saved|stored)(?:password)?|(?:do_?nt|donot)change(?:me)?|fake(?:password)?|placeholder|dummy|pin(?:code)?|passcode|passphrase|(?:secret|api|access)key|password(?:again|here|confirm(?:ation)?)|leave(?:blank|empty|unchanged)|keep(?:password|current|existing|unchanged)|(?:please)?(?:enter|type|insert|your|ihr|dein|neues|votre|nouveau|nueva|tu|su|the|a|new|current|old|confirm|repeat|retype|re-?enter|verify|create|choose|login|user|admin){1,3}(?:password|passwort|kennwort|motdepasse|contraseña|clave|passcode|pin)|.{0,16}(?:비밀번호|암호|密码|密碼|パスワード).{0,4}(?:입력|输入|輸入|入力).{0,12}|(?:请|請)?(?:输入|輸入).{0,6}(?:密码|密碼))\z/i) }
        # "Password" in the languages forms are written in, where `PlainPassword::WORDS` has no word.
        LABELS = Set{"contraseña", "clave", "parola", "пароль", "비밀번호", "암호", "パスワード", "密码", "密碼", "hasło", "haslo", "wachtwoord",
                     "lösenord", "losenord", "passord", "adgangskode", "kodeord", "salasana", "heslo", "jelszó", "jelszo", "şifre", "sifre",
                     "senha", "palavrapasse", "mậtkhẩu", "matkhau", "katasandi", "รหัสผ่าน", "كلمةالمرور", "סיסמה", "κωδικός"}

        MAX_FIELDS  = 64
        MAX_REPORTS =  4

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless text = page(ctx)
          found = Set(String).new
          each_field(Passive.markup(text)) do |attributes|
            value = HTML.unescape(attributes["value"]? || "")
            next unless password?(value, attributes)
            name = evidence_text(attributes["name"]?.presence || attributes["id"]?.presence || "(no name)")
            report(ctx, acc, name, value) if found.add?(name)
            return if found.size >= MAX_REPORTS
          end
        end

        # A page with a password field in it.
        private def page(ctx : Context) : String?
          return unless (resp = ctx.response) && ctx.html? && (resp.status < 400 || resp.status.in?(400, 422))
          return unless (text = ctx.client_body_text) && CleartextCredentials.password_gate.matches?(text)
          text if PasswordValueInForm.kind.matches?(text)
        end

        # The attributes of every password field.
        private def each_field(html : String, & : Hash(String, String) ->) : Nil
          left = MAX_FIELDS
          html.scan(PasswordValueInForm.input) do |m|
            next unless PasswordValueInForm.kind.matches?(m[1])
            return if (left -= 1) < 0
            attributes = attributes(m[1])
            yield attributes if attributes["type"]?.try(&.strip.compare("password", case_insensitive: true)) == 0
          end
        end

        private def report(ctx : Context, acc : Array(Detection), name : String, value : String) : Nil
          echo = echoed?(ctx, value)
          acc << Detection.new("password_value_in_form", Category::INFOLEAK, ctx.host, ctx.url,
            echo ? "Submitted password printed back into the form" : "Password printed in a form field",
            echo ? Store::Severity::Low : Store::Severity::Medium, name, ctx.fid)
        end

        private def attributes(tag : String) : Hash(String, String)
          found = {} of String => String
          tag.scan(PasswordValueInForm.attribute) do |m|
            # The first of two counts, as in a browser.
            found[m[1].downcase] ||= m[2]? || m[3]? || m[4]? || ""
          end
          found
        end

        private def password?(value : String, attributes : Hash(String, String)) : Bool
          return false if value.size < 3 || value.size > 1024 || value.count(' ') > 1 && sentence?(value)
          return false if PasswordValueInForm.one_sign.matches?(value.delete(' ')) || PasswordValueInForm.mask.matches?(value) || PasswordValueInForm.slot.matches?(value)
          !SecretInUrl.no_value?(value.strip) && !label?(value, attributes)
        end

        # `Leave blank to keep`. A passphrase of words is lost with it.
        private def sentence?(value : String) : Bool
          value.each_char.none?(&.ascii_number?)
        end

        # Does the value only say what belongs here? The page's own code may show that too, when it clears the
        # field of it: `onfocus="if(this.value=='Kennwort')this.value=''"`.
        private def label?(value : String, attributes : Hash(String, String)) : Bool
          bare = letters(value)
          return true if bare.empty? || LABELS.includes?(bare) || AuthSecretInResponse::PlainPassword::WORDS.includes?(bare)
          return true if PasswordValueInForm.note.matches?(bare.gsub(/[^\p{L}\p{N}]++/, ""))
          return true if {"placeholder", "name", "id", "title", "aria-label"}.any? { |other| letters(attributes[other]? || "") == bare }
          attributes.any? do |name, code|
            name.starts_with?("on") && (code = HTML.unescape(code)) && (code.includes?("'#{value}'") || code.includes?("\"#{value}\""))
          end
        end

        private def letters(text : String) : String
          text.gsub(/(?:[\s:;=|*.,()\[\]<>_\-?'"\/]|[^\x00-\x7F\p{L}\p{N}\p{M}])++/, "").downcase
        end

        # Did the request hold this very value, as a parameter, a field or a JSON string?
        private def echoed?(ctx : Context, value : String) : Bool
          return true if ctx.query_pairs.any? { |(_, sent)| decoded(sent) == value }
          return false unless body = ctx.request_body_text
          return body.split('&').any? { |pair| decoded(pair.partition('=')[2]) == value } if Gori::MediaType.form_urlencoded?(ctx.req.headers.get?("Content-Type"))
          body.includes?(value.to_json) || body.includes?("\r\n\r\n#{value}\r\n")
        end

        private def decoded(text : String) : String
          text.includes?('%') || text.includes?('+') ? URI.decode_www_form(text).scrub : text
        rescue ArgumentError
          text
        end
      end
    end
  end
end
