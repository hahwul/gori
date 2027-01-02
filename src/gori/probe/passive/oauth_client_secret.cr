require "base64"
require "uri"
require "./rule"
require "./secrets"
require "./json_objects"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # An OAuth client secret that anyone with the page can read (category "infoleak"). The secret is
      # what tells the authorization server that the APPLICATION is asking. Shipped to the browser it
      # tells nobody: an attacker exchanges a stolen code with it, or asks for an app-only token under
      # the client's own rights. A page has no place to keep one, so it should be a public client with
      # PKCE (RFC 6749 §2.1, RFC 9700 §2.1.1).
      #
      # Two places show it:
      #   * a literal `client_secret` in a script or a page, or in a settings file served to a caller
      #     with no identity. An answer to a signed-in user may be a developer console showing them
      #     their own app: JSON is left out then, and a page is Low;
      #   * a token request a browser's page sent with the secret in the form, the JSON or the Basic
      #     header, and the server took. High for `grant_type=client_credentials`, where the secret
      #     alone buys the token.
      #
      # Several payment and AI services name a per-transaction value `client_secret` and mean it for
      # the page: Stripe's `pi_…_secret_…`, a JWT, OpenAI's `ek_…` and `ck_…`. Those are left out. So is a secret
      # with a format of its own (`GOCSPX-…`), which `secret_in_body` reports.
      class OAuthClientSecret < Rule
        def info : RuleInfo
          RuleInfo.new("oauth_client_secret", "OAuth client secret exposed to the browser",
            "Flags an OAuth client_secret in a page, script or public settings file, or sent by a browser in a token request.",
            Category::INFOLEAK)
        end

        # The name, whatever the writer's case. The lookbehind keeps PCRE on the rarer end of it. Most
        # scripts do not hold it, and one scan says so for all the forms below.
        class_getter named : Regex { Utf8.tolerant(/(?:ecret|ECRET)(?<=(?i:client.secret)|(?i:clientsecret))/) }

        # The name and the literal it is given.
        class_getter literal : Regex do
          Utf8.tolerant(/(?:ecret|ECRET)(?<=(?i:client.secret)|(?i:clientsecret))\\?["']?\s{0,8}[:=]\s{0,8}\\?["'`]([^"'`\\\s]{16,200})\\?["'`]/)
        end

        # How a script builds the token request itself: `form.append("client_secret", "…")`, and the pair
        # inside a string. The second is read in scripts only, since every OAuth guide prints it.
        class_getter appended : Regex { Utf8.tolerant(/\.(?:append|set)\(\s{0,8}["'`]client_secret["'`]\s{0,8},\s{0,8}["'`]([^"'`\\\s]{16,200})["'`]/) }
        class_getter paired : Regex { Utf8.tolerant(/client_secret=([A-Za-z0-9_\-.~%]{16,200})(?=["'`&\\])/) }

        # Names joined by dots or dashes: a form's label, an element's id.
        class_getter label : Regex { /\A(?:[A-Za-z]+\d?[._\-])+[A-Za-z]+\d?\z/ }
        # The secrets RFC 6749, RFC 7591 and OpenID Connect Registration print.
        EXAMPLES = Set{"7Fjfp0ZBr1KtDRbnfVdmIw", "cf136dc3c1fc93f31185e5885805d", "ZJYCqe3GGRvdrudKyZS0XhGv_Z45DuKhCUk0gBR1vZk"}

        # A secret is random: digits and letters, and no words of a placeholder.
        class_getter secret_value : Regex { /\A(?=[^\d]*\d)(?=[^A-Za-z]*[A-Za-z])[A-Za-z0-9_\-.~+\/=!@#$%^&*]{16,200}\z/ }
        # A value made for the page, one with its own entry in `Secrets`, and a slot for one.
        class_getter meant : Regex { /_secret_|\A(?:eyJ|ek_|pi_|seti_|polar_c_|ck_|cs_(?:live|test)_|GOCSPX-|\$|%|https?:|process\.env|import\.meta)|\{\{|\}\}|client.?secret|secret_?(?:field|label|input|text)|\A(?:test|dummy|sample|fake|demo)/i }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          if found = sent(ctx)
            emit(ctx, acc, "OAuth client secret sent by the browser", found[1], found[0])
          elsif (resp = ctx.response) && (200..299).includes?(resp.status) && served?(ctx)
            check_served(ctx, acc)
          end
        end

        private def check_served(ctx : Context, acc : Array(Detection)) : Nil
          return unless text = ctx.long_script_text || ctx.client_body_text || ctx.body_text
          return unless ctx.sieve.may?(OAuthClientSecret.named) && OAuthClientSecret.named.matches?(text)
          return if ctx.json_answer? && JsonObjects.described.matches?(text)
          return unless held?(ctx, text)
          emit(ctx, acc, "OAuth client secret in client-side code",
            ctx.html? && !ctx.anonymous? ? Store::Severity::Low : Store::Severity::Medium, "client_secret in #{place(ctx)}")
        end

        private def held?(ctx : Context, text : String) : Bool
          holds?(text, OAuthClientSecret.literal) || holds?(text, OAuthClientSecret.appended) ||
            (ctx.js? && holds?(text, OAuthClientSecret.paired)) || held_escaped?(ctx, text)
        end

        # In the JSON of an attribute, or of a string that escapes its quotes (`'{\u0022clientSecret\u0022:…'`).
        private def held_escaped?(ctx : Context, text : String) : Bool
          return true if ctx.attribute_json.try { |given| holds?(given, OAuthClientSecret.literal) }
          text.matches?(BodyLeaks.escaped_quote) && holds?(BodyLeaks.unescaped(text, own_quotes: false), OAuthClientSecret.literal)
        end

        private def place(ctx : Context) : String
          return "a script" if ctx.js?
          ctx.html? ? "a page" : "a settings file"
        end

        private def holds?(text : String, form : Regex) : Bool
          text.scan(form) { |m| return true if OAuthClientSecret.random_secret?(m[1]) && !OAuthClientSecret.command?(text, m.byte_begin) && !front_end_key?(text, m.byte_begin) }
          false
        end

        # Unleash, a service of feature flags, calls the key of its front-end proxy a client secret. It is
        # made for the page, and stands beside the proxy's address.
        class_getter unleash : Regex { Utf8.tolerant(/unleash[^{}]{0,8}\{[^{}]*\z/i) }

        private def front_end_key?(text : String, at : Int32) : Bool
          from = Math.max(0, at - 200)
          OAuthClientSecret.unleash.matches?(text.byte_slice(from, at - from).scrub)
        end

        # The page of a guide is a script too when Docusaurus or MDX built it, and prints a command line or a
        # block of code: `<pre><code class="language-js">`, Markdown's own fence.
        class_getter command : Regex { Utf8.tolerant(/\bcurl\b|--data|\s-d\s|(?:\blanguage-(?:jsx?|tsx?|javascript|typescript|json[5c]?|bash|sh|shell(?:-session)?|powershell|zsh|console|py|rb|cpp|dart|hcl|markup|none|plain|curl|python|php|ruby|java|kotlin|go|golang|rust|csharp|swift|ya?ml|toml|ini|env|dotenv|properties|https?|html|xml|sql|graphql|diff|text|txt|plaintext)(?![\w\-])|```[a-z]{1,12}\b|<code\b)(?!.*(?:<\/code|<script|```))/m) }

        def self.command?(text : String, at : Int32) : Bool
          from = Math.max(0, at - 300)
          command.matches?(text.byte_slice(from, at - from).scrub)
        end

        private def emit(ctx : Context, acc : Array(Detection), title : String, severity : Store::Severity, evidence : String) : Nil
          acc << Detection.new("oauth_client_secret", Category::INFOLEAK, ctx.host, ctx.url, title, severity, evidence, ctx.fid)
        end

        private def served?(ctx : Context) : Bool
          return ctx.req.method == "GET" && ctx.anonymous? if ctx.json_answer? && !ctx.html?
          ctx.html? || ctx.js?
        end

        def self.random_secret?(value : String) : Bool
          secret_value.matches?(value) && !meant.matches?(value) && !Secrets.placeholder?(value) &&
            !label.matches?(value) && !EXAMPLES.includes?(value)
        end

        # A token request from a page that the server answered, and what the secret came in.
        private def sent(ctx : Context) : {String, Store::Severity}?
          return unless ctx.req.method == "POST" && ctx.sent_by_page? && (resp = ctx.response) && resp.status < 400
          return unless (body = ctx.request_body_text) && OAuthClientSecret.grant.matches?(body) && !explorer?(ctx)
          return unless (grant = field(body, "grant_type")) && (place = secret_place(ctx, body))
          {"grant_type=#{evidence_text(grant)} with the client secret in #{place}",
           grant == "client_credentials" ? Store::Severity::High : Store::Severity::Medium}
        end

        class_getter grant : Regex { Utf8.tolerant(/grant_type/) }

        # The page of an API explorer sends the secret its user typed into it.
        class_getter explorer : Regex { /\/(?:swagger|api-?docs?|redoc|docs|graphiql|playground|scalar)(?:[\/\-_.?#]|\z)/i }

        private def explorer?(ctx : Context) : Bool
          ctx.req.headers.get?("Referer").try { |from| OAuthClientSecret.explorer.matches?(Utf8.subject(from)) } || false
        end

        # The server took it, so it is a secret whatever it looks like.
        private def secret_place(ctx : Context, body : String) : String?
          return "the body" if real?(field(body, "client_secret"))
          "the Basic header" if basic_secret?(ctx, body)
        end

        private def real?(value : String?) : Bool
          !value.nil? && !value.strip.downcase.in?("", "undefined", "null", "none")
        end

        # The value of `name` in a form or a JSON object, nil when it is empty.
        private def field(body : String, name : String) : String?
          if body.lstrip.starts_with?('{')
            body.match(/"#{name}"\s*:\s*"([^"\\]{1,2048})"/).try(&.[1])
          else
            body.split('&').find(&.starts_with?("#{name}=")).try { |pair| URI.decode_www_form(pair.partition('=')[2]).scrub.presence }
          end
        end

        # `client:secret`. A public client leaves the second half empty. The log-in of a staging site in
        # front of the application is another user than the client the body names, or stands beside a
        # proof by PKCE that names none.
        private def basic_secret?(ctx : Context, body : String) : Bool
          value = ctx.req.headers.get?("Authorization").try(&.strip) || return false
          return false unless value.size > 6 && value[0, 6].compare("Basic ", case_insensitive: true) == 0
          user, _, secret = Base64.decode_string(value[6..].strip).partition(':')
          return false unless real?(secret)
          client = field(body, "client_id") || return field(body, "code_verifier").nil?
          client == user || client == URI.decode_www_form(user)
        rescue Base64::Error
          false
        end
      end
    end
  end
end
