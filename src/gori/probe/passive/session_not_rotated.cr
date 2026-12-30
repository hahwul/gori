require "json"
require "uri"
require "./rule"
require "./cacheable_api"
require "./cookies"
require "./secret_in_url"
require "./session_cookie_in_body"
require "../../media_type"
require "../../sign_in"
require "../../url"

module Gori
  module Probe
    module Passive
      # A sign-in that worked and left the visitor with the session id they came with (category "cookies").
      # Whoever knew the id before, because they planted it with an XSS, from a sibling subdomain or on a
      # shared machine, is signed in as well: session fixation. A server should issue a new id the moment a
      # password was taken.
      #
      # Everything has to be there in one exchange: a POST with one password in it, to a path that says
      # sign-in, or from a page that does; a session cookie of the kind that only names a record on the server
      # (`PHPSESSID`, `JSESSIONID`, `connect.sid`); and an answer that says yes, by redirecting to somewhere
      # that is neither the form nor an error, or in JSON. When the answer sets that cookie anew, sets another
      # that may be the login (`.ASPXAUTH`), or hands out a token, the old id is not the login.
      #
      # Known misses: a login answered with a page, one that asks for a second factor, and a form whose
      # address says nothing of a sign-in.
      class SessionNotRotated < Rule
        def info : RuleInfo
          RuleInfo.new("session_not_rotated", "Session id kept across sign-in",
            "Flags a successful password sign-in whose response issues no new session id (session fixation).",
            Category::COOKIES)
        end

        # A cookie store (Rails, Flask) writes the login into the value, which changes by itself.
        class_getter server_side : Regex { /\A(?:__(?:host|secure)-)?(?:phpsessid|jsessionid|asp\.net_sessionid|aspsessionid[a-z]{8}|connect\.sid|sails\.sid|ci_sessions?|cfid|cftoken|sessionid|session_?id|sess_?id|sid|session|[a-z0-9]{1,24}[_\-.]?(?:sessid|sessionid|sid))\z/i }

        # All of these see an address with its camel humps taken apart, in lower case.
        #
        # Steps that take a password and are no sign-in, and ones that are none unless a segment is one's name.
        class_getter other_step : Regex { /forgot|(?<![a-z])(?:reset|recover|sudo|re-?auth|share|join|invite|sign-?_?up|enrol|verif|delete|unlock|smtp|settings|connections?(?![a-z])|t?otp|mfa|2fa|two-?_?(?:step|factor))/ }
        class_getter unless_named : Regex { /(?<![a-z])(?:regist|passw|pwd|change|update|confirm|create)|\/users?\z/ }
        class_getter named : Regex { /\/(?:log-?_?[io]n|sign-?_?(?:in|on)|sessions?|j_security_check)(?:\.[a-z]{2,5})?(?:\/|\z)/ }
        class_getter sign_in_path : Regex { /log-?_?[io]n|sign-?_?in|(?<![a-z])(?:(?:web|o)?auth(?:enticate|entication|ori[sz]e)?|sessions?)(?![a-z])|(?:check|user)-?_?auth|auth-?_?(?:check|user)|security_check/ }
        # A page with the form on it, not `/settings/login-and-security`.
        class_getter sign_in_page : Regex { /(?<![a-z])(?:log-?_?[io]n|sign-?_?(?:in|on))(?![a-z]|[\-_](?:and|history|activity|security|settings|methods?|options?|alerts?|sessions?))|\/sessions?(?:\/|\z)|auth\/?\z/ }
        # Where one that failed, or is not done yet, sends the browser on; and a token on the way there.
        class_getter not_yet : Regex { /err(?:or|=)|fail|denied|invalid|(?:in|not.{0,3})correct|disabled|suspend|unauth|expired|retry|(?<!un)(?<!b)locked|blocked(?![\-_](?:dates?|days?|times?|slots?))|wrong|verif|approv(?!als|ed)|challenge|captcha|passcode|webauthn|authenticator|u2f|(?:second|two).?(?:factor|step)|login=|(?<![a-z])(?:t?otp|mfa|2fa|err|bad|duo|sms|pin(?!-?board)|codes?|choose.?method|security.?questions?)(?![a-z])|send.?code|[?&](?:msg|message|reason|alert|notice)=|[?&#]\w{0,20}(?:token|jwt|ticket)=/ }
        class_getter yes : Regex { Utf8.tolerant(/"(?:success|ok|authenticated|is_?authenticated|logged_?in|is_?logged_?in)"\s*+:\s*+(?:true|1)\b|"(?:status|result)"\s*+:\s*+(?:"(?:success|ok|succeeded)"|true\b)|"(?:error|has_?errors?)"\s*+:\s*+false\b|"(?:result|success)"\s*+:\s*+"Y"|"(?:user|member|account|profile)"\s*+:\s*+\{\s*+"(?!exists)|"(?:message|msg)"\s*+:\s*+"(?:(?:logged|signed)[ -]?in\b(?! users?\b)|(?:log-?in|sign-?in|authentication)(?: was| is)? success)/i) }
        class_getter no : Regex { Utf8.tolerant(/"(?:success|ok|valid|authenticated|is_?authenticated|logged_?in|is_?logged_?in)"\s*+:\s*+(?:false|0|null)|"login(?:_?yn)?"\s*+:\s*+(?:false|"N")|(?:\A\s*+|"(?:user|account|member|profile|data|result)"\s*+:\s*+)\{[^{}\[\]]{0,2000}?"(?:is_?)?locked"\s*+:\s*+true|"(?:result|data|is_?login|login_?yn)"\s*+:\s*+(?:false|"(?:N|false)")|"\w{0,20}(?:result|status)"\s*+:\s*+"(?:fail|error|false)|"err(?:or)?_?(?:code|no)"\s*+:\s*+(?:"(?!0*+"|success|ok"|none"|null")[^"]|-?[1-9])|"code"\s*+:\s*+[45]\d\d\b|"errors?"\s*+:\s*+(?:"[^"]|true|\{\s*+"|\[\s*+[^\]\s])/i) }
        # A refusal that only the message says, in an envelope that says yes: `{"ok":true,"message":"Wrong password"}`.
        class_getter refusal : Regex { Utf8.tolerant(/"(?:message|msg|(?:error|err|status|result|return|ret)_?(?:message|msg|text)|reason|detail|description)"\s*+:\s*+"[^"]{0,160}?(?:invalid|incorrect|wrong|fail|denied|not[ _](?:found|match|exist|valid|correct|allowed|registered|recogni[sz]ed|authori[sz]ed)|(?:does|do|did)(?: not|n.t) (?:match|exist)|(?<!un)(?<!b)locked|disabled|suspended|unauth|mismatch|try again|no such|일치하지|맞지 ?않|(?:아이디|비밀번호|정보|이메일|계정)[^"]{0,40}?확인(?:해|하세|하시| ?바랍)|잘못|실패|올바르지|존재하지|정확하지|틀[렸립]|正しく(?:あり|な)|失敗|错误|錯誤|失败|不正确|不存在)/i) }
        # What the message of a login that went well says, whatever else the envelope does. There are too many
        # ways to say no to know them all (`Your password has expired`, `휴면 계정입니다`).
        class_getter message : Regex { Utf8.tolerant(/"(?:message|msg)"\s*+:\s*+"([^"]{2,512})"/i) }
        class_getter welcome : Regex do
          english = /(?<!un)(?<!not )(?<!without )success|welcome|(?<!be )(?<!not )(?:logged|signed)[ \-]?in|log-?in (?:ok|done|complete)|(?<![a-z])ok(?![a-z])|(?<!un)(?<!not )authenticated|granted|(?<![a-z])h(?:ello|i)(?![a-z])/i
          korean = /(?:성공|완료)(?! ?(?:하지|되지|할 수))|(?:로그인|처리|확인) ?(?:되(?!지)|됐|됨|했|하였)|환영|반갑|(?<!비)정상(?![^"]{0,24}(?:않|못|아니|아닙))/i
          others = /(?<!不)(?<!未)成功|歓迎|欢迎|歡迎|ようこそ|ログインしました|完了しました|[ée]xito|bienven|réussi|sucesso|bem-?vind|(?<!nicht )erfolg(?!los)|willkommen|angemeldet|benvenut|riuscit|başarı|hoş ?geldin|(?<!не )успешн|добро пожаловать|(?<!tidak )berhasil|(?<!không )thành công/i
          Utf8.tolerant(/#{english}|#{korean}|#{others}/)
        end
        class_getter owner : Regex { Utf8.tolerant(/"(?:user|member|account|profile)"\s*+:\s*+\{\s*+"/i) }
        # A second step, or a login that is not the cookie: a token, a new session id, a JWT of any name.
        class_getter hands_out : Regex { Utf8.tolerant(/verif(?!ied)|(?:needs?|requires?|pending|await\w{0,3}|device)[_\- ]?approval|challenge|captcha|passcode|webauthn|u2f|(?:second|two).?(?:factor|step)|(?:(?<![a-z])(?:t?otp|mfa|2fa)|(?-i:(?<=[a-z])(?:Totp|TOTP|Otp|OTP|Mfa|MFA|2fa|2FA)))(?!_?(?:enabled|active|at)"\s*+:\s*+(?:false|null|0))|sms[_\-]?(?:code|verif|auth|challenge)|"(?![\w\-]{0,24}(?:csrf|xsrf))(?:[\w\-]{0,24}(?:token|jwt)|access|key|session_?id|sid)"\s*+:\s*+["{]|"auth_?code"\s*+:\s*+"(?=[^"\d]{0,64}\d)[^"\s]{12}|"eyJ[\w\-]{8}/i) }

        # Answers that hand the token out in a header.
        TOKEN_HEADERS = {"Authorization", "X-Auth-Token", "X-Access-Token", "X-Token"}

        MAX_BODY   = 16 * 1024
        MAX_FIELDS = 64
        MIN_VALUE  = 16
        # Of a cookie that may be the login instead.
        MIN_LOGIN = 12

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.req.method == "POST" && (resp = ctx.response)
          return unless held = session_cookie(ctx)
          path = path_of(ctx.req.target)
          return if other_step?(path)
          return unless signs_in?(ctx, path) && accepted?(ctx, resp, path) && !renewed?(ctx, resp, held)
          acc << Detection.new("session_not_rotated", Category::COOKIES, ctx.host, ctx.url,
            "Session id is not renewed at sign-in", Store::Severity::Medium, evidence_text(held[0]), ctx.fid)
        end

        private def path_of(target : String) : String
          Url.origin_path(Utf8.subject(target)).partition(/[?#]/)[0]
        end

        # `/Account/logOn` as `/account/log-on`.
        private def plain(address : String) : String
          address.gsub(/(?<=[a-z])(?=[A-Z])/, "-").downcase
        end

        private def other_step?(path : String) : Bool
          path = plain(path)
          SessionNotRotated.other_step.matches?(path) || (SessionNotRotated.unless_named.matches?(path) && !SessionNotRotated.named.matches?(path))
        end

        # A value of the kind that a login goes by, not `ann.smith` or `2026-12-30`.
        private def login_value?(value : String) : Bool
          value.size >= MIN_VALUE || (value.size >= MIN_LOGIN && value.each_char.any?(&.ascii_number?) && value.each_char.any?(&.ascii_letter?))
        end

        private def session_cookie(ctx : Context) : {String, String}?
          ctx.req.headers.get_all("Cookie").each do |line|
            Utf8.subject(line).split(';') do |crumb|
              name, eq, value = crumb.partition('=')
              name, value = name.strip, value.strip.strip('"')
              next if eq.empty? || !SessionNotRotated.server_side.matches?(name) || CacheableApi.tracking?(name.to_slice)
              # ColdFusion numbers its `CFID`.
              next if value.bytesize < MIN_VALUE || SessionCookieInBody.other_name.matches?(name)
              return {name, value}
            end
          end
          nil
        end

        # One password with something in it, on a path or from a page that says sign-in.
        private def signs_in?(ctx : Context, path : String) : Bool
          page = page_of(ctx)
          return false unless SessionNotRotated.sign_in_path.matches?(plain(path)) || (page && SessionNotRotated.sign_in_page.matches?(plain(page)))
          return false unless body = ctx.request_body_text
          return false if body.empty? || body.bytesize > MAX_BODY
          passwords = [] of String
          fields(ctx, body) do |name, value|
            name = SecretInUrl.normalize(name.rpartition('[')[2].rchop(']'))
            passwords << value if SecretInUrl.password_name?(name) && !name.starts_with?("bind") && !SecretInUrl.password_action.matches?(name)
          end
          passwords.size == 1 && !passwords[0].empty?
        end

        # The page the form was on.
        private def page_of(ctx : Context) : String?
          ctx.req.headers.get?("Referer").try { |referer| path_of(referer) }
        end

        private def fields(ctx : Context, body : String, & : String, String ->) : Nil
          type = ctx.req.headers.get?("Content-Type")
          if Gori::MediaType.json_document?(type)
            return unless root = Gori::RawJson.claims(body)
            root.first(MAX_FIELDS).each do |name, value|
              if text = value.as_s?
                yield name, text
              elsif inner = value.as_h?
                inner.first(MAX_FIELDS).each { |key, member| yield key, member.as_s if member.as_s? }
              end
            end
          elsif Gori::MediaType.essence(type) == "application/x-www-form-urlencoded"
            body.split('&', MAX_FIELDS) do |pair|
              name, _, value = pair.partition('=')
              yield (URI.decode_www_form(name) rescue name).scrub, value
            end
          end
        end

        private def accepted?(ctx : Context, resp : Proxy::Codec::RawResponse, path : String) : Bool
          return false if TOKEN_HEADERS.any? { |name| resp.headers.has?(name) }
          case resp.status
          when 301, 302, 303 then moved_on?(ctx, resp.headers.get?("Location"), path)
          when 204           then true
          when 200, 201
            # PHP says `text/html` of what it echoes.
            return false unless Gori::MediaType.json_document?(ctx.content_type) || ctx.json_answer?
            return false unless (text = ctx.body_text) && text.bytesize <= MAX_BODY
            SessionNotRotated.yes.matches?(text) && !SessionNotRotated.no.matches?(text) && !SessionNotRotated.hands_out.matches?(text) &&
              !refused?(spelled(text))
          else false
          end
        end

        private def refused?(text : String) : Bool
          return true if SessionNotRotated.refusal.matches?(text)
          return false if SessionNotRotated.owner.matches?(text)
          said = text.scan(SessionNotRotated.message).map(&.[1]).select(&.each_char.any?(&.letter?))
          !said.empty? && said.none? { |message| SessionNotRotated.welcome.matches?(message) }
        end

        # PHP writes every letter beyond ASCII as `\uXXXX`.
        private def spelled(text : String) : String
          return text unless text.includes?("\\u")
          text.gsub(/\\u([0-9a-f]{4})/i) { |_, m| (code = m[1].to_i(16)).in?(0xD800..0xDFFF) ? '\uFFFD' : code.chr }
        end

        # To the page behind the form, not back to it.
        private def moved_on?(ctx : Context, location : String?, path : String) : Bool
          return false unless location && !(location = Utf8.subject(location).strip).empty?
          return false if location.includes?('\0') || path.includes?('\0')
          address = local(location)
          return false if SessionNotRotated.not_yet.matches?(plain(address))
          to = same(landing(path, address.partition(/[?#]/)[0]))
          return false if to == same(path) || SignIn.page?(to) || other_step?(to)
          # A page that keeps its path to itself leaves the front page, or one above the form's target.
          form = page_of(ctx).try { |page| same(page) }.presence
          form ? to != form : !to.empty? && !same(path).starts_with?("#{to}/")
        end

        # The path, query and fragment of a `Location`: a host's name says nothing.
        private def local(location : String) : String
          return location unless location.starts_with?("//") || location.matches?(/\A[A-Za-z][A-Za-z0-9+.\-]*:\/\//)
          rest = location.partition("//")[2]
          (at = rest.index(/[\/?#]/)) ? rest[at..] : "/"
        end

        # `index.php` and `../members/` behind `/admin/check.php`.
        private def landing(path : String, to : String) : String
          return path if to.empty?
          to.starts_with?('/') ? to : Path.posix(path.rpartition('/')[0] + "/", to).normalize.to_s
        end

        # One spelling for the addresses of one page: `/admin/`, `/admin`, `/admin/index.php`.
        private def same(path : String) : String
          path.downcase.sub(/\/(?:index|default)\.[a-z]{2,5}\z/, "/").rstrip('/')
        end

        # Does the answer set the cookie to something else, or another that may hold the login?
        private def renewed?(ctx : Context, resp : Proxy::Codec::RawResponse, held : {String, String}) : Bool
          resp.headers.get_all("Set-Cookie").any? do |line|
            segments = Utf8.subject(line).split(';')
            name, _, value = segments[0].partition('=')
            name, value = name.strip, value.strip.strip('"')
            next value != held[1] if name.compare(held[0], case_insensitive: true) == 0
            next false if !login_value?(value) || CacheableApi.tracking?(name.to_slice) || name.matches?(/csrf|xsrf|flash|lang|locale/i)
            !Cookies.deletion?(segments, ctx)
          end
        end
      end
    end
  end
end
