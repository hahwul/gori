require "../../cache_status"
require "./rule"
require "./cache_control"
require "./cacheable_api"
require "./cors"
require "./site"

module Gori
  module Probe
    module Passive
      # What a shared cache is allowed to keep, and what it keys that copy on. Both findings are the
      # same failure seen from two sides: a proxy/CDN storing one client's response and handing it
      # to the next.
      #
      #   * `cacheable_set_cookie` (headers) — the response both SETS a cookie and tells a shared
      #     cache it may store it. Whoever the cache serves that copy to is issued the same
      #     `Set-Cookie`: a session shared between strangers if it is a session cookie, and a CSRF
      #     token everyone holds if it is that. This is the CDN-in-front-of-a-logged-in-page bug.
      #   * `cors_no_vary_origin` (cors) — the response ECHOES the request `Origin` into
      #     `Access-Control-Allow-Origin` while being cacheable and NOT varying on `Origin`. The
      #     cached copy carries one requester's origin in a header the next requester's browser will
      #     read, so the allowlist a cache serves has nothing to do with who is asking.
      #
      # Both gate on the server having said so EXPLICITLY, never on the heuristic "no directives,
      # so a cache may guess". That guess is true of most of the web and would make this rule fire
      # everywhere. `cacheable_set_cookie` requires `public` / `s-maxage` (a shared cache was
      # invited), or a session cookie on an answer whose headers say it came out of a shared cache,
      # whatever it had been told; `cors_no_vary_origin` also fires on a positive `max-age` (RFC 9111 lets a shared
      # cache honour that) but not on `private`, which is the server telling shared caches to keep
      # out — a `private, max-age=60` API response is a browser cache, not a CDN.
      #
      # `CacheableApi` is the neighbour, not the overlap: it asks whether a JSON BODY may be stored
      # at all (and gates on the response being authenticated), where this asks what a SHARED cache
      # does with the response's headers. A JSON login response can legitimately be both.
      class SharedCache < Rule
        def info : RuleInfo
          RuleInfo.new("shared_cache", "Shared-cache exposure",
            "Flags a Set-Cookie on a publicly cacheable response, a session cookie on one served from a shared cache, and a reflected CORS origin cached without Vary: Origin.",
            Category::HEADERS)
        end

        # Cookie names whose being shared between clients is a session compromise rather than a
        # hygiene note. Matched as a substring of the downcased name, so `__Host-session_id`,
        # `XSRF-TOKEN` and `remember_me` all land here.
        # Also Drupal's `SESS` and a hash, GitHub's `_gh_sess`, WordPress's `wordpress_logged_in_…` and
        # ASP.NET's own; not the `sId` of `anonymousId`. Koa's is `koa.sess`, and those of CAS, OpenAM,
        # Mellon, TYPO3 and PrestaShop say nothing of the kind. `Authorization` is one, and `author_id` is not.
        class_getter session_ish : Regex { /session|sess_|(?:_|\b)sess\b|(?:_|\b)sso\b|(?:\A|keycloak)_identity\b|\b(?:castgc|tgc|iplanetdirectorypro|mellon-cookie|[fb]e_typo_user|li_at|mysapsso2|obssocookie|xf_user)\b|sess[0-9a-f]{16}|sessid|\Aprestashop-[0-9a-f]{32}\z|auth(?!or(?!i[sz]ation))|token|jwt|login|logged_?in|remember|csrf|xsrf|\.aspnet(?!(?:core)?\.(?:consent|culture|mvc\.cookietempdata))|(?-i:sid|SID|Sid)\b/i }

        MAX_COOKIE_NAMES = 3

        def each_time? : Bool
          true
        end

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          check_set_cookie(ctx, resp, ctx.shared_cache_control, acc)
          check_cors_vary(ctx, resp, ctx.cache_control, acc) # a browser's own copy is one too
        end

        private def check_set_cookie(ctx : Context, resp : Proxy::Codec::RawResponse,
                                     parts : Array(String), acc : Array(Detection)) : Nil
          cookies = resp.headers.get_all("Set-Cookie")
          return if cookies.empty?
          return unless ctx.req.method.in?("GET", "HEAD") # an answer to POST is not reused
          return if withholds_set_cookie?(parts)
          storeable = CacheControl.shared_storeable?(parts) && !CacheControl.always_revalidated?(parts)
          why = storeable ? directive_evidence(parts) : served_from_cache(resp)
          return unless why
          cookies = kept_cookies(cookies, ctx)
          return if cookies.empty?
          names = cookies.compact_map { |cookie| cookie_name(cookie) }
          severity = kept_severity(names, cookies, ctx, resp)
          title = "Set-Cookie on a response #{storeable ? "a shared cache may store" : "served from a shared cache"}"
          return unless storeable || cookies.any? { |c| session?(c) }
          acc << Detection.new("cacheable_set_cookie", Category::HEADERS, ctx.host, ctx.url, title, severity, "#{named(names)} (#{why})", ctx.fid)
        end

        # What the kept cookies are worth: a session High, and any other Medium. An answer that a cache
        # just served has passed whoever set them up, so an experiment there is Low, but not what names a
        # person, holds a basket or is a token (`access=eyJ…`). So is the number that something in front of
        # the site gives a browser along with a style sheet or a picture. Nobody gets anything from the
        # country or the flag of another visitor (`geo=KR`). An anti-forgery token that everyone holds
        # opens no account by itself, nor does what Auth.js gives a visitor before the sign-in.
        private def kept_severity(names : Array(String), cookies : Array(String), ctx : Context, resp : Proxy::Codec::RawResponse) : Store::Severity
          logins = cookies.select { |c| session?(c) }
          return Store::Severity::High if logins.any? { |c| !SharedCache.anti_forgery.matches?(Utf8.subject(c.partition('=')[0])) }
          return Store::Severity::Medium unless logins.empty?
          return Store::Severity::Low if cookies.all? { |c| nobodys?(c.partition(';')[0]) }
          return Store::Severity::Medium if names.any? { |n| SharedCache.personal.matches?(n) } || cookies.any? { |c| Cookies.token?(c) }
          return Store::Severity::Low if CacheStatus.classify(resp.headers).hit?
          asset?(ctx) && cookies.none? { |c| SharedCache.php_session.matches?(Utf8.subject(c)) } ? Store::Severity::Low : Store::Severity::Medium
        end

        # PHP sends its session with a script too, and an application may call it what it likes: by the names
        # of CakePHP, Magento, Symfony, Yii, Zen Cart and FuelPHP, or by what PHP itself writes for an id.
        class_getter php_session : Regex { /\A\s*+(?:cakephp|adminhtml|(?:[\w\-]*[_\-])?(?:frontend|backend)|symfony|zenid|fuelcid|concrete5)\s*+=|\A[^=;]*+=\s*+"?(?:[0-9a-z]{26}|[0-9a-z]{32}|[0-9a-f]{40})"?\s*+(?:;|\z)/i }

        class_getter anti_forgery : Regex { /[cx]srf|forgery|requestverificationtoken|(?:authjs|next-auth)\.(?:callback-url|state|nonce|pkce)/i }

        private def asset?(ctx : Context) : Bool
          type = Gori::MediaType.essence(ctx.ct_low || "") || return false
          ctx.js? || Cors.file_type.matches?(type) || Cors.media_type.matches?(type)
        end

        private def session?(cookie : String) : Bool
          name = cookie_name(cookie)
          !name.nil? && SharedCache.session_ish.matches?(name) && !Cookies.state?(cookie.partition(';')[0].partition('=')[2])
        end

        # `cart=17` is a setting by its value alone. A place or a display setting is one by its name.
        private def nobodys?(pair : String) : Bool
          name = Utf8.subject(pair.partition('=')[0])
          SharedCache.setting_name.matches?(name) || (Cookies.setting_value?(pair) && !SharedCache.personal.matches?(name))
        end

        class_getter setting_name : Regex { /(?:\A|[_\-.])(?:geo(?:ip|info|data|[_\-]?(?:country|location))?|country(?:_?code)?|user_location|theme)\z|timezone/i }

        class_getter personal : Regex { /(?:\A|[_\-.])(?:is_?)?(?:admin|staff|role|vip|premium)s?\z|\A(?:is_?)?(?:tier|plan|level|perm(?:ission)?)s?\z|user|(?:\A|[_\-.])u?id\z|account|member|customer|cart|basket|order|profile|email/i }

        # The cookies a CDN or a load balancer adds (`__cf_bm`, `AWSALB`) are put on the answer
        # after its own cache, on every static file of the site.
        # Nor is a cookie that is being taken away anyone's session.
        private def kept_cookies(cookies : Array(String), ctx : Context) : Array(String)
          made = ctx.response.try { |resp| served_at(ctx, resp) }
          cookies.select do |c|
            CacheableApi.app_cookie?(c.to_slice, first_only: true) && !sticky?(c) && !Cookies.deletion?(c.split(';'), ctx) &&
              !(made && set_behind_cache?(c, *made))
          end
        end

        # A load balancer's note of the machine that answered, by the names of Azure, HAProxy and others
        # (`SERVERID`, `gateway-affinityCORS`), or by what ingress-nginx writes in any of them
        # (`1700000000.123.45.6789|0123…`). It names nobody.
        class_getter balancer : Regex { /\A\s*+(?:[\w.\-]*affinity(?:cors)?|serverid)\s*+=|\A[^=;]*+=\s*+\d{10}\.\d{1,6}\.\d{1,6}\.\d{1,6}\|[0-9a-f]{32}\s*+(?:;|\z)/i }

        private def sticky?(cookie : String) : Bool
          SharedCache.balancer.matches?(Utf8.subject(cookie))
        end

        # When a copy left the cache and when it had come there. Some caches keep the `Date` of the answer and
        # some write their own, which the time of the capture tells apart.
        private def served_at(ctx : Context, resp : Proxy::Codec::RawResponse) : {Int64, Int64}?
          age = resp.headers.get?("Age").try(&.strip.to_i?) || return
          return unless age > FETCH_TIME
          date = resp.headers.get?("Date").try { |value| CookieDate.parse(value) }.try(&.to_unix) || return
          seen = ctx.row.created_at // 1_000_000
          {date, date + age}.each { |now| return {now, now - age} if (seen - now).abs <= CLOCKS_APART }
        end

        CLOCKS_APART = 5

        # A cookie that runs out a round time after the copy was served was not in it: the edge adds the
        # country, an experiment, a visit to each answer it sends.
        private def set_behind_cache?(cookie : String, served : Int64, stored : Int64) : Bool
          expires = cookie.split(';').find(&.lstrip.downcase.starts_with?("expires=")) || return false
          at = CookieDate.parse(expires.partition('=')[2]).try(&.to_unix) || return false
          round_minutes?(at - served) && !round_minutes?(at - stored)
        end

        private def round_minutes?(seconds : Int64) : Bool
          seconds > 0 && (seconds + 2) % 60 <= 4
        end

        private def named(names : Array(String)) : String
          shown = names.first(MAX_COOKIE_NAMES).join(" ")
          names.size > MAX_COOKIE_NAMES ? "#{shown} …" : shown
        end

        # What these add to an answer: Cloudflare, Vercel, Netlify and Akamai. None of them stores an answer
        # with a cookie, nor does Fastly (`X-Served-By: cache-icn1450023-ICN`) unless told to, and all
        # of them run code at the edge that sets one behind the cache.
        EDGE_HEADERS = {"CF-Cache-Status", "X-Vercel-Cache", "X-NF-Request-ID", "Akamai-GRN", "X-Akamai-Transformed"}

        # A cache that kept the answer against what its headers ask says so itself.
        private def served_from_cache(resp : Proxy::Codec::RawResponse) : String?
          age = resp.headers.get?("Age").try(&.strip.to_i?) || return nil
          return nil unless age > 0 && CacheStatus.classify(resp.headers).hit? && !(age <= FETCH_TIME && passed_on?(resp))
          return nil if EDGE_HEADERS.any? { |name| resp.headers.get?(name) }
          return nil if resp.headers.get?("X-Served-By").try(&.starts_with?("cache-"))
          "served from cache, Age: #{age}"
        end

        # A cache that went to the origin says so (`X-Cache: cp5027 miss, cp5027 pass`), and then a small
        # `Age` is how long that took. With a greater one the `MISS` is an inner cache's, stored along.
        FETCH_TIME = 10

        private def passed_on?(resp : Proxy::Codec::RawResponse) : Bool
          said = {"X-Cache", "X-Cache-Status", "X-Proxy-Cache"}.flat_map { |name| resp.headers.get_all(name) }
          !said.empty? && said.none? { |v| SharedCache.cache_hit.matches?(Utf8.subject(v)) } &&
            said.any? { |v| SharedCache.cache_miss.matches?(Utf8.subject(v)) }
        end

        class_getter cache_hit : Regex { /hit|stale|revalidated|updating/i }
        class_getter cache_miss : Regex { /(?:\b|_)(?:miss|pass|bypass)\b/i }

        # Is `acao` the Origin of this request, and another site's? A host's own, and that of the site it
        # belongs to (`https://acme.test` at `static.acme.test`), is as likely the one value it ever answers
        # with.
        private def echoed?(ctx : Context, acao : String) : Bool
          origin = ctx.request_origin.try(&.strip)
          return false unless origin && !origin.empty? && acao == origin
          Site.host(origin).try { |host| whose(host) } != whose(ctx.host)
        end

        # Each bucket and each API of Amazon's is somebody's own.
        private def whose(host : String) : String
          SharedCache.amazon.matches?(host) ? host.downcase : Site.of(host)
        end

        class_getter amazon : Regex { /\.amazonaws\.com(?:\.cn)?\z/i }

        private def check_cors_vary(ctx : Context, resp : Proxy::Codec::RawResponse,
                                    parts : Array(String), acc : Array(Detection)) : Nil
          return unless ctx.req.method.in?("GET", "HEAD") # nor is a preflight's, or that to POST
          # Exactly one ACAO, for the reason `Cors` documents: with zero or several the browser
          # fails the check outright, so there is no cached policy to get wrong.
          acao_all = resp.headers.get_all("Access-Control-Allow-Origin")
          return unless acao_all.size == 1
          acao = acao_all.first.strip
          # `*` and `null` are CONSTANTS — the same bytes whoever asks — so a cache serving them to
          # the next requester serves exactly what the server would have. Only a value that varies
          # with the request can be mis-served, and the one way to know passively that it varies is
          # to catch it echoing THIS request's Origin.
          return if acao.empty? || acao == "*" || acao.downcase == "null"
          return unless echoed?(ctx, acao)
          # `private` bars shared caches even when `max-age` is set; a per-user browser copy of
          # one origin's ACAO cannot be served to another origin.
          return unless CacheControl.storeable?(parts)
          return if CacheControl.directive?(parts, "private") || CacheControl.always_revalidated?(parts)
          return if varies_on_origin?(resp)
          acc << Detection.new("cors_no_vary_origin", Category::CORS, ctx.host, ctx.url,
            "Reflected CORS origin on a cacheable response without Vary: Origin",
            Store::Severity::Low, "#{acao[0, 80]} (#{directive_evidence(parts)})", ctx.fid)
        end

        # `no-cache="Set-Cookie"` (RFC 9111 §5.2.2.4) lets a shared cache keep the page but never
        # replay the named field without revalidating with the origin, which is the long-standing
        # way to cache a page that also sets a cookie. `private="Set-Cookie"` (§5.2.2.7) bars a
        # shared cache from storing the field at all. Either way no stranger receives the cookie.
        private def withholds_set_cookie?(parts : Array(String)) : Bool
          parts.any? do |part|
            name, eq, arg = part.partition('=')
            next false if eq.empty? || !{"no-cache", "private"}.includes?(name.strip)
            arg.strip.strip('"').split(',').any? { |field| field.strip == "set-cookie" }
          end
        end

        # `Vary` may be split across several headers (RFC 9110 §5.3 field-value combination), so
        # read them all. `Vary: *` means the response is never reused for another request, which is
        # a stricter answer than naming Origin and is equally safe.
        private def varies_on_origin?(resp : Proxy::Codec::RawResponse) : Bool
          resp.headers.get_all("Vary").any? do |v|
            v.scrub.downcase.split(',').any? do |tok|
              t = tok.strip
              t == "origin" || t == "*"
            end
          end
        end

        # `name` from a `Set-Cookie: name=value; …` line; nil for the attribute-only garbage a
        # malformed header can be. Only the NAME is ever read — the value is the secret.
        private def cookie_name(header : String) : String?
          first = header.split(';', 2)[0]
          eq = first.index('=') || return nil
          name = first[0...eq].strip.scrub.gsub(/[^\x20-\x7e]/, "")
          name = name[0, 48] if name.size > 48
          name.empty? ? nil : name
        end

        # The directive that made this storeable, for the evidence string. Reported rather than the
        # whole header so a long `Cache-Control` cannot bloat the issue row.
        private def directive_evidence(parts : Array(String)) : String
          return "Cache-Control: public" if CacheControl.directive?(parts, "public")
          if n = CacheControl.int(parts, "s-maxage")
            return "s-maxage=#{n}" if n > 0
          end
          if n = CacheControl.int(parts, "max-age")
            return "max-age=#{n}" if n > 0
          end
          "cacheable"
        end
      end
    end
  end
end
