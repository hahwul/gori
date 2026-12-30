require "./rule"
require "./sent"
require "./site"

module Gori
  module Probe
    module Passive
      # A request for a mailed link (a new password, an invitation, a confirmed address) that says itself
      # where the link leads: `{"email":"…","resetUrl":"https://app.acme.test/reset"}`. A server that puts
      # that address into the mail sends the victim's token wherever the caller says. The rule sees the
      # question only, so it is Low: put another host there and read the mail.
      #
      # Left out are the step that uses the link (it brings the token or a new password) and Google's
      # identity service, which checks the address against the project's own hosts.
      class ResetLinkFromClient < Rule
        def info : RuleInfo
          RuleInfo.new("reset_link_from_client", "Mailed link's address chosen by the client",
            "Flags a password reset, invitation or confirmation request that carries the URL for the link in the mail.",
            Category::INFOLEAK)
        end

        class_getter step : Regex { /(?:forg[eo]t(?:ten)?|reset|recover(?:y)?|lost)[-_]?(?:my)?[-_]?(?:pass(?:word|wd)?|pwd|account|credentials?)|pass(?:word|wd)?[-_\/]?(?:reset|recover|forg[eo]t|request|link|email)|magic[-_]?link|passwordless|invit(?:e|ation)s?(?-i:(?![a-z]))|(?:resend|send|request)[-_\/]?(?:verif|confirm|activation|magic|email[-_]?verif)|(?:verif(?:y|ication)|confirm(?:ation)?)[-_\/]?(?:e?mail|account)|e?mail[-_\/]?(?:verif|confirm)|\/(?:recover|forg[eo]t|otp)\/?\z|(?:\/(?:auth|users?)\/(?:password|confirmation)|\/(?:resend|recovery|magic[-_]?url|teams\/[^\/]{1,64}\/memberships)|sign[-_]?in\/(?:e?mail|resend|nodemailer|sendgrid|postmark)|change[-_]?e?mail)\/?\z/i }
        # A new account: it brings a password, and the mail that confirms the address follows.
        class_getter joining : Regex { /sign[-_]?up|regist(?:er|ration)/i }
        class_getter joined : Regex { /\A(?:client|callback|confirm|verif|activat)[a-z]{0,24}(?:ur[li]|link)\z/ }

        # The name of such an address, bare: `resetUrl`, `redirect_to`, `clientURI`, `callbackURL`.
        class_getter address : Regex { /\A(?:redirect|callback|return|continue|next|success|landing)(?:to|page)?(?:ur[li]|link)?\z|\A(?:reset|password|recover|verif|confirm|activat|invit|accept|magic|login|signin|app|client|front|base|site|action|link|email|mail|target|portal|host|domain|origin)[a-z]{0,24}(?:ur[li]|link|href)\z|\A(?:origin|domain|host|link|ur[li])\z/ }
        # `inviterAvatarUrl`
        class_getter picture : Regex { /\Alinkedin|(?:avatar|image|img|photo|picture|logo|icon|document|video|file|banner|thumbnail)(?:ur[li]|link|href)\z/ }
        # An invitation that arrived already.
        class_getter answered : Regex { /\/(?:accept|decline|reject|rsvp|respond|join|template)s?\/?\z/i }
        # An invitation to a meeting brings the meeting's own `url`.
        class_getter invited : Regex { /invit(?:e|ation)/i }
        class_getter captcha : Regex { /\A(?:03A|0cAF|P1_)/ }

        # One that says the step itself, on whatever path (`/graphql`).
        class_getter spoken : Regex { /\A(?:reset|passwordreset|recover|verif|confirm|activat|invit|magic)[a-z]{0,24}(?:ur[li]|link)\z/ }
        class_getter person : Regex { /\A(?:[a-z]*e?mails?|[a-z]*(?:address|addresses)|user(?:name)?|login(?:id)?|identifier|recipients?)\z/ }
        # The antiforgery token of ASP.NET (`__RequestVerificationToken`) is none of the mail's.
        class_getter used : Regex { /\A(?:(?!requestverif)[a-z]*(?:reset|invit|verif|confirm|activat|recover)[a-z]*)?(?:token|code|key|hash)\z|\A(?:otp|pin|passcode)\z/ }
        class_getter password : Regex { /pass(?:word|wd|phrase)/ }
        # `confirmUrl` of a payment is where the shopper returns to.
        class_getter payment : Regex { /\A(?:(?:total|order)?amount|orderid|price|goodsname|productname|cancelur[li])\z/ }
        class_getter absolute : Regex { /\Ahttps?:\/\/([^\/?#@\s]{3,255})/i }
        # The host alone, to which the server puts the rest: `"frontendHost":"app.acme.test"`. A `domain` is whose
        # accounts may join.
        class_getter host_name : Regex { /\A(?:(?:front(?:end)?|app|base|site|client|portal|web|reset|redirect|callback)(?:host(?:name)?|domain|origin)|host|origin)\z/ }
        # With an end that a host may have, which the name of an app (`com.acme.app`), of a step (`web.signup`) and
        # of a person have none of.
        class_getter host : Regex { /\A(?!(?:com|org|io)\.)(?:[a-z0-9\-]{1,63}\.){1,8}(?:[a-z]{2}|com|net|org|info|biz|edu|gov|app|dev|cloud|site|online|shop|store|tech|xyz|page|link|live|life|world|email|agency|digital|studio|space|website|club|group|team|bank|pro|systems|services|solutions|network|company|center|run|top|corp|one|test|example|local|localhost|internal|lan|xn--[a-z0-9\-]{1,59})(?::\d{1,5})?\/?\z/i }
        class_getter gate : Regex { Utf8.tolerant(/https?(?::|%3a)(?:\\?\/|%2f){2}/i) }
        class_getter host_gate : Regex { Utf8.tolerant(/(?:host(?:_?name)?|domain|origin)["']?\s{0,4}[:=]\s{0,4}["']?[\w\-]{1,63}\.[\w\-]/i) }

        CHECKED = "googleapis.com"

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && app.req.method.in?("POST", "PUT", "PATCH") && Sent.taken?(app)
          return unless (text = app.input_text) && (ResetLinkFromClient.gate.matches?(text) || ResetLinkFromClient.host_gate.matches?(text))
          return if ctx.host.downcase.ends_with?(CHECKED)
          return unless (link = link(app)) && asked?(app, link)
          acc << Detection.new("reset_link_from_client", Category::INFOLEAK, ctx.host, ctx.url,
            "Client chooses the address of a mailed link", Store::Severity::Low,
            evidence_text("#{link.name} (#{link.where}): #{Sent.shown(link.value).presence || link.value}", 120), ctx.fid)
        end

        # The address: named for the step itself, or in a request for one.
        private def link(app : Context) : Context::Input?
          return if ResetLinkFromClient.answered.matches?(Sent.path(app))
          name = place(app)
          return if name.nil? && Sent.report?(app)
          meeting = ResetLinkFromClient.invited.matches?(Sent.path(app))
          app.inputs.find do |input|
            bare = Sent.bare(input.name)
            next if ResetLinkFromClient.picture.matches?(bare) || (meeting && bare.in?("url", "uri", "link"))
            next name && ResetLinkFromClient.host_name.matches?(bare) if ResetLinkFromClient.host.matches?(input.value)
            (ResetLinkFromClient.spoken.matches?(bare) || name.try(&.matches?(bare))) && ResetLinkFromClient.absolute.matches?(input.value)
          end
        end

        # The names an address has in a request of this path, or of this GraphQL operation.
        private def place(app : Context) : Regex?
          path = Sent.path(app)
          return ResetLinkFromClient.address if ResetLinkFromClient.step.matches?(path)
          return ResetLinkFromClient.joined if ResetLinkFromClient.joining.matches?(path) && app.inputs.any? { |input| ResetLinkFromClient.password.matches?(Sent.bare(input.name)) }
          ResetLinkFromClient.address if Sent.operation(app.inputs).try { |operation| ResetLinkFromClient.step.matches?(operation.names) }
        end

        # A mail is asked for somebody, and its link not used already.
        private def asked?(app : Context, link : Context::Input) : Bool
          return false unless app.inputs.any? { |input| person?(input) }
          name = Sent.bare(link.name)
          # The hosted sign-in page of an identity service: the address is the application's, which it checks.
          return false if name == "redirecturi" && app.inputs.any? { |input| Sent.bare(input.name) == "clientid" }
          joins = ResetLinkFromClient.spoken.matches?(name) || ResetLinkFromClient.joining.matches?(Sent.path(app))
          app.inputs.none? { |input| used?(input, joins) }
        end

        private def person?(input : Context::Input) : Bool
          !input.value.empty? && ResetLinkFromClient.person.matches?(Sent.bare(input.name))
        end

        private def used?(input : Context::Input, joins : Bool) : Bool
          return false if input.value.empty?
          # The antiforgery field of Laravel and Symfony, and the answer of a captcha.
          return false if input.name == "_token" || ResetLinkFromClient.captcha.matches?(input.value)
          name = Sent.bare(input.name)
          ResetLinkFromClient.used.matches?(name) || ResetLinkFromClient.payment.matches?(name) || (!joins && ResetLinkFromClient.password.matches?(name))
        end
      end
    end
  end
end
