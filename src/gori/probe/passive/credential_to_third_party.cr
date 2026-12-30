require "base64"
require "compress/gzip"
require "uri"
require "./rule"
require "./account_step"
require "./jwt"
require "./jwt_expired_accepted"
require "./secret_in_url"
require "./secrets"
require "./site"
require "../../jwt"

module Gori
  module Probe
    module Passive
      # A page that tells somebody else's service a credential of its own (category "infoleak"). Three ways:
      #
      #   * the address of the page, with a token in it, in the body of a report to analytics, error tracking
      #     or support chat: `"$current_url":"https://acme.test/reset?token=…"`. The reader of those reports
      #     can take the account over, as GitHub's bounty programme once paid for. `secret_in_url` covers the
      #     same in the query of a beacon (`dl=`), and `secret_in_referer` in the `Referer`. An address to come
      #     back to (`return_url`, `RelayState`) is handed over on purpose, to a payment or a sign-in;
      #   * a JWT that the page's own site issued or that is meant for it, sent to one of the services in
      #     `OUTSIDERS`, which have no use for it: an HTTP client that adds `Authorization` to every call, an
      #     error report with the request in it. Not asked of any other host, since an application's own API
      #     often has another domain;
      #   * the secret key of a provider (Stripe, OpenAI, SendGrid) in a header of a call the page makes. The
      #     key is in every visitor's hands, unless this visitor typed it in themselves. A token that is one
      #     person's (GitHub, Linear, DigitalOcean) belongs to the visitor as a rule, so it is left out.
      #
      # The finding is on the host that received it. Evidence names the kind and the page's host.
      class CredentialToThirdParty < Rule
        def info : RuleInfo
          RuleInfo.new("credential_to_third_party", "Credential sent to a third party",
            "Flags a page URL with a token, the site's own JWT, or a provider's secret key in a request a page sends to another site.",
            Category::INFOLEAK)
        end

        # Services that measure, record or serve for a site and never check its tokens, by the end of
        # their host.
        OUTSIDERS = {"google-analytics.com", "analytics.google.com", "googletagmanager.com", "doubleclick.net", "segment.io", "segment.com",
                     "mixpanel.com", "amplitude.com", "posthog.com", "heapanalytics.com", "hotjar.com", "hotjar.io", "fullstory.com",
                     "clarity.ms", "mouseflow.com", "logrocket.io", "logrocket.com", "lr-ingest.io", "lr-in.com", "smartlook.com",
                     "sentry.io", "bugsnag.com", "rollbar.com", "datadoghq.com", "datadoghq.eu", "browser-intake-datadoghq.com",
                     "nr-data.net", "newrelic.com", "raygun.io", "trackjs.com", "honeybadger.io",
                     "facebook.com", "facebook.net", "tiktok.com", "linkedin.com", "bing.com", "pinterest.com", "snapchat.com", "criteo.com",
                     "hubspot.com", "hs-analytics.net", "matomo.cloud", "plausible.io", "appcues.com", "optimizely.com",
                     "launchdarkly.com", "klaviyo.com", "cloudinary.com", "jsdelivr.net", "unpkg.com", "cdnjs.cloudflare.com",
                     "ipify.org", "ipapi.co", "ipinfo.io", "ip-api.com", "maps.googleapis.com", "fonts.googleapis.com", "api.mapbox.com"}

        def self.outsider?(host : String) : Bool
          host = host.downcase
          OUTSIDERS.any? { |name| host.ends_with?(name) && (host.size == name.size || host[-name.size - 1] == '.') }
        end

        # An absolute URL inside a report, once its escapes are gone.
        class_getter link : Regex { Utf8.tolerant(/https?:\/\/[^\s"'<>\\`^{|}]{8,2048}+/i) }
        class_getter worth : Regex { Utf8.tolerant(/:(?:\\*+(?:\/|u002[fF])){2}|eyJ/) }
        class_getter field : Regex { Utf8.tolerant(/\A[\w.\-\[\]%]{1,64}=/) }
        class_getter slash : Regex { Utf8.tolerant(/\\++(?:\/|u002[fF])/) }
        class_getter ampersand : Regex { Utf8.tolerant(/\\++u0026/) }
        class_getter escaped : Regex { Utf8.tolerant(/"https?%3a%2f%2f[^"\\]++"/i) }
        # Words with dashes between them, the title of an article.
        class_getter slug : Regex { /\A(?=[\d\-_]*[a-z])(?:[a-z]+|\d+)(?:[\-_](?:[a-z]+|\d+)){2,}\z/ }
        class_getter base64 : Regex { Utf8.tolerant(/\A(?:eyJ|W3s)[A-Za-z0-9+\/_\-]{16,}+={0,2}\z/) }
        # A last segment that may be a token: long, and with digits in it.
        class_getter token : Regex { /\A(?=[^\d]*\d)[A-Za-z0-9_\-.~]{20,}\z/ }

        # A page gets these for its visitor, by signing them in there or by asking for them: each is issued to
        # a person and acts as that person.
        class_getter personal : Regex { /\A(?:GitHub|GitLab|npm|JWT|Linear|Supabase access|DigitalOcean|Atlassian|Docker Hub|New Relic user|Postman|PyPI|Terraform Cloud)/ }

        # The name of a field for an address to come back to, in lower case without `_` and `-`:
        # `merchantReturnUrl`, `success_url`, `next`. Not `errorUrl`, the page that an error was on.
        class_getter back : Regex { /(?:return|redirect|callback|success|cancel|notif(?:y|ication)|webhook|postback)(?:to|back|page)?(?:ur[li]|link|path|address|endpoint)?\]?\z|\A(?:back|next|continue|relaystate)(?:to)?(?:ur[li])?\z|\A(?:done|finish|complete|result|fail(?:ure|ed)?|approval?|confirm(?:ation)?)ur[li]\z/ }
        # The name that stands right before a string of a JSON, which may be a string itself.
        class_getter member : Regex { Utf8.tolerant(/([\w.\-]{1,64})\\*+"\s{0,4}:\s{0,4}\\*+"?\z/) }

        MAX_BODY  = Context::BODY_CAP
        MAX_LINKS = 64
        MAX_JWTS  =  4

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless page = Site.sender(ctx)
          text = report(ctx)
          if text && (label = linked(ctx, text, page))
            add(ctx, acc, "Page address with a token sent to another site", "#{label} in a URL of #{page}")
          end
          own_jwt(ctx, text, page).try do |place|
            add(ctx, acc, "Site's own JWT sent to another site", "JWT of #{page} in #{place}")
          end
          provider_key(ctx).try do |(provider, name)|
            add(ctx, acc, "Provider secret key sent by a page", "#{provider} in #{name}")
          end
        end

        private def add(ctx : Context, acc : Array(Detection), title : String, evidence : String) : Nil
          acc << Detection.new("credential_to_third_party", Category::INFOLEAK, ctx.host, ctx.url, title,
            Store::Severity::Medium, evidence_text(evidence, 160), ctx.fid)
        end

        # --- the body of a report -----------------------------------------------------------------

        # The body as text without its escapes, nil when no address or token can be in it.
        private def report(ctx : Context) : String?
          return if (body = ctx.detail.request_body).nil? || body.size < 24
          text = zipped(body) || ctx.request_body_text || return
          text = form(text) || unescaped(text)
          return unless CredentialToThirdParty.worth.matches?(text)
          return text unless text.includes?('\\')
          text.gsub(CredentialToThirdParty.slash, "/").gsub(CredentialToThirdParty.ampersand, "&")
        end

        # A form, one field a line: the next field is not a parameter of the address in this one. A field may be
        # a report in Base64 (`data=eyJ…`), as Mixpanel and older PostHog scripts write it.
        private def form(text : String) : String?
          return unless CredentialToThirdParty.field.matches?(text)
          text.split('&').join('\n') do |pair|
            name, _, value = pair.partition('=')
            next "" if back?(URI.decode(name).scrub)
            value = URI.decode_www_form(value) rescue next pair
            packed = value.tr(" ", "+")
            CredentialToThirdParty.base64.matches?(packed) ? unpacked(packed) || value : value
          end.scrub
        end

        # With the addresses that JSON holds percent-encoded behind it, each string by itself.
        private def unescaped(text : String) : String
          String.build do |io|
            io << text
            text.scan(CredentialToThirdParty.escaped) { |m| io << '\n' << URI.decode(m[0]).scrub unless handed_over?(text, m.byte_begin + 1) }
          end
        end

        # PostHog's script zips its reports and says so in the query only.
        private def zipped(body : Bytes) : String?
          return unless body[0] == 0x1f && body[1] == 0x8b
          plain = IO::Memory.new
          Compress::Gzip::Reader.open(IO::Memory.new(body)) { |gzip| IO.copy(gzip, plain, MAX_BODY) }
          Utf8.text(plain.to_slice)
        rescue IO::Error | Compress::Gzip::Error | Compress::Deflate::Error
          nil
        end

        private def unpacked(value : String) : String?
          Utf8.text(Base64.decode(value))
        rescue Base64::Error
          nil
        end

        private def linked(ctx : Context, text : String, page : String) : String?
          site = Site.of(page)
          left = MAX_LINKS
          seen = Set(String).new
          text.scan(CredentialToThirdParty.link) do |m|
            next if seen.includes?(m[0]) || !(host = Site.host(m[0])) || Site.of(host) != site
            # Of the page's own site: a report may list a hundred scripts of others before the page.
            return if (left -= 1) < 0
            found = routes(m[0]).compact_map { |url| credential(ctx, url) }.first?
            return found if found && !handed_over?(text, m.byte_begin)
            # One that was handed over may stand once more, under another name.
            seen << m[0] unless found
          end
          nil
        end

        # Is the string that opens at `at` the value of a member that names an address to come back to?
        private def handed_over?(text : String, at : Int32) : Bool
          from = {at - 96, 0}.max
          CredentialToThirdParty.member.match(text.byte_slice(from, at - from).scrub).try { |m| back?(m[1]) } || false
        end

        private def back?(name : String) : Bool
          CredentialToThirdParty.back.matches?(name.downcase.delete("_\\-"))
        end

        # `url`, and the address that a script routes by in its fragment: `/#/reset?token=…`.
        private def routes(url : String) : Array(String)
          page, _, route = url.partition('#')
          return [url] unless route.starts_with?('/') || route.starts_with?("!/")
          origin = page.split('/', 4).first(3).join('/')
          [page, "#{origin}#{route.lchop('!')}"]
        end

        # What the address gives away: a parameter that holds a credential, or a token at the end of a path that
        # is a step for one.
        private def credential(ctx : Context, url : String) : String?
          if (found = SecretInUrl.new.credential_in(ctx, url)) && !counter?(url, found[0])
            return "#{found[0]} (parameter)"
          end
          address, _, query = url.partition(/[?#]/)
          path = "/#{address.split('/', 4)[3]?}".rstrip('/')
          before, _, last = path.rpartition('/')
          step = AccountStep.of_path(before)
          return "token of #{step[1]}" if token?(last) && step[0] >= AccountStep::Kind::Strong
          step = AccountStep.of_path(path)
          named = query.split('&').find do |pair|
            name, _, value = pair.partition('=')
            token?(value) && AccountStep.token_name?(name, step[0])
          end
          "#{named.partition('=')[0]} of #{step[1]}" if named && step[0] >= AccountStep::Kind::Strong
        end

        private def token?(value : String) : Bool
          CredentialToThirdParty.token.matches?(value) && !CredentialToThirdParty.slug.matches?(value)
        end

        # `sessionId=824174986`: a visit's number, as feature flags and analytics count them. A short value is no
        # token either, though it may be a password.
        private def counter?(url : String, name : String) : Bool
          return false if SecretInUrl.password_name?(SecretInUrl.normalize(name))
          url.split(/[?&#]/).any? { |pair| pair.partition('=')[0] == name && pair.partition('=')[2].matches?(/\A(?:\d{0,15}|.{0,7})\z/) }
        end

        # --- the site's own token -----------------------------------------------------------------

        private def own_jwt(ctx : Context, text : String?, page : String) : String?
          return unless CredentialToThirdParty.outsider?(ctx.host)
          site = Site.of(page)
          left = MAX_JWTS
          JwtWeaknesses.each_request_token(ctx.req.headers) do |place, token|
            return if (left -= 1) < 0
            return place if issued_by?(token, site) || own_user?(place, token)
          end
          return unless text
          left = MAX_JWTS
          text.scan(Gori::Jwt::SCAN_RE) do |m|
            return if (left -= 1) < 0
            return "the body" if issued_by?(m[0], site)
          end
          nil
        end

        USER_CLAIMS = {"email", "username", "user_name", "preferred_username", "user_id", "userId", "uid", "id", "sub"}

        # A token that names a user and nobody who issued it is what an application signs for its own API. A
        # service that takes one of its own knows it by the issuer, or gets it in another header.
        private def own_user?(place : String, token : String) : Bool
          return false unless place == "Authorization" && (claims = JwtExpiredAccepted.claims(token))
          {"iss", "aud", "azp", "scope"}.none? { |name| claims.has_key?(name) } && USER_CLAIMS.any? { |name| claims.has_key?(name) }
        end

        # Issued by the page's site, or for it.
        private def issued_by?(token : String, site : String) : Bool
          return false unless claims = JwtExpiredAccepted.claims(token)
          names = [claims["iss"]?.try(&.as_s?)]
          claims["aud"]?.try { |aud| (aud.as_a? || [aud]).first(8).each { |item| names << item.as_s? } }
          names.compact.any? do |name|
            host = Site.host(name) || name
            host.includes?('.') && Site.of(host) == site
          end
        end

        # --- a provider's key ---------------------------------------------------------------------

        # What the key is and the header it is in.
        private def provider_key(ctx : Context) : {String, String}?
          return unless ctx.sent_by_page?
          ctx.req.headers.each do |header|
            next if header.value.bytesize < 20 || !Context.credential_header.matches?(Utf8.subject(header.name))
            value = Utf8.subject(header.value)
            if value[0, 6].compare("Basic ", case_insensitive: true) == 0
              value = Utf8.text(Base64.decode(value[6..])) rescue next
            end
            label = Secrets.patterns.find { |(pattern, _, _, _)| Secrets.leaked?(pattern, nil, value) }.try(&.[1])
            return {label, header.name} if label && !label.starts_with?(CredentialToThirdParty.personal)
          end
          nil
        end
      end
    end
  end
end
