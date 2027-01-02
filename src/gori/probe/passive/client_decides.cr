require "./rule"
require "./sent"
require "./site"

module Gori
  module Probe
    module Passive
      # A request that tells the server what the server should know by itself: that the code was right
      # (`"otpVerified":true`), that the order is paid (`payment_status=success`), what the article costs
      # (`"unit_price":19.9` in a checkout). Low for an outcome, Info for a price, which many applications
      # send and compare.
      #
      # Left out are reports to analytics, filters (`{"filter":{"verified":true}}`), administration pages,
      # where a person does decide, and what a payment service sends through the browser with its signature.
      class ClientDecides < Rule
        def info : RuleInfo
          RuleInfo.new("client_decides", "Client sends a value the server should decide",
            "Flags a verification or payment result (Low) or a price in a checkout (Info) that the client sends.",
            Category::INFOLEAK)
        end

        CHECKS = "otp|2fa|mfa|totp|twofactor|sms|phone|mobile|e?mail|kyc|identity|id|captcha|recaptcha|pin|password|user|account|face|document"
        # A step that is there to be passed: `skipOtp` says all, `skipEmail` is a setting.
        GATES = "otp|2fa|mfa|totp|twofactor|captcha|recaptcha|kyc"
        # Bare names: `otp_verified`, `isEmailVerified`, `kycApproved`, `skipOtp`, `payment_status`, `isPaid`.
        class_getter verified : Regex { /\A(?:is|has)?(?:#{CHECKS})(?:is)?(?:verified|validated|approved|confirmed|passed|verification(?:status|result|success))\z|\A(?:is|has)?ageverified\z|\A(?:kyc|verification)(?:status|state|result)\z|\A(?:otp|2fa|mfa|totp|sms|phone|mobile|e?mail|kyc|identity|captcha)status\z|\Ais(?:verified|validated)\z|\A(?:sms|phone|mobile|hp|e?mail|self|nice)(?:auth|cert|verify|verified|confirm)yn\z|\A(?:skip|bypass)(?:#{GATES})\z|\A(?:skip|bypass|disable)(?:(?:#{GATES})(?:verification|check|validation)|(?:#{CHECKS})(?:verification|check|validation))\z/ }
        class_getter paid : Regex { /\A(?:is)?(?:payment|transaction|txn|order|invoice)(?:is)?(?:status|state|result|success(?:ful)?|paid|completed|approved)\z|\A(?:is|has)paid\z/ }
        # How far an order is, its kitchen, its courier and its buyer say as well: `orderStatus=completed`.
        class_getter progress : Regex { /\A(?:is)?order/ }
        class_getter carried_out : Regex { /\A(?:completed?|approved)\z/i }
        # PayPal says so of an order when it is paid.
        class_getter pays : Regex { /pay|checkout|capture/i }
        class_getter payer : Regex { /\A(?:payer|payment)(?:id|method|type)\z/ }
        # `smsAuthYn=Y` there is a wish to be asked for a code, or what a poll asks of its voters.
        class_getter wish : Regex { /security|2fa|mfa|two-?_?factor|alarm|notif|marketing|config|setting|preference|vote|poll|survey|search|inquiry|sms|otp/i }
        # Beside a bare `status`: whose result it is.
        class_getter transaction : Regex { /\A(?:impuid|merchantuid|reference|trxref|txref|paymentkey|paymentintent(?:id)?|(?:transaction|payment|txn|trx|tx|capture)(?:id|ref|reference))\z/ }
        # Where a page goes with what its payment window told it: `/pay/complete`, `/payResult`.
        class_getter pay_step : Regex { /(?<![a-z])pay[\/_\-]?(?:complete|confirm|result|success|done|finish|verify|return|callback)/i }
        class_getter paying : Regex { /\/(?:pay|paid|capture)\/?\z/i }
        class_getter price : Regex { /\A(?:(?:(?:unit|item|product|total|final|sale|net|gross|sub|order|cart|plan|discounted|original|paid)?price|(?:unit)?amount|total)(?:incents|cents)|(?:unit|item|product|total|final|sale|net|gross|sub|order|cart|plan|discounted|original|paid)price|price|unitamount|totalcost|(?:ord(?:er)?|pay|goods|tot(?:al)?|sale|prod(?:uct)?|settle)amt|(?:sell|tot|goods)price|(?:sale|sell|tot|goods|ord|unit|item|prd)prc|(?:order|cart|grand|sub|item)?total(?:amount|price)?|discount(?:amount|percent(?:age)?|rate|value)?|(?:shipping|delivery)(?:fee|cost|price)|taxamount|(?:order|pay|paid|payment|payable|final)?amount|cost|goodsprice)\z/ }
        # Something is bought: an amount alone is what the client decides in a transfer or a donation.
        class_getter goods : Regex { /\A(?:prdcd|(?:prod|prd)(?:id|code|no|cd)|(?:product|item|sku|variant|plan|package|course|ticket|room|listing|offer|goods)s?(?:id|code|no)?|(?:line|cart|order|basket)?items|seats|quantity|qty|cart(?:id)?)\z/ }
        class_getter checkout : Regex { /(?:checkout|(?<!re|b|c|work|work[-_]|purchase|purchase[-_])order|payment|purchase(?![-_]?order)|cart(?!oon|ogr)|basket(?!ball)|billing|subscri(?:be|ption)|booking|reservation|buy)/i }

        class_getter yes : Regex { /\A(?:true|1|y|yes|ok|done|pass(?:ed)?|success(?:ful)?|verified|approved|confirmed|valid(?:ated)?)\z/i }
        class_getter settled : Regex { /\A(?:true|1|y|yes|paid|success(?:ful)?|succeeded|completed?|approved|captured?|settled|settlement)\z/i }
        class_getter amount : Regex { /\A(?:[$€£¥₩]\s?|[A-Z]{3}\s)?(?!0+(?:[.,]0+)?(?:\s?[€₩]|\s[A-Z]{3})?\z)\d{1,12}(?:[.,]\d{1,4})?(?:\s?[€₩]|\s[A-Z]{3})?\z/ }
        # `"amount":{"value":1999,"currency":"EUR"}`
        class_getter money : Regex { /(?:amount|price|total)\.(?:value|amount)\z/i }
        # What somebody else in the page is: the badge of who is answered, of a seller.
        class_getter others_badge : Regex { /(?:\A|[.\[\]])(?:reply_?to|parent|author|sender|seller|creator|owner|host|poster|mentions?|follow\w{0,4}|recipient|comments?|posts?|artist|channel)(?:\[\d*\])?[.\[]/i }
        # What a service that decides on features is told of a visitor.
        class_getter traits : Regex { /(?:\A|\.)(?:traits|custom|customattributes|user_?properties|context\.properties)\./i }
        class_getter flags : Regex { Utf8.tolerant(/"(?:forced(?:Variations|Features)|statsigMetadata)"\s{0,4}:/) }

        class_getter gate : Regex { Utf8.tolerant(/verif|(?:auth|cert|confirm)_?yn|validated|approved|confirmed|passed|kyc|(?:\b|%5b|%22)status(?:\]|%5d)?\\?(?:"|%22)?(?:\s{0,8}(?:[:=]|%3a)(?:\s|\+|%20){0,4}|\s{2,8})\\?(?:"|%22)?(?:true|1|y|paid|succe|complete|approved|captur|settle)|amount|amt|cost|skip|bypass|disable|prc|paid|(?:payment|transaction|txn|order|invoice)[_\-]?(?:is[_\-]?)?(?:status|state|result|success|completed)|price|total|discount|shipping|delivery|tax_?amount/i) }
        class_getter signature : Regex { /\A(?:[a-z]*(?:signature|hmac|checksum|securehash)|sign|sig|hash|mac)\z/ }
        class_getter filter : Regex { /(?:\A|[.\[])(?:\$?where|filters?|query|search|conditions?|criteria)(?:[.\[\]]|\z)/i }
        class_getter paid_plan : Regex { /[\/._-](?:checkout|billing|subscri(?:be|ptions?))(?:[\/._-]|\z)/i }
        class_getter staff : Regex { /(?:\A|[\/._-])(?:admin(?:istration)?|backoffice|back-office|manage(?:ment|r)?|staff|cms|dashboard|seller|vendor)(?:[\/._-]|\z)/i }

        # A list that is asked for with a POST: its `orderStatus` is what to look for.
        class_getter listing : Regex { /[\/_.\-](?:lists?|search|query|paged?|paging|filter|datatables?|exports?|counts?|stats|statistics|summary)\/?\z|\/reports?(?:\/|\z)/i }
        # What a person wants to be told, or to see in a table: `{"push":{"orderStatus":true}}`.
        class_getter settings : Regex { /(?:\A|[\/._\-\[])(?:[a-z\-]*(?:notification|preference|setting)s?|columns?)(?:[\/._\-\[\]]|\z)/i }
        # An order at an exchange or a broker, whose price is the client's to say.
        class_getter trade : Regex { /\A(?:order_side_)?(?:buy|sell|bid|ask|long|short)(?:_to_(?:open|close|cover))?\z/i }
        class_getter trade_code : Regex { /\A(?:bns(?:tp|type|gb|cd|code)|sll?buy|buysell|sellbuy|isucd|ordtp|(?:stk|stock)(?:cd|code)\z)/ }
        class_getter trade_name : Regex { /(?:side|type|action|direction|instruction)\z/ }
        # A picture of a signature, a hash of a coin's network, the address of a network card.
        class_getter no_signature : Regex { /\A(?:data:|0x|(?:[0-9a-f]{2}[:\-]){5}[0-9a-f]{2}\z)/i }
        class_getter paging : Regex { /\A(?:page(?:no|num(?:ber)?|index|size|limit)?|perpage|limit|offset|draw|first)\z/ }
        class_getter sorting : Regex { /\A(?:sort(?:by|order|field|column)?|orderby)\z/ }

        MAX_REPORTED = 4

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (app = ctx.app) && app.req.method.in?("POST", "PUT", "PATCH") && Sent.taken?(app)
          return unless (text = app.input_text) && ClientDecides.gate.matches?(text)
          operation = Sent.operation(app.inputs)
          bought = {Sent.path(app), operation.try(&.names)}.any? { |name| name && ClientDecides.checkout.matches?(name) }
          return if operation.try(&.query?) || decided?(app) || listed?(app) || Sent.report?(app, named: !bought) || ClientDecides.flags.matches?(text)
          judge(ctx, acc, app, bought)
        end

        private def judge(ctx : Context, acc : Array(Detection), app : Context, bought : Bool) : Nil
          inputs = app.inputs.reject { |input| ClientDecides.filter.matches?(input.path) }
          return if inputs.any? { |input| signature?(input) }
          outcomes(ctx, acc, inputs, Sent.path(app), bought)
          prices(ctx, acc, inputs) if bought && Site.sender(app).nil?
        end

        # Somebody whose business it is sends it. A customer pays for a plan on a dashboard too.
        private def decided?(app : Context) : Bool
          path = Sent.path(app)
          {path, app.host}.any? { |name| ClientDecides.staff.matches?(name) } && !ClientDecides.paid_plan.matches?(path)
        end

        private def signature?(input : Context::Input) : Bool
          input.value.size >= 16 && ClientDecides.signature.matches?(Sent.bare(input.name)) && !ClientDecides.no_signature.matches?(input.value)
        end

        private def listed?(app : Context) : Bool
          ClientDecides.listing.matches?(Sent.path(app)) || app.inputs.any? do |input|
            name = Sent.bare(input.name)
            ClientDecides.sorting.matches?(name) || (input.path == input.name && ClientDecides.paging.matches?(name) && input.value.matches?(/\A\d{1,9}\z/))
          end
        end

        private def outcomes(ctx : Context, acc : Array(Detection), inputs : Array(Context::Input), path : String, bought : Bool) : Nil
          return if ClientDecides.settings.matches?(path)
          status = (bought || ClientDecides.pay_step.matches?(path)) && transaction?(path, inputs)
          bill = bought || bill?(path, inputs)
          priced = bill || inputs.any? { |input| ClientDecides.price.matches?(Sent.bare(input.name)) }
          pays = status || (bought && pays?(path, inputs))
          wish = ClientDecides.wish.matches?(path)
          found = inputs.select do |input|
            next if described?(input)
            verified?(input, wish) || (settled?(input, status, bill, priced) && (pays || !underway?(input)))
          end
          report(ctx, acc, "Client sends the result of a check or a payment", Store::Severity::Low, found, value: true)
        end

        # A choice among the settings, or a trait of the thing itself.
        private def described?(input : Context::Input) : Bool
          ClientDecides.settings.matches?(input.path) || ClientDecides.traits.matches?(input.path)
        end

        private def bill?(path : String, inputs : Array(Context::Input)) : Bool
          ClientDecides.bill.matches?(path) || inputs.any? { |input| ClientDecides.bill.matches?(input.name) && !input.name.matches?(/paid/i) }
        end

        private def pays?(path : String, inputs : Array(Context::Input)) : Bool
          ClientDecides.pays.matches?(path) || inputs.any? { |input| ClientDecides.payer.matches?(Sent.bare(input.name)) }
        end

        private def verified?(input : Context::Input, wish : Bool) : Bool
          name = Sent.bare(input.name)
          return false unless ClientDecides.verified.matches?(name) && ClientDecides.yes.matches?(input.value)
          return false if wish && name.ends_with?("yn")
          !(name.in?("isverified", "isvalidated") && ClientDecides.others_badge.matches?(input.path))
        end

        # `isPaid` alone is a kind of leave, or of a job, where nothing is paid for.
        private def settled?(input : Context::Input, status : Bool, bill : Bool, priced : Bool) : Bool
          name = Sent.bare(input.name)
          return false unless ClientDecides.paid.matches?(name) || (status && name == "status") || (bill && name == "paid")
          (priced || !name.in?("ispaid", "haspaid")) && ClientDecides.settled.matches?(input.value)
        end

        private def underway?(input : Context::Input) : Bool
          name = Sent.bare(input.name)
          ClientDecides.progress.matches?(name) && (ClientDecides.carried_out.matches?(input.value) || name.matches?(/(?:completed|approved)\z/))
        end

        class_getter bill : Regex { /pay(?!roll|load|_?period)|order|invoice|bill|purchase|checkout|transaction|subscri/i }

        private def transaction?(path : String, inputs : Array(Context::Input)) : Bool
          paying = ClientDecides.paying.matches?(path)
          inputs.any? { |input| !input.value.empty? && (ClientDecides.transaction.matches?(Sent.bare(input.name)) || (paying && input.path == "id")) }
        end

        private def prices(ctx : Context, acc : Array(Detection), inputs : Array(Context::Input)) : Nil
          found = inputs.select { |input| price?(input) && ClientDecides.amount.matches?(input.value) }
          return if found.empty? || inputs.none? { |input| goods?(input) }
          return if inputs.any? { |input| ClientDecides.trade_code.matches?(Sent.bare(input.name)) }
          return if inputs.any? { |input| ClientDecides.trade.matches?(input.value) && ClientDecides.trade_name.matches?(Sent.bare(input.name)) }
          report(ctx, acc, "Client sends the price of an order", Store::Severity::Info, found)
        end

        private def price?(input : Context::Input) : Bool
          ClientDecides.price.matches?(Sent.bare(input.name)) || ClientDecides.money.matches?(input.path)
        end

        private def goods?(input : Context::Input) : Bool
          !input.value.empty? && (ClientDecides.goods.matches?(Sent.bare(input.name)) || input.path.matches?(/(?:\A|\.)(?:line_?|cart_?|order_?)?(?:items|products)\[/i))
        end

        private def report(ctx : Context, acc : Array(Detection), title : String, severity : Store::Severity, found : Array(Context::Input),
                           *, value : Bool = false) : Nil
          return if found.empty?
          labels = found.uniq(&.name).first(MAX_REPORTED).map { |input| evidence_text("#{input.name}#{"=#{input.value}" if value} (#{input.where})") }
          acc << Detection.new("client_decides", Category::INFOLEAK, ctx.host, ctx.url, title, severity, labels.join(", "), ctx.fid)
        end
      end
    end
  end
end
