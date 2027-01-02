require "uri"
require "socket"
require "./rule"
require "./markup"
require "./secrets"
require "./secret_in_url"
require "../../media_type"
require "../../saml"

module Gori
  module Probe
    module Passive
      # Credentials over cleartext `http://` (category "headers"), the shapes `Auth` does not
      # cover. `Auth` speaks for the `Authorization: Basic` / `WWW-Authenticate: Basic` header pair;
      # this rule speaks for the ordinary login form, which is how nearly every application actually
      # transmits a password:
      #   * a REQUEST over http:// whose body carries a password-shaped parameter with a real value
      #     — the password has already crossed the network in the clear (High);
      #   * a form POST that carries a cleartext SAML bearer assertion (High); and
      #   * a RESPONSE over http:// that renders a `<input type="password">` — the credentials have
      #     not been sent yet, but the form that will send them was itself delivered over a channel
      #     an attacker can rewrite, so neither the field nor its `action` can be trusted (Medium).
      #     This is the condition every current browser marks "Not secure" in the address bar.
      #
      # Not overlapping its neighbours by construction: a password in the QUERY string is
      # `secret_in_url` (which flags it on any scheme, because a URL leaks to logs and Referer
      # regardless of TLS), so only the request BODY is read here; and a form on an HTTPS page
      # POSTing to an `http://` action is `insecure_form_action`, which is the mirror case — a
      # secure page with an insecure destination, rather than an insecure page.
      class CleartextCredentials < Rule
        def info : RuleInfo
          RuleInfo.new("cleartext_credentials", "Cleartext credential submission",
            "Flags passwords and SAML bearer assertions submitted over http://, and password inputs served over http://.",
            Category::HEADERS)
        end

        # Credential names after normalisation that are not a password's (see `password_name?`):
        # the OAuth client secret is a credential by any other name. Kept to names whose ONLY
        # reading is a credential: `pin`, `otp` and `code` are left out because each has a common
        # non-credential meaning (a postcode field, a promo code) and this rule reports High.
        CREDENTIAL_NAMES = Set{
          "clientsecret", "secret", "apikey", "apisecret",
        }

        # Values that are a password field's NAME rather than its value — `showPassword=false`,
        # `remember_pwd=on`. A real password is none of these, and a form that ships UI state under
        # a password-ish name is otherwise a guaranteed High.
        NON_SECRET_VALUES = Secrets::PLACEHOLDER_VALUES

        # A JSON member whose NAME is credential-shaped, capturing the name and its non-empty
        # STRING value. The first arm covers suffixed password names; the rest mirror the exact
        # normalised names in CREDENTIAL_NAMES without making a broad `secret` suffix into a
        # false-positive magnet (`password_name?` then turns away `bypass`). An unquoted boolean
        # (`"showPassword": false`) never matches the `"…"` value; quoted UI-state values are
        # screened while the scan CONTINUES, so an earlier `"showPassword":"false"` cannot hide a
        # later real `"password":"…"` member.
        class_getter json_credential : Regex { Utf8.tolerant(/"([A-Za-z0-9_.\[\]-]*(?:pass(?:word|wd|phrase)?|pwd|pswd|pw)\d?|client[_-]?secret|secret|api[_-]?(?:key|secret))"\s*:\s*"((?:[^"\\]++|\\.)+)"/i) }

        # `<Password>hunter2</Password>`, and WS-Security's `<wsse:Password Type="…#PasswordText">`;
        # a `#PasswordDigest` is a hash with a nonce in it.
        class_getter xml_credential : Regex { Utf8.tolerant(/<(?:[\w.\-]{1,64}:)?([\w.\-]{0,64}(?:pass(?:word|wd|phrase)|pwd)\d?)(?:\s(?![^<>]*PasswordDigest)[^<>]*)?>(?:<!\[CDATA\[)?((?:[^<\]]|\](?!\]>)){1,256})(?:\]\]>)?<\//i) }

        # Who is signing in, in the JSON body that holds a bare `pw`.
        class_getter json_key : Regex { Utf8.tolerant(/"([A-Za-z0-9_.-]{1,40})"\s*:/) }

        # What a submit button says: words, or the `1` of `<button value=1>`.
        class_getter button_label : Regex { /\A(?:[A-Za-z]+(?: [A-Za-z]+)*|\d)\z/ }

        # `<input … type=password>`. The negative lookbehind is the same one the neighbouring HTML
        # scans use: without it a `data-type="password"` attribute matches, because `\b` treats the
        # hyphen as a boundary.
        class_getter password_input : Regex { Utf8.tolerant(/<input\b[^>]*(?<![-\w])type\s*=\s*["']?password\b/i) }
        # Cheap necessary-condition gate for it, a REGEX for the reason `body_leaks` documents at
        # length: PCRE2 memchr-skips a literal where `String#includes?` walks every offset, and
        # PASSWORD_INPUT itself opens on `<input`, which a form-heavy page carries everywhere.
        class_getter password_gate : Regex { Utf8.tolerant(/password/i) }

        class_getter password_tag_gate : Regex { Utf8.tolerant(/pass(?:w|p)|pwd/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.scheme == "http"
          # A loopback origin is "potentially trustworthy" to every browser (W3C Secure Contexts):
          # nothing leaves the machine, so there is no cleartext channel to observe. Flagging a
          # developer's own `http://localhost:3000` login form is pure noise, and the same
          # reasoning already excluded 127.0.0.1 from `body_leaks`' private-IP scan.
          return if loopback?(ctx.host)
          check_request(ctx, acc)
          check_response(ctx, acc)
        end

        # The password already went over the wire. High: this is a live secret an observer has,
        # not a hardening gap.
        private def check_request(ctx : Context, acc : Array(Detection)) : Nil
          body = ctx.request_body_text
          return if body.nil? || body.empty?
          ct = ctx.req.headers.get?("Content-Type").try(&.downcase) || ""
          body = pairs(ctx.multipart_fields) if Gori::MediaType.multipart?(ct)
          check_saml(ctx, body, acc) if ctx.req.method == "POST" && MediaType.essence(ct) == "application/x-www-form-urlencoded"
          sent = if json_body?(ct, body)
                   json_password(body)
                 elsif xml_body?(ct, body)
                   xml_password(body)
                 else
                   form_password(body)
                 end
          return if sent.nil?
          name, encrypted = sent
          acc << det(ctx, "cleartext_credentials",
            "Password #{"encrypted by the page " if encrypted}submitted in a request body over cleartext HTTP",
            encrypted ? Store::Severity::Low : Store::Severity::High, name)
        end

        # JSON by its label, or by its first byte when the label says nothing: `fetch` sends a string
        # body as `text/plain`, XMLHttpRequest code labels it a form, and some clients name no type at all.
        # A form's own `{` is `%7B`.
        private def json_body?(ct : String, body : String) : Bool
          return true if Gori::MediaType.json_document?(ct)
          unlabelled?(ct) && CleartextCredentials.json_start.matches?(body)
        end

        private def xml_body?(ct : String, body : String) : Bool
          (unlabelled?(ct) || ct.includes?("xml")) && body.lstrip.starts_with?('<')
        end

        class_getter json_start : Regex { Utf8.tolerant(/\A\s*+(?:\{|\[\s*+\{)/) }

        private def unlabelled?(ct : String) : Bool
          ct.empty? || MediaType.essence(ct).in?("text/plain", "application/x-www-form-urlencoded")
        end

        private def pairs(fields : Array({String, String})) : String
          fields.join('&') { |(name, value)| "#{URI.encode_www_form(name)}=#{URI.encode_www_form(value)}" }
        end

        private def check_saml(ctx : Context, body : String, acc : Array(Detection)) : Nil
          return unless ctx.row.state.complete?
          return if ctx.detail.request_body_truncated? || body.bytesize >= Context::BODY_CAP
          return unless Saml.form_post_bearer_response?(body)
          # A SAML target can contain credentials or identity data. Link the stored flow and
          # keep only its origin in the finding, just as the evidence omits the assertion.
          origin = Url.request_url(ctx.scheme, ctx.host, "/", ctx.row.port)
          acc << Detection.new("cleartext_saml_assertion", Category::HEADERS, ctx.host, origin,
            "SAML bearer assertion submitted over cleartext HTTP", Store::Severity::High,
            "SAMLResponse (HTTP-POST, bearer subject confirmation)", ctx.fid)
        end

        # The login page itself arrived over cleartext, so an on-path attacker can rewrite the form
        # before the user ever types into it. Medium: nothing has leaked yet.
        private def check_response(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.response
          return unless ctx.html? && ctx.sieve.may?(CleartextCredentials.password_gate)
          text = ctx.client_body_text
          return if text.nil? || !CleartextCredentials.password_gate.matches?(text)
          # HTML comments are not rendered; a documentation example must not look like a login form.
          return unless CleartextCredentials.password_input.matches?(Passive.without_comments(text))
          acc << det(ctx, "cleartext_password_form",
            "Password field served over cleartext HTTP", Store::Severity::Medium,
            "<input type=password>")
        end

        # The name of a password that was sent, and whether the page had encrypted it.
        alias Sent = {String, Bool}

        # The first form-encoded pair whose name is credential-shaped and whose value is a real
        # one; nil when there is none, and an encrypted one only when no other is. Parsed by hand rather than through `URI::Params` so a
        # malformed body (a stray `&&`, a pair with no `=`) is skipped rather than raising — the
        # request body is operator/target bytes, not something to be trusted into a parser.
        # Whether the body is a login's is asked once: a page can have the browser submit thousands of
        # `pw` pairs, and an answer for each read the whole body again.
        private def form_password(body : String) : Sent?
          login, encrypted = nil.as(Bool?), nil.as(Sent?)
          body.split('&').each do |pair|
            eq = pair.index('=')
            next if eq.nil? || eq == 0
            name = decode(pair[0...eq])
            next unless password_name?(name) || pw_suffix?(name)
            value = decode(pair[(eq + 1)..])
            next if value.empty? || no_password?(name, value)
            if bare_pw?(name) || !password_name?(name)
              login = form_login?(body) if login.nil?
              next unless login
            end
            return {safe_name(name), false} unless encrypted?(name, value)
            encrypted ||= {safe_name(name), true}
          end
          encrypted
        end

        private def no_password?(name : String, value : String) : Bool
          no_secret?(value) || button?(name, value) || private_post?(name, value)
        end

        # A board's `secret=secret` or `secret=Y`: only the writer may read the post.
        private def private_post?(name : String, value : String) : Bool
          name.compare("secret", case_insensitive: true) == 0 && (value.size < 4 || value.compare("secret", case_insensitive: true) == 0)
        end

        private def json_password(body : String) : Sent?
          login, encrypted = nil.as(Bool?), nil.as(Sent?)
          body.scan(CleartextCredentials.json_credential) do |m|
            # A quoted boolean-ish value (`"showPassword":"false"`) is UI state, not a
            # transmitted secret. Keep walking: a real password can be a later member.
            next if no_secret?(m[2])
            name = m[1]
            next if button?(name, m[2])
            suffixed = !password_name?(name) && pw_suffix?(name)
            if bare_pw?(name) || suffixed
              login = json_login?(body) if login.nil?
              next unless login
            end
            next unless suffixed || password_name?(name)
            return {safe_name(name), false} unless encrypted?(name, m[2])
            encrypted ||= {safe_name(name), true}
          end
          inline_password(body).try { |name| {name, false} } || encrypted
        end

        # The argument of a GraphQL field that is written into the query: `login(password:\"…\")`.
        class_getter inline_argument : Regex { Utf8.tolerant(/[(,\s](\w{0,40}(?:assword|asswd|wd|assphrase))\s*+:\s*+\\"((?:[^"\\]|\\\\.){1,256})\\"/) }

        # Any other text may quote a call.
        class_getter graphql_query : Regex { Utf8.tolerant(/"query"\s*+:\s*+"(?:\s|\\[nrt])*+(?:\{|(?:query|mutation|subscription)\b)/) }

        private def inline_password(body : String) : String?
          return unless CleartextCredentials.graphql_query.matches?(body)
          body.scan(CleartextCredentials.inline_argument) do |m|
            return safe_name(m[1]) if password_name?(m[1]) && !no_secret?(m[2])
          end
          nil
        end

        # A method that WordPress and other blogs take with the user's name and password behind it.
        class_getter blog_method : Regex { Utf8.tolerant(/<methodName>\s*+((?:wp|metaWeblog|blogger|mt)\.\w{1,40})\s*+<\/methodName>[\s\S]*?<value>[\s\S]*?<value>/) }

        private def xml_password(body : String) : Sent?
          CleartextCredentials.blog_method.match(body).try { |m| return {safe_name(m[1]), false} unless m[1].starts_with?("mt.supported") }
          return unless CleartextCredentials.password_tag_gate.matches?(body)
          encrypted = nil
          body.scan(CleartextCredentials.xml_credential) do |m|
            next if m[2].blank? || no_secret?(m[2].strip) || !password_name?(m[1])
            return {safe_name(m[1]), false} unless encrypted?(m[1], m[2].strip)
            encrypted ||= {safe_name(m[1]), true}
          end
          encrypted
        end

        private def no_secret?(value : String) : Bool
          NON_SECRET_VALUES.includes?(value.downcase) || SecretInUrl.masked.matches?(value) || SecretInUrl.public_value?(value)
        end

        # What RSA makes of a password in the page (JSEncrypt, which many a Korean or Chinese site on http
        # signs in with): one block of 1024, 2048 or 4096 bits, in hex or Base64. A hash is shorter, and is
        # as good as the password. So is the block to whoever sends it again, or who gives the page a key of
        # his own on the way, so that it is Low and not nothing. A client secret is no password that a page
        # encrypts, and may be as long.
        CIPHER_SIZES = {128, 256, 512}
        class_getter hex : Regex { /\A[0-9a-fA-F]++\z/ }
        class_getter base64 : Regex { /\A[A-Za-z0-9+\/_\- ]++={0,2}\z/ }

        private def encrypted?(name : String, value : String) : Bool
          return false unless 171 <= value.bytesize <= 2100 # the longest, percent-encoded
          return false if CREDENTIAL_NAMES.includes?(bare_name(name))
          value = URI.decode_www_form(value, plus_to_space: false) if value.includes?('%')
          return CleartextCredentials.hex.matches?(Utf8.subject(value)) if CIPHER_SIZES.any? { |size| value.bytesize == size * 2 }
          bare = value.rstrip('=').bytesize
          CIPHER_SIZES.any? { |size| bare == (size * 4 + 2) // 3 } && CleartextCredentials.base64.matches?(Utf8.subject(value))
        end

        # `pw` alone is as often a width; beside a login name it is the password (`id=…&pw=…`).
        private def bare_pw?(name : String) : Bool
          name.compare("pw", case_insensitive: true) == 0
        end

        # `empPw`, `cust_pw`: a word of its own at the end, which once the case and the punctuation are gone
        # nothing tells from a name that only ends so. Beside a login name, for the same reason.
        class_getter pw_word : Regex { /(?:[a-z]P[wW]|[_\-.\[]pw)\]?\z/ }

        private def pw_suffix?(name : String) : Bool
          CleartextCredentials.pw_word.matches?(name) || name.ends_with?("_PW")
        end

        private def form_login?(body : String) : Bool
          body.split('&').any? { |pair| login_name?(pair.partition('=')[0]) }
        end

        private def json_login?(body : String) : Bool
          body.scan(CleartextCredentials.json_key) { |m| return true if login_name?(m[1]) }
          false
        end

        private def login_name?(name : String) : Bool
          name = SecretInUrl.normalize(name)
          SecretInUrl::LOGIN_NAMES.includes?(name) || SecretInUrl::LOGIN_IDS.includes?(name)
        end

        # `forgot_password=Send` is the button, not the password.
        private def button?(name : String, value : String) : Bool
          SecretInUrl.password_action.matches?(SecretInUrl.normalize(name)) &&
            CleartextCredentials.button_label.matches?(value)
        end

        # A parameter name reads as a credential once punctuation and case are dropped, so
        # `user[password]`, `login-password` and `newPassword` all normalise onto the same set.
        # The open-ended forms (`confirm_password`, Django's `new_password1`, WordPress' `pass1`)
        # are `SecretInUrl.password_name?`, so a query and a body read the same names.
        private def password_name?(name : String) : Bool
          norm = bare_name(name)
          return false if norm.empty?
          return true if CREDENTIAL_NAMES.includes?(norm)
          SecretInUrl.password_name?(norm)
        end

        private def bare_name(name : String) : String
          name.downcase.gsub(/[^a-z0-9]/, "")
        end

        private def decode(s : String) : String
          URI.decode_www_form(s).scrub
        rescue
          s.scrub
        end

        # The name lands in stored evidence and in the TUI: keep it printable and short. It is a
        # parameter name, so nothing real is lost — and it is the NAME, never the password.
        private def safe_name(name : String) : String
          cleaned = name.scrub.gsub(/[^\x20-\x7e]/, "")
          cleaned = cleaned[0, 48] if cleaned.size > 48
          cleaned.empty? ? "password" : cleaned
        end

        private def loopback?(host : String) : Bool
          h = host.downcase
          h == "localhost" || h == "::1" || h == "[::1]" ||
            h.ends_with?(".localhost") || Socket::IPAddress.valid_v4?(h) && h.starts_with?("127.")
        end

        private def det(ctx : Context, code : String, title : String,
                        sev : Store::Severity, evidence : String) : Detection
          Detection.new(code, Category::HEADERS, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
