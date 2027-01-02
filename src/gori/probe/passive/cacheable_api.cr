require "./auth"
require "./rule"
require "../../ascii_bytes"
require "./cache_control"
require "./cookies"
require "../../media_type"

module Gori
  module Probe
    module Passive
      # JSON / API responses that a browser or shared cache may store (category "headers").
      # Sensitive payloads (tokens, PII, account data) left cacheable via missing or weak
      # Cache-Control are a common API footgun — especially `application/json` without
      # `no-store`. Response-gated; document (HTML) headers stay in SecurityHeaders.
      #
      # Outside successful OAuth token exchanges, the request must carry a Cookie or an
      # Authorization header, or the response must set a cookie. The whole risk is a cache retaining
      # one user's data and serving it to another, which requires the data to be one user's in the
      # first place: a public, unauthenticated JSON endpoint left cacheable is a performance
      # decision, not a finding. Without that gate this fired Medium on every Cache-Control-less
      # 2xx JSON response, which is most of them on most servers — the rule's volume came almost
      # entirely from endpoints with nothing to leak.
      class CacheableApi < Rule
        def info : RuleInfo
          RuleInfo.new("cacheable_api", "Cacheable API responses",
            "Flags cacheable authenticated JSON/API responses and OAuth token responses missing no-store.",
            Category::HEADERS)
        end

        def each_time? : Bool
          true
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          return unless json_api?(ctx)
          return unless success?(resp)
          # Empty bodies have nothing sensitive to cache; skip pure ACKs.
          return if body_empty?(ctx)
          if ctx.oauth_token_grant
            # A public OAuth client can receive credentials without sending a Cookie or Authorization.
            unless CacheControl.directive?(ctx.cache_control, "no-store")
              emit(ctx, acc, "oauth_token_no_store", "OAuth token response lacks no-store",
                "OAuth token response lacks Cache-Control: no-store")
            end
            return
          end
          return unless private_answer?(ctx, resp)
          return if kept_by_cdn(ctx, resp, acc)
          parts = ctx.cache_control
          return if CacheControl.directive?(parts, "no-store")

          if reason = cacheable_reason(ctx, parts, resp.headers.get?("Expires"), resp.headers.get?("Pragma"))
            report(ctx, resp, acc, reason, evidence_for(parts, reason), CacheControl.targeted(resp.headers).nil? && shared_cache?(ctx, resp, parts))
          end
        end

        # Is the CDN told to keep it, by a header of its own that goes before `Cache-Control: private`?
        private def kept_by_cdn(ctx : Context, resp : Proxy::Codec::RawResponse, acc : Array(Detection)) : Bool
          return false unless (told = CacheControl.targeted(resp.headers)) && CacheControl.shared_storeable?(told) &&
                              !CacheControl.always_revalidated?(told)
          own = ctx.cache_control
          withheld = CacheControl.directive?(own, "private") || CacheControl.directive?(own, "no-store")
          report(ctx, resp, acc, "by the CDN", told.join(", "), true, withheld)
          true
        end

        private def report(ctx : Context, resp : Proxy::Codec::RawResponse, acc : Array(Detection), reason : String, evidence : String,
                           shared : Bool, withheld : Bool = false) : Nil
          emit(ctx, acc, "cacheable_json", "JSON response may be cached (#{reason})", evidence,
            shared && CacheableApi.signed_in?(ctx, resp) && (withheld || someones?(ctx)) ? Store::Severity::Medium : Store::Severity::Low)
        end

        # Does the address or the answer speak of a person? A site's features, news and translations are
        # asked for with a session too, and are kept for all on purpose. An answer that the server itself
        # calls private is one's own whatever it says.
        private def someones?(ctx : Context) : Bool
          CacheableApi.own_path.matches?(ctx.req.target.partition('?')[0].gsub(CacheableApi.hump, "-")) ||
            ctx.body_text.try { |text| CacheableApi.own_field.matches?(text) } || false
        end

        # `/api/getMyInfo`
        class_getter hump : Regex { Utf8.tolerant(/(?<=[a-z\d])(?=[A-Z])/) }
        class_getter own_path : Regex { Utf8.tolerant(/[\/_\-](?:my-?page|pay-?slips?|salar(?:y|ies)|bookings?|reservations?|contacts|api-?keys?|credentials|me|my|mine|self|whoami|viewer|(?:current[_\-]?)?user(?:s|info|data)?|accounts?|profiles?|members?|customers?|patients?|carts?|baskets?|orders?|checkout|wallets?|balances?|invoices?|billing|payments?|transactions?|subscriptions?|messages?|inbox|notifications?|favou?rites?|wish-?lists?|sessions?|tokens?|addresses|cards?)(?![a-z])/i) }
        class_getter own_field : Regex { Utf8.tolerant(/"(?:(?:user|customer|member|account|patient|contact|billing|shipping)?_?(?:e-?mail(?:_?address)?|(?:first|last|full|user|nick|cust(?:omer)?|member|patient|guest|employee|recipient|receiver)_?(?:name|nm)|(?:phone|hp)(?:_?(?:no|num(?:ber)?))?|birth_?(?:day|date|dt|ymd)|(?:card|account|acct)_?(?:no|num(?:ber)?)|rrn|address_?(?:line_?)?1|balance)|(?:current_?|logged_?in_?)?user(?:_?(?:id|info|data))?|me|viewer|my_?\w+|profile|(?:customer|member|patient)(?:_?id)?|(?:cart|basket|order|invoice|subscription|session|conversation)(?:_?id)?|orders|cart_?items|(?:access|refresh|id|csrf|auth|session)_?token|ssn|iban|roles|permissions|dob|diagnosis|api_?keys)"\s*+:\s*+(?!null|false|""|\[\s*+\]|\{\s*+\})|"(?:mobile|cell|tel)(?:_?(?:no|num(?:ber)?|phone))?"\s*+:\s*+"[+(]?\d/i) }

        # Only an answer to GET or HEAD is reused without the server naming both a lifetime and the
        # URL it stands for (RFC 9110 §9.3.3): a GraphQL POST or a JSON write is not kept.
        private def private_answer?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          ctx.req.method.in?("GET", "HEAD") && CacheableApi.authenticated?(ctx, resp) && !public_document?(ctx, resp)
        end

        private def emit(ctx : Context, acc : Array(Detection), code : String, title : String, evidence : String,
                         severity : Store::Severity = Store::Severity::Medium) : Nil
          acc << Detection.new(code, Category::HEADERS, ctx.host, ctx.url, title, severity, evidence, ctx.fid)
        end

        # Does what the request or the answer carries look like a login? `geo=KR` and `basketCount=0` are
        # an app's cookies too, and nearly every one of the answers a CDN keeps for all is asked for with
        # some such.
        def self.signed_in?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          # Kept under the header or the cookie it came with, the answer is nobody else's (a CDN may not
          # ask, so Low).
          return true if AUTH_HEADERS.any? { |name| caller_header?(ctx, name) && !kept_under?(resp, name) }
          return true if resp.headers.get_all("Set-Cookie").any? { |line| session_cookie?(line.partition(';')[0]) }
          !kept_under?(resp, "Cookie") && session_sent?(ctx)
        end

        def self.kept_under?(resp : Proxy::Codec::RawResponse, name : String) : Bool
          resp.headers.get_all("Vary").any? { |v| v.split(',').any?(&.strip.compare(name, case_insensitive: true).==(0)) }
        end

        # A user's token. An API key is as often the one key of all visitors.
        AUTH_HEADERS = {"Authorization", "X-Auth-Token", "X-Access-Token", "X-Authorization", "X-Session-Token",
                        "X-JWT-Token", "Private-Token", "Access-Token", "Auth-Token"}

        # Does the header `name` of the request say who is asking? A script sends `Bearer undefined` before
        # anyone signed in, and a Supabase page its project's public key.
        def self.caller_header?(ctx : Context, name : String) : Bool
          ctx.req.headers.get_all(name).any? do |value|
            value = Utf8.subject(value)
            credentials = value.strip.rpartition(' ')[2]
            !Context.no_credential.matches?(value) && !credentials.in?(Auth::EMPTY_BASIC) && !SecretInUrl.supabase_anon?(credentials)
          end
        end

        def self.session_sent?(ctx : Context) : Bool
          ctx.session_sent?
        end

        def self.session_cookie?(pair : String) : Bool
          name = pair.partition('=')[0].strip
          SharedCache.session_ish.matches?(Utf8.subject(name)) && !tracking?(name.to_slice)
        end

        # Do the headers let a SHARED cache keep the answer and hand it to the next visitor? `private`
        # rules that out, and so does a request with `Authorization` unless `public`, `s-maxage` or
        # `must-revalidate` says otherwise (RFC 9111 §3.5). What is left is a copy in the user's own browser, and an answer
        # that names no lifetime at all.
        private def shared_cache?(ctx : Context, resp : Proxy::Codec::RawResponse, parts : Array(String)) : Bool
          return true if CacheControl.shared_storeable?(parts)
          return false if CacheControl.directive?(parts, "private")
          age = CacheControl.int(parts, "max-age")
          return false unless age ? age > 0 : lasts?(ctx, resp)
          ctx.req.headers.get?("Authorization").nil? || CacheControl.directive?(parts, "must-revalidate")
        end

        # `Expires` later than the answer itself.
        private def lasts?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          http_date(resp.headers.get?("Expires")).try(&.>(ctx.answered_at)) || false
        end

        # nil too for a day that is not in the calendar, on which `HTTP.parse_time` raises.
        private def http_date(value : String?) : Time?
          value.try { |date| HTTP.parse_time(date) }
        rescue ArgumentError
          nil
        end

        # application/json, application/*+json (problem+json, ld+json, …), text/json.
        private def json_api?(ctx : Context) : Bool
          Gori::MediaType.json_document?(ctx.content_type)
        end

        # The response is tied to a particular caller: the request authenticated with a Cookie or
        # a header of its own, or the response hands back a Set-Cookie (so it is establishing
        # or refreshing a session). Any of those means a shared cache serving this body to the
        # next visitor is a real disclosure; without them it is public data.
        #
        # Analytics and consent cookies do not count: a browser sends `_ga`/`_gid` with every
        # request to a site running Google Analytics, so a public JSON endpoint fetched by its own
        # marketing page looked authenticated. Nor do the cookies a CDN, bot manager or load
        # balancer sets on every visitor (`__cf_bm`, `AWSALB`), in either direction. Only a cookie
        # outside that set (any session, CSRF or app cookie) makes the response one user's.
        def self.authenticated?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          req = ctx.req.headers
          return true if AUTH_HEADERS.any? { |name| caller_header?(ctx, name) }
          return true if resp.headers.get_all("Set-Cookie").any? { |line| app_cookie?(line.to_slice, first_only: true) }
          req.get_all("Cookie").any? { |line| app_cookie?(line.to_slice) }
        end

        # The edge's cookies are `Cookies.edge?`; the last lines are display settings a page keeps for
        # visitors nobody signed in.
        TRACKING = CookieNames.new(
          {"_ga", "_gid", "_gat", "_gcl_au", "_fbp", "_fbc", "_clck", "_clsk",
           "_uetsid", "_uetvid", "_ttp", "_tt_enable_cookie", "ajs_anonymous_id", "ajs_user_id",
           "optanonconsent", "optanonalertboxclosed", "cookieconsent_status",
           "__gads", "__gpi", "__eoi", "hubspotutk", "__hstc", "__hssc", "__hssrc", "_dd_s", "_dd_s_v2",
           "cookieconsent", "cookieyes-consent", "euconsent-v2", "__stripe_mid", "__stripe_sid",
           "s_cc", "s_sq", "s_vi", "s_fid", "_scid", "_scid_r", "_sctr", "_pin_unauth",
           "_rdt_uuid", "li_fat_id", "_mkto_trk", "_vwo_uuid", "_vwo_uuid_v2",
           "_shopify_y", "_shopify_s", "__qca", "cto_bundle", "cto_bidid", "optimizelyenduserid", "tealeafakasid",
           "lang", "language", "locale", "next_locale", "i18next", "i18n_redirected", "theme", "tz", "timezone",
           # Named after a session or a token, and there before anyone signs in: Application
           # Insights, consent dialogs, pixels, session replay, chat windows and monitoring scripts.
           "ai_session", "ai_user", "didomi_token", "ttcsid", "tasessionid", "tltsid", "analytics_session_id",
           "quantummetricsessionid", "quantummetricuserid", "rl_session", "rl_anonymous_id", "rl_user_id", "rl_trait",
           "_gd_session", "_gd_visitor", "_gd_svisitor", "_parsely_session", "_parsely_visitor", "s_sess",
           "s_pers", "s_ecid", "mbox", "_twsid", "_twpid", "gpp_sid", "fpid", "fpgsid", "fpau", "fplc", "optimizelysession",
           "aatsession", "signals-sdk-session-id", "signals-sdk-user-id", "trwsa.sid", "sessiontimer", "utag_main", "__kla_id", "_cb",
           "fccdcf", "fcnec", "_pubcid", "_pubcid_cst", "_sharedid", "_sharedid_cst", "_sp_su",
           "lpsessionid", "lpvid", "bcsessionid", "da_sid", "da_lid", "xtsid", "xtvid", "dc_sid", "dc_session_id", "uuid_tt_dd", "yabs-sid",
           "lotame_domain_check", "wcs_bt", "_fwb", "_shopify_analytics", "_shopify_marketing",
           "dtcookie", "dtsa", "dtpc", "dtlatc", "rxvisitor", "rxvt", ".aspnet.consent", ".aspnetcore.culture",
           # Visitor numbers of ad exchanges and of measuring services, and what a script keeps beside them.
           "g_state", "_gtmeec", "_grecaptcha", "test_cookie", "receive-cookie-deprecation", "_cc_id", "__obref", "_scor_uid", "_zitok",
           "_yjsu_yjad", "_ly_su", "_kmpid", "dable_uid", "pcid", "nnb", "uids", "oaid", "oax", "apache", "af_id", "afuserid", "af_sync",
           "personalization_id", "guest_id_ads", "guest_id_marketing", "bcookie", "bscookie", "lidc", "li_sugr", "li_gc",
           "usermatchhistory", "analyticssynchistory", "yandexuid", "yuidss", "bidupsid", "cna", "isg", "tfstk", "xlly_s",
           "cb_user_id", "cb_group_id", "cb_anonymous_id", "drift_aid", "driftt_aid", "6suuid", "pardot", "at_check", "ir_pi", "ir_gbd",
           "_pcid", "_pctx", "_pcus", "__pvi", "__tbc", "__pat", "compass_uid", "cx_p", "cx_g", "__pdst",
           "usprivacy", "consentuuid", "otgppconsent", "_otpreferencessynced", "notice_behavior", "notice_preferences", "notice_gdpr_prefs", "cookiehub",
           # What WordPress and Magento keep for their own scripts.
           "wordpress_test_cookie", "private_content_version", "section_data_ids", "mage-messages"},
          {"_ga_", "_gat_", "_gac_", "_gcl_", "_dc_gtm_", "gtm_", "_hj", "amcv_", "amcvs_", "intercom-", "__utm",
           "_pk_id", "_pk_ses", "_ym_", "amp_", "ph_phc_", "sbjs_", "ttcsid_",
           "analytics_session_id.", "crisp-client", "kndctr_", "_evga_", "_sfid_", "_sp_id.", "_sp_ses.",
           "_cs_", "hm_lvt_", "hm_lpvt_", "hmaccount", "adrum_", "ab.storage.",
           "_trk_", "_harry_", "kampyle", "qsi_", "everest_", "sa-user-id", "panoramaid", "permutive-id", "sailthru_", "_lr_", "_lc2_fpi",
           "_cq_", "_biz_", "_iiq_", "_chartbeat", "_cb_", "___nrbi", "__rtbh.", "pbjs_", "rl_page_init_", "osano_consentmanager", "lpsid-",
           "baiduid", "wp-settings-", "mage-cache-", "mage-translation-"})
        MIXPANEL_PREFIX = "mp_".to_slice
        MIXPANEL_SUFFIX = "_mixpanel".to_slice

        # Does one Cookie line carry a crumb that is not analytics, consent or the edge's own?
        # `first_only` reads a Set-Cookie line, whose later crumbs are attributes. Walks the bytes:
        # this runs for every JSON response to a cookie-bearing request, and splitting the line
        # allocated a String per crumb (bench/probe_passive_bench --rules, `small JSON GET`).
        def self.app_cookie?(line : Bytes, first_only : Bool = false) : Bool
          i = 0
          while i < line.size
            stop = line.index(';'.ord.to_u8, i) || line.size
            eq = line.index('='.ord.to_u8, i)
            name = AsciiBytes.trim(line[i, {eq || stop, stop}.min - i])
            return true unless name.empty? || tracking?(name)
            return false if first_only
            i = stop + 1
          end
          false
        end

        # A cookie that is the same thing for a visitor nobody signed in: the edge's, an analytics or
        # consent script's, or a display setting.
        def self.tracking?(name : Bytes) : Bool
          # Akamai's mPulse, in capitals: `rt` is a refresh token.
          return true if Cookies.edge?(name) || name == "RT".to_slice
          return true if TRACKING.includes?(name)
          AsciiBytes.starts_with_ci?(name, MIXPANEL_PREFIX) && name.size >= MIXPANEL_SUFFIX.size &&
            AsciiBytes.starts_with_ci?(name[name.size - MIXPANEL_SUFFIX.size, MIXPANEL_SUFFIX.size], MIXPANEL_SUFFIX)
        end

        # The same bytes for everyone, whatever cookie came along: the discovery documents of
        # RFC 8615; a build artifact, whose name changes with its content (`immutable`); the
        # data of a page Next.js rendered ahead of any request (`/_next/data/` with a shared
        # lifetime); and a `.json` FILE a web server read from disk (a translation bundle), which
        # says so with `Last-Modified` and byte ranges, or with nginx's ETag where its gzip filter
        # took the ranges away, or stands in an S3 bucket. A request that sent `Authorization` keeps the finding, since the
        # server may have checked it before opening the file.
        private STATIC_JSON = {".json", ".map"}

        private def public_document?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          return false if CacheableApi.caller_header?(ctx, "Authorization")
          path = ctx.req.target.partition('?')[0]
          return true if public_path?(path) || CacheableApi.key_set?(ctx.body_text)
          said = {ctx.cache_control, document_control(ctx)}
          return true if said.any? { |parts| named_by_content?(ctx, parts, path) }
          return false unless STATIC_JSON.any? { |ext| path.ends_with?(ext) }
          return true if CacheableApi.next_data.matches?(path) && said.any? { |parts| CacheControl.int(parts, "s-maxage").try(&.>(0)) }
          return false unless modified = resp.headers.get?("Last-Modified")
          resp.headers.get?("Accept-Ranges").try(&.strip) == "bytes" || resp.headers.get?("Server").try(&.strip) == "AmazonS3" ||
            nginx_file_tag?(resp.headers.get?("ETag"), modified)
        end

        # An application of Next.js may stand under a path of its own (`/blog/_next/data/…`).
        class_getter next_data : Regex { Utf8.tolerant(/\A(?:\/[\w.\-]{1,40}){0,3}\/_next\/data\//) }

        # What the CDN is told to keep of an answer that the server itself calls private is no document.
        private def document_control(ctx : Context) : Array(String)
          own = ctx.cache_control
          CacheControl.directive?(own, "private") || CacheControl.directive?(own, "no-store") ? own : ctx.shared_cache_control
        end

        private def named_by_content?(ctx : Context, parts : Array(String), path : String) : Bool
          return true if a_year?(ctx, parts, path) && CacheableApi.hashed_file.matches?(path)
          parts.includes?("immutable") && !CacheControl.directive?(parts, "private") &&
            (parts.includes?("public") || CacheableApi.data_file.matches?(path))
        end

        # The other way to say `immutable`: a year for every cache, of a file with a hash for a name
        # (`horizon.specrules-5654ba2e.json`), and not a date, a number, the end of a UUID or a record's id in
        # MongoDB, which has 24 digits.
        class_getter hashed_file : Regex { Utf8.tolerant(/(?<!-[0-9a-f]{4}-[0-9a-f]{4})[.\-_](?=[a-f]*\d)(?=\d*[a-f])(?![0-9a-f]{24}\.)[0-9a-f]{8,64}(?:\.(?:min|[a-z]{2}(?:-[A-Za-z]{2,4})?)){0,2}\.(?:json|map)(?:\.(?:br|gz))?\z/) }

        # An export has one, and a file of the application's no person's.
        class_getter address : Regex { Utf8.tolerant(/"[\w.+\-]{1,64}@[\w\-]{1,63}(?:\.[\w\-]{1,63}){1,4}"/) }

        # One that was compressed ahead (`auth-fece0d784f570c85.min.en.json.br`) is a file, whoever may keep it.
        private def a_year?(ctx : Context, parts : Array(String), path : String) : Bool
          return false unless (CacheControl.int(parts, "max-age") || 0) >= 31_536_000
          return true if CacheControl.directive?(parts, "public")
          (path.ends_with?(".br") || path.ends_with?(".gz")) && !ctx.body_text.try { |text| CacheableApi.address.matches?(text) }
        end

        # `/api/users/john.doe` is none.
        class_getter data_file : Regex { Utf8.tolerant(/\.(?:\w{0,6}json|map|gltf|webmanifest)\z/i) }

        # The site's metadata, and a web app's manifest.
        private def public_path?(path : String) : Bool
          path.starts_with?("/.well-known/") || path.ends_with?("/manifest.json") || path.ends_with?(".webmanifest")
        end

        # The public keys an identity provider signs with (`/oauth2/v1/keys`), unless one of them came
        # with its private half.
        def self.key_set?(text : String?) : Bool
          return false unless text && text.bytesize < Context::BODY_CAP
          key_set.matches?(text) && !private_key.matches?(text)
        end

        class_getter key_set : Regex { Utf8.tolerant(/\A\s*+\{\s*+"keys"\s*+:\s*+\[\s*+\{[^{}]*?"kty"/) }
        class_getter private_key : Regex { Utf8.tolerant(/"(?:d|k)"\s*+:/) }

        # nginx tags a file `"<modified>-<size>"`, both in hex, weak once the answer is compressed.
        private def nginx_file_tag?(etag : String?, modified : String) : Bool
          stamp = etag.try(&.strip.lchop("W/").strip('"').partition('-')[0].to_i64?(16)) || return false
          http_date(modified).try(&.to_unix) == stamp
        end

        private def success?(resp : Proxy::Codec::RawResponse) : Bool
          s = resp.status
          s >= 200 && s < 300
        end

        private def body_empty?(ctx : Context) : Bool
          b = ctx.detail.response_body
          b.nil? || b.empty?
        end

        # Returns a short human reason when the response is (likely) storeable, else nil.
        private def cacheable_reason(ctx : Context, parts : Array(String), expires : String?, pragma : String?) : String?
          if parts.empty?
            # Expires in the past / 0 / -1 plus Pragma: no-cache is the old HTTP/1.0 stack —
            # treat that as not cacheable even without Cache-Control.
            return nil if expires_disables?(ctx, expires) && pragma_no_cache?(pragma)
            return "missing Cache-Control"
          end
          # The header was split once across ALL physical field lines. directive?/int are then
          # allocation-free name checks over that token list; `SharedCache` uses the same parser.
          max_age = CacheControl.int(parts, "max-age")
          s_maxage = CacheControl.int(parts, "s-maxage")
          return nil if stale_on_arrival?(parts, max_age, s_maxage)
          return "Cache-Control: public" if CacheControl.directive?(parts, "public")
          return "s-maxage=#{s_maxage}" if s_maxage.try(&.>(0))
          return "max-age=#{max_age}" if max_age.try(&.>(0))
          # private/no-cache alone still lets a browser keep a copy (must revalidate at
          # best). For JSON APIs we want no-store; flag when neither no-cache nor max-age=0
          # is present either — pure `private` or empty directives.
          if CacheControl.directive?(parts, "private") && !CacheControl.directive?(parts, "no-cache") && max_age != 0
            return "private without no-store/no-cache"
          end
          nil
        end

        # Kept, but not reused without asking, by any cache: `public, max-age=0, must-revalidate`, which
        # Vercel puts on every answer. `public` adds nothing to a lifetime of zero.
        private def stale_on_arrival?(parts : Array(String), max_age : Int64?, s_maxage : Int64?) : Bool
          return true if parts.includes?("no-cache")
          max_age == 0 && (s_maxage.nil? || s_maxage == 0) && !CacheControl.serves_stale?(parts)
        end

        private def pragma_no_cache?(pragma : String?) : Bool
          CacheControl.directive?(CacheControl.parse(pragma), "no-cache")
        end

        # Expires values that mean "already stale" / do not cache.
        private def expires_disables?(ctx : Context, expires : String?) : Bool
          return false unless exp = expires.try(&.strip)
          return true if exp == "0" || exp == "-1"
          # HTTP-date in the past — best-effort parse; on failure don't suppress the issue.
          http_date(exp).try(&.<=(ctx.answered_at)) || false
        end

        private def evidence_for(parts : Array(String), reason : String) : String
          if parts.empty?
            reason
          else
            v = parts.join(", ")
            v.size > 80 ? "#{v[0, 80]}…" : v
          end
        end
      end
    end
  end
end
