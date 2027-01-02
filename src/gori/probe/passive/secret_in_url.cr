require "base64"
require "uri"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # Sensitive data carried in the query string (category "infoleak"): it leaks via logs,
      # browser history, and the Referer header. Names are matched NORMALIZED (lowercased with
      # '-'/'_' stripped) so hyphen/underscore/case variants collapse to one form, and a
      # JWT-shaped value under ANY name is flagged regardless of the name.
      class SecretInUrl < Rule
        def info : RuleInfo
          RuleInfo.new("secret_in_url", "Secrets in URL",
            "Flags credentials, tokens, and JWTs carried in the request URL, where they leak via logs, history, and Referer.",
            Category::INFOLEAK)
        end

        HIGH_PARAMS = Set{"token", "accesstoken", "refreshtoken", "idtoken", "authtoken",
                          "secret", "clientsecret", "secretkey", "password", "passwd", "pwd",
                          "pass", "passphrase",
                          "jwt", "apikey", "authorization", "bearer", "sessiontoken",
                          "privatetoken", "accesskey", "apitoken", "apisecret",
                          "appsecret", "consumersecret", # WooCommerce's `consumer_key=ck_…&consumer_secret=cs_…`
                          "xapikey", "xaccesstoken", "xauthtoken", "secretaccesskey"}
        # The token of a link sent by mail, which works once.
        LINK_TOKENS = Set{"resetpasswordtoken", "passwordresettoken", "resettoken", "confirmationtoken",
                          "invitationtoken", "unlocktoken", "emailtoken", "magictoken", "verificationtoken",
                          "emailverificationtoken", "activationtoken", "logintoken", "invitetoken", "verifytoken",
                          "confirmtoken", "passwordtoken", "tokenhash", "oobcode"}
        # Session identifiers, and the key of an Azure API Management or Azure Maps subscription.
        MED_PARAMS = Set{"session", "sessionid", "sid", "subscriptionkey", "ocpapimsubscriptionkey"} | LINK_TOKENS
        LOW_PARAMS = Set{"sig", "signature"} # signed-URL params (frequently intentional)
        # Names of the medium tier that also name something else (`auth_key=on`, a feed's number), so
        # only a value long enough to be a secret counts. Among them the token of a private feed,
        # GitLab's CI job, Matomo's API and Moodle's. Not `user_token`: a form's anti-CSRF field.
        LONG_PARAMS = Set{"authkey", "sessionkey", "ssotoken", "feedtoken", "jobtoken", "tokenauth", "wstoken",
                          "bearertoken", "sessid"}
        LONG_VALUE = 16

        # All three segments ≥6 chars: the old 1-char-signature tail (`[...]+`) matched dotted
        # non-JWT values like `eyJx.yy.z`. A real signed JWT's signature is far longer.
        #
        # The first is `{6}` and then `*`: PCRE walks to the end of a `{6,}` run again from each `eyJ`
        # in it, and a URL of `-eyJ` over and over took seconds. It does not for a `*`.
        class_getter jwt_value : Regex { /\beyJ[A-Za-z0-9_\-]{6}[A-Za-z0-9_\-]*\.[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}/ }

        # Name tiers in priority order (High > Medium > Low); the highest present wins. Built
        # once at load — was a fresh Hash literal allocated on every flow just to iterate it.
        TIERS = [
          {Store::Severity::High, HIGH_PARAMS},
          {Store::Severity::Medium, MED_PARAMS | LONG_PARAMS},
          {Store::Severity::Low, LOW_PARAMS},
        ]

        # Google Analytics' own `sid`, on the collect URL gtag calls: the time the visit started,
        # next to the property it reports to. It opens nothing.
        class_getter analytics_property : Regex { /\AG-[A-Z0-9]+\z/ }

        # The query of one request. Its names are looked up from maps built once: a page can send
        # the operator's browser to a URL of ten thousand `sid=` pairs, and a walk over the pairs for
        # each of them stalled the scan for seconds.
        private class Query
          getter pairs : Array({String, String})
          # Where the URL points, which is not the flow's host for a URL inside a parameter.
          getter host : String
          getter path : String
          # Each pair's name, normalized.
          getter norms : Array(String) { @pairs.map { |(name, _)| SecretInUrl.normalize(name) } }
          # The first value under each normalized name.
          getter values : Hash(String, String) do
            norms.each_with_index.with_object({} of String => String) { |(name, i), acc| acc[name] ||= @pairs[i][1] }
          end
          # What each segment of the path names, without an extension.
          getter files : Set(String) { @path.split('/').map(&.partition('.')[0]).to_set }
          getter? login : Bool { values.each_key.any? { |name| LOGIN_NAMES.includes?(name) } }
          getter? login_id : Bool { login? || values.each_key.any? { |name| LOGIN_IDS.includes?(name) } }
          getter? counter : Bool { SecretInUrl.counter.matches?(@host) }
          getter? address_search : Bool { SecretInUrl.address_search.matches?("#{@host}#{@path}") }

          def initialize(@pairs : Array({String, String}), @host : String, @path : String)
          end

          @public_file : Bool?
          @judged = 0
          @logins : String?
          @strangers : String?

          # The cookies of the request that are a login's by their name, one in a line.
          def logins(ctx : Context) : String
            @logins ||= cookies(ctx) { |pair| SecretInUrl.login_cookie.matches?(pair) }
          end

          # All but those with a tracker's name.
          def strangers(ctx : Context) : String
            @strangers ||= cookies(ctx) { |pair| !SecretInUrl.trackers_name.matches?(pair) }
          end

          private def cookies(ctx : Context, & : String -> Bool) : String
            ctx.req.headers.get_all("Cookie").flat_map(&.split(';').select { |pair| yield Utf8.subject(pair) }).join('\n')
          end

          # May one more value be looked for in the headers? A page can put thousands in one URL.
          def judge_one? : Bool
            (@judged += 1) <= JUDGED_MAX
          end

          JUDGED_MAX = 16

          # Is what the flow of this query brought a picture or a recording that the server lets every cache keep?
          # Whatever its `token` is, the file is not for one visitor only. A document may be, and `public, max-age=0` is
          # what Express says of any file.
          def public_file?(ctx : Context) : Bool
            known = @public_file
            return known unless known.nil?
            @public_file = !!ctx.row.status.try { |status| 200 <= status < 300 } && kept_by_all?(ctx.cache_control) &&
                           SecretInUrl.media_file.matches?(@path) && !SecretInUrl.document.matches?(@path)
          end

          private def kept_by_all?(parts : Array(String)) : Bool
            return false unless CacheControl.directive?(parts, "public")
            return false if {"private", "no-store", "no-cache"}.any? { |name| CacheControl.directive?(parts, name) }
            (CacheControl.int(parts, "s-maxage") || CacheControl.int(parts, "max-age") || 0) > 0
          end

          def named?(*names : String) : Bool
            names.all? { |name| values.has_key?(name) }
          end
        end

        # What stands beside a `pass` that is a password. On its own the word is as often a ticket
        # (`?pass=weekend`) or a render pass (`?pass=2`).
        LOGIN_NAMES = Set{"user", "username", "usr", "uname", "login", "loginname", "email", "mail", "account",
                          "uid", "userid"}
        # What stands beside a `pw`, which is otherwise a page's width: `id=…&pw=…` is how a Korean
        # login form spells itself.
        LOGIN_IDS = Set{"id", "loginid", "memid", "memberid", "mbid", "usrid", "empno", "empid", "custid", "custno", "mngrid", "mgrid",
                        "adminid", "admid", "staffid", "stdid", "stdno", "sabun", "mbrid", "acctid"}

        private def analytics_sid?(query : Query, value : String) : Bool
          return true if value.size == 10 && value.each_char.all?(&.ascii_number?) &&
                         query.values["tid"]?.try { |v| SecretInUrl.analytics_property.matches?(v) }
          # Microsoft Ads (`bat.bing.com/action/0?ti=…&Ver=2&mid=…&sid=…`), the Snowplow tracker
          # (`/i?e=pv&tv=js-3…&duid=…&sid=…`), Statsig's SDK (`/v1/rgstr?k=client-…&st=…&sv=…&t=…&sid=…`)
          # and Google's video ads (`/gampad/ads?…&env=vp&gdfp_req=1&sid=…`) name their visit the same way.
          query.named?("ti", "ver", "mid") || query.named?("e", "tv", "duid") ||
            query.named?("k", "st", "sv") || query.named?("gdfpreq", "env")
        end

        # A key the vendor issues to be read by every visitor: a Google `AIza…` key (Firebase sign-in
        # and Maps load with it, and `secrets` rates it Low in a body for the same reason).
        class_getter public_google_key : Regex { /\AAIza[0-9A-Za-z_\-]{35}\z/ }

        # `auth_key` as Alibaba's CDN and those that follow it sign the URL of one file:
        # `<expires>-<random>-<uid>-<md5>`. Worth what a `sig` is.
        class_getter cdn_signature : Regex { /\A\d{10}-\w{1,64}-\w{1,64}-[0-9a-f]{32}\z/ }

        # What this parameter's value is worth, given what its name says (`tier`); nil for a value
        # that opens nothing.
        private def severity(query : Query, idx : Int32, tier : Store::Severity) : Store::Severity?
          name, value = query.norms[idx], query.pairs[idx][1]
          return if no_credential?(query, idx, name, value)
          return Store::Severity::Low if one_file?(query, name, value) || (name == "token" && named_word?(value))
          found = name.in?("sid", "session", "sessionid") ? session_severity(query, name, value, tier) : tier
          found && signs_media?(query, name) ? {found, Store::Severity::Low}.min : found
        end

        private def no_credential?(query : Query, idx : Int32, name : String, value : String) : Bool
          return true if placeholder?(value) || SecretInUrl.public_value?(value) || maps_checksum?(query, name, value)
          return true if other_word?(query, name, value) || names_another_thing?(query, idx) || site_key?(query, name, value)
          return true if short_word?(name, value) || typed_search?(query, name, value) || (name == "tokenhash" && value.starts_with?("0x"))
          # Of a login it is what somebody tried.
          !query.login? && SecretInUrl.status_word.matches?(decode(value))
        end

        # Too short for what a longer one of this name would be, or the name of another kind of token.
        private def short_word?(name : String, value : String) : Bool
          (LONG_PARAMS.includes?(name) && value.size < LONG_VALUE) ||
            (name == "token" && (SecretInUrl.ticker.matches?(value) || SecretInUrl.token_name.matches?(value)))
        end

        # `token=ethereum`, `token=lapt`, and not the `token=secret` of somebody who made one up.
        class_getter made_up_token : Regex { /secret|pass|admin|root|token|key|test|demo/ }

        private def named_word?(value : String) : Bool
          SecretInUrl.plain_word.matches?(value) && !SecretInUrl.made_up_token.matches?(value.downcase)
        end

        # The visit that a search of addresses is billed as, a UUID the page makes up: Google's
        # `?input=1600%20Amph&sessiontoken=<uuid>`, Mapbox's `?q=1600&session_token=<uuid>`.
        private def typed_search?(query : Query, name : String, value : String) : Bool
          return false unless name == "sessiontoken" && SecretInUrl.uuid.matches?(value)
          return true if query.named?("input") || query.named?("placeid")
          (query.named?("q") || query.named?("query")) && query.address_search?
        end

        class_getter address_search : Regex { /\bmapbox\.com|\bgoogleapis\.com|(?:(?<![A-Za-z])(?i:places?|address(?:es)?|geo(?:cod(?:e|er|ing))?)|(?<=[a-z])(?:Places?|Address(?:es)?|Geo(?:cod(?:e|er|ing))?))(?![a-z])|(?i:autocomplete|suggest|searchbox)/ }

        # What a page says of a credential, in the place of one: `/login?token=expired`, `?session=timed_out`.
        class_getter status_word : Regex { /\A(?:(?:session|token|link|code|password|login|auth)[_\- ]?(?:has[_\- ]?|is[_\- ]?)?)?(?:expired?|invalid|missing|required|revoked|sent|failed|failure|errors?|success(?:ful)?|ok|updated|changed|reset|time[_\- ]?(?:d[_\- ]?)?out|denied|not[_\- ]?found|empty|valid(?:ated)?|verified|unverified|confirmed|used|already[_\- ]?used|incorrect|mismatch)\z/i }

        # Stripe's secret of one payment or setup, which Stripe.js sends to finish it.
        class_getter payment_secret : Regex { /\A(?:pi|seti)_[A-Za-z0-9]+_secret_[A-Za-z0-9]+\z/ }

        # `token=USDT` names a coin.
        class_getter ticker : Regex { /\A(?:[A-Z]{2,5}|(?i:btc|eth|bnb|sol|xrp|ada|trx|dai|usd[tce]|w?(?:st)?eth|wbtc|matic|busd|doge|shib|link|avax|uni|near|dot|ltc|pepe|arb|op))\z/ }
        # A pair of them, `ETHUSDT`, the number of one, and a design token's name, `color.primary`.
        class_getter token_name : Regex { /\A(?:[A-Z]{2,6}(?:USD[TC]?|BUSD|BTC|ETH|KRW|EUR|JPY|PERP)|\d{1,3}|[a-z]{2,20}(?:\.[a-z]{2,20}){1,4})\z/ }

        # Whether it opens one file, page or payment and nothing else.
        private def one_file?(query : Query, name : String, value : String) : Bool
          return true if name == "token" && (media_link?(query, value) || form_token?(query, value))
          meant_for_a_page?(value) || SecretInUrl.payment_secret.matches?(value) || firebase_download?(query) ||
            (name == "authkey" && SecretInUrl.cdn_signature.matches?(value)) || signs_path?(query, value)
        end

        # A link that Akamai (`token=exp=1735533300~acl=…~hmac=…`) or Bunny (`token=…&expires=1735533300`) signs
        # for a recording or a picture. A mailed link has an `expires` too, and no such name.
        class_getter media_file : Regex { /\.(?:m3u8|mpd|ts|m4s|cmf[va]|mp[34]|m4a|webm|aac|vtt|jpe?g|png|webp|avif|gif|pdf|zip)\z/i }
        class_getter document : Regex { /\.(?:pdf|zip)\z/i }
        class_getter epoch : Regex { /\A1\d{9}\z/ }

        # One of the pieces that a stream is cut into, with a checksum for its `token`. A `.ts` with no number of its
        # own is TypeScript: `/src/main.ts`, `/src/base64.ts`.
        class_getter segment : Regex { /(?:\.(?:m4s|cmf[va])|(?:(?<![a-z\d])|seg(?:ment)?|chunk|frag(?:ment)?|sequence|media|stream|video|audio|hls)\d+\.ts)\z/i }

        private def signs_segment?(query : Query, name : String, value : String) : Bool
          name == "token" && SecretInUrl.segment.matches?(query.path) && SecretInUrl.hex_token.matches?(value)
        end

        private def media_link?(query : Query, value : String) : Bool
          return true if (value.includes?("exp=") && value.includes?("hmac=")) || signs_segment?(query, "token", value)
          return false unless SecretInUrl.media_file.matches?(query.path)
          (query.named?("sig") && !SecretInUrl.document.matches?(query.path)) || !!query.values["expires"]?.try { |at| SecretInUrl.epoch.matches?(at) }
        end

        # Patreon's pictures (`?token-hash=…&token-time=1799884800`), TikTok's (`?refresh_token=…&x-expires=…&x-signature=…`)
        # and the recordings that CloudFront signs for a visit (`?session=…&Policy=…&Signature=…`).
        FILE_TOKENS = {"tokenhash", "refreshtoken", "session"}

        private def signs_media?(query : Query, name : String) : Bool
          return false if !FILE_TOKENS.includes?(name) || !SecretInUrl.media_file.matches?(query.path) || SecretInUrl.document.matches?(query.path)
          return true if query.named?("policy", "signature") || query.named?("expires", "signature", "keypairid")
          {"tokentime", "xexpires"}.any? { |until_when| query.values[until_when]?.try { |at| SecretInUrl.epoch.matches?(at) } }
        end

        # The anti-CSRF token of a shop's cart (PrestaShop) or of Drupal's way out, worth the click it is for.
        class_getter hex_token : Regex { /\A[0-9a-f]{32}\z/ }
        class_getter long_hex_token : Regex { /\A(?:[0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64})\z/ }
        class_getter drupal_token : Regex { /\A[A-Za-z0-9_\-]{43}\z/ }

        private def form_token?(query : Query, value : String) : Bool
          return true if SecretInUrl.drupal_token.matches?(value) && query.path.ends_with?("/user/logout")
          return false unless SecretInUrl.hex_token.matches?(value)
          query.named?("idproduct") && {"add", "delete", "update", "op", "action"}.any? { |name| query.named?(name) }
        end

        # A JWT that names the file it was asked with, as Wix signs an image (`"obj":[[{"path":"/f/a.png"}]]`),
        # GitHub one of a private repository, Supabase one of its storage (`"url":"avatars/a.png"`), and Mux a
        # recording, by its id and a letter for what it is.
        class_getter signed_path : Regex { Utf8.tolerant(/"path"\s*:\s*"((?:\\?\/[^"\\\/?]{1,200}){2,20})["?]/) }
        class_getter signed_url : Regex { Utf8.tolerant(/"url"\s*:\s*"([^"\\\/?]{1,200}(?:\\?\/[^"\\\/?]{1,200}){1,20})"/) }
        class_getter signed_id : Regex { Utf8.tolerant(/\A(?=.*"aud"\s*:\s*"[a-z]").*"sub"\s*:\s*"([A-Za-z0-9]{20,100})"/) }

        private def signs_path?(query : Query, value : String) : Bool
          return false unless query.path.size > 1 && (claims = SecretInUrl.claims(value))
          return true if claims.scan(SecretInUrl.signed_path).any? do |m|
                           named = m[1].delete('\\')
                           query.path == named || query.path.starts_with?("#{named}/")
                         end
          if m = SecretInUrl.signed_url.match(claims)
            return true if query.path.ends_with?("/#{m[1].delete('\\')}")
          end
          return false unless id = SecretInUrl.signed_id.match(claims).try(&.[1])
          query.files.includes?(id)
        end

        # FullStory's recording, an embedded post of X, Adobe Target's delivery API and the script Microsoft knows a
        # device by, which number the visit they are part of.
        private def visit?(query : Query) : Bool
          query.named?("orgid", "pageid", "seq") || query.host.downcase.in?("syndication.twitter.com", "platform.twitter.com") ||
            (query.path == "/rest/v1/delivery" && query.named?("client")) ||
            query.path.in?("/mdt.js", "/Images/Clear.PNG") || query.named?("mdt", "customerid", "pageid")
        end

        # What a `sid` stands for where it is none: the line that a visitor of a busy site waits in
        # (NetFunnel's `/ts.wseq?opcode=5101&nfid=0&…&sid=service_1`), the consent settings of a site
        # (Usercentrics), and the shelf of a shop (`/pr?sid=mcr,96v,az2`).
        class_getter code_list : Regex { /\A[a-z0-9]{2,4}(?:,[a-z0-9]{2,4})+\z/ }

        private def names_a_service?(query : Query, value : String) : Bool
          query.named?("opcode", "nfid") || query.host.downcase.ends_with?(".usercentrics.eu") || SecretInUrl.code_list.matches?(value)
        end

        # The number that Google Analytics gives a browser (`GA1.1.1093841.1798609351`), which some
        # services take for a session's.
        class_getter analytics_client : Regex { /\AGA\d\.\d\.\d+\.\d{10}\z/ }

        private def session_severity(query : Query, name : String, value : String, tier : Store::Severity) : Store::Severity?
          return if SecretInUrl.plain_word.matches?(value) || SecretInUrl.term.matches?(value) || SecretInUrl.analytics_client.matches?(value) || visit?(query)
          return Store::Severity::Info if SecretInUrl.record_number.matches?(value)
          return tier unless name == "sid"
          return if analytics_sid?(query, value) || names_a_service?(query, value)
          # Engine.IO names the polling transport it is on (Socket.IO sends this on every request), and
          # Google's WebChannel its version and request number (Firestore). The id dies with the
          # connection and is no login, but it does address a live one.
          query.named?("eio", "transport") || query.named?("ver", "rid") ? Store::Severity::Info : tier
        end

        class_getter directory : Regex { /\A(?:\/|%2[Ff])(?:[\w.\-]+(?:\/|%2[Ff])|[a-z]{1,16}\z)/ }

        # A password's name that is also another word: `pass=2` is a step, `pw=1280` a page's width, and
        # `pwd=/home/ann` the directory a file manager is in.
        private def other_word?(query : Query, name : String, value : String) : Bool
          return !query.login? && SecretInUrl.directory.matches?(value) if name == "pwd"
          return !query.login? if SecretInUrl.bare_pass.matches?(name)
          return !query.login_id? && SecretInUrl.pixels.matches?(value) if name == "psw"
          name == "pw" && (!query.login_id? || SecretInUrl.pixels.matches?(value))
        end

        # A parameter that only shares its name with a credential: the CSRF field of a Laravel or
        # Symfony form (`_token`), which a search form submits by GET; the order PayPal sends a buyer
        # back with (`?token=5O190127TN364715T&PayerID=…`, `?token=EC-…`); the search a Shopify
        # result link belongs to (`?_pos=2&_sid=c1f4d0a83&_ss=r`); and the site a measuring service
        # counts for (6sense's beacon, DoubleVerify's settings of a campaign).
        private def names_another_thing?(query : Query, idx : Int32) : Bool
          raw, value = query.pairs[idx]
          case query.norms[idx]
          when "token"
            return !value.starts_with?("eyJ") if decode(raw) == "_token"
            # The fingerprint Alibaba's sites send to their bot check.
            return true if query.named?("cna", "ext")
            query.named?("svisitor") || query.host.downcase.ends_with?(".doubleverify.com") || paypal_order?(query, value)
          when "sid"     then query.named?("pos", "ss")
          when "session" then query.named?("svisitor")
            # The signature of a SAML message, which stands beside it to be checked.
          when "signature" then query.named?("sigalg") && (query.named?("samlrequest") || query.named?("samlresponse"))
          else                  false
          end
        end

        private def paypal_order?(query : Query, value : String) : Bool
          SecretInUrl.paypal_order.matches?(value) &&
            (value.starts_with?("EC-") || query.named?("payerid") || query.host.downcase.ends_with?("paypal.com"))
        end

        class_getter paypal_order : Regex { /\A(?:EC-)?[0-9A-Z]{17}\z/ }

        # `?session=morning` and `?session=42` are a conference's session or a row's number. No
        # generator of session ids makes the first, and only a poor one makes the second: a client of Unleash
        # takes any number below a billion. Nor the time a visit started at, in milliseconds.
        class_getter plain_word : Regex { /\A(?:[a-z]{1,12}|[A-Z][a-z]{1,11})\z/ }
        # The year or the term of a school (`2025-2026`, `FA26`, `spring_2026`) and the title of a talk (`opening-keynote`).
        class_getter term : Regex { /\A(?:(?:19|20)\d\d(?:(?:[-_\/.]|%2[Ff])\d{1,4}){0,2}|[A-Z]{2,4}[-_]?\d\d|[A-Za-z]{2,8}(?:[-_ ]|%20|\+)?(?:19|20)\d\d|[a-z]{2,14}(?:[-_][a-z]{2,14}){1,8})\z/ }
        class_getter record_number : Regex { /\A(?:\d{1,9}|1[5-9]\d{11})\z/ }

        # A key that ships in a page and is limited by what it may do there.
        private def meant_for_a_page?(value : String) : Bool
          SecretInUrl.public_google_key.matches?(value) || SecretInUrl.supabase_anon?(value)
        end

        # A value made to be read by every visitor: a Mapbox `pk.`, a Supabase, Stripe or PostHog
        # publishable key, the Checkout session Stripe adds to the shop's own success page
        # (`session_id=cs_live_…`, worth nothing without the secret key), and the address of a crypto
        # TOKEN, which is what `token=0x…` names. Also a `pk_` that names no mode (Clearbit), and the key of
        # an application that reports to Microsoft's telemetry.
        class_getter public_key : Regex do
          /\A(?:pk\.eyJ|sb_publishable_|(?:pk|cs)_(?:live|test)_|phc_|0x[0-9A-Fa-f]{40}\z|pk_[0-9a-f]{32}\z
            |[0-9a-f]{32}-[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}-\d{4}\z)/x
        end
        class_getter pixels : Regex { /\A\d{1,4}\z/ }

        def self.public_value?(value : String) : Bool
          public_key.matches?(value)
        end

        # The `anon` JWT of a Supabase project, which its docs put in the page: row-level security is
        # what guards the data. `service_role` is the secret one.
        def self.supabase_anon?(value : String) : Bool
          supabase_role?(value, "anon")
        end

        def self.supabase_role?(value : String, role : String) : Bool
          return false unless claims = claims(value)
          return false unless issuer = supabase_issuer.match(claims)
          claims.includes?(%("role":"#{role}")) || (!issuer[1]?.nil? && claims.includes?(%("role": "#{role}")))
        end

        # `supabase-demo` signs the keys that a self-hosted one is shipped with, spaces and all.
        class_getter supabase_issuer : Regex { Utf8.tolerant(/"iss":(?:\s*"supabase(-demo)"|"supabase")/) }

        # What the JWT `value` says, as text; nil for one too short to say anything asked here.
        def self.claims(value : String) : String?
          return unless value.starts_with?("eyJ") && (segment = value.split('.', 3)[1]?)
          # Not for Base64 to refuse: it raises, which cost a URL of ten thousand short tokens half a
          # second. `{"t":81432}` is 15 characters of it.
          return if segment.bytesize < 12 || segment.bytesize % 4 == 1 || !segment.each_byte.all? { |b| base64url?(b) }
          Utf8.text(Base64.decode(segment))
        rescue Base64::Error
          nil
        end

        private def self.base64url?(b : UInt8) : Bool
          b.unsafe_chr.ascii_alphanumeric? || b === '-' || b === '_'
        end

        # The Maps JavaScript API signs its own calls with a number of up to six digits.
        private def maps_checksum?(query : Query, name : String, value : String) : Bool
          name == "token" && value.size <= 6 && value.each_char.all?(&.ascii_number?) &&
            query.host.compare("maps.googleapis.com", case_insensitive: true) == 0
        end

        # Where a service is asked with the key its snippet puts in the customer's page: {parameter, host}.
        SITE_KEYS = [{"token", "mixpanel.com"}, {"token", "posthog.com"}, {"token", "fontawesome.com"}, {"token", "requestmetrics.com"}, {"token", "qualified.com"},
                     {"apikey", "amplitude.com"}, {"apikey", "cdn-api-weglot.com"}, {"accesstoken", "cdn.contentful.com"}]

        private def snippet_key?(query : Query, name : String) : Bool
          SITE_KEYS.any? do |(param, site)|
            name == param && (host = query.host.downcase).ends_with?(site) && (host.size == site.size || host[-site.size - 1] == '.')
          end
        end

        # Two more a page prints for everyone: the site key of SAP Customer Data Cloud (Gigya), which
        # its script tag carries, and the checksum an embedded tweet computes from the tweet's id.
        private def site_key?(query : Query, name : String, value : String) : Bool
          snippet_key?(query, name) || (name == "apikey" && (SecretInUrl.gigya_key.matches?(value) || SecretInUrl.domain_name.matches?(value))) ||
            (name == "token" && query.host.compare("cdn.syndication.twimg.com", case_insensitive: true) == 0)
        end

        # The name of a site, which some services take for a key (`apikey=nasa.gov`).
        class_getter domain_name : Regex { /\A(?:[a-z][a-z\-]{0,40}\.){1,3}(?:[a-z]{2}|com|org|net|gov|edu|mil|int|info|biz|app|dev|news|shop|store|site|online|tech|cloud)\z/ }

        # A key that the page's own script sent from the browser is one that every visitor is given. It may
        # still have been meant for the server alone, so it stays Medium, and Low for the address of a
        # script, which stands in the page itself. An app that sends its own users' keys to its own host
        # (Jellyfin, Redash) does so in a session.
        # The key of a tracking pixel (`/WTS/event.jpeg?accesskey=…`) stands in the page like a script's.
        private def sent_by_page(ctx : Context, query : Query, name : String, value : String, severity : Store::Severity) : Store::Severity
          return session_sent_by(ctx, query, value, severity) if session_name?(name)
          return severity unless severity.high?
          if name.in?("token", "authorization")
            return page_token?(ctx, query, name, value) ? Store::Severity::Low : severity
          end
          return severity unless name.in?("apikey", "xapikey", "accesskey")
          return severity if ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip) == "same-origin" && CacheableApi.session_sent?(ctx)
          return Store::Severity::Low if name == "apikey" && asks_settings?(ctx, query)
          for_destination(ctx, name, severity)
        end

        # A page reads its settings, or sends who asks. What changes them is an application's (`PUT /admin/feature_flags/42`).
        private def asks_settings?(ctx : Context, query : Query) : Bool
          fetch_dest(ctx) == "empty" && ctx.req.method.in?("GET", "POST") && ctx.row.status != 201 &&
            SecretInUrl.page_settings.matches?(query.path) && !SecretInUrl.operators.matches?("#{query.host}#{query.path}")
        end

        class_getter operators : Regex { /admin|manage|console|back-?office/i }

        private def page_token?(ctx : Context, query : Query, name : String, value : String) : Bool
          other_sites_script?(ctx) || query.public_file?(ctx) || (name == "token" && for_the_page?(ctx, query, value))
        end

        # Where a page asks which features it has and which version of a widget: the key for it is the page's.
        class_getter page_settings : Regex { /(?<![a-z0-9])(?:ff|feature[_\-]?flags?|flag[_\-]?config|sdk[_\-]?(?:version|config|settings))(?![a-z])/i }

        private def for_the_page?(ctx : Context, query : Query, value : String) : Bool
          return true if resized_image?(ctx, query, value) || click_token?(ctx, query, value)
          return false if value.size >= 8 && ctx.cookie_holds?(value)
          return true if fetch_dest(ctx) == "image" && beacon?(ctx)
          counted?(ctx, query) && (value.starts_with?("eyJ") ? counts_visits?(ctx, query, value) : !held?(ctx, query, value))
        end

        # The anti-CSRF token of an application that puts one behind each link of its own (TYPO3, PrestaShop's
        # back office, Dolibarr, phpMyAdmin): worth nothing without the session's cookie, which was sent too.
        private def click_token?(ctx : Context, query : Query, value : String) : Bool
          return false unless SecretInUrl.long_hex_token.matches?(value) && LINK_PARTS.any? { |name| query.named?(name) }
          return false if SecretInUrl.mailed_link.matches?(query.path) || SecretInUrl.feed.matches?(query.path) || {"email", "user", "uid", "userid"}.any? { |name| query.named?(name) }
          headers = ctx.req.headers
          headers.get?("Sec-Fetch-Site").try(&.strip) == "same-origin" && headers.get?("Sec-Fetch-Mode").try(&.strip) == "navigate" &&
            (ctx.session_sent? || headers.get_all("Cookie").any? { |line| SecretInUrl.admin_cookie.matches?(Utf8.subject(line)) }) &&
            !ctx.cookie_holds?(value)
        end

        # The sessions of those applications whose name does not say that it is one.
        class_getter admin_cookie : Regex { /(?:\A|;\s*)(?:PrestaShop-|DOLSESSID_|phpMyAdmin|be_typo_user)/ }

        # What the address of a page in such an application is made of.
        LINK_PARTS = {"controller", "action", "route", "id", "db", "table", "module", "op", "do", "task", "socid"}
        class_getter mailed_link : Regex { /reset|passw|invit|verif|confirm|activat|magic|login|sign|auth|sso|unsubscribe|share|download|api\b/i }

        # What another program fetches by such an address has no cookie to go with it.
        class_getter feed : Regex { /export|calendar|\.ics\z|feed|\brss\b|webhook|invoice|report|pdf/i }

        # A picture that a service fetched and made smaller, for which the page signed the address:
        # `/image?src=https%3A%2F%2F…%2Fa.png&width=640&token=<hex>`. One that is for its reader alone says so.
        class_getter for_one : Regex { /\b(?:private|no-store|no-cache)\b/i }
        class_getter address : Regex { /\A(?:https?(?::|%3[Aa])|\/|%2[Ff])/ }

        SIZES = {"w", "h", "width", "height", "q", "quality", "size", "dpr", "fit", "resize", "format"}

        private def resized_image?(ctx : Context, query : Query, value : String) : Bool
          return false unless {"src", "url"}.any? { |name| query.values[name]?.try { |source| SecretInUrl.address.matches?(source) } }
          return false if ctx.cookie_holds?(value) || ctx.req.headers.get_all("Authorization").any?(&.includes?(value))
          return true if ctx.ct_low.try(&.starts_with?("image/")) && beacon?(ctx)
          return false unless ctx.row.status.try { |status| 200 <= status < 400 } && (resp = ctx.response)
          # A redirect to the picture says nothing of its type.
          return false unless ctx.ct_low.try(&.starts_with?("image/")) ||
                              (ctx.row.status.try(&.>=(300)) && ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip.downcase) == "image")
          for_everyone?(ctx, query, resp)
        end

        private def for_everyone?(ctx : Context, query : Query, resp : Proxy::Codec::RawResponse) : Bool
          return false unless SIZES.any? { |name| query.named?(name) } || CacheControl.directive?(ctx.cache_control, "public")
          {"Cache-Control", "Pragma"}.none? { |name| resp.headers.get_all(name).any? { |line| SecretInUrl.for_one.matches?(Utf8.subject(line)) } }
        end

        # The severity of a key by what the page asked the browser for with it.
        private def for_destination(ctx : Context, name : String, severity : Store::Severity) : Store::Severity
          case ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip.downcase)
          when "script"                                    then Store::Severity::Low
          when "image"                                     then beacon?(ctx) ? Store::Severity::Low : embedded(ctx, name, severity)
          when "style", "font", "iframe", "audio", "video" then embedded(ctx, name, severity)
          when "empty"
            return severity if ctx.req.headers.get?("Sec-Fetch-Mode").try(&.strip.downcase) == "navigate"
            # An empty list is an answer: nothing was found this time.
            ctx.req.method == "GET" && cross_site?(ctx) && beacon?(ctx) && nothing_back?(ctx) ? Store::Severity::Low : Store::Severity::Medium
          else severity
          end
        end

        # A map tile or a frame of another site stands in the page with its `apiKey`.
        private def embedded(ctx : Context, name : String, severity : Store::Severity) : Store::Severity
          name != "accesskey" && cross_site?(ctx) ? Store::Severity::Medium : severity
        end

        # The severity of a session's id by who was told it. One that the browser holds as a cookie too is a
        # login. One in the address of another site's script stands in the page, and one that comes with a
        # login of its own (a chat's `session_id`) is no login.
        private def session_sent_by(ctx : Context, query : Query, value : String, severity : Store::Severity) : Store::Severity
          quiet = beacon?(ctx) || dropped?(ctx)
          # What a tracker keeps in a cookie of its own is the number of a visit all the same.
          return severity if value.size >= 8 && ctx.cookie_holds?(value) && !(quiet && trackers_cookie?(ctx, query, value))
          return {severity, Store::Severity::Info}.min if quiet || other_sites_script?(ctx) || visit_told?(ctx, query, value)
          beside_a_login?(ctx, value) ? {severity, Store::Severity::Low}.min : severity
        end

        # A report to another site that said nothing of a session, or nothing at all.
        private def dropped?(ctx : Context) : Bool
          cross_site?(ctx) && unread?(ctx) && (ctx.response.nil? || no_news?(ctx))
        end

        private def beside_a_login?(ctx : Context, value : String) : Bool
          SecretInUrl.uuid.matches?(value) && (CacheableApi.caller_header?(ctx, "Authorization") || CacheableApi.session_sent?(ctx))
        end

        # The ping that keeps a single sign-on alive carries the login itself. A tracker has a `sid` too.
        class_getter login_cookie : Regex { /\A\s*(?:[^=]*(?:sso|login|auth|jsession|phpsess|asp\.net|moodlesession)[^=]*|sessionid|session|(?:\w+_)?_?session|(?:user|app)_?session(?:_?id)?|connect\.sid|iplanetdirectorypro|(?-i:S?SID))=/i }

        private def login_holds?(ctx : Context, query : Query, value : String) : Bool
          # One too many to look for is taken for a login's.
          !query.judge_one? || query.logins(ctx).includes?(value)
        end

        # What a tracker calls a cookie of its own (`__jdb`, `_INSIGHT_CK_1`, `TrkSession_1`). The site's own subdomain is
        # sent the login's cookie too, by any other name.
        class_getter trackers_name : Regex { /\A\s*(?:trk|_(?!_(?:host|secure)-|t=|[^=]*(?:sess|token|jwt|auth|login|sso|sid|key)))/i }

        private def trackers_cookie?(ctx : Context, query : Query, value : String) : Bool
          return false if login_holds?(ctx, query, value)
          return true if cross_site?(ctx) && beacon?(ctx)
          !query.strangers(ctx).includes?(value)
        end

        private def session_name?(name : String) : Bool
          name.in?("sid", "session", "sessionid")
        end

        class_getter uuid : Regex { /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i }

        private def cross_site?(ctx : Context) : Bool
          ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip.downcase) == "cross-site"
        end

        private def other_sites_script?(ctx : Context) : Bool
          cross_site?(ctx) && fetch_dest(ctx) == "script" && !CacheableApi.session_sent?(ctx)
        end

        private def fetch_site(ctx : Context) : String?
          ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip.downcase)
        end

        private def fetch_dest(ctx : Context) : String?
          ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip.downcase)
        end

        # The browser asks first whether it may send the request. What follows says more of its sender.
        private def preflight?(ctx : Context) : Bool
          ctx.req.method == "OPTIONS" && !ctx.req.headers.get?("Access-Control-Request-Method").nil?
        end

        # The bytes a tracking pixel is made of, at most.
        PIXEL_MAX = 1024

        # A report a page sent to another site, which answered it with nothing or with a pixel. The
        # `sid` in one numbers a visit: an id that opened something would have got it back.
        private def beacon?(ctx : Context) : Bool
          return false unless ctx.response && ctx.row.status.try { |status| 200 <= status < 300 }
          size = ctx.detail.response_body.try(&.size) || 0
          pixel = 0 < size <= PIXEL_MAX && !!ctx.ct_low.try(&.starts_with?("image/"))
          return false unless size <= 2 || pixel
          # The site's own cookies go along with a dot of its own; an empty answer may be a login's.
          cross_site?(ctx) || (ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip.downcase) == "same-site" && (pixel || !CacheableApi.session_sent?(ctx)))
        end

        # A report to another host whose answer no script reads: `navigator.sendBeacon`, which is a POST where a page that
        # is fetched ahead is a GET, or an `<img>` that got no picture back.
        private def unread?(ctx : Context) : Bool
          return false unless ctx.req.headers.get?("Sec-Fetch-Mode").try(&.strip.downcase) == "no-cors"
          return false unless {ctx.req.method, fetch_dest(ctx)}.in?({"GET", "image"}, {"POST", "empty"})
          fetch_site(ctx).in?("cross-site", "same-site") && answer_size(ctx) <= PIXEL_MAX
        end

        private def answer_size(ctx : Context) : Int32
          ctx.detail.response_body.try(&.size) || 0
        end

        # Nothing at all, or a dot.
        private def nothing_back?(ctx : Context) : Bool
          size = answer_size(ctx)
          size == 0 || (size <= PIXEL_MAX && !!ctx.ct_low.try(&.starts_with?("image/")))
        end

        # Or the word that the report came in. An id that opened something gets more than that back.
        private def no_news?(ctx : Context) : Bool
          return false unless ctx.row.status.try { |status| 200 <= status < 300 }
          return true if nothing_back?(ctx)
          text = ctx.body_text
          !!text && text.bytesize <= Cors::ACKNOWLEDGEMENT && !text.includes?('[') && Cors.acknowledgement.matches?(text)
        end

        # Who counts visits says so in the name of its host: `analytics.example.com`, `js-error-tracer-api.example.com`.
        # In a path the same words name what an application does: `/ads/42`, `/user/collect/add`.
        class_getter counter : Regex { /(?<![a-z0-9])(?:analytics|pixels?|metrics|telemetry|trac(?:[ek](?:r|rs|ing)?)?|webstats?|beacons?|rum|collect(?:or)?|ads?)(?![a-z])/i }
        # An id with the time in it, which a page makes up: `sess_1798889850713_639zn6jmf`. A server signs the time.
        class_getter stamped : Regex { /\A[A-Za-z]{2,12}[_\-]1[5-9]\d{11}[_\-][a-z0-9]{4,12}\z/ }

        # Was a host that counts told, by a request that cannot name its sender in a header?
        private def counted?(ctx : Context, query : Query) : Bool
          unread?(ctx) && query.counter?
        end

        # Is `value` a login's, which a header of the request holds too? So is one too many to look for.
        private def held?(ctx : Context, query : Query, value : String) : Bool
          return true unless query.judge_one?
          value.size >= 8 && (ctx.cookie_holds?(value) || ctx.req.headers.get_all("Authorization").any?(&.includes?(value)))
        end

        private def visit_told?(ctx : Context, query : Query, value : String) : Bool
          return true if puzzle?(query)
          return false unless ctx.req.method == "GET" && fetch_dest(ctx) == "empty" && fetch_site(ctx).in?("cross-site", "same-site")
          (query.counter? || SecretInUrl.stamped.matches?(value)) && no_news?(ctx)
        end

        # The session of a puzzle, which ends with it. A form that is sent with one solved names its `captchaId` too.
        private def puzzle?(query : Query) : Bool
          query.host.downcase.starts_with?("captcha.") || (query.named?("captchaid") && query.path.downcase.includes?("/captcha"))
        end

        # The proof of work Fastly's bot check asks a browser for, which it sends to the site's own host, and
        # what the puzzle of Arkose reports there.
        private def bot_check?(ctx : Context, name : String) : Bool
          (name == "token" && ctx.req.target.starts_with?("/_fs-ch-")) || (name == "sessiontoken" && ctx.req.target.starts_with?("/fc/a/?"))
        end

        class_getter gigya_key : Regex { /\A[34]_[A-Za-z0-9_\-]{40,}\z/ }

        # A Firebase Storage download link: its `token` is what makes the link work, like the
        # signature of a signed URL.
        private def firebase_download?(query : Query) : Bool
          query.host.compare("firebasestorage.googleapis.com", case_insensitive: true) == 0 &&
            query.values["alt"]? == "media"
        end

        # The severity of a JWT under `name`, or nil when the protocol puts one there that opens
        # nothing: OAuth's `state`, which providers sign as a JWT (Supabase), a signed authorization
        # request (RFC 9101 `request`), and the login page of Cloudflare Access. `id_token_hint` is
        # what OIDC logout sends; it is no credential but it does leak its claims.
        private def jwt_severity(ctx : Context, query : Query, name : String) : Store::Severity?
          case name
          when "id_token_hint" then Store::Severity::Low
          when "state"
            {"clientid", "responsetype", "code", "error"}.any? { |n| query.named?(n) } ? nil : Store::Severity::High
          when "request" then query.named?("clientid") ? nil : Store::Severity::High
          when "meta"    then ctx.req.target.starts_with?("/cdn-cgi/access/") ? nil : Store::Severity::High
            # What a Shopify checkout may show, signed by the shop, and Azure's word that a browser is none of a bot.
          when "buyer_flags", "afd_azwaf_tok" then nil
          else                                     Store::Severity::High
          end
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          pairs = ctx.query_pairs
          best = nil.as({String, Store::Severity}?)
          unless pairs.empty?
            query = Query.new(pairs, ctx.host, Utf8.subject(ctx.req.target.partition('?')[0]))
            # A JWT-shaped value under any name is the strongest, lowest-FP signal — flag High.
            best = jwt_param(ctx, query, sent: true)
            best = named_param(query, best, ctx) unless best && best[1].high?
            best = inner_param(ctx, pairs) || best unless best && best[1] >= Store::Severity::Medium
          end
          if !(best && best[1].high?) && (label = vendor_key(ctx.req.target))
            emit(acc, ctx, label, Store::Severity::High)
          elsif best
            emit(acc, ctx, display_name(best[0]), best[1])
          end
        end

        # A key whose own shape gives it away, whatever its parameter is called (`?k=ghp_…`), and in the
        # path too.
        private def vendor_key(target : String) : String?
          return if target.bytesize < 20
          target = Utf8.subject(target)
          Secrets.patterns.find { |(pattern, _, gate)| Secrets.leaked?(pattern, gate, target) }.try(&.[1])
        end

        # The credential of a URL that travels inside a parameter: the page address an analytics beacon
        # reports (`dl=https%3A%2F%2F…%2Freset%3Ftoken%3D…`), or where a redirect goes on to. Judged as
        # that URL would be, but no higher than Medium, like the copy a Referer makes.
        private def inner_param(ctx : Context, pairs : Array({String, String})) : {String, Store::Severity}?
          looked = 0
          pairs.each do |(name, value)|
            next unless SecretInUrl.inner_url.matches?(value)
            break if (looked += 1) > INNER_MAX
            found = credential_in(ctx, decode(value)) || next
            return {"#{found[0]} in #{name}", Store::Severity::Medium}
          end
          nil
        end

        # The parameter of `url`, an address that stands in some other text, that is a credential worth
        # Medium or more there.
        def credential_in(ctx : Context, url : String) : {String, Store::Severity}?
          at = url.index(/[?#]/) || return
          site, slash, path = url[0, at].partition("://")[2].partition('/')
          host = site.partition(':')[0]
          inner = url[at + 1..].split(/[&#]/, remove_empty: true).map do |pair|
            n, _, v = pair.partition('=')
            {n, v}
          end
          query = Query.new(inner, host.empty? ? ctx.host : host, "#{slash}#{path}")
          found = jwt_param(ctx, query) || named_param(query, nil) || return
          found if found[1] >= Store::Severity::Medium
        end

        INNER_MAX = 8
        # An absolute URL or a path, with a query or a fragment behind it. Also what a QR code for an authenticator
        # says, `otpauth://totp/Acme?secret=…`, whoever draws it.
        class_getter inner_url : Regex { /\A(?:(?:https?|otpauth)(?::|%3[Aa])|\/|%2[Ff])[^?#%]*+(?:%(?!3[Ff]|23)[^?#%]*+)*+(?:[?#]|%3[Ff]|%23)/ }

        # `sent` when `query` is the request's own, whose headers say what it was for.
        private def jwt_param(ctx : Context, query : Query, sent : Bool = false) : {String, Store::Severity}?
          best = nil.as({String, Store::Severity}?)
          query.pairs.each do |(n, v)|
            # Nothing ranks higher, and a URL may hold thousands.
            break if best && best[1].high?
            next unless SecretInUrl.jwt_value.matches?(v) && !SecretInUrl.public_value?(v)
            next unless sev = jwt_worth(ctx, query, n, v, sent)
            best = {n, sev} if best.nil? || sev > best[1]
          end
          best
        end

        private def jwt_worth(ctx : Context, query : Query, name : String, value : String, sent : Bool) : Store::Severity?
          return Store::Severity::Low if SecretInUrl.supabase_anon?(value)
          return unless sev = jwt_severity(ctx, query, name)
          return Store::Severity::Low if signs_path?(query, value) || names_nobody?(value)
          sent && counted?(ctx, query) && counts_visits?(ctx, query, value) ? Store::Severity::Low : sev
        end

        # The number of a mail or a campaign (`{"t":81432}`) and the times it is good for. Any other name may
        # say whose it is (`{"idx":5}`), and the times alone open a door to whoever has it.
        class_getter timed_only : Regex { Utf8.tolerant(/\A\{(?=[^{}]*"(?:t|magic|campaign)")\s*(?:"(?:iat|exp|nbf|t|ts|time|timestamp|magic|v|ver|version|campaign)"\s*:\s*\d{1,13}(?:\.\d{1,9})?\s*+(?:,\s*+)?){1,5}\}\z/) }

        private def names_nobody?(value : String) : Bool
          SecretInUrl.claims(value).try { |claims| SecretInUrl.timed_only.matches?(claims) } || false
        end

        # Who a JWT is for, or until when: what every login says and the number of a shop or a visitor does not.
        class_getter somebody : Regex { Utf8.tolerant(/"(?:sub|exp|jti|sid|id|idx|no|uid|uuid|guid|oid|seq|e?mail|phone|mobile|tel|hp|name|login|account|(?:user|member|customer|login|account|session|client|phone|mobile|emp(?:loyee)?|cust|mem|mbe?r?)(?:_?(?:name|id|no|idx|key|seq|uuid|num(?:ber)?))?|username|scopes?|roles?|permissions?|auth(?:orities)?|data|payload)"\s{0,4}:/i) }
        # What is counted: `{"glb_uid":"1798…","visits":1}`. An object inside is a user's.
        class_getter visitors : Regex { Utf8.tolerant(/\A\{(?=[^{}]*"(?:visits?|visitor_?id|(?:first|last)_?(?:seen|visit))"\s*:)[^{}]*\}\s*\z/i) }
        # And where: `{"mall_id":"acme","shop_no":1}`. A word that is not one of these may make it a seller's login
        # (`"grade":"admin"`).
        class_getter shop_alone : Regex { Utf8.tolerant(/\A\{(?:\s*"(?:(?:mall|shop|store|site)_?(?:id|no)|iss|aud|iat|ts|v|ver|(?:lang|language|country|currency)(?:_?code)?|path_role|workspace|is_(?:yts|container|mobile))"\s*:\s*(?:"[^"\\]{0,128}"|[\d.]{1,20}|true|false)\s*(?:,|(?=\}))){1,16}\}\s*\z/i) }

        private def counts_visits?(ctx : Context, query : Query, value : String) : Bool
          return false if held?(ctx, query, value) || !(claims = SecretInUrl.claims(value))
          SecretInUrl.shop_alone.matches?(claims) || (SecretInUrl.visitors.matches?(claims) && !SecretInUrl.somebody.matches?(claims))
        end

        # The parameter with the highest name tier (High > Medium > Low), or `best` when that ranks
        # at least as high.
        # `ctx` when `query` is the request's own, not one inside a parameter.
        private def named_param(query : Query, best : {String, Store::Severity}?,
                                ctx : Context? = nil) : {String, Store::Severity}?
          # Normalize each name ONCE up front: the tier loop used to re-normalize every param
          # for every tier, so a URL with no sensitive name (the common case) ran `normalize` —
          # a decode + downcase + character strip — three times per parameter.
          # A named slot with nothing in it carries no secret: `?token=` on a failed callback, or the
          # `?token=undefined` / `?jwt=null` an SPA builds before its state is set. Same screen as
          # RefererCredentials, so the two rules agree on what a credential value is.
          # The value is screened only for a parameter whose name already matched: screening
          # every value decoded and downcased each one on every flow with a query
          # (bench/probe_passive_bench --rules, `302 redirect`).
          TIERS.each do |(tier, names)|
            query.norms.each_with_index do |nm, idx|
              break if best && best[1] >= tier
              next unless names.includes?(nm) || (tier.high? && password_param?(nm))
              next unless sev = ctx ? severity_sent(ctx, query, idx, tier) : severity(query, idx, tier)
              best = {query.pairs[idx][0], sev} if best.nil? || sev > best[1]
            end
            break if best && best[1] >= tier
          end
          best
        end

        # `severity` for a parameter of the request's own query.
        private def severity_sent(ctx : Context, query : Query, idx : Int32, tier : Store::Severity) : Store::Severity?
          name = query.norms[idx]
          return if for_no_user?(ctx, query, name)
          value = query.pairs[idx][1]
          sev = severity(query, idx, tier) || (tier if logged_in_by?(ctx, query, name, value))
          sev = tier if sev && value.size >= 8 && logins_own?(ctx, query, name, value, sev)
          sev.try { |found| sent_by_page(ctx, query, name, value, found) }
        end

        # What signs a file, and a number of nine digits, are a login's where its cookie holds them.
        private def logins_own?(ctx : Context, query : Query, name : String, value : String, found : Store::Severity) : Bool
          if found.low?
            (signs_media?(query, name) || signs_segment?(query, name, value)) && ctx.cookie_holds?(value)
          else
            found.info? && value.size == 9 && session_name?(name) && SecretInUrl.record_number.matches?(value) &&
              ctx.cookie_holds?(value) && login_holds?(ctx, query, value)
          end
        end

        # What a bot check, a CORS preflight or a beacon sends opens nothing.
        private def for_no_user?(ctx : Context, query : Query, name : String) : Bool
          bot_check?(ctx, name) || (session_name?(name) && preflight?(ctx)) || (LOW_PARAMS.includes?(name) && !grants?(ctx, query) && beacon?(ctx))
        end

        # `opening-keynote` or the visit of a search all the same, where the cookie of a session holds it.
        private def logged_in_by?(ctx : Context, query : Query, name : String, value : String) : Bool
          return false unless name == "sessiontoken" || (name.in?("sid", "session", "sessionid") && SecretInUrl.term.matches?(value))
          value.size >= 8 && !SecretInUrl.plain_word.matches?(value) && ctx.cookie_holds?(value) && login_holds?(ctx, query, value)
        end

        # Azure signs what its bearer may do, by a version (`sv=…&sp=cw&se=…&sig=…`); a file that is put or deleted
        # is answered with nothing as well.
        private def grants?(ctx : Context, query : Query) : Bool
          return true if !ctx.req.method.in?("GET", "POST") || SIGNERS.any? { |name| query.named?(name) }
          ctx.req.method == "POST" && Gori::MediaType.json_document?(ctx.req.headers.get?("Content-Type"))
        end

        # Beside a signature of Azure's, CloudFront's, S3's and Google's.
        SIGNERS = {"sv", "keypairid", "awsaccesskeyid", "googleaccessid"}

        # A field that names what a page DOES about a password holds no password.
        class_getter password_action : Regex { /forgot|lost|reset|show|hide|remember|recover|change|update|require|expire|\A(?:is(?!su)|has(?!h)|must|needs?|force|allow|enable)/ }

        # Every name `password_word` takes holds one of these.
        class_getter password_gate : Regex { /pas|pw|psw|senha|contrase|mdp|kennw|wacht/ }

        class_getter bare_pass : Regex { /\Apass\d?\z/ }

        private def password_param?(norm : String) : Bool
          SecretInUrl.password_gate.matches?(norm) && SecretInUrl.password_name?(norm) && !SecretInUrl.password_action.matches?(norm)
        end

        # A name once lowercased and stripped of punctuation: the password words themselves with
        # whatever stands in front (`confirm_password`, `user[pwd]`), a number or a role behind
        # (`password1`, `password_new`), and `pass` only behind a word that makes it a password
        # (`user_pass`, `txtPass`; `bypass` and `boarding_pass` are not), as is `pw` (`userPw`,
        # `mb_pw`; not `pwa` or `pw_width`). `password_hint` and `password_strength` stay out. Also what
        # a login form calls it in Portuguese, Spanish, French, German and Dutch.
        class_getter password_word : Regex { /(?:(?:password|passwd|passwrd|pwd|pswd|senha|contrasen?a|motdepasse|mdp|passwort|kennwort|wachtwoord)(?:new|old|current|confirm(?:ation)?|conf|again|repeat)?|(?:\A|user|usr|login|admin|root|auth|acc(?:oun)?t|member|db|sql|smtp|mail|ftp|http|proxy|wifi|wlan|pppo?e?|txt|new|old|cur|current|conf(?:irm)?|repeat|my|pass)pass|passphrase|(?:\A|user|usr|login|admin|auth|member|mem|mb|new|old|cur|current|conf(?:irm)?|repeat|my)ps?w|(?:txt|db|smtp|ftp|wifi|j)psw|(?:\A|user|login|my|txt)psw(?:new|old|current|confirm(?:ation)?|again|repeat))\d?\z/ }

        def self.password_name?(name : String) : Bool
          SecretInUrl.password_word.matches?(name.downcase.delete("^a-z0-9"))
        end

        private def emit(acc : Array(Detection), ctx : Context, evidence : String, sev : Store::Severity) : Nil
          acc << Detection.new("secret_in_url", Category::INFOLEAK, ctx.host, ctx.url,
            "Sensitive parameter in URL", sev, evidence, ctx.fid)
        end

        # Lowercase + strip '-'/'_' so hyphen/underscore/case variants collapse to one form.
        # `delete` takes a char SET and is exactly equivalent to the old `gsub(/[-_]/, "")`,
        # without spinning up a PCRE match per parameter name.
        private def placeholder?(value : String) : Bool
          SecretInUrl.no_value?(decode(value).strip)
        end

        # A decoded value that holds none: nothing, a word a script writes for nothing, a mask, or the place in
        # a template that nobody filled in (`{{token}}`, `%TOKEN%`, `YOUR_API_KEY`).
        def self.no_value?(value : String) : Bool
          value.empty? || Secrets::PLACEHOLDER_VALUES.includes?(value.downcase) || masked.matches?(value) || slot.matches?(value)
        end

        class_getter slot : Regex do
          Utf8.tolerant(/\A(?:\$?\{[^{}]*\}|\{\{[^{}]*\}\}|\{%[^{}]*%\}|<[^<>]*>|\[[A-Za-z][\w \-]*\]|%[A-Za-z_]+%|none|nan|nil|n\/a|unknown|\[object Object\]
            |demo_key|(?:your|insert)[_\-]?(?:api|access|auth|secret)?[_\-]?(?:key|token|secret|password)(?:[_\-]?here)?
            |(?-i:MY_(?:[A-Z]{1,12}_)?(?:KEY|TOKEN|SECRET|PASSWORD)))\z/ix)
        end

        # What a page shows in place of a password it will not print.
        class_getter masked : Regex { Utf8.tolerant(/\A[*•●]+\z/) }

        def self.normalize(name : String) : String
          (URI.decode_www_form(name) rescue name).scrub.downcase.delete("-_")
        end

        # A parameter name that marks its value as a credential or session id (High or Medium tier).
        def self.credential_name?(name : String) : Bool
          n = normalize(name)
          HIGH_PARAMS.includes?(n) || MED_PARAMS.includes?(n) || password_name?(n)
        end

        private def display_name(name : String) : String
          decode(name).downcase
        end

        private def decode(name : String) : String
          # scrub: percent-decoding RE-introduces invalid UTF-8 (e.g. `%80`) even when the raw
          # target was already scrubbed (`Context#query_pairs`), so normalize's gsub(/[-_]/) would raise.
          # A real secret/param name is ASCII, so scrubbing can't hide a match. (rescue → `name`,
          # which the Context already scrubbed, so both branches yield valid UTF-8.)
          URI.decode_www_form(name).scrub
        rescue
          name
        end
      end
    end
  end
end
