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
        class_getter no : Regex { Utf8.tolerant(/"(?:success|ok|valid|authenticated|is_?authenticated|logged_?in|is_?logged_?in)"\s*+:\s*+(?:false|0|null)|"login(?:_?yn)?"\s*+:\s*+(?:false|"N")|(?:\A\s*+|"(?:user|account|member|profile|data|result)"\s*+:\s*+)\{[^{}\[\]]{0,2000}?"(?:is_?)?locked"\s*+:\s*+true|"(?:result|is_?login|login_?yn)"\s*+:\s*+(?:false|"(?:N|false)")|"(?:(?:log-?in|auth(?:entication)?|return|ret|res|response|api|request|proc(?:ess)?)_?)?(?:result|status)"\s*+:\s*+"(?:fail|error|false)|"err(?:or)?_?(?:code|no)"\s*+:\s*+(?:"(?!(?:[a-z]{0,2}0*+|[a-z]?200|0x0|\s*+-?|no?|none|null|ok|normal|completed?)"|[^"]{0,40}?(?:suc|no_?err))[^"]|-?(?!200\b)[1-9])|"code"\s*+:\s*+[45]\d\d\b|"errors?"\s*+:\s*+(?:"[^"]|true|\{\s*+"|\[\s*+[^\]\s])/i) }
        # A refusal that only the message says, in an envelope that says yes: `{"ok":true,"message":"Wrong password"}`.
        class_getter refusal : Regex { Utf8.tolerant(/"(?:message|msg|(?:error|err|status|result|return|ret)_?(?:message|msg|text)|reason|detail|description)"\s*+:\s*+"[^"]{0,160}?(?:invalid|incorrect|wrong|fail|denied|not[ _](?:found|match|exist|valid|correct|allowed|registered|recogni[sz]ed|authori[sz]ed)|(?:does|do|did)(?: not|n.t) (?:match|exist)|(?<!un)(?<!b)locked|disabled|suspended|unauth|mismatch|try again|no such|일치하지|맞지 ?않|(?:아이디|비밀번호|정보|이메일|계정)[^"]{0,40}?확인(?:해|하세|하시| ?바랍)|잘못|실패|올바르지|존재하지|정확하지|틀[렸립]|正しく(?:あり|な)|失敗|错误|錯誤|失败|不正确|不存在)/i) }
        class_getter nothing : Regex { Utf8.tolerant(/"data"\s*+:\s*+(?:false|"(?:N|false)")/) }
        # There is no end of ways to say no (`Outside of working hours`, `휴면 계정입니다`), and fewer to say yes. So the
        # message of an answer has to say yes, in the words of `welcome`, and nothing that turns it around: a negation,
        # a limit, something to be done first, or the password, which nobody mentions who has let one in.
        class_getter doubt : Regex do
          english = %q(\bnot\b|n(?:'|’|&#39;)t\b|\bno (?:longer|such|access|account|user|active|permission)|\bnever\b|\bunsuc|\bcannot\b|\bunable|\balready|\banother|\belsewhere|password|passcode|credential|activat|expir|\block(?:ed|out)|suspend|pending|inactive|unknown|\bfirst\b|\bbefore\b|require|\bmust\b|\bneed|\blimit|\bmax|exceed|too many|\btry\b|\battempt|denied|reject|refus|restrict|contact\b|\bdevices?\b|concurrent|duplicate|(?<!no )(?<!no_)(?<!without )\berrors?\b)
          korean = %q(않|없(?!음)|못|아니|아닌|아닙|불가|초과|만료|휴면|정지|중지|탈퇴|제한|이미|비밀 ?번호|필요|중복|후(?:에)? ?(?:이용|로그인|다시|접속|사용)|다른 (?:곳|기기|장소|브라우저|pc)|잠[겼긴금김]|거부|차단|대기|비정상|미승인|미인증|정상적인 (?:접근|경로)|(?:오류|에러)(?! ?없))
          eastern = %q((?<!エラーはあり)(?<!エラーがあり)(?<!問題あり)(?<!問題はあり)ません|(?:で|し|れ)ない|既に|期限|ロック|必要|無効|停止|パスワード|失敗|異常|不|未|非|锁|鎖|过期|過期|密码(?!正确)|密碼|禁|错(?!误)|(?<!无)(?<!没有)错误|錯|异常|无法|無法|还没|還沒|限制|停用)
          western = %q(\bn(?:icht|on|ie|ão|iet|e|em|ej)\b|\bn['’](?:a|est)|\bkein|\bgeen\b|\bikke\b|\binte\b|\btidak\b|\bbelum\b|\bkhông\b|\bchưa\b|(?<!\p{L})(?:не|нет)(?!\p{L})|\bdeğil|\bpas\b|\bsin (?:éxito|acceso|permiso)|\bsem (?:sucesso|acesso|permiss)|başarısız|\bzuerst\b|mot de passe|passwor[td]|contraseña|senha|парол|şifre|parola|mật khẩu|kata sandi|has[łl]o|heslo|jelszó|wachtwoord|lösenord|adgangskode|salasana|فشل|غير)
          Utf8.tolerant(Regex.new("#{english}|#{korean}|#{eastern}|#{western}", Regex::Options::IGNORE_CASE))
        end
        class_getter welcome : Regex do
          english = %q(suc+e(?:s|ed)|welcome|(?:logged|signed)[ \-_]?[io]n|log-?in[ _]?(?:ok|done|complete|accepted)|\A(?:log|sign)[ \-_]?in\z|(?<![a-z])ok(?![a-z])|_ok\b|(?-i:[a-z]O[kK]\b)|(?<![a-z])(?:authenticated|authori[sz]ed|granted|h(?:ello|i)|good (?:morning|afternoon|evening|day)|completed?|done|normal|good|great|correct|glad|nice|thanks?|verified|valid|accepted|approved|processed|passed)(?![a-z])|authentication (?:ok|passed|complete)|redirect|dashboard|last (?:login|visit)|(?:user|member) found|you(?:'| a)re (?:all set|in)\b|session[ .](?:created|started|established|opened)|no[ _]?errors?)
          korean = %q(성공|완료|(?:로그인|접속|인증|승인|조회|처리|확인|저장)(?:이|을)? ?(?:되(?!지)|됐|됨|했|하(?:였|셨)|합니다|중)|\A(?:로그인|확인|통과|일치)(?: 처리)?\z|정상|환영|반갑|안녕|어서 ?오|이동합|(?:이상|오류|에러|문제) ?없|좋은 하루|즐거운 하루|일치합니다|(?:마지막|최근) ?(?:접속|로그인))
          eastern = %q(成功|完了|歓迎|ようこそ|(?:ログイン|サインイン|認証|処理|承認|確認)(?:が|を)?(?:しました|され|できました|中|OK\b)|正常|[お](?:かえり|帰り)なさい|こんにちは|おはよう|こんばんは|いらっしゃい|移動します|エラーなし|(?:エラーは|問題)ありません|前回ログイン|欢迎|歡迎|已登[录入錄]|完成|通[过過]|[您你]好|跳转|正在登[录入錄]|登[录入錄]中|已处理|上次登录|无错误|没有错误|\A无\z)
          western = %q(connecté|connexion (?:réussie|effectuée|établie)|succès|bienven|\bbon(?:jour|soir)\b|réussi|erfolgreich|angemeldet|eingeloggt|willkommen|\bhallo\b|\bguten (?:tag|morgen|abend)|[ée]xito|(?<![a-z])correct[oa]\b|sesión iniciada|iniciado sesión|concedid|\bhola\b|sucesso|efetuad|realizad|(?<![a-z])autenticad|bem[ \-]?vind|\bol[áa]\b|effettuat|completata|riuscit|benvenut|\bciao\b|buongiorno|gelukt|geslaagd|ingelogd|welkom|inloggad|välkommen|lyckades|logget in[nd]|velkommen|onnistui|tervetuloa|zalogowan|pomyślnie|\bwita[jm]|powiodło się|\budane\b|suk[cs]es|úsp[ěe]|přihlášen|vítejte|sikeres|üdvöz|succes|reușit|bine ați|başar[ıi]|yapıldı|hoş ?geldin|merhaba|выполнен|успе[хш]|вошли|(?<!\p{L})авторизованы|пожаловать|здравствуйте|привет|готово|виконано|успіш|ласкаво|επιτυχ|καλώς|بنجاح|تم تسجيل|مرحب|نجاح|موفق|خوش آمدید|בהצלחה|ברוכ?ים? הב|ברוך הב|सफल|स्वागत|สำเร็จ|ยินดีต้อนรับ|thành công|chào|berhasil|selamat datang|berjaya|matagumpay)
          Utf8.tolerant(Regex.new("#{english}|#{korean}|#{eastern}|#{western}", Regex::Options::IGNORE_CASE))
        end
        # A number of the result, or nothing at all: `S0000`, `N/A`.
        class_getter no_words : Regex { /\A\s*+(?:[a-z]\d*|null|none|n\/a|true)\s*+\z/i }
        # What only a visitor is given who was let in: where to go on, and who they are.
        class_getter let_in : Regex { Utf8.tolerant(/"(?:redirect|next|return|landing|target|main)_?(?:url|uri|to|page|path)?"\s*+:\s*+"([^"]{1,512})"|"(?:user|member|login|emp|mb)_?(?:id|name|no|nm|seq)"\s*+:\s*+(?:"[^"]|[1-9])/i) }
        # Where an envelope keeps its own message, and not one of somebody's inbox.
        ENVELOPES = Set{"result", "data", "response", "header", "status", "error", "body", "meta"}
        class_getter owner : Regex { Utf8.tolerant(/"(?:login_?)?(?:user|member|account|profile)(?:_?info)?"\s*+:\s*+\{\s*+"/i) }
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
          said = messages(text).reject { |message| message.includes?('\uFFFD') || message.each_char.none?(&.letter?) || SessionNotRotated.no_words.matches?(message) }
          return SessionNotRotated.nothing.matches?(text) if said.empty?
          return true if said.any? { |message| SessionNotRotated.doubt.matches?(message) }
          said.none? { |message| SessionNotRotated.welcome.matches?(message) } && !let_in?(text)
        end

        private def let_in?(text : String) : Bool
          return false unless m = SessionNotRotated.let_in.match(text)
          to = m[1]? || return true
          !SessionNotRotated.not_yet.matches?(plain(to)) && !SignIn.page?(to.partition(/[?#]/)[0]) && !other_step?(to)
        end

        private def messages(text : String) : Array(String)
          found = [] of String
          return found unless root = Gori::RawJson.claims(text)
          root.each do |name, value|
            if message?(name)
              found << value.as_s if value.as_s?
            elsif ENVELOPES.includes?(name.downcase)
              value.as_h?.try &.each { |key, member| found << member.as_s if message?(key) && member.as_s? }
            end
          end
          found.map { |message| Utf8.subject(message) }
        end

        private def message?(name : String) : Bool
          name.matches?(/\A(?:(?:result|return|ret|res|response|status)_?)?(?:message|msg)\z/i)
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
