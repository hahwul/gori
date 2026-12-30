require "./oauth_client_secret"

module Gori
  module Probe
    module Passive
      # A literal that only its own name calls a secret: `TOP_SECRET_KEY:"…"`, `consumerSecretKey:"…"`,
      # `URL_SIGNING_SECRET="…"`, `process.env.JWT_SECRET||"…"`. It has no format for `Secrets` to know,
      # and what it opens cannot be told from here, so `BodyLeaks` reports it under a code of its own.
      #
      # The name has to END in `secret` or `secret key`, and say whose: a member called `secret` alone is
      # as often a value the page got for this visit. A `client_secret` is `OAuthClientSecret`'s.
      module NamedSecret
        # Opens on the rarer end of the word, which PCRE skips to.
        class_getter literal : Regex do
          Utf8.tolerant(/(?:cret|CRET)(?<=[Ss]ecret|SECRET)(?:(?:[_\-]?(?:[Aa]ccess|ACCESS))?[_\-]?(?:[Kk]ey|KEY))?_{0,2}(?:["']?\s{0,4}(?:[:=]|\|\||\?\?)\s{0,4}["'`]|\\"\s{0,4}:\s{0,4}\\")([^"'`\\\s]{16,200})["'`\\]/)
        end

        # Another rule's, one that names no owner, one made for the visit, a sample's, and what a button
        # does. `NEXT_PUBLIC_` is how a framework ships a variable to the page, not what it is.
        class_getter other_name : Regex do
          made_up = /(?-i:(?<![a-z])test|Test|(?<![A-Z])TEST)|mock|fake|dummy|example|sample|demo|placeholder/i
          action = /\A(?:get|set|create|(?:re)?generate|rotate|roll|copy|reveal|show|enter|reset|delete|revoke|view|list|update|fetch|(?:in)?valid|missing|expired|wrong|bad)[_\-]?(?:(?:new|my|your|api|app|client|webhook|signing|shared)[_\-]?)?secret|(?-i:\A(?:refresh|verify|validate)(?:New|My|Your|Api|App|Client|Webhook|Signing|Shared)Secret)/i
          /\A[_$]*secret[_$]*\z|client.?secret[_$]*\z|csrf|xsrf|nonce|(?-i:payment_?[sS]ession)|visitor|guest|ephemeral|(?!(?-i:PUBLIC_(?!SECRET)))public|#{made_up}|#{action}/i
        end
        # Words where a random value should be (a path, a class made of the name, a file, a sample), and
        # Stripe's key for tests.
        class_getter words : Regex { /secret|passw|\A(?:sk|rk)_test_|\.(?:svg|png|jpe?g|gif|webp|css|js|json|woff2?|html?)\z|\A\.{0,2}\/?(?:[A-Za-z]+\d?[._\-\/])+[A-Za-z]+\d?\z|\A(?:\d?[a-z]+\d?-){2,}(?:[a-z]+\d?|\d{1,2})\z/i }

        NAME_WINDOW = 80
        # Values read per body, and names reported.
        MAX_VALUES = 256
        MAX_NAMES  =   8

        # The names of those that `text`, the body of `ctx`, gives away: only the `members` of JSON, or any.
        def self.names(ctx : Context, text : String, *, members : Bool = false,
                       html : Bool = ctx.html? && !ctx.json_answer?) : Array(String)
          found = [] of String
          return found unless served?(ctx) && literal.matches?(text) && !describes?(ctx, text)
          code = Code.new(text.to_slice, html)
          read = 0
          text.scan(literal) do |m|
            break if (read += 1) > MAX_VALUES || found.size == MAX_NAMES
            next unless secret?(m[1]) && (name = named(text, code, m.byte_begin(0), m.byte_begin(1), members))
            next if temporary?(text, name, m.byte_begin(0)) || digest_of_file?(text, name, m)
            found << name unless found.includes?(name)
          end
          found
        end

        # A literal of Basic authentication in a script: `Authorization:"Basic YXBwOnMzY3IzdA=="`, and the pair a
        # script encodes itself, `"Basic "+btoa("app:s3cr3t")`, or by way of a variable.
        class_getter basic : Regex do
          Utf8.tolerant(/Basic (?<=["'`]Basic )(?:([A-Za-z0-9+\/]{8,300}={0,2})["'`]|(?:["'`]\s{0,80}+(?:\+|\.concat\()|\$\{)\s{0,80}+(?:(?:(?:window|self|globalThis)\.)?#{pair}|([\w$]{1,64}+)(?![\w$.(\[])))/)
        end
        class_getter pair : Regex { Utf8.tolerant(/btoa\(\s{0,80}+["'`]([^"'`\\\s:${}<>]{1,64}:[^"'`\\\s${}<>]{4,128})["'`]\s{0,80}+\)/) }
        class_getter pair_name : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]{1,64}+)\s{0,4}=\s{0,80}+(?:(?:window|self|globalThis)\.)?\z/) }
        BASIC = "Authorization: Basic"

        # A password nobody chose: a guide's (`user:pass`, `client_id:client_secret`, `Aladdin:open sesame`,
        # `elastic:changeme`), the user's name again, a slot.
        class_getter shown_password : Regex do
          /\A(?:(?:my|your|the|a|some|client|api|app|access|user)?[_\-]?(?:pass(?:word|wd|phrase)?|passw0rd|pwd|secret|token|key)(?:[_\-]?key)?|changeme|open sesame|bar|test|example|x+|\*+|\.+)(?:123)?\z|\Ayour|[<>{}\[\]$]/i
        end

        # Does `text`, the script or page of `ctx`, hold one?
        def self.basic?(ctx : Context, text : String) : Bool
          return false unless (ctx.html? || ctx.js?) && served?(ctx) && basic.matches?(text)
          code = Code.new(text.to_slice, ctx.html?)
          pairs = nil
          read = 0
          text.scan(basic) do |m|
            break if (read += 1) > MAX_VALUES
            if m[3]?
              pairs ||= kept_pairs(text, code)
              return true if kept_pair?(pairs, m, code)
            elsif basic_literal?(text, code, m)
              return true
            end
          end
          false
        end

        private def self.basic_literal?(text : String, code : Code, m : Regex::MatchData) : Bool
          encoded = m[1]?
          return false unless chosen?(encoded ? decoded(encoded) : m[2])
          # The closing quote, or the call, is code and not a sample inside of another string.
          at = m.byte_begin(0) + (encoded ? "Basic ".bytesize + encoded.bytesize : m[0].byte_index("btoa") || 0)
          code.at(at) == text.to_slice[at] && !OAuthClientSecret.command?(text, m.byte_begin(0))
        end

        # The variables that hold such a pair, and where they get it: `const credentials=btoa("app:s3cr3t")`.
        private def self.kept_pairs(text : String, code : Code) : Array({String, Int32})
          found = [] of {String, Int32}
          read = 0
          text.scan(pair) do |m|
            break if (read += 1) > MAX_VALUES
            at = m.byte_begin(0)
            next unless code.at(at) == 'b'.ord && chosen?(m[1])
            from = {at - PAIR_NAME, 0}.max
            name = Utf8.text(text.to_slice[from, at - from])[pair_name, 1]? || next
            found << {name, at}
          end
          found
        end

        # Is the variable in `m` one of them? In a minified bundle another `e` stands a function further.
        private def self.kept_pair?(pairs : Array({String, Int32}), m : Regex::MatchData, code : Code) : Bool
          return false unless code.at(m.byte_begin(3)) == m[3].to_slice[0]
          pairs.any? { |(name, from)| name == m[3] && (0..PAIR_USE).includes?(m.byte_begin(0) - from) }
        end

        PAIR_NAME =   200
        PAIR_USE  = 2_000

        # Is there a password in `pair` that somebody chose?
        private def self.chosen?(pair : String?) : Bool
          return false unless pair
          user, _, password = pair.partition(':')
          return false if user.empty? || password.size < 4 || password.rchop('@').compare(user, case_insensitive: true) == 0
          !shown_password.matches?(password) && !Secrets.masked.matches?(password)
        end

        # The text in `encoded` if it is a printable pair.
        private def self.decoded(encoded : String) : String?
          pair = Base64.decode_string(encoded)
          pair if pair.includes?(':') && pair.valid_encoding? && pair.each_char.all?(&.printable?)
        rescue Base64::Error
          nil
        end

        # Is `text` a schema, whose secrets are descriptions of some?
        private def self.describes?(ctx : Context, text : String) : Bool
          !ctx.html? && !ctx.js? && JsonObjects.described.matches?(text)
        end

        # `{"settings-secret":"a882f0ac848b0b6b4ca7","vault":"2c1ee68372215b1ce064"}`: a chunk or a file by its
        # name, beside another with a digest as long.
        class_getter digest : Regex { /\A[0-9a-f]{16,128}\z/ }
        class_getter other_digest : Regex { Utf8.tolerant(/(?:\A["'`]?\s{0,4},\s{0,4}|[{,]\s{0,4})["']?([\w$.\-\/]{1,64})["']?\s{0,4}:\s{0,4}["'`]([0-9a-f]{16,128})["'`](?=\s{0,4}(?:[,}]|\z))/) }
        class_getter no_file : Regex { /id\z|key|token|secret|pass|salt|\A(?:build|release|revision|rev|version|commit|hash|sha)\z/i }
        # No page or chunk is called so.
        class_getter sure_name : Regex { /\A(?:jwt|session|signing|sign|app|api|webhook|cookie|auth|hmac|encryption|csrf|master|shared)[_\-]/i }

        private def self.digest_of_file?(text : String, name : String, m : Regex::MatchData) : Bool
          return false unless name.includes?('-') && digest.matches?(m[1]) && !sure_name.matches?(name)
          from = {m.byte_begin(0) - DIGEST_WINDOW, 0}.max
          around = Utf8.text(text.to_slice[from, {m.byte_end(0) + DIGEST_WINDOW, text.bytesize}.min - from])
          around.scan(other_digest) { |other| return true if other[2].size == m[1].size && !no_file.matches?(other[1]) }
          false
        end

        DIGEST_WINDOW = 240

        # A session token stands beside keys that were handed out for an upload, and an empty slot for one beside
        # any others.
        class_getter session_token : Regex { Utf8.tolerant(/(?:session|security|sts)[_\-]?token(?:\\?["'`]?\s{0,4}[:=]\s{0,4}\\?["'`]|\s{0,4}>\s{0,4})[^\s"'`<>\\]{8}/i) }

        private def self.temporary?(text : String, name : String, at : Int32) : Bool
          return false unless name.matches?(/secret[_\-]?access|access[_\-]?key|tmp_?secret/i)
          from = {at - KEYS_WINDOW, 0}.max
          session_token.matches?(Utf8.text(text.to_slice[from, {2 * KEYS_WINDOW, text.bytesize - from}.min]))
        end

        KEYS_WINDOW = 400

        # The name around `at` that is given the literal at `value`, or nil when it says something else or
        # is only quoted there.
        private def self.named(text : String, code : Code, at : Int32, value : Int32, members : Bool) : String?
          bytes = text.to_slice
          from, stop = name_at(bytes, at, value)
          name = Utf8.text(bytes[from, stop - from])
          return if other_name.matches?(name)
          sign = stop + (bytes[stop...value].index(&.unsafe_chr.in?(':', '=', '|', '?')) || return)
          return unless live = code.at(sign)
          name if (live == bytes[sign] && !members) || data?(text, from, stop, value, members)
        end

        # An answer to a signed-in user may show them a secret of their own, so JSON counts only for a
        # caller with no identity.
        private def self.served?(ctx : Context) : Bool
          return false unless (resp = ctx.response) && (200..299).includes?(resp.status)
          return ctx.req.method == "GET" && ctx.anonymous? if ctx.json_answer? && !ctx.html?
          ctx.html? || ctx.js?
        end

        # One with a format is reported by that.
        private def self.secret?(value : String) : Bool
          OAuthClientSecret.random_secret?(value) && !words.matches?(value) && Secrets.patterns.none?(&.[0].matches?(value))
        end

        # Where the name around `at`, in front of its value, starts and ends.
        private def self.name_at(bytes : Bytes, at : Int32, value : Int32) : {Int32, Int32}
          from = at
          floor = {at - NAME_WINDOW, 0}.max
          while from > floor && (JsScan.ident_char?(bytes[from - 1].unsafe_chr) || bytes[from - 1] == '-'.ord)
            from -= 1
          end
          stop = at
          while stop < value && (JsScan.ident_char?(bytes[stop].unsafe_chr) || bytes[stop] == '-'.ord)
            stop += 1
          end
          {from, stop}
        end

        # The member of JSON that a script holds in a string, which is written without a space
        # (`JSON.parse("{\"apiSecret\":\"…\"}")`, the rows of Next.js). Any other name in a string is the
        # code sample of a guide, as a bundler ships it. What escapes the quotes of a value has any JSON, `spaced` or not.
        private def self.data?(text : String, from : Int32, stop : Int32, value : Int32, spaced : Bool) : Bool
          bytes = text.to_slice
          return false unless from > 0 && bytes[from - 1] == '"'.ord
          sign = bytes[stop, value - stop]
          (sign.in?(PAIR, QUOTED_PAIR) || (spaced && sign == SPACED_PAIR)) && !OAuthClientSecret.command?(text, from)
        end

        PAIR        = %q(":").to_slice
        QUOTED_PAIR = %q(\":\").to_slice
        SPACED_PAIR = %q(": ").to_slice

        # The body without what its strings hold: of a page, the script that was last asked about. Asked
        # from front to back.
        private class Code
          SCRIPT     = "<script".to_slice
          SCRIPT_END = "</script".to_slice

          def initialize(@bytes : Bytes, @html : Bool)
            @from = 0
            @stop = @html ? 0 : @bytes.size
            @live = nil.as(Bytes?)
          end

          # The byte at `at`, a space where that is inside of a string, or nil in the text of a page.
          def at(at : Int32) : UInt8?
            until at < @stop || @stop == @bytes.size
              step
            end
            return unless @from <= at < @stop
            live = @live ||= JsScan.strip(Utf8.text(@bytes[@from, @stop - @from])).to_slice
            live[at - @from]?
          end

          # On to the next script.
          private def step : Nil
            @live = nil
            open = AsciiBytes.index_ci(@bytes, SCRIPT, @stop)
            @from = open.try { |tag| @bytes.index('>'.ord.to_u8, tag) }.try(&.succ) || @bytes.size
            @stop = AsciiBytes.index_ci(@bytes, SCRIPT_END, @from) || @bytes.size
          end
        end
      end
    end
  end
end
