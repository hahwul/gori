require "./rule"
require "../../ascii_bytes"
require "../../proxy/codec/content_decode"

module Gori
  module Probe
    module Passive
      # Prototype-pollution suspicion (category "client"). Two independent signals:
      #   * client script writing to a prototype key (`obj.__proto__ =`, `x["__proto__"] =`,
      #     `constructor.prototype[…]`, `Object.prototype[…]`) or calling a merge/assign API
      #     that is classically pollution-prone ($.extend(true,…), lodash merge/set); and
      #   * a request whose query/body carries a `__proto__` / `constructor[prototype]` key — a
      #     real pollution surface, or an in-flight probe against a nested-param parser.
      # Scans the comment-stripped fragments (Context#client_scripts_nocomment): string literals
      # stay visible so the "__proto__" string-key form is kept, but a commented-out example
      # no longer false-matches. Kept Low: the JS shapes appear in benign library code too, so
      # these are leads, not confirmations.
      class PrototypePollution < Rule
        def info : RuleInfo
          RuleInfo.new("prototype_pollution", "Prototype pollution (suspected)",
            "Flags client code writing to __proto__/constructor.prototype or using pollution-prone deep-merge APIs, and requests carrying __proto__/constructor[prototype] parameters.",
            Category::CLIENT)
        end

        PROTO_ASSIGNMENT = "__proto__ assignment"

        # The class-inheritance helper Babel and TypeScript put in every bundle: a function that
        # links its two parameters (`function (d, b) { d.__proto__ = b; }`). It sets the prototype of
        # the one object it was given. Read back from each assignment over a bounded window, which
        # holds the longest of them (Babel 6's `_inherits`).
        class_getter proto_assignment : Regex { Utf8.tolerant(/\.__proto__\s*=(?!=)\s*[\w$]*/) }
        class_getter inherits_helper : Regex { Utf8.tolerant(/\(\s*([\w$]++)\s*,\s*([\w$]++)\s*\)\s*(?:=>|\{)[\s\S]*(?<![\w$.])\1\s*\.__proto__\s*=\s*\2\z/) }
        HELPER_WINDOW = 800
        # Assignments read before the script is reported as it stands.
        MAX_ASSIGNMENTS = 64

        # Is every `x.__proto__ =` in `code` such a helper?
        def self.only_inherits?(code : String) : Bool
          bytes = code.to_slice
          count = 0
          code.scan(proto_assignment) do |m|
            stop = m.byte_end(0)
            return false if (count += 1) > MAX_ASSIGNMENTS || (bytes[stop]?.try(&.unsafe_chr) || ';').in?('.', '[', '(')
            from = {m.byte_begin(0) - HELPER_WINDOW, 0}.max
            return false unless inherits_helper.matches?(Utf8.text(bytes[from, stop - from]))
          end
          true
        end

        # Assignment into a prototype key, dot or (possibly quoted) bracket form, plus the
        # deep-merge/assign APIs most commonly behind real CVEs.
        class_getter sink_patterns : Array({Regex, String}) do
          ([
            {/\.__proto__\s*=(?!=)/, PROTO_ASSIGNMENT},
            {/\[\s*["'`]__proto__["'`]\s*\]\s*=(?!=)/, "__proto__ key assignment"},
            {/\bconstructor\s*\.\s*prototype\s*\[[^=;{}]{0,80}\]\s*(?:\|\||&&|\?\?|\+)?=(?!=)/, "constructor.prototype[] write"},
            {/\bObject\s*\.\s*prototype\s*\[[^=;{}]{0,80}\]\s*(?:\|\||&&|\?\?|\+)?=(?!=)/, "Object.prototype[] write"},
            {/\$\s*\.\s*extend\s*\(\s*true\b/, "$.extend(true) deep merge"},
            # `set` with its path spelled out (`_.set(o, "a.b", v)`) takes no key from outside.
            {/(?:(?<![\w$.])|(?<=\bwindow\.)|(?<=\bself\.)|(?<=\bglobalThis\.))_\s*\.\s*(?:(?:merge|mergeWith|defaultsDeep)\s*\(|(?:set|setWith)\s*\((?![^,()"'`]{0,120}+,\s*(?:"[^"\\\n]{0,200}"|'[^'\\\n]{0,200}'|`[^`$\\]{0,200}`)\s*,))/, "lodash deep merge/set"},
          ] of {Regex, String}).map { |(re, label)| {Utf8.tolerant(re), label} }
        end

        # `constructor[prototype]…` / `constructor.prototype…` in a request target, bare, as a nested
        # key (`user[constructor][prototype]`) or in JSON, percent-encoded once or twice. The two words
        # alone are any page about them (`/docs/object/constructor?see=prototype`).
        class_getter target_constructor : Regex { Utf8.tolerant(/constructor(?:[\]\["'{:.\s+]|%(?:25)?[0-9A-Fa-f]{2}){1,12}prototype/) }

        # A prototype key inside a request body region (urlencoded / JSON / bracketed).
        class_getter req_body_proto : Regex { Utf8.tolerant(/(?:["'\[]\s*__proto__|__proto__\s*[\]"':=]|constructor(?:\]|%5D)?(?:\[|%5B).{0,12}prototype|["']constructor["']\s*:\s*\{\s*["']prototype["']\s*:)/i) }

        # Every alternative of REQ_BODY_PROTO needs one of these two literals, so their absence
        # from the body is proof the pattern cannot match. Lowercase because the pattern is /i and
        # `AsciiBytes.contains_ci?` wants an already-lowercase needle. Held as constants so the
        # slices are built once for the process, not per flow.
        private PROTO_NEEDLE       = "__proto__".to_slice
        private CONSTRUCTOR_NEEDLE = "constructor".to_slice

        def check(ctx : Context, acc : Array(Detection)) : Nil
          check_request(ctx, acc)
          seen = Set(String).new
          ctx.client_scripts_nocomment.each do |code| # keep string keys, drop comments (no commented-out-code FPs)
            PrototypePollution.sink_patterns.each do |(re, label)|
              next unless re.matches?(code)
              next if label == PROTO_ASSIGNMENT && PrototypePollution.only_inherits?(code)
              next unless seen.add?(label)
              acc << Detection.new("prototype_pollution", Category::CLIENT, ctx.host, ctx.url,
                "Prototype-pollution sink in client script", Store::Severity::Low, label, ctx.fid)
            end
          end
        end

        private def check_request(ctx : Context, acc : Array(Detection)) : Nil
          # target.includes? is byte-safe on a possibly non-UTF-8 target (no PCRE); the body
          # text is already scrubbed, so the regex there is safe.
          target = ctx.req.target
          hit = target.includes?("__proto__") ||
                (target.includes?("constructor") && PrototypePollution.target_constructor.matches?(target.scrub))
          hit ||= body_has_proto_key?(ctx)
          return unless hit
          acc << Detection.new("prototype_pollution_param", Category::CLIENT, ctx.host, ctx.url,
            "Prototype-pollution parameter in request", Store::Severity::Low,
            "__proto__/constructor.prototype in request", ctx.fid)
        end

        # Does the request body carry a prototype key?
        #
        # `Context#request_body_text` is what actually answers this, but materialising it means
        # content-decoding, capping, copying and UTF-8-scrubbing up to 64 KiB — and this rule is
        # not response-gated, so an ordinary JSON API POST paid that full copy on EVERY captured
        # flow just to be told "no". (No other built-in rule asks for the request body; only a
        # user's custom rule does, and it has its own memoised getter.)
        #
        # So the RAW bytes are scanned first for a necessary literal. That is exact whenever the
        # body is not compressed: `decode` returns the same bytes and `scrub` only ever maps an
        # invalid sequence to U+FFFD, which can neither create nor destroy an ASCII `__proto__`.
        # A body that IS compressed skips the prefilter and takes the old path — the plaintext
        # literal is not in the compressed bytes, so gating on it there would be a false negative.
        # `content_encoded?` is the codebase's fail-closed predicate for that question, so an
        # obs-folded or otherwise unreadable head lands on the safe side by construction.
        #
        # The prefilter scans the WHOLE body while the regex sees only the first 64 KiB, so it is
        # a strict superset of what can match — it can wave through a body the regex then rejects
        # (exactly as before), never the reverse.
        private def body_has_proto_key?(ctx : Context) : Bool
          body = ctx.detail.request_body
          return false if body.nil? || body.empty?
          unless Proxy::Codec::ContentDecode.content_encoded?(ctx.detail.request_head)
            return false unless AsciiBytes.contains_ci?(body, PROTO_NEEDLE) ||
                                AsciiBytes.contains_ci?(body, CONSTRUCTOR_NEEDLE)
          end
          text = ctx.request_body_text
          !text.nil? && PrototypePollution.req_body_proto.matches?(text)
        end
      end
    end
  end
end
