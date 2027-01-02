require "uri"
require "./rule"
require "./secrets"
require "./json_objects"
require "./account_step"
require "../../media_type"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # A value that proves who the user is, returned in the JSON answer to whoever asked (category
      # "infoleak"): the one-time code the server just sent by SMS or mail, a password reset token or
      # link, the seed of an authenticator app, a password in clear text. Each is account takeover on
      # its own: ask for a victim's code, read it in the answer.
      #
      # A field name is only a hint, so the value must have the shape of the thing and the exchange
      # must not be one where the server hands it out by design:
      #   * a value the request carried is an echo (`{"otp":"482913"}` posted to be checked);
      #   * a reset token given for a code, a password or an answer is the next step of the flow;
      #   * a TOTP seed is shown once at enrolment, next to its `otpauth://` URI or QR code;
      #   * a password an administrator has just issued is shown to them once;
      #   * a password counts only in the record of a user (an e-mail address or a user name beside
      #     it), since a language file, a form schema and a meeting invitation have a `password` too.
      #
      # Known misses: a code under a name that has other uses (`code`, a status number far more often;
      # `confirmationCode`, a booking's; `passcode`, a meeting's), and a record cut by the body cap
      # before its user name.
      class AuthSecretInResponse < Rule
        def info : RuleInfo
          RuleInfo.new("auth_secret_in_response", "Authentication secret in response",
            "Flags a one-time code, password reset token or link, TOTP seed or plaintext password returned in a JSON response.",
            Category::INFOLEAK)
        end

        # Keys are compared in lower case without `_`, `-`, `.` and spaces.
        OTP_KEYS = Set{"otp", "otpcode", "otpvalue", "otppin", "onetimepassword", "onetimecode", "onetimepasscode", "onetimepin",
                       "smsotp", "smscode", "mobileotp", "phoneotp", "emailotp", "emailcode", "loginotp", "logincode",
                       "verificationcode", "verifycode", "emailverificationcode", "phoneverificationcode", "smsverificationcode",
                       "mobileverificationcode", "mfacode", "2facode", "twofacode", "twofactorcode", "resetcode",
                       "resetotp", "passwordresetcode", "resetpasswordcode", "resetpasswordotp", "forgotpasswordcode", "forgotpasswordotp",
                       "debugotp", "otpdebug", "devotp", "testotp", "generatedotp", "userotp", "signupotp", "registerotp", "otpnumber"}
        # What Korean and Chinese services call one. A card payment's approval has the same names, a document its number.
        PROOF_NUMBER_KEYS = Set{"authno", "certno", "authnum", "certnum", "authnumber", "certnumber", "authcode", "certcode",
                                "smsauthno", "smsauthnum", "smsauthcode", "smscertno", "smscertnum", "hpauthno", "hpcertno",
                                "phoneauthno", "phoneauthcode", "mobileauthno", "emailauthno", "emailauthnum", "emailauthcode"}
        # The same where a telephone or a mailbox was named. Else they are the digits of a product or of a case.
        CHECK_NUMBER_KEYS = Set{"verifyno", "verifynum", "verifynumber", "vcode", "validatecode", "checkcode"}
        # In the answer of a forgotten-password step only.
        STEP_KEYS        = Set{"token", "link", "url"}
        RESET_TOKEN_KEYS = Set{"resettoken", "passwordresettoken", "resetpasswordtoken", "forgotpasswordtoken",
                               "forgotpwdtoken", "resetpwdtoken", "pwdresettoken", "passwordresetkey", "resetpasswordkey"}
        RESET_LINK_KEYS = Set{"resetlink", "reseturl", "passwordresetlink", "passwordreseturl", "resetpasswordlink",
                              "resetpasswordurl", "forgotpasswordlink", "forgotpasswordurl"}
        SEED_KEYS = Set{"totpsecret", "totpseed", "totpkey", "otpsecret", "otpsecretkey", "otpseed", "mfasecret", "2fasecret", "twofasecret",
                        "twofactorsecret", "google2fasecret", "googleauthsecret", "googleauthenticatorsecret", "authenticatorsecret",
                        "authenticatorkey", "gasecret"}
        PASSWORD_KEYS = Set{"password", "passwd", "pwd", "userpassword", "userpwd", "loginpassword", "accountpassword", "adminpassword",
                            "plainpassword", "plaintextpassword", "passwordplain", "cleartextpassword", "rawpassword", "memberpassword", "memberpwd",
                            "userpw", "memberpw", "loginpw", "mempw", "loginpwd", "mempwd", "mbpassword"}
        # A password the server made up. An administrator who creates an account is shown it.
        ISSUED_KEYS = Set{"temppassword", "temporarypassword", "tmppassword", "initialpassword", "generatedpassword", "newpassword",
                          "defaultpassword"}
        USER_KEYS = Set{"username", "loginid", "loginname", "accountname", "user", "login", "nickname"}
        # What Korean sites call the name somebody signs in with, and others a number of theirs.
        USER_ID_KEYS = Set{"userid", "memberid", "memid", "mbid"}
        class_getter login_id : Regex { /\A(?=.{4,20}\z)(?!.*_(?:id|no|num|name|key)\z)(?!(?:invalid|wrong|missing|duplicated?|already|not|too|must)_)(?!(?:string|varchar|char|text|number|integer|boolean|bool|object|left|right|center|bottom|middle|show|hide|hidden|visible|invisible|desc|required|optional|readonly|disabled|enabled|none|null|undefined|empty|true|false|default|anonymous|unknown)\d{0,2}\z)[a-z][a-z_]{1,15}\d{0,8}\z/ }
        # What has a password of its own beside the number of who made it: a meeting, a shared file, a locker, a call.
        class_getter own_thing : Regex { /\A(?:title|topic|subject|url|link|ttl|ssid|expir[a-z]*|(?:meeting|room|share|file|doc|document|locker|door|reservation|booking|webinar|conference|event|device)(?:id|no|num|number|code|name|url)?)\z/ }
        BARE_PASSWORD_KEYS = Set{"password", "passwd", "pwd"}
        MAIL_KEYS          = Set{"email", "emailaddress", "mail", "useremail", "loginemail"}
        ROW_KEYS           = Set{"id", "uuid", "userid"}
        MESSAGE_KEYS       = Set{"message", "msg", "detail", "details", "description", "info", "text", "status", "result", "data", "response"}

        KINDS = {OTP_KEYS => :code, RESET_TOKEN_KEYS => :token, RESET_LINK_KEYS => :link, SEED_KEYS => :seed,
                 PASSWORD_KEYS => :password, ISSUED_KEYS => :issued, MESSAGE_KEYS => :message,
                 PROOF_NUMBER_KEYS => :proof_number, CHECK_NUMBER_KEYS => :check_number, STEP_KEYS => :step}
          .each_with_object({} of String => Symbol) { |(keys, kind), all| keys.each { |key| all[key] = kind } }

        # Nearly every JSON answer holds none of these. Each opens on a literal, with what stands in front of
        # it looked back for, so that PCRE can skip to it or `TextSieve` turn it down.
        # `code` needs a letter in front: a bare one is the status member of half the APIs there are.
        class_getter gates : Array(Regex) do
          [/[Oo][Tt][Pp]/, /ass[wW](?:or)?d/, /[Pp][wW](?:d|(?<=[rnm]P[wW]|[rnm]_[pP][wW])")/, /ASSWORD/, /eset(?<=[Rr]eset)[A-Za-z_\-]{0,16}\\?"\s*:\s*\\?"/, /orgot(?<=[Ff]orgot)[A-Za-z_\-]{0,16}\\?"\s*:\s*\\?"/, /RESET[A-Za-z_\-]{0,16}\\?"\s*:\s*\\?"/,
           /ode"(?<=[a-zA-Z_\-][Cc]ode")\s*:\s*"?(?:\d{4,8}|[A-Z0-9]{6,8})[",}\s]/, # of `mfa`, `2fa`, `factor`, `authenticator`, `auth` and `ga`
           /ecret"(?<=(?:fa|or|th|ga)[Ss]ecret"|(?:fa|or|th|ga)_[Ss]ecret")/, /ey"(?<=(?:fa|or|th|ga)[Kk]ey"|(?:fa|or|th|ga)_[Kk]ey")/,
           /ne[_\- ]?[Tt]ime[_\- ]?(?:[Pp]ass|[Pp]in|[Cc]ode)/, /(?:erification|ecurity|ogin) [Cc]ode/,
           /(?:[Aa]uth|[Cc]ert|erify)_?(?:[Nn]o|[Nn]um(?:ber)?)"/, /인증 ?번호|验证码|驗證碼|認証コード|digo de verifica/].map { |rx| Utf8.tolerant(rx) }
        end

        # Letters count in an answer to a request that asks for something: on a page that is read, a code of
        # letters is a certificate's or a class's.
        class_getter code_value : Regex { /\A(?:\d{4,8}|(?=[A-Z]*\d)(?=\d*[A-Z])[A-Z0-9]{6,8})\z/ }
        # The codes a document or a test account shows.
        class_getter sample_code : Regex { /\A(?:(\d)\1+|0?1234\d{0,4}|987654|654321|121212|112233)\z/ }
        # `Your OTP is 482913`, `Your OTP for login is 482913`, `Use 482913 as your verification code`.
        class_getter told_code : Regex do
          name = %q((?:OTP|one[\s\-]?time (?:password|passcode|code|pin)|(?:verification|security|login|sign[\s\-]?in|authentication|sms) code))
          Utf8.tolerant(/\b#{name}(?: code| password)?(?: ?\(\w{2,8}\))?(?:(?: (?:for|to)(?: \w{1,20}){1,4}?)? is\s?:?|\s?[:=])\s?(\d{4,8})(?![\d\-*]| ?(?:sec|min|hour|attempt))|(?<![\d\-*])(\d{4,8}) (?:is|as) your (?:\w{1,20} ){0,3}?#{name}\b/i)
        end
        # `OTP sent successfully: 482913`, `인증번호 [482913]`, `您的验证码为482913`, `Su código de verificación es 482913`.
        # Only a colon or a bracket, or the word for `is`, leads to the code: `OTP sent to 15550100` is a telephone.
        class_getter told_abroad : Regex do
          sent = %q(\bOTP (?:code )?(?:was |has been )?sent(?: successfully)?[.!]? ?[:\x28\[] ?(?:OTP ?[:=] ?)?(\d{4,8})(?![\d\-*]))
          name = %q((?:인증 ?번호|验证码|驗證碼|認証コード|c(?:ó|o)digo de verifica(?:ci|ç)(?:ó|o|ã|a)[no]))
          Utf8.tolerant(/#{sent}|#{name} ?(?:는|은|为|為|是|は|es|é)? ?[:：\[(【「]? ?(\d{4,8})(?![\d\-*]| ?(?:초|분|秒|分|seg|min))/)
        end
        # What a sentence says before a number it turns down, or before an error's.
        class_getter turned_down : Regex { Utf8.tolerant(/invalid|incorrect|wrong|expired|error|fail|already/i) }
        # Not the name of an error (`ERR_TOKEN_4003`).
        class_getter token_value : Regex { /\A(?=[^\d]*\d)(?!(?=\w*?(?:ERR|INVALID|EXPIRED|FAIL|MISSING|DENIED|REQUIRED|FORBID|UNAUTH|NOT_|BAD_))[A-Z]{2,20}(?:_[A-Z]{2,20}|_\d{1,6}){1,8}\z)[A-Za-z0-9_\-.~+\/=:|]{8,1024}\z/ }
        # In a link: too long and too mixed for a word.
        class_getter link_token : Regex { /\A(?=(?:[^\d]*\d){2})[A-Za-z0-9_\-.~]{16,}\z/ }
        class_getter link_name : Regex { /\A(?!code_challenge|api_?-?key|.*(?:client|tenant|public|site)).*(?:token|code|key|hash|secret|ticket|otp|signature)|\A(?:t|k|h|sig)\z/i }
        class_getter link_step : Regex { /reset|passw|forgot|recover/i }
        class_getter uuid : Regex { /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i }
        class_getter seed_value : Regex { /\A(?:(?:[A-Z2-7]{4} ?){4,32}|(?:[a-z2-7]{4} ?){4,32})={0,6}\z/ }
        class_getter mail : Regex { /\A[^\s@]{1,64}@[^\s@]{1,255}\.[A-Za-z]{2,}\z/ }

        # How many values one body may cost: each is searched for in the request.
        MAX_VALUES = 64

        LABELS = {:code => "one-time code", :message => "one-time code", :token => "password reset token", :link => "password reset link",
                  :seed => "TOTP seed", :password => "plaintext password", :issued => "plaintext password", :proof_number => "one-time code", :check_number => "one-time code"}

        FLOW_TOKEN = "flow token"

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless text = answer(ctx)
          exchange = Exchange.new(ctx, text)
          return unless exchange.renews_password? || AuthSecretInResponse.gates.any? { |gate| ctx.sieve.may?(gate) && gate.matches?(text) }
          return if ctx.sieve.may?(JsonObjects.described) && JsonObjects.described.matches?(text)
          seen = Set(String).new
          JsonObjects.each(text) do |members|
            judge_record(ctx, acc, members, exchange, seen)
            # An answer of another service, handed on as a string.
            members.each do |member|
              next unless member.value.starts_with?("{\"") || member.value.starts_with?("[{\"")
              JsonObjects.each(member.value) { |inner| judge_record(ctx, acc, inner, exchange, seen); seen.size < 4 && !exchange.spent? }
            end
            seen.size < 4 && !exchange.spent?
          end
        end

        private def judge_record(ctx : Context, acc : Array(Detection), members : Array(JsonObjects::Member), exchange : Exchange, seen : Set(String)) : Nil
          record = Record.new(members)
          members.each { |member| judge(ctx, acc, member, record, exchange, seen) }
        end

        # The body of a JSON answer. One that says no still hands out the token when only the mail failed.
        private def answer(ctx : Context) : String?
          return if (resp = ctx.response).nil? || resp.status.in?(300..399)
          return unless text = ctx.body_text
          text if labelled_json?(ctx) || unlabelled_json?(ctx, text)
        end

        # Reports `member` when it hands out a secret of a kind that is not among those `seen`.
        private def judge(ctx : Context, acc : Array(Detection), member : JsonObjects::Member, record : Record,
                          exchange : Exchange, seen : Set(String)) : Nil
          kind = kind_of(ctx, member) || return
          label = LABELS[kind]? || (AuthSecretInResponse.bare(member.key) == "token" ? "password reset token" : "password reset link")
          # A bare `token` may name the flow, whose code was mailed, and the `resetToken` still follow.
          unsure = kind == :step && label.ends_with?("token")
          return if seen.includes?(label) || (unsure && seen.includes?(FLOW_TOKEN)) || !leaked?(kind, member, record, exchange)
          seen << (unsure ? FLOW_TOKEN : label)
          severity = unsure ? Store::Severity::Medium : Store::Severity::High
          acc << Detection.new("auth_secret_in_response", Category::INFOLEAK, ctx.host, ctx.url,
            "Authentication secret returned in a response", severity,
            "#{label} in \"#{evidence_text(member.key)}\"", ctx.fid)
        end

        # What a refusal calls a code or a password is what it was sent.
        private def kind_of(ctx : Context, member : JsonObjects::Member) : Symbol?
          kind = KINDS[AuthSecretInResponse.bare(member.key)]?
          return if kind != :password && ctx.req.method == "GET" && !labelled_json?(ctx)
          kind if kind.in?(:token, :link) || !ctx.row.status.try(&.>=(400))
        end

        private def labelled_json?(ctx : Context) : Bool
          Gori::MediaType.json_document?(ctx.content_type)
        end

        # PHP sends `echo json_encode(…)` as a page unless told otherwise. One that is only read counts for the
        # password of a user.
        private def unlabelled_json?(ctx : Context, text : String) : Bool
          return false unless ctx.content_type.nil? || ctx.html? || MediaType.essence(ctx.content_type || "") == "text/plain"
          bytes = text.to_slice
          bytes += 3 if text.starts_with?('\u{feff}')
          bytes = AsciiBytes.trim(bytes)
          return false if bytes.size < 2
          {bytes[0], bytes[-1]}.in?({'{'.ord, '}'.ord}, {'['.ord, ']'.ord})
        end

        private def leaked?(kind : Symbol, member : JsonObjects::Member, record : Record, exchange : Exchange) : Bool
          value = member.value
          case kind
          when :code                        then one_time_code?(member, record, exchange)
          when :message                     then told_code?(value, exchange)
          when :token                       then reset_token?(value, exchange)
          when :link                        then reset_link?(value, exchange)
          when :step                        then exchange.renews_password? && next_step?(member, exchange)
          when :proof_number, :check_number then proof_number?(kind, member, record, exchange)
          when :seed                        then seed?(value, record, exchange)
          when :password                    then own_password?(member, record, exchange)
          else                                   exchange.asked_openly? && password?(value, record, exchange)
          end
        end

        private def proof_number?(kind : Symbol, member : JsonObjects::Member, record : Record, exchange : Exchange) : Bool
          exchange.sends_code? && (kind == :proof_number || exchange.to_phone?) && !member.value.to_i?.nil? && one_time_code?(member, record, exchange)
        end

        private def seed?(value : String, record : Record, exchange : Exchange) : Bool
          AuthSecretInResponse.seed_value.matches?(value) && !exchange.enrolment?(record)
        end

        private def next_step?(member : JsonObjects::Member, exchange : Exchange) : Bool
          AuthSecretInResponse.bare(member.key) == "token" ? reset_token?(member.value, exchange) : reset_link?(member.value, exchange)
        end

        private def reset_token?(value : String, exchange : Exchange) : Bool
          AuthSecretInResponse.token_value.matches?(value) && handed_out?(value, exchange)
        end

        private def reset_link?(value : String, exchange : Exchange) : Bool
          link_tokens(value, exchange).any? { |token| handed_out?(token, exchange) }
        end

        def self.bare(key : String) : String
          key.downcase.delete("_\\-. ")
        end

        private def one_time_code?(member : JsonObjects::Member, record : Record, exchange : Exchange) : Bool
          value = member.value
          return false unless code?(value) && (exchange.asks? || (value.to_i? && !exchange.handover?))
          return false if member.number? && counted?(member, record)
          # `{"loginCode":"1003","message":"…"}`: the number of a result.
          return false if value.matches?(/\A\d00\d{1,2}\z/) && member.key.downcase.ends_with?("code") && record.told?
          !exchange.sent?(value)
        end

        # A bare number that counts something: `"OTP":10012` in a table of error codes, a quote of OTP
        # Bank, `{"otp":3600,"session":86400}` of the times things live.
        private def counted?(member : JsonObjects::Member, record : Record) : Bool
          return true if member.value.ends_with?("00")
          return true if member.value.size != 6 && (member.key == "OTP" || record.numbers?)
          member.key == "OTP" && record.constants?
        end

        private def code?(value : String) : Bool
          AuthSecretInResponse.code_value.matches?(value) && !AuthSecretInResponse.sample_code.matches?(value)
        end

        # The code in the sentence that says it was sent. In a short answer to a request that asks for
        # something: a list of messages quotes the ones its owner received.
        private def told_code?(value : String, exchange : Exchange) : Bool
          return false if !exchange.asks? || exchange.text.bytesize > 4096
          return false unless m = AuthSecretInResponse.told_code.match(value) || AuthSecretInResponse.told_abroad.match(value)
          return false if AuthSecretInResponse.turned_down.matches?(m.pre_match)
          code = m[1]? || m[2]
          code?(code) && !exchange.sent?(code)
        end

        # What may be the token in a link of the forgotten-password step: `/reset/<user>/<token>` has two.
        private def link_tokens(value : String, exchange : Exchange) : Array(String)
          tokens = [] of String
          return tokens if value.bytesize > 2048 || value.includes?(' ')
          after = value.lchop("https:").lchop("http:")
          after = after.byte_slice(after.byte_index('/', 2) || after.bytesize) if after.starts_with?("//")
          return tokens unless after.starts_with?('/')
          after.split(/[?#]/) do |part|
            next token_segments(part, exchange, tokens) if part.starts_with?('/')
            part.split('&') do |pair|
              name, _, token = pair.partition('=')
              tokens << token if AuthSecretInResponse.link_name.matches?(name) && AuthSecretInResponse.link_token.matches?(token)
            end
          end
          tokens
        end

        # `/account/reset/<token>`: the token stands behind the name of the step. A UUID there in the
        # settings of a page is the tenant's.
        private def token_segments(path : String, exchange : Exchange, tokens : Array(String)) : Nil
          step = false
          path.split('/') do |segment|
            tokens << segment if step && AuthSecretInResponse.link_token.matches?(segment) &&
                                 (exchange.asks? || !AuthSecretInResponse.uuid.matches?(segment))
            step ||= AuthSecretInResponse.link_step.matches?(segment)
          end
        end

        private def own_password?(member : JsonObjects::Member, record : Record, exchange : Exchange) : Bool
          return false if record.lent? && BARE_PASSWORD_KEYS.includes?(AuthSecretInResponse.bare(member.key))
          password?(member.value, record, exchange)
        end

        private def password?(value : String, record : Record, exchange : Exchange) : Bool
          PlainPassword.like?(value, record) && !exchange.relay? && !exchange.sent?(value)
        end

        # A reset token nobody proved anything for.
        private def handed_out?(value : String, exchange : Exchange) : Bool
          !Secrets.placeholder?(value) && !exchange.proof? && !exchange.sent?(value)
        end

        # What the request and the answer say as a whole. Read once: a page can ask for each of these ten
        # thousand times, and most of them walk the request body.
        class Exchange
          getter text : String

          def initialize(@ctx : Context, @text : String)
            @path = Utf8.subject(@ctx.req.target.partition('?')[0]).as(String)
            @left = MAX_VALUES
          end

          # GraphQL reads by POST: only a mutation asks for something there.
          class_getter graphql_change : Regex { Utf8.tolerant(/\bmutation\b/) }
          class_getter graphql_read : Regex { Utf8.tolerant(/"query"\s*+:\s*+"\s*+(?:\\n|\s)*+(?:query\b|\{|subscription\b|fragment\b)/) }

          # The request asks for something to be done, rather than for what is there.
          getter? asks : Bool do
            @ctx.req.method != "GET" && !@ctx.request_body_text.try { |body| Exchange.graphql_read.matches?(body) && !Exchange.graphql_change.matches?(body) }
          end

          # The step of a forgotten password, by the path. `/api/auth/reset` alone renews other things.
          getter? renews_password : Bool do
            asks? && AccountStep.of_path(@path)[0].takeover?
          end

          # The step that sends a code to a telephone or an address. Every path of an app may stand under
          # `/mobile/`, and a certificate has a number of its own.
          class_getter code_path : Regex do
            to = %q((?:cert(?!ificat)|phone|mobile|e?mail))
            asks = %q((?:send|req(?:uest)?|issue))
            /sms|otp|verif|(?:auth|cert)[_\-]?(?:no|num|code|key)|#{to}[a-z_\-]{0,20}\/?#{asks}|#{asks}[a-z_\-]{0,20}\/?#{to}|(?:phone|e?mail)[\/_\-]?(?:auth(?!or)|cert(?!ificate))|(?:auth|cert)[\/_\-]?(?:phone|e?mail)|mobile[_\-]?(?:auth(?!or)|cert(?!ificate))|certification[\/_\-]?send|(?:auth(?!or)|member|user)[a-z_\-]{0,12}\/send[_\-]?code|\/send[_\-]?auth(?!or)/i
          end
          class_getter paid_path : Regex { /pay|order|card|approv|purchase|checkout|receipt|invoice/i }

          getter? sends_code : Bool do
            asks? && Exchange.code_path.matches?(@path) && !Exchange.paid_path.matches?(@path)
          end

          # The number a passenger tells the driver, or a buyer the courier, stands in the app for that.
          class_getter handover_path : Regex { /\/(?:rides?|trips?|orders?|deliver(?:y|ies)|parcels?|shipments?|bookings?|pickups?|lockers?)(?:[\/_\-]|\z)/i }
          # A login of the courier's app sends a code all the same.
          class_getter sent_path : Regex { /send|sms|log-?in|sign-?(?:in|up)/i }
          # `/api/orders/verify` may as well; `/api/rides/7781/verification-code` is the ride's own.
          class_getter one_handover : Regex { /\/(?:rides?|trips?|orders?|deliver(?:y|ies)|parcels?|shipments?|bookings?|pickups?|lockers?)\/(?=[^\/]{0,60}\d)[^\/]++\/(?:(?:pick-?up|delivery|driver|handover)[_\-\/]?)?verif[\w\-]*+(?:\/code)?(?:\?|\z)/i }
          getter? handover : Bool do
            Exchange.handover_path.matches?(@path) && !Exchange.sent_path.matches?(@path) &&
              (!@path.matches?(/verif/i) || Exchange.one_handover.matches?(@path))
          end

          # The password of a TURN server is made for one call.
          class_getter relay_path : Regex { /(?:\/|[_\-])(?:turn|stun|ice|webrtc|rtc)(?:[_\-]?(?:servers?|config|credentials?))?(?:\/|\z)/i }
          class_getter relay_body : Regex { Utf8.tolerant(/"(?:turns?:[^"]|ice_?[Ss]ervers")/) }

          getter? relay : Bool { Exchange.relay_path.matches?(@path) || Exchange.relay_body.matches?(@text) }

          # The step somebody who is not signed in takes, whatever cookie a visitor carries. A reset under
          # `/admin/` or `/users/7/` is an administrator's, and so is one that sends a token.
          class_getter open_path : Regex { /\A(?!.*(?:admin|manage|(?:users?|members?|accounts?|employees?|staff)\/[^\/]+\/)).*(?:forgot|lost|recover|reset|sign-?up|register)/i }

          # Reading an account that exists, or a request from nobody: an administrator who creates one
          # sends a credential.
          getter? asked_openly : Bool do
            @ctx.req.method == "GET" || @ctx.anonymous? || (!@ctx.credentialed? && Exchange.open_path.matches?(@path))
          end

          class_getter mailbox : Regex { Utf8.tolerant(/sms|phone|mobile|e-?mail|(?<![A-Za-z])(?:hp|tel)(?![a-z])/i) }

          # Does the request speak of where a code is sent?
          def to_phone? : Bool
            {@ctx.req.target, @ctx.request_body_text}.any? { |text| text && Exchange.mailbox.matches?(Utf8.subject(text)) }
          end

          # A name of the request with a value: query and form pairs, JSON members, multipart fields.
          class_getter sent_name : Regex do
            Utf8.tolerant(/(?:\A|[?&"\s{,])([A-Za-z0-9_\-]{2,40})(?:"?\s*+[:=]\s*+"?[^\s"&,}]|"\r?\n\r?\n[^\r\n])/)
          end
          PROOF_KEYS = Set{"code", "pin", "answer", "passcode", "securityanswer"}
          # `forgotPasswordInput` and `password_reset` name the step, and `redirectAfterPasswordUrl` where
          # its link should lead.
          class_getter proof_name : Regex { /(?<!forgot|forget|reset)password(?!reset|forgot|forget)(?!.*(?:url|uri|link|page|path)\z)/ }

          # The request already answered a challenge: a code, a password, a security question.
          getter? proof : Bool do
            {@ctx.request_body_text, Utf8.subject(@ctx.req.target.partition('?')[2])}.any? do |text|
              !text.nil? && !text.empty? && proof_in?(text)
            end
          end

          private def proof_in?(text : String) : Bool
            text.scan(Exchange.sent_name) do |m|
              name = AuthSecretInResponse.bare(m[1])
              return true if PROOF_KEYS.includes?(name) || OTP_KEYS.includes?(name) || Exchange.proof_name.matches?(name)
            end
            false
          end

          # Was `value` in the request? Counted, and true of everything once the count is up.
          def sent?(value : String) : Bool
            return true if (@left -= 1) < 0
            return true if AsciiBytes.index(@ctx.req.target.to_slice, value.to_slice)
            body = @ctx.request_body_text || return false
            return true if AsciiBytes.index(body.to_slice, value.to_slice)
            encoded = URI.encode_www_form(value)
            encoded != value && !AsciiBytes.index(body.to_slice, encoded.to_slice).nil?
          end

          def spent? : Bool
            @left < 0
          end

          # The answer that sets an authenticator up shows its seed to the user who asked for it.
          class_getter enrol_path : Regex { /\/(?:[a-z\d]+[_\-])*(?:setup|set-up|enrol|enroll|enrollment|enrolment|enable|activate|activation|generate|register|registration|create|new|provision|associate|configure|init|initialize|begin|start|qr|qrcode|qr-code)(?:[_\-][a-z\d]+)*(?:\/|\z)/i }
          # Where the settings of an authenticator live.
          class_getter factor_path : Regex { /(?:\/|[_\-])(?:mfa|2fa|totp|otp|two-?factor|authenticators?)(?:[_\-\/]|\z)/i }
          class_getter shown_body : Regex { Utf8.tolerant(/otpauth:|otpauth%3A|"[A-Za-z_\-]{0,20}[Qq][Rr](?:[_\-]?(?:code|image|url|uri|data|svg)\w{0,12})?"\s*:/i) }
          class_getter codes_body : Regex { Utf8.tolerant(/"(?:recovery|backup|scratch)_?[Cc]odes"/) }
          # The operation of a GraphQL request that adds one.
          class_getter enrol_call : Regex { Utf8.tolerant(/\b(?:enable|set_?up|enrol|generate|create|activate|register|configure|begin|start|add)[A-Za-z_]{0,30}?(?:totp|mfa|2fa|otp|two_?factor|authenticator)|\b(?:totp|mfa|two_?factor|authenticator)[A-Za-z_]{0,20}?(?:enable|set_?up|enrol|generate|create|activate|register|begin|start)/i) }

          private getter? shown : Bool do
            Exchange.enrol_path.matches?(@path) || Exchange.shown_body.matches?(@text) ||
              @ctx.request_body_text.try { |body| Exchange.enrol_call.matches?(body) } || false
          end
          private getter? codes : Bool { Exchange.codes_body.matches?(@text) }
          private getter? factor : Bool { Exchange.factor_path.matches?(@path) }

          # Beside a user's name or address, backup codes and a seed that was only read are a row of the
          # table of users.
          def enrolment?(record : Record) : Bool
            return true if shown?
            return factor? && @ctx.req.method != "GET" if record.account?
            codes? || factor?
          end
        end

        # What the members of one object say together, read once however many of them ask.
        class Record
          def initialize(@members : Array(JsonObjects::Member))
          end

          # The account's own name, empty when it has none. Not nil, which `getter` would look up again
          # for each of ten thousand passwords in one object.
          getter user : String do
            @members.find { |m| user_name?(m) }.try(&.value) || ""
          end

          # `user` without the words a label for it is made of.
          getter bare_user : String { user.gsub(PlainPassword.field_word, "") }

          getter? account : Bool { mail? || !user.empty? }

          getter? mail : Bool do
            @members.any? { |m| MAIL_KEYS.includes?(AuthSecretInResponse.bare(m.key)) && AuthSecretInResponse.mail.matches?(m.value) }
          end

          # Is the password somebody's only by a `userId`, and beside something that has one of its own?
          getter? lent : Bool do
            !mail? && @members.none? { |m| USER_KEYS.includes?(AuthSecretInResponse.bare(m.key)) && user_name?(m) } &&
              @members.any? { |m| AuthSecretInResponse.own_thing.matches?(AuthSecretInResponse.bare(m.key)) }
          end

          # Does the answer say something in words?
          getter? told : Bool { @members.any? { |m| m.key.matches?(/\A(?:result_?)?(?:message|msg)\z/i) } }

          # A row of a table of users: a number or a UUID, not the name itself, and a real address or a name no label has.
          getter? stored : Bool do
            (mail? || (!user.empty? && user == user.downcase && !PlainPassword::WORDS.includes?(user))) &&
              @members.any? { |m| ROW_KEYS.includes?(AuthSecretInResponse.bare(m.key)) && m.value.each_char.any?(&.ascii_number?) && !user_name?(m) }
          end

          # What an answer says about itself. `{"status":200,"otp":4821}` counts nothing.
          ENVELOPE = Set{"status", "statuscode", "success", "ok", "code", "error", "errorcode", "result", "id", "userid",
                         "expires", "expiresin", "expiry", "ttl", "timestamp"}

          # Nothing but numbers beside each other: counts, times, prices.
          getter? numbers : Bool do
            rest = @members.reject { |m| ENVELOPE.includes?(AuthSecretInResponse.bare(m.key)) }
            rest.size > 1 && rest.all?(&.number?)
          end

          # A table of constants: more than one name in capitals with a number.
          getter? constants : Bool do
            @members.count { |m| m.number? && m.key == m.key.upcase } > 1
          end

          # A label under the same name (`"username":"Username"`) is a language file's, and one that opens on
          # the time it ends a TURN server's. A number or a UUID points at a row of another table: a
          # meeting has the `user` who called it and a password.
          private def user_name?(m : JsonObjects::Member) : Bool
            name = AuthSecretInResponse.bare(m.key)
            return !m.number? && AuthSecretInResponse.login_id.matches?(m.value) if USER_ID_KEYS.includes?(name)
            return false unless USER_KEYS.includes?(name)
            !m.value.empty? && !m.number? && !AuthSecretInResponse.uuid.matches?(m.value) && !m.value.matches?(/\A1\d{9}:/) && !m.value.includes?(' ') && AuthSecretInResponse.bare(m.value) != name
          end
        end

        # Is this a password somebody typed, or something else that stands under the name.
        module PlainPassword
          # A letter with a digit or a sign that no label has: `Required!` and `password.required` are text.
          class_getter mixed : Regex { /\A(?=[^A-Za-z]*[A-Za-z])(?=[^\d@#$%^&]*[\d@#$%^&])[^\s<>{}\x{80}-\x{10FFFF}]{6,64}\z/ }
          # `admin`, `sunshine` and `1234` are what people choose, and also what a label and a flag look
          # like. They count in a stored row only.
          class_getter plain : Regex { /\A[^\s<>{}\x{80}-\x{10FFFF}]{4,64}\z/ }
          # Compared without `_` and `-`.
          WORDS = Set{"password", "passwd", "passwort", "kennwort", "motdepasse", "contrasena", "senha", "required", "missing", "unknown",
                      "expired", "changed", "encrypted", "hashed", "removed", "deleted", "locked", "blocked", "default", "disabled",
                      "enabled", "invalid", "secret", "protected", "private", "notset", "unset", "unused", "notused", "empty", "blank",
                      "none", "null", "true", "false", "nopassword", "nopass", "nologin", "undefined", "active", "inactive", "pending",
                      "optional", "present", "exists", "verified", "unchanged", "managed", "sociallogin", "string", "varchar", "integer", "text", "char", "uuid", "bcrypt", "argon2", "scrypt",
                      "external", "internal", "local", "oauth", "oauth2", "oidc", "saml", "ldap", "social", "google", "facebook", "github",
                      "gitlab", "microsoft", "apple", "twitter", "linkedin", "kakao", "naver", "discord", "slack", "azure", "azuread",
                      "okta", "auth0", "cognito", "firebase", "supabase", "clerk", "keycloak"}

          # Not a password at all: a path (`pwd` is the working directory too), a validation rule, a
          # column type, an error code, a selector, a reference to another text (vue-i18n's `@:`,
          # i18next's `$t(`, Symfony's `%name%`), a note that the value was left out.
          class_getter other : Regex { /\A(?:\w+:\/\/|arn:|\/|[A-Za-z]:\\|\[|@:|@\.|\$t?\(|%[\w.\-]+%\z|[#.][a-z][a-z_\-]*\z|\w+\(\d+\)\z|[A-Z]{2,}[_\-]\d+\z|\d+ ?days?\z|(?:required|nullable|string|min|max)\b)|redacted|filtered|hidden|masked|placeholder|\*{3}|•{3}/i }

          # Stored in a form of its own: a crypt hash, an LDAP or framework prefix, a bare digest, a
          # ciphertext in base64. `password_hash_exposed` reads the hashes.
          class_getter stored_form : Regex { /\A(?:\$[\w.\-]{1,24}\$|\{[\w\-]+\}|[0-9a-fA-F]{32,}(?:\z|:)|(?:[0-9a-f]{16}|[0-9A-F]{16}|[0-9a-fA-F]{24})\z|\*[0-9A-F]{40}\z|(?i:pbkdf2|bcrypt|scrypt|argon2|sha\d+|md5|hmac|enc|vault|aes)[\w\-]*[:$(]|eyJ|AQICAH|(?:[A-Za-z0-9+\/]{4}){5,}(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)\z|[A-Za-z0-9+\/]{43,}\z)/ }
          class_getter field_word : Regex { /user_?name|user|login|e?mail|password|passwd|pwd|pass|name/i }

          def self.like?(value : String, record : Record) : Bool
            return false if other.matches?(value) || Secrets.masked.matches?(value)
            return false if stored_form.matches?(value) || WORDS.includes?(AuthSecretInResponse.bare(value))
            return true if record.stored? && plain.matches?(value)
            mixed.matches?(value) && (record.mail? || named?(value, record))
          end

          # `form.user1` beside `form.password1` is a pair of labels, not an account.
          private def self.named?(value : String, record : Record) : Bool
            return false if record.user.empty?
            return true if record.bare_user.size == record.user.size
            rest = value.gsub(field_word, "")
            return false if record.bare_user == rest
            # `user.kim2024` of `user.kim` is a password.
            return true if value.starts_with?(record.user) || !password_word.matches?(value) || !selector.matches?(rest)
            record.bare_user.delete("0-9_\\-") != rest.delete("0-9_\\-")
          end

          # `txtUserName` and `txtPassword1`, `input[name=user]` and `input[name=pass1]`.
          class_getter selector : Regex { /\A(?:txt|input)|[\[.#]/ }
          class_getter password_word : Regex { /pass|pwd|pw\d?\z/i }
        end
      end
    end
  end
end
