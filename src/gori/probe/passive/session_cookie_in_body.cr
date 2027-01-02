require "uri"
require "./rule"
require "./secrets"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # A session cookie the response body prints back (category "infoleak"). `HttpOnly` keeps a script
      # from reading the cookie, and a page that carries its value gives it to the script anyway: with
      # any XSS on the origin, `fetch("/that/page")` is a session theft. A debug page, `phpinfo()`, an
      # echo endpoint and a page that writes its session id into a script all do this.
      #
      # `HttpOnly` is not visible in a request, so the value itself has to say whether a script can
      # already read it: one that also stands elsewhere in the request (a bearer, a custom header, a
      # form field) was put there by a script, and one the response sets again without `HttpOnly` is
      # open anyway. Either way there is nothing to report.
      #
      # Only a cookie named as a session or login one counts, with a value too long and too mixed to
      # turn up by chance. Evidence is the cookie's name, never its value.
      class SessionCookieInBody < Rule
        def info : RuleInfo
          RuleInfo.new("session_cookie_in_body", "Session cookie echoed in a response body",
            "Flags a session cookie's value printed in the response body, where a script can read it despite HttpOnly.",
            Category::INFOLEAK)
        end

        MIN_VALUE = 16
        # A browser sends as many cookies as a site sets, and each is one search of the body.
        MAX_COOKIES = 8

        class_getter session_name : Regex do
          /\A(?:__(?:host|secure)-)?(?:phpsessid|jsessionid\w*|asp\.net_sessionid|\.?aspxauth|aspsessionid\w*|\.aspnet(?:core)?\.\S+|cftoken|connect\.sid|s?sess[0-9a-f]{32}|wordpress_(?:logged_in|sec)_\w+|sid|ssid|jwt|[\w.\-]*(?:session(?:[_\-.]?(?:id|key|token|data))?|sess(?:[_\-.]?id)?|[_\-.]sid)|(?:[\w.\-]*[_\-.])?(?:auth|authn|sso|login|remember(?:[_\-.]?me|_(?:web|user|admin)_\w+)?|(?:auth|access|refresh|id|session|login|user|api|bearer|sso|jwt|remember)[_\-.]?token|token))\z/i
        end
        # Given to every visitor, or no login: analytics, anti-forgery, a cart, a device, a conversation,
        # the group of an experiment (YouTube's `__Secure-ROLLOUT_TOKEN`), the time of the last visit.
        # Each word from its start: `real_estate_session` holds no state.
        class_getter other_name : Regex { /csrf|xsrf|antiforgery|(?:\A|[_\-.])(?:last|visit|anon|guest|analytic|device|pixel|rollout|experiment|variant|consent|nonce|correlation|culture|(?:chat|conversation|track|tracking|cart|basket|state|ai|sp|ab|ga|ph|mp)(?:[_\-.]|\z))/i }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless resp = ctx.response
          sent = session_cookies(ctx.req.headers.get_all("Cookie"))
          given = session_cookies(issued(ctx, resp)).reject { |(name, _)| sent.any?(&.[0].== name) || (embedded?(ctx) && SessionCookieInBody.visitor_id.matches?(name)) }
          return if sent.empty? && given.empty?
          return unless text = ctx.client_body_text || ctx.body_text
          sent.select! { |(name, value)| printed?(text, value) && !form_token?(text, name, value) }
          given.select! { |(_, value)| printed?(text, value) && !handed_on?(text, value) }
          (sent + given).each do |(name, value)|
            next if script_has?(ctx, resp, name, value)
            acc << Detection.new("session_cookie_in_body", Category::INFOLEAK, ctx.host, ctx.url,
              "Session cookie value in a response body", Store::Severity::Medium, evidence_text(name), ctx.fid)
          end
        end

        # A page or a script may print the cookie in the very answer that sets it. JSON that does is a login's,
        # for a client that keeps no cookies.
        private def issued(ctx : Context, resp : Proxy::Codec::RawResponse) : Array(String)
          return [] of String unless ctx.html? || ctx.js?
          resp.headers.get_all("Set-Cookie").compact_map do |line|
            segments = Utf8.subject(line).split(';')
            segments[0] if segments.any?(&.strip.compare("httponly", case_insensitive: true).== 0) && !Cookies.deletion?(segments, ctx)
          end
        end

        # `/cart;jsessionid=…`: a server that does not know yet whether the browser keeps its cookie writes it
        # into the links and the forms of the first page. So does one that has a form send a token twice.
        private def handed_on?(text : String, value : String) : Bool
          return false unless at = AsciiBytes.index(text.to_slice, value.to_slice)
          before = Utf8.subject(String.new(text.to_slice[{at - FIELD_WINDOW, 0}.max...at]))
          SessionCookieInBody.link_parameter.matches?(before) || SessionCookieInBody.field.matches?(before)
        end

        # What a frame or a script of another site sets on its first answer numbers a visitor, and the script
        # gets the number to send along: a chat window, a log of visits. It has the maker's name in front
        # (`acme_session_id`). Under a name that a framework gives, it may as well be a login page's.
        class_getter visitor_id : Regex { /\A(?!(?:__(?:host|secure)-)?(?:phpsessid|jsessionid|asp\.net_|aspsession|_?session|.*(?:login|admin|user|member|auth|sso)))[\w.\-]+session[_\-.]?id\z/i }

        private def embedded?(ctx : Context) : Bool
          ctx.req.headers.get?("Sec-Fetch-Site").try(&.strip) == "cross-site" && !ctx.req.headers.get?("Sec-Fetch-Dest").try(&.strip).in?(nil, "document")
        end

        # A token that a form sends beside its cookie is compared with it, and proves a form and no login.
        # Only the name tells it from a login's (`admin_token`), so it has to say so, or to be the
        # `github_token` of a form that goes to GitHub, which is none that GitHub gave out. Steam's
        # `sessionid` is such a one too. Each place where the page has the value counts: a script that
        # holds it as well is no form.
        private def form_token?(text : String, name : String, value : String) : Bool
          page, wanted = text.to_slice, value.to_slice
          own = SessionCookieInBody.form_name.matches?(name) && !SessionCookieInBody.issued_token.matches?(value)
          steam, from = false, 0
          MAX_PLACES.times do
            unless at = AsciiBytes.index(page, wanted, from)
              return from > 0 && (own || steam)
            end
            before = Utf8.subject(String.new(page[{at - FIELD_WINDOW, 0}.max...at]))
            if SessionCookieInBody.steam.matches?(before)
              steam = true
            elsif !SessionCookieInBody.field.matches?(before)
              return false
            end
            from = at + wanted.size
          end
          false
        end

        MAX_PLACES = 8

        class_getter steam : Regex { /\bg_sessionID\s*+=\s*+["']\z/ }
        class_getter form_name : Regex { /(?:\A|[_\-.])(?:form|page|request|submit|action|github)[_\-.]token\z/i }
        # A JWT, and what GitHub gives out.
        class_getter issued_token : Regex { /\A(?:eyJ|EAA[A-Z]|gh[a-z]_|github_pat_|[0-9a-f]{40}\z)/ }

        FIELD_WINDOW = 400

        class_getter link_parameter : Regex { /(?:[;?&]|\\u0026|\\x26|%3[Bb]|%3[Ff]|%26)[\w.\-]{1,30}(?:=|%3[Dd])\z/ }
        # Whatever the field is called: a framework names its cookie and its field each in its own way.
        class_getter field : Regex { /<(?:input|meta)\b[^<>]*\z/i }

        private def session_cookies(lines : Array(String)) : Array({String, String})
          found = [] of {String, String}
          lines.each do |line|
            Utf8.subject(line).split(';') do |crumb|
              name, eq, value = crumb.partition('=')
              value = value.strip.strip('"')
              next if eq.empty? || value.bytesize < MIN_VALUE || !mixed?(value)
              name = name.strip
              next if CacheableApi.tracking?(name.to_slice) || SessionCookieInBody.other_name.matches?(name)
              next unless SessionCookieInBody.session_name.matches?(name)
              found << {name, value}
              return found if found.size >= MAX_COOKIES
            end
          end
          found
        end

        # LinkedIn's `JSESSIONID` (`ajax:4821…`) is its anti-forgery token.
        # Letters and digits both: a number alone may be an order's, letters alone a word's. Classic
        # ASP's id is capitals only. A date, an address of either kind and a name with a number behind
        # it are no id.
        class_getter random : Regex { /\A(?!\d{4}-\d\d-\d\d|[a-z]++(?:[._\-][a-z]++)++\d{0,4}\z)(?!ajax:|.*(?:@|%40|:\/\/|%3A%2F%2F))(?:(?=[^A-Za-z]*[A-Za-z])(?=[^\d]*\d)|[A-Z]{20,}\z)/ }

        private def mixed?(value : String) : Bool
          SessionCookieInBody.random.matches?(value)
        end

        # As sent, or decoded, which is how a server prints `s%3Aabc…`.
        private def printed?(text : String, value : String) : Bool
          return true if AsciiBytes.index(text.to_slice, value.to_slice)
          decoded = decode(value)
          decoded != value && decoded.bytesize >= MIN_VALUE && !AsciiBytes.index(text.to_slice, decoded.to_slice).nil?
        end

        private def script_has?(ctx : Context, resp : Proxy::Codec::RawResponse, name : String, value : String) : Bool
          ctx.once! # the value may stand in the Referer
          return true if ctx.req.headers.any? { |h| h.name.compare("Cookie", case_insensitive: true) != 0 && AsciiBytes.index(h.value.to_slice, value.to_slice) }
          return true if AsciiBytes.index(ctx.req.target.to_slice, value.to_slice)
          return true if ctx.request_body_text.try { |body| AsciiBytes.index(body.to_slice, value.to_slice) }
          resp.headers.get_all("Set-Cookie").any? { |line| open_cookie?(ctx, line, name) }
        end

        private def open_cookie?(ctx : Context, line : String, name : String) : Bool
          segments = Utf8.subject(line).split(';').map(&.strip)
          segments[0].partition('=')[0].strip == name && !Cookies.deletion?(segments, ctx) &&
            segments.none? { |s| s.compare("httponly", case_insensitive: true) == 0 }
        end

        private def decode(value : String) : String
          value.includes?('%') ? URI.decode(value).scrub : value
        end
      end
    end
  end
end
