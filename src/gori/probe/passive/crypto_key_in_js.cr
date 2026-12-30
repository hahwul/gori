require "./rule"
require "./js_scan"

module Gori
  module Probe
    module Passive
      # A script that signs or encrypts with a key it brings along: `CryptoJS.HmacSHA256(body, "q8Zr…")`,
      # `AES.encrypt(password, key)`, `createHmac("sha256", "…")`, `importKey("raw", encode("…"))`. Whoever
      # opens the script has the key, so a signature that the server trusts can be made for any request, and
      # what is encrypted can be read. Low: what the key opens is on the server.
      #
      # The call has to be code, not a sample inside of a string, and the key a literal: right there, or in a
      # variable of the same block that nothing else mentions in between. Labels that a standard prescribes
      # (`Bitcoin seed`, `WebAppData`), placeholders and words are left out, and so are an initialization vector
      # and a public key. The evidence names the call and the length, never the key.
      #
      # Known misses: a key put together at run time or passed in, a property of an object, and a library whose bundler dropped its names.
      class CryptoKeyInJs < Rule
        def info : RuleInfo
          RuleInfo.new("crypto_key_in_js", "Hard-coded signing or encryption key in JavaScript",
            "Flags a script that passes a literal key to an HMAC or a cipher (CryptoJS, WebCrypto, createHmac).",
            Category::INFOLEAK)
        end

        # One pattern each: they share no opening letters, so in one PCRE had nothing to skip ahead on, and the
        # sieve let every long script through.
        class_getter gates : Array(Regex) do
          [/Hmac(?:SHA|MD5|RIPEMD)/, /\.AES\./, /\.DES\./, /\.RC4\./, /TripleDES\./, /Rabbit\./, /HMAC\.create/, /createHmac/,
           /create(?:C|Dec)ipheriv/, /importKey/].map { |rx| Utf8.tolerant(rx) }
        end
        # Each up to its opening parenthesis. Group 1 is what is called.
        class_getter call : Regex { Utf8.tolerant(/(?<![\w$])((?:Hmac(?:SHA(?:1|224|256|384|512|3)|MD5|RIPEMD160))|(?:AES|DES|TripleDES|RC4|Rabbit)\.(?:en|de)crypt|HMAC\.create|createHmac|create(?:C|Dec)ipheriv|importKey)\)?\s{0,4}\(/) }

        LITERAL = %q((?:"((?:[^"\\\\]|\\\\.){1,200})"|'((?:[^'\\\\]|\\\\.){1,200})'|`([^`\\\\$]{1,200})`))
        # A literal, or one that is turned into bytes: `CryptoJS.enc.Utf8.parse("…")`, `Buffer.from("…")`.
        class_getter key : Regex { /\A\s{0,8}(?:(?:[\w$]{1,40}(?:\(\))?\.){0,3}(?:enc\.)?(?:Utf8|Hex|Base64|Latin1)\.parse\(\s{0,8}|Buffer\.from\(\s{0,8}|(?:\(?\s{0,4}new\s{1,4}TextEncoder(?:\(\s{0,4}\))?\s{0,4}\)?|[\w$]{1,40})\.encode\(\s{0,8})?#{LITERAL}(?:\s{0,8}(?:,\s{0,4}["'][\w\-]{1,10}["']\s{0,4})?\))?\s{0,8}\z/ }
        # The variable, as it is or turned into bytes.
        class_getter variable : Regex { /\A\s{0,8}(?:(?:[\w$]{1,40}(?:\(\))?\.){0,3}(?:enc\.)?(?:Utf8|Hex|Base64|Latin1)\.parse\(\s{0,8}|(?:new\s{1,4}TextEncoder(?:\(\))?|[\w$]{1,40})\.encode\(\s{0,8})?([A-Za-z_$][\w$]{0,63})(?:\s{0,8}\))?\s{0,8}\z/ }
        # `Uint8Array.from(atob("…"), …)`.
        class_getter bytes : Regex { /\A\s{0,8}Uint8Array\.from\(\s{0,8}(?:window\.)?atob\(\s{0,8}#{LITERAL}\s{0,8}\)/ }

        # What a standard prescribes, a slot and a placeholder.
        class_getter label : Regex { /WebAppData|\A(?:aws4_request|AWS4)|\{\{|\$\{|%[A-Z_]{2,}%|<[\w\- ]{1,64}>|your|example|sample|dummy|placeholder|changeme|undefined|unset|lorem|(.)\1{7,}|#\{|\A[a-z]+\d*[_\-.]?v\d+\z|\A(?:__\w+__|@@?\w+@@?)\z/i }
        # The keys that NIST and FIPS 197 test AES with, and a call inside a test.
        class_getter vector : Regex { /\A(?:2b7e151628aed2a6|603deb1015ca71be|8e73b0f7da0e6452|000102030405)/i }
        # Read in a slice that may end inside of a character.
        class_getter raw : Regex { Utf8.tolerant(/\A\s{0,64}["'`]raw["'`]/) }
        # `importKey` takes public keys, too, and those only verify. The rest of its arguments say which it is.
        class_getter secret_use : Regex { Utf8.tolerant(/\A[^()]{0,200}?(?:HMAC|AES-|PBKDF2|HKDF|["'`](?:sign|encrypt|decrypt|deriveKey|deriveBits)["'`])/) }
        class_getter test : Regex { /(?<![\w$])(?:expect|assert(?:\.\w{1,24})?)\((?:[^;{}]{0,80})\z/ }
        class_getter word : Regex { /\A(?=[^\d]{0,200}\d)(?=[^A-Za-z]{0,200}[A-Za-z])[!-~]{8,}\z/ }
        class_getter called : Regex { /secret|passw|key|salt/i }
        SIZES = {16, 24, 32}

        # `function(e, t = "…")` as a compiler writes it for old browsers.
        class_getter default : Regex { /\A\s{0,8}arguments\.length\s{0,4}>\s{0,4}\d\s{0,4}&&\s{0,4}(?:void 0|undefined)\s{0,4}!==\s{0,4}arguments\[\d\]\s{0,4}\?\s{0,4}arguments\[\d\]\s{0,4}:/ }

        # In one response, whatever the number of its scripts.
        MAX_CALLS = 64
        # How many of them may take a variable, how far before the call it is looked for, and how long an
        # argument may be.
        MAX_HELD =    16
        REACH    = 4_000
        ARGUMENT = 2_000

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return unless ctx.html? || ctx.js?
          gates = CryptoKeyInJs.gates.select { |gate| ctx.sieve.may?(gate) }
          return if gates.empty? || ctx.client_body_text.try { |text| gates.none?(&.matches?(text)) }
          found = [] of String
          seen = looked = 0
          ctx.client_scripts_nocomment.each_with_index do |kept, i|
            next if gates.none?(&.matches?(kept))
            break if seen > MAX_CALLS
            seen, looked = calls(ctx.client_code[i], kept, found, seen, looked)
          end
          return if found.empty?
          acc << Detection.new("crypto_key_in_js", Category::INFOLEAK, ctx.host, ctx.url,
            "Script holds the key it signs or encrypts with", Store::Severity::Low, found.uniq!.first(4).join(", "), ctx.fid)
        end

        # `code` is `kept` with its strings blanked, byte for byte. Gives back how many calls it has read.
        private def calls(code : String, kept : String, found : Array(String), seen : Int32, looked : Int32) : {Int32, Int32}
          bytes = code.to_slice
          code.scan(CryptoKeyInJs.call) do |m|
            break if (seen += 1) > MAX_CALLS
            next unless span = second(bytes, m.byte_end(0))
            text = kept.byte_slice(span[0], span[1] - span[0])
            next if m[1] == "importKey" && !secret?(kept, m.byte_end(0), span[1])
            key = literal(text)
            key ||= held(code, kept, m.byte_begin(0), text) if (looked += 1) <= MAX_HELD
            next if key.nil? || tested?(bytes, m.byte_begin(0))
            found << "#{m[1]}: #{key.size}-character key" if key?(key, m[1])
          end
          {seen, looked}
        end

        # Is it `importKey("raw", …, "PBKDF2"` or another that takes a secret?
        private def secret?(kept : String, from : Int32, after : Int32) : Bool
          CryptoKeyInJs.raw.matches?(kept.byte_slice(from, 72)) && CryptoKeyInJs.secret_use.matches?(kept.byte_slice(after, 256))
        end

        private def tested?(bytes : Bytes, at : Int32) : Bool
          from = {at - 100, 0}.max
          CryptoKeyInJs.test.matches?(Utf8.text(bytes[from, at - from]))
        end

        # The second argument of the call whose arguments start at `from`.
        private def second(bytes : Bytes, from : Int32) : {Int32, Int32}?
          depth = 0
          start = nil
          stop = {from + ARGUMENT, bytes.size}.min
          (from...stop).each do |i|
            case bytes[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord
              return start.try { |at| {at, i} } if depth == 0
              depth -= 1
            when ','.ord
              next unless depth == 0
              return {start, i} if start
              start = i + 1
            end
          end
        end

        private def literal(text : String) : String?
          text = text.strip
          (CryptoKeyInJs.key.match(text) || CryptoKeyInJs.bytes.match(text)).try { |m| m[1]? || m[2]? || m[3]? }
        end

        # The literal in the variable `text`, as it was set last before `at`: only where nothing between the two
        # mentions the name, nothing closes the block it was set in, and nothing after sets it again. In a
        # minified script the next function has another of the same name.
        private def held(code : String, kept : String, at : Int32, text : String, call : Int32 = at, again : Bool = true) : String?
          return unless name = CryptoKeyInJs.variable.match(text.strip).try(&.[1])
          from = {at - REACH, 0}.max
          before = Utf8.text(code.to_slice[from, at - from])
          return unless before.bytesize == at - from
          quoted = Regex.escape(name)
          start = head = nil
          before.scan(/(?<![\w$.])#{quoted}\s{0,4}=(?![=>])/) { |m| start, head = m.byte_end(0), m.byte_begin(0) }
          return unless start && head && JsScan.in_scope?(code.to_slice, from + start, at)
          stop = value_end(code.to_slice, from + start, at) - from
          mention = /(?:(?<![\w$.])|\.\.\.)#{quoted}(?![\w$]|\s{0,4}:)/
          return if mention.matches?(before.byte_slice(stop)) || set_again?(code, call, quoted)
          value = kept.byte_slice(from + start, stop - start).sub(CryptoKeyInJs.default, "")
          # `const secret = "…", key = Utf8.parse(secret)`.
          literal(value) || (held(code, kept, from + head, value, call, false) if again)
        end

        private def set_again?(code : String, at : Int32, quoted : String) : Bool
          after = Utf8.text(code.to_slice[at, {REACH, code.bytesize - at}.min])
          after.matches?(/(?<![\w$.]|let\s|var\s|const\s)#{quoted}\s{0,4}(?:[+|&?]{1,2})?=(?![=>])/)
        end

        # Where the value at `from` ends.
        private def value_end(bytes : Bytes, from : Int32, limit : Int32) : Int32
          depth = 0
          (from...limit).each do |i|
            case bytes[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord
              return i if depth == 0
              depth -= 1
            when ','.ord, ';'.ord then return i if depth == 0
            when '\n'.ord         then return i if depth == 0 && i > from
            end
          end
          limit
        end

        private def key?(key : String, call : String) : Bool
          return false if key.size < 8 || key.includes?(' ') || CryptoKeyInJs.label.matches?(key) || CryptoKeyInJs.vector.matches?(key)
          return true if CryptoKeyInJs.word.matches?(key) || CryptoKeyInJs.called.matches?(key)
          SIZES.includes?(key.bytesize) && call.matches?(/crypt|ipher/)
        end
      end
    end
  end
end
