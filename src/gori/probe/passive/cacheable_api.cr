require "./rule"
require "../../ascii_bytes"
require "./cache_control"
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
          # Only an answer to GET or HEAD is reused without the server naming both a lifetime and the
          # URL it stands for (RFC 9110 §9.3.3): a GraphQL POST or a JSON write is not kept.
          return unless ctx.req.method.in?("GET", "HEAD")
          return unless authenticated?(ctx, resp)
          return if public_document?(ctx, resp)

          parts = ctx.cache_control
          return if CacheControl.directive?(parts, "no-store")

          if reason = cacheable_reason(parts, resp.headers.get?("Expires"), resp.headers.get?("Pragma"))
            emit(ctx, acc, "cacheable_json", "JSON response may be cached (#{reason})", evidence_for(parts, reason))
          end
        end

        private def emit(ctx : Context, acc : Array(Detection), code : String, title : String, evidence : String) : Nil
          acc << Detection.new(code, Category::HEADERS, ctx.host, ctx.url,
            title, Store::Severity::Medium, evidence, ctx.fid)
        end

        # application/json, application/*+json (problem+json, ld+json, …), text/json.
        private def json_api?(ctx : Context) : Bool
          Gori::MediaType.json_document?(ctx.content_type)
        end

        # The response is tied to a particular caller: the request authenticated with a Cookie or
        # an Authorization header, or the response hands back a Set-Cookie (so it is establishing
        # or refreshing a session). Any of those means a shared cache serving this body to the
        # next visitor is a real disclosure; without them it is public data.
        #
        # Analytics and consent cookies do not count: a browser sends `_ga`/`_gid` with every
        # request to a site running Google Analytics, so a public JSON endpoint fetched by its own
        # marketing page looked authenticated. Nor do the cookies a CDN, bot manager or load
        # balancer sets on every visitor (`__cf_bm`, `AWSALB`), in either direction. Only a cookie
        # outside that set (any session, CSRF or app cookie) makes the response one user's.
        private def authenticated?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          req = ctx.req.headers
          return true if req.get?("Authorization").try { |v| !v.strip.empty? }
          return true if resp.headers.get_all("Set-Cookie").any? { |line| CacheableApi.app_cookie?(line.to_slice, first_only: true) }
          req.get_all("Cookie").any? { |line| CacheableApi.app_cookie?(line.to_slice) }
        end

        TRACKING_COOKIES = {"_ga", "_gid", "_gat", "_gcl_au", "_fbp", "_fbc", "_clck", "_clsk",
                            "_uetsid", "_uetvid", "_ttp", "ajs_anonymous_id", "ajs_user_id",
                            "optanonconsent", "optanonalertboxclosed", "cookieconsent_status",
                            "__cf_bm", "__cflb", "_cfuvid", "cf_clearance", "awsalb", "awsalbcors",
                            "awsalbtg", "awsalbtgcors", "awselb", "awselbcors", "arraffinity",
                            "arraffinitysamesite", "_abck", "ak_bmsc", "bm_sz", "bm_sv", "bm_mi", "datadome",
                            "__gads", "__gpi", "__eoi", "hubspotutk", "__hstc", "__hssc", "__hssrc", "_dd_s",
                            "cookieconsent", "cookieyes-consent", "euconsent-v2", "__stripe_mid", "__stripe_sid",
                            "s_cc", "s_sq", "s_vi", "s_fid", "_scid", "_scid_r", "_sctr", "_pin_unauth",
                            "_rdt_uuid", "li_fat_id", "_mkto_trk", "_vwo_uuid", "_vwo_uuid_v2"}.map(&.to_slice)
        TRACKING_PREFIXES = {"_ga_", "_gat_", "_gac_", "_gcl_", "_hj", "amcv_", "amcvs_", "intercom-", "__utm", "_pk_id", "_pk_ses", "_ym_", "amp_",
                             "bigipserver", "incap_ses_", "visid_incap_", "nlbi_"}.map(&.to_slice)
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

        private def self.tracking?(name : Bytes) : Bool
          return true if TRACKING_COOKIES.any? { |t| t.size == name.size && AsciiBytes.starts_with_ci?(name, t) }
          return true if TRACKING_PREFIXES.any? { |pre| AsciiBytes.starts_with_ci?(name, pre) }
          AsciiBytes.starts_with_ci?(name, MIXPANEL_PREFIX) && name.size >= MIXPANEL_SUFFIX.size &&
            AsciiBytes.starts_with_ci?(name[name.size - MIXPANEL_SUFFIX.size, MIXPANEL_SUFFIX.size], MIXPANEL_SUFFIX)
        end

        # The same bytes for everyone, whatever cookie came along: the discovery documents of
        # RFC 8615, and a `.json` FILE a web server read from disk (a translation bundle), which
        # says so with `Last-Modified` and byte ranges. A request that sent `Authorization` keeps
        # the finding, since the server may have checked it before opening the file.
        private def public_document?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          return false if ctx.req.headers.get?("Authorization")
          path = ctx.req.target.partition('?')[0]
          return true if path.starts_with?("/.well-known/")
          path.ends_with?(".json") && !resp.headers.get?("Last-Modified").nil? &&
            resp.headers.get?("Accept-Ranges").try(&.strip) == "bytes"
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
        private def cacheable_reason(parts : Array(String), expires : String?, pragma : String?) : String?
          if parts.empty?
            # Expires in the past / 0 / -1 plus Pragma: no-cache is the old HTTP/1.0 stack —
            # treat that as not cacheable even without Cache-Control.
            return nil if expires_disables?(expires) && pragma_no_cache?(pragma)
            return "missing Cache-Control"
          end
          # The header was split once across ALL physical field lines. directive?/int are then
          # allocation-free name checks over that token list; `SharedCache` uses the same parser.
          return "Cache-Control: public" if CacheControl.directive?(parts, "public")
          if (n = CacheControl.int(parts, "s-maxage")) && n > 0
            return "s-maxage=#{n}"
          end
          max_age = CacheControl.int(parts, "max-age")
          if (n = max_age) && n > 0
            return "max-age=#{n}"
          end
          # private/no-cache alone still lets a browser keep a copy (must revalidate at
          # best). For JSON APIs we want no-store; flag when neither no-cache nor max-age=0
          # is present either — pure `private` or empty directives.
          if CacheControl.directive?(parts, "private") && !CacheControl.directive?(parts, "no-cache") && max_age != 0
            return "private without no-store/no-cache"
          end
          nil
        end

        private def pragma_no_cache?(pragma : String?) : Bool
          CacheControl.directive?(CacheControl.parse(pragma), "no-cache")
        end

        # Expires values that mean "already stale" / do not cache.
        private def expires_disables?(expires : String?) : Bool
          return false unless exp = expires.try(&.strip)
          return true if exp == "0" || exp == "-1"
          # HTTP-date in the past — best-effort parse; on failure don't suppress the issue.
          t = Time::Format::HTTP_DATE.parse(exp)
          t <= Time.utc
        rescue
          false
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
