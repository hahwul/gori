require "./rule"
require "./cacheable_api"
require "./sent"

module Gori
  module Probe
    module Passive
      # A login with Google, Kakao or another provider that tells the server only WHO signed in, and not what
      # the provider gave to prove it: `{"provider":"google","email":"bob@…"}` answered with a token of the
      # application. The page asked the provider and then reported the result, so another address in the same
      # request is another user's account. Medium.
      #
      # It is reported only when there is nothing in the request that could be the proof: no token, code,
      # credential, signature or password under any name, no long random value under a name that says nothing,
      # no login header, and no cookie of the application's, since the server may have kept the result of the
      # provider's own answer in a session. And only when it worked: the answer hands out a token. An e-mail
      # address alone asks where to go on, so there has to be a name, a picture or an id beside it.
      class SocialLoginUnverified < Rule
        def info : RuleInfo
          RuleInfo.new("social_login_unverified", "Social login without the provider's token",
            "Flags a social login request that sends only an e-mail or a provider user id, with no token or code, and is answered with a session token.",
            Category::INFOLEAK)
        end

        PROVIDERS = "google|facebook|fb|apple|kakao(?:talk)?|naver|line|twitter|github|gitlab|linkedin|microsoft|azure(?:ad)?|discord|twitch|instagram|tiktok|wechat|weixin|qq|weibo|yahoo|vk(?:ontakte)?|yandex|snapchat|spotify|zalo"
        class_getter gate : Regex { Utf8.tolerant(/#{PROVIDERS}|social|oauth|sns|provider/i) }

        # These see an address with its humps taken apart.
        # A place where one logs in, and not where one signs up for a newsletter, shares or gets a room's token.
        class_getter login : Regex { /(?<![a-z])(?:(?:wx-?_?)?log-?_?in|sign-?_?in|log-?_?on|auth(?:entication|enticate|orize|v\d)?|sso|oauth2?)(?![a-z])/ }
        class_getter social_path : Regex { /(?<![a-z])(?:social|sns|wx|#{PROVIDERS})(?=login|(?![a-z]))/ }

        class_getter provider : Regex { /\A(?:#{PROVIDERS})(?:\.com|[_\-]?(?:oauth2?|login|user))?\z/i }
        # `provider`, `loginType`, `snsType`. A bare `type`, `source` or `channel` says as much of a campaign.
        class_getter provider_name : Regex { /\A(?:(?:auth|login|signin|social|sns|oauth|identity|join)?(?:provider)(?:name|id|type)?|(?:auth|login|signin|social|sns|oauth|identity|join)(?:type|method|platform|channel|kind|name)?)\z/ }
        # Whose account it is there: `googleId`, `providerId`, `sub`.
        class_getter user_id : Regex { /\A(?:(?:#{PROVIDERS})(?:user|account)?(?:id|sub|uid)|(?:social|sns|oauth|provider|external|federated|identity|firebase)(?:user|account)?(?:id|uid|key)|sub|openid|unionid)\z/ }
        class_getter own : Regex { /\A(?:#{PROVIDERS}|social|sns|oauth|openid|unionid)/i }
        class_getter told : Regex { /\A(?:uid|id|userid)\z|\Ais(?:social|sns|oauth)|\A(?:#{PROVIDERS}|social|sns|oauth|user|account|profile|full|first|last|middle|given|family|display|real)?(?:nick)?name\z|picture|photo|avatar|image/ }
        class_getter mail : Regex { /\A[^\s@"'<>*]{1,64}@[A-Za-z0-9.\-]{1,190}\.[A-Za-z]{2,24}\z/ }

        # Anything that could be the proof. A device's own token and a captcha's prove nothing of a user.
        class_getter proof : Regex { /token|jwt|credential|assertion|passw|pwd|passcode|secret|otp|\Apin\z|nonce|ticket|state|hash|hmac|digest|mac\z|verifier|proof|cipher|encrypt|enc\z|access|response|payload|(?:\A|js|auth|oauth|authori[sz]ation|verification|verify|login|sms|google|apple|kakao|naver)code|\Aauth\z|\Aauthorization\z|\Akey\z|signature|\Asig(?:n|ned)?\z|session|idp|saml|cookie/ }
        class_getter no_proof : Regex { /\A(?:fcm|device|push|apns?|notification|firebasemessaging|registration|messaging)(?:push)?tokens?\z|captcha|turnstile|provider|issessi/ }
        # A value nobody could write down, under a name that does not say what it is.
        class_getter opaque : Regex { /\A(?=[^\d]{0,200}\d)(?=[^A-Za-z]{0,200}[A-Za-z])[A-Za-z0-9_\-+\/=.~|]{20,}\z|\AeyJ/ }
        class_getter plain_name : Regex { /device|install|uuid|udid|visitor|finger|photo|image|picture|avatar|url|uri|version|agent|locale|timezone|referr/ }
        class_getter carries : Regex { /[?&#](?:code|(?:access_|id_)?token|state|credential)=/i }

        # What a login hands out, by its name: not the `signupToken` or `tempToken` of a next step.
        class_getter token : Regex { Utf8.tolerant(/"(?:(?:access|auth|session|user|login|bearer|api|id)_?)?(?:token|jwt)"\s{0,4}:\s{0,4}"(?:Bearer )?[^"\s]{16,}"/i) }
        class_getter cookie : Regex { /\A\s{0,4}(?:__(?:Secure|Host)-)?(?:[\w.\-]{0,32}[_.\-])?(?:(?:access|refresh|auth|id|session|login|user|bearer|jwt)[_\-]?(?:token|jwt)|jwt|token)=(?:"|s%3A|s:)?[^;"\s]{16,}/i }
        class_getter no_login : Regex { /csrf|xsrf|cart|guest|visitor|anon|waf|temp|state|nonce|verif|device|push/i }
        class_getter unfinished : Regex { Utf8.tolerant(/"(?:needs?|requires?|is|must|should|pending|temp|has)?_?(?:sign_?up|regist(?:er|ration)|verif(?:y|ication)|mfa|2fa|otp|additional_?info|agree(?:ment)?s?|terms|guest|anonymous|new_?(?:user|member|account)?)(?:_?(?:needed|required|pending))?"\s{0,4}:\s{0,4}(?:true|1\b|")|"(?:status|step|next|state|result|code|type|action)"\s{0,4}:\s{0,4}"[^"]{0,40}(?:verif|otp|mfa|2fa|pending|regist|sign_?up|guest)/i) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && app.req.method == "POST" && (resp = ctx.response) && resp.status.in?(200, 201)
          return unless place = place(app)
          return unless who = claimed(app, place)
          return if app.inputs.any? { |input| proof?(input) } || !accepted?(ctx, resp) || Sent.report?(app)
          acc << Detection.new("social_login_unverified", Category::INFOLEAK, ctx.host, ctx.url,
            "Social login takes the user's word for who they are", Store::Severity::Medium, evidence_text(who, 96), ctx.fid)
        end

        # The path, and the GraphQL operation, of a login without a session.
        private def place(app : Context) : String?
          path = Sent.plain(Sent.path(app))
          return unless text = app.input_text
          return unless SocialLoginUnverified.gate.matches?(text) || SocialLoginUnverified.social_path.matches?(path)
          return unless app.anonymous?
          operation = Sent.operation(app.inputs)
          path += "/#{Sent.plain(operation.names)}" if operation && !operation.query?
          path if SocialLoginUnverified.login.matches?(path)
        end

        # The names of what says who signed in, and where: nil when it is no social login.
        private def claimed(app : Context, path : String) : String?
          names = app.inputs.map { |input| {input, Sent.bare(input.name)} }
          provider = names.find { |(input, name)| SocialLoginUnverified.provider_name.matches?(name) && SocialLoginUnverified.provider.matches?(input.value) }
          at = SocialLoginUnverified.social_path.match(path).try(&.[0])
          ids = names.select { |(input, name)| input.value.size > 3 && SocialLoginUnverified.user_id.matches?(name) }.map(&.[0])
          # `googleId` names the provider itself.
          own = ids.find { |input| SocialLoginUnverified.own.matches?(input.name) }
          return unless provider || at || own
          mail = names.find { |(input, name)| mail?(input, name) }.try(&.[0])
          return if ids.empty? && !told?(names)
          who = [mail, own || ids.first?].compact.map(&.name).uniq!
          return if who.empty?
          at = "#{provider[0].name}=#{provider[0].value}" if provider
          "#{who.join(" and ")} only#{" (#{at})" if at}"
        end

        private def mail?(input : Context::Input, name : String) : Bool
          name.includes?("mail") && SocialLoginUnverified.mail.matches?(input.value)
        end

        # An address alone asks where to go on. One with a name, a picture or an id is what the provider told.
        private def told?(names : Array({Context::Input, String})) : Bool
          names.any? { |(input, name)| SocialLoginUnverified.told.matches?(name) && !input.value.empty? }
        end

        private def proof?(input : Context::Input) : Bool
          return false if Context.no_credential.matches?(input.value)
          name = Sent.bare(input.name)
          return true if name.empty? || SocialLoginUnverified.carries.matches?(input.value)
          return false if SocialLoginUnverified.no_proof.matches?(name)
          return true if SocialLoginUnverified.proof.matches?(name)
          return false if SocialLoginUnverified.user_id.matches?(name) || name.in?("uid", "id", "userid") || SocialLoginUnverified.plain_name.matches?(name) || SocialLoginUnverified.mail.matches?(input.value)
          SocialLoginUnverified.opaque.matches?(input.value)
        end

        private def accepted?(ctx : Context, resp : Proxy::Codec::RawResponse) : Bool
          text = ctx.body_text
          return false if text && SocialLoginUnverified.unfinished.matches?(text)
          return true if text && ctx.json_answer? && SocialLoginUnverified.token.matches?(text)
          resp.headers.get_all("Set-Cookie").any? do |line|
            line = Utf8.subject(line)
            SocialLoginUnverified.cookie.matches?(line) && !SocialLoginUnverified.no_login.matches?(line.partition('=')[0])
          end
        end
      end
    end
  end
end
