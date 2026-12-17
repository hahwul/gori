require "./rule"

module Gori
  module Probe
    module Passive
      # A payment card number (PAN) returned in a JSON response (category "infoleak"). An API that
      # serializes the stored card instead of its token or its last four digits hands the full
      # number to anyone who reads the response, which takes the service into PCI DSS scope for
      # every client that does.
      #
      # Every signal is required, so the rule refuses rather than guesses:
      #   * a 2xx JSON response;
      #   * the value sits under a key that names a card number (`card_number`, `cardNumber`,
      #     `pan`, `cc_number`, `ccnum`, `creditCard`, …) or under `number` directly inside a
      #     `card`/`creditCard`/`paymentCard` object. The names are matched whole, so `company`,
      #     `expand`, `panel` and `span` never qualify;
      #   * the value, a JSON number or a string of digit groups split by single spaces or dashes,
      #     has 13 to 19 digits, passes Luhn, and its prefix and length match a real brand;
      #   * it is not a published test number (Stripe, Adyen, PayPal and Braintree documentation)
      #     and has no run of seven identical digits, the shape of a synthetic fixture;
      #   * its digits do not appear in the request target or body once the separators a number
      #     is written with (space, `-`, `+`, `%20`) are removed: that is the client's own input
      #     echoed, in whatever grouping it was sent;
      #   * the body is not an API description (`openapi` or `swagger` as its first member), whose
      #     examples are documentation.
      # A masked value (`************4242`) fails the digit shape. Evidence is the key, the brand
      # and the last four digits, never the number. The rule reports one finding per flow, so it
      # judges at most MAX_JUDGED numbers that pass every other signal and refuses past them: a
      # bulk echo of the client's own cards costs a bounded scan.
      #
      # Known misses: a PAN under an unrelated key name, in an HTML page, in a non-JSON API,
      # nested under `number` more than 256 bytes into its card object, and one served after
      # MAX_JUDGED echoed numbers.
      class CardNumberExposed < Rule
        def info : RuleInfo
          RuleInfo.new("card_number_exposed", "Payment card number in response",
            "Flags a full, Luhn-valid payment card number returned as a JSON value under a card-number key.",
            Category::INFOLEAK)
        end

        # A member value that could be a card number: a quoted run of 13 to 23 digits, spaces and
        # dashes, or a bare 13 to 19 digit integer, opening on 2 to 6 as every brand below does.
        # The first digit keeps millisecond and microsecond timestamps (which open on 1) from
        # matching at all. It opens on the colon, which PCRE skips to and fails at once on every
        # ordinary value, so the key is read only behind a match.
        class_getter value : Regex { Utf8.tolerant(/:\s*(?:"([2-6][\d -]{11,21}\d)"|([2-6]\d{12,18})(?![\d.eE]))/) }

        # A key naming the card number, matched whole, and the card object a nested `number`
        # belongs to.
        class_getter number_key : Regex do
          /\A(?:(?:(?:credit|debit|payment)[_-]?)?card(?:[_-]?(?:number|num|no|pan))?|pan|cc[_-]?(?:number|num|no)|primary[_-]?account[_-]?number)\z/i
        end
        class_getter card_key : Regex { /\A(?:(?:credit|debit|payment)[_-]?)?card\z/i }
        class_getter grouped : Regex { /\A\d+(?:[ -]\d+)*\z/ }
        class_getter api_description : Regex { /\A\s*\{\s*"(?:openapi|swagger)"\s*:/ }

        # How far back from a nested `number` its card object may open, and how long a key is read.
        NESTED_WINDOW = 256
        KEY_MAX       =  64
        MAX_JUDGED    =   8

        # {brand, lowest prefix, highest prefix, valid lengths}. Prefixes compare as strings of
        # the same width, so `2221`..`2720` is the Mastercard 2-series range. First match wins.
        BRANDS = [
          {"Visa", "4", "4", [13, 16, 19]},
          {"Mastercard", "51", "55", [16]},
          {"Mastercard", "2221", "2720", [16]},
          {"Amex", "34", "34", [15]},
          {"Amex", "37", "37", [15]},
          {"Discover", "6011", "6011", (16..19).to_a},
          {"Discover", "644", "649", (16..19).to_a},
          {"Discover", "65", "65", (16..19).to_a},
          {"UnionPay", "62", "62", (16..19).to_a},
          {"JCB", "3528", "3589", (16..19).to_a},
          {"Diners", "300", "305", (14..19).to_a},
          {"Diners", "309", "309", (14..19).to_a},
          {"Diners", "36", "36", (14..19).to_a},
          {"Diners", "38", "39", (14..19).to_a},
        ]

        # Published test numbers, from the Stripe, Adyen, PayPal and Braintree testing pages.
        TEST_NUMBERS = %w[
          135410014004955 2222400010000008 2222400030000004 2222400050000009 2222400060000007
          2222400070000005 2222410700000002 2222410740360010 2223000048400011 2223000048410010
          2223003122003222 2223520443560010 3056930009020004 30569309025904 3530111333300000
          3566002020360505 3566111111111113 3569990010095841 36006666333344 36070500001020
          36227206271667 36259600000004 3636500000000260 3636500000000989 36461510000013
          36461510000039 370000000000002 370000000100018 371449635398431 374512431123241
          375529658790105 376680816376961 378282246310005 378734493671000 38520000009814
          4000000000000002 4000000000000010 4000000000000028 4000000000000036 4000000000000044
          4000000000000069 4000000000000077 4000000000000101 4000000000000119 4000000000000127
          4000000000000259 4000000000000341 4000000000001208 4000000000001976 4000000000002685
          4000000000003055 4000000000003097 4000000000003220 4000000000003725 4000000000004954
          4000000000005126 4000000000005423 4000000000006975 4000000000007726 4000000000009235
          4000000000009979 4000000000009987 4000000000009995 4000000001000043 4000000001000050
          4000000001000068 4000000032200000 4000000320000021 4000000360000006 4000000400000008
          4000000404000038 4000000404000079 4000000404004816 4000000404005649 4000000560000004
          4000000760000002 4000001000000000 4000001120000005 4000001240000000 4000001520000001
          4000001560000002 4000001580000008 4000001700000003 4000001880000005 4000001910000009
          4000001960000008 4000002030000002 4000002080000001 4000002180000000 4000002330000009
          4000002460000001 4000002500000003 4000002500001001 4000002500003155 4000002760000008
          4000002760000016 4000002760003184 4000002920000005 4000003000000030 4000003440000004
          4000003480000005 4000003560000008 4000003720000005 4000003720000278 4000003800000008
          4000003800000446 4000003920000003 4000004280000005 4000004380000004 4000004400000000
          4000004420000006 4000004580000002 4000004700000007 4000004840008001 4000005280000002
          4000005540000008 4000005780000007 4000005910000000 4000006000000066 4000006040000068
          4000006160000005 4000006200000007 4000006420000001 4000006820000007 4000007020000003
          4000007030000001 4000007050000006 4000007240000007 4000007520000008 4000007560000009
          4000007640000003 4000007840000001 4000008260000000 4000008260000075 4000008260003178
          4000008400000027 4000008400000159 4000008400000407 4000008400000779 4000008400000795
          4000008400001017 4000008400001280 4000008400001629 4000008405600003 4000008580000003
          4000020000000000 4000033003300335 4000050360000001 4000051230000072 4000056655665556
          4000057640000008 4000058260000005 4000058400306072 4000058400307872 4000060000000006
          4000111111111115 4000111111111511 4000160000000004 4000180000000002 4000582600000045
          4000582600000094 4000582600000102 4000582600000110 4000620000000007 4000640000000005
          4000760000000001 4001000360000005 4001007020000002 4001020000000009 4001590000000001
          4001858821843804 4002690000000008 4003550000000003 4005519000000006 4005519200000004
          4009040000000009 4009348888881881 4012000033330026 4012000033330125 4012000033330224
          4012000033330323 4012000033330422 4012000033330521 4012000033330620 4012000033330729
          4012000077777777 4012004338508385 4012888888881881 4013250000000000006 4017340000000003
          4023490000000008 4023898493988028 4035501000000008 4035501428146300 4054561192161907
          4061219946393810 4089670000000014 4100000000000019 4111111111111111 4111111145551142
          4111112014267661 4111130000000003 4111140000000002 4131840000000003 4151500000000008
          4166676667666746 4199350000000002 4217651111111119 4242424242424241 4242424242424242
          4293189100000008 4360000001000005 4400000000000008 4400002000000004 4444333322221111
          4484600000000004 4500600000000061 4571000000000001 4607000000000009 4646464646464644
          4687380100010006 4772129056533503 4871049999999910 4915805038587737 4917610000000000
          4977949494949497 4988080000000000 4988438843884305 5000550000000029 5002510000000013
          5019555544445555 5062210000000009 5063516945005047 5066991111111118 5100060000000002
          5101108206957373 5103221911199245 5105000300000018 5105008400000002 5105105105105100
          5127880999999990 5130290000000009 5200007840000022 5200828282828210 5200828282828897
          5413330033003303 5454545454545454 5555050360000080 5555341244441115 5555444433331111
          5555552500001001 5555555555554444 5555558265554449 5577000055770004 6011000990139424
          6011000991300009 6011111111111117 6011601160116611 6011609900000003 6011981111111113
          6026507838377928 6062828888666688 6200000000000005 6200000000000047 6200680000000004
          6200680000000038 6205500000000000004 6221261111117766 6223164991230014 6243030000000001
          6250946000000016 6250947000000014 6304000000000000 6445644564456445 6445645000000002
          6555900000604105 6703444444444449 6771798021000008 6771798021000016 8171999900000000021
          8171999927660000
        ].to_set

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return unless ctx.ct_low.try(&.includes?("json"))
          text = ctx.body_text || return
          sent = nil
          judged = 0
          text.scan(CardNumberExposed.value) do |m|
            digits, brand, label = candidate(text, m) || next
            judged += 1
            return if judged > MAX_JUDGED || (judged == 1 && CardNumberExposed.api_description.matches?(text))
            next if (sent ||= request_digits(ctx)).includes?(digits)
            acc << Detection.new("card_number_exposed", Category::INFOLEAK, ctx.host, ctx.url,
              "Payment card number returned in a response", Store::Severity::Medium,
              "#{brand} ending #{digits[-4..]} in \"#{label}\"", ctx.fid)
            return
          end
        end

        # {digits, brand, key} for a value match that is a branded card number under a card key.
        private def candidate(text : String, m : Regex::MatchData) : {String, String, String}?
          raw = m[1]? || m[2]
          return nil if m[1]? && !CardNumberExposed.grouped.matches?(raw)
          digits = raw.delete(" -")
          brand = CardNumberExposed.brand_of(digits) || return nil
          label = label_before(text.to_slice, m.byte_begin(0)) || return nil
          {digits, brand, label}
        end

        # The name of the member whose colon is at `colon`, when it names a card number, or
        # `card.number` for a `number` member directly inside a card object.
        private def label_before(bytes : Bytes, colon : Int32) : String?
          name, start = key_before(bytes, colon) || return nil
          return name if CardNumberExposed.number_key.matches?(name)
          name == "number" ? card_parent(bytes, start) : nil
        end

        # `<card>.number` when the object holding the key that opens at `start` is the value of a
        # card key, read back to its brace before any other brace and within NESTED_WINDOW.
        private def card_parent(bytes : Bytes, start : Int32) : String?
          open = start - 1
          while open >= 0 && start - open <= NESTED_WINDOW
            c = bytes[open].unsafe_chr
            break if c == '{'
            return nil if c == '}'
            open -= 1
          end
          return nil unless open >= 0 && bytes[open] == '{'.ord
          i = skip_ws_back(bytes, open - 1)
          return nil unless i >= 0 && bytes[i] == ':'.ord
          parent, _ = key_before(bytes, i) || return nil
          CardNumberExposed.card_key.matches?(parent) ? "#{parent}.number" : nil
        end

        # The quoted key ending just before `colon` (whitespace allowed) and where its opening
        # quote sits, or nil.
        private def key_before(bytes : Bytes, colon : Int32) : {String, Int32}?
          close = skip_ws_back(bytes, colon - 1)
          return nil unless close > 0 && bytes[close] == '"'.ord
          open = close - 1
          while open >= 0 && close - open <= KEY_MAX && bytes[open] != '"'.ord
            open -= 1
          end
          return nil unless open >= 0 && bytes[open] == '"'.ord
          {String.new(bytes[open + 1, close - open - 1]), open}
        end

        private def skip_ws_back(bytes : Bytes, i : Int32) : Int32
          while i >= 0 && bytes[i].unsafe_chr.ascii_whitespace?
            i -= 1
          end
          i
        end

        # The request target and body without the separators a card number is written with, so
        # a number the client sent in any grouping reads as its bare digits. Built once per flow.
        private def request_digits(ctx : Context) : String
          "#{ctx.req.target}\n#{ctx.request_body_text}".gsub(/ |-|\+|%20/, "")
        end

        # The brand of a full card number, or nil when the digits are not one: wrong length,
        # Luhn failure, no brand at that prefix and length, a published test number, or a run of
        # seven identical digits.
        def self.brand_of(digits : String) : String?
          return nil unless 13 <= digits.size <= 19 && luhn?(digits)
          return nil if TEST_NUMBERS.includes?(digits) || digits.matches?(/(\d)\1{6}/)
          BRANDS.each do |(name, lo, hi, lengths)|
            prefix = digits[0, lo.size]
            return name if lo <= prefix <= hi && lengths.includes?(digits.size)
          end
          nil
        end

        def self.luhn?(digits : String) : Bool
          sum = 0
          digits.reverse.each_char_with_index do |c, i|
            d = c.to_i
            d = d * 2 > 9 ? d * 2 - 9 : d * 2 if i.odd?
            sum += d
          end
          sum % 10 == 0
        end
      end
    end
  end
end
