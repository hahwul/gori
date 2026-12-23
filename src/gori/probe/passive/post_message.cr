require "./rule"

module Gori
  module Probe
    module Passive
      # Cross-origin messaging weaknesses (category "client") — the "other client-side sink
      # points" family, centred on window.postMessage. Three signals, over the comment-stripped
      # fragments (Context#client_scripts_nocomment): string literals ("message", "*") stay
      # visible for the string-key form, but commented-out example code no longer false-matches:
      #   * a WINDOW message handler that consults neither the origin nor the source of the
      #     message — the classic missing sender check that lets any frame drive the handler;
      #   * postMessage(data, "*") — a wildcard target origin, leaking the message to any
      #     document that happens to occupy the target window; and
      #   * document.domain = … — a same-origin relaxation that widens the trust boundary.
      class PostMessage < Rule
        def info : RuleInfo
          RuleInfo.new("post_message", "Cross-origin messaging (postMessage)",
            "Flags message handlers with no origin check, postMessage(...) to a wildcard target origin, and document.domain relaxation.",
            Category::CLIENT)
        end

        # A window message handler whose body we can actually SEE: the listener must be followed
        # by an inline function literal (`function (e) {`, `(e) => {`, or what a minifier makes of
        # it, `e=>{` and `e=>run(e.data)`). The group is an arrow's sole plain parameter. A handler
        # passed by NAME (`addEventListener("message", onMsg)`) is deliberately not matched — its body is defined
        # elsewhere, so no window around this call site can tell whether it checks the origin, and
        # guessing would be a false positive.
        class_getter listener : Regex { Utf8.tolerant(/(?:addEventListener\s*\(\s*["'`]message["'`]\s*,|\bonmessage\s*=(?!=))\s*(?:async\b\s*)?(?:function\b[^(]{0,80}\([^)]{0,500}\)\s*\{|(?:\(\s*([\w$]+)\s*\)|\([^)]{0,500}\)|([\w$]+))\s*=>)/) }
        # Any sender check: `.origin`, `.source` compared or passed to a check (`e.source.postMessage`
        # only replies, and `e.data.source` is the sender's own claim), or either one destructured
        # from the event in the body. Searched in a WINDOW after the handler opens, not across the
        # whole fragment: `.origin` is ubiquitous in a bundled SPA, so a whole-fragment test meant
        # one unrelated occurrence anywhere in a 256 KiB bundle suppressed every finding in it —
        # the rule detected nothing at all on exactly the targets it matters most for. Scoping the
        # test to the handler body restores that, and pairing it with the inline-function gate
        # above keeps the conservative bias: we only judge handlers we can read.
        class_getter sender_check : Regex { Utf8.tolerant(/\.origin\b|(?<!\bdata)\.source\s*(?:[!=]==?|[,)])|[!=]==?\s*[\w$]+\.source\b|\{[^{}]*\b(?:origin|source)\b[^{}]*\}\s*=(?!=)/) }
        # …or in the handler's own parameter list: `({origin, data}) => {`.
        class_getter destructured : Regex { Utf8.tolerant(/\(\s*\{[^)]*\b(?:origin|source)\b/) }
        # What `addEventListener` / `onmessage` may hang off and still be a window. Everything else
        # with a `message` event (WebSocket, Worker, MessagePort, BroadcastChannel, EventSource, a
        # service worker container) has one fixed peer, so there is no origin to check.
        WINDOWS = {"window", "globalThis", "self", "top", "parent", "frames"}
        # `self`, `globalThis` and a bare call are the window in a page and the worker's own scope in a worker
        # script, where the only sender is the page that started it. A worker gives itself away by
        # answering with a bare `postMessage(…)`, loading with `importScripts(…)`, or its file name
        # (`confetti-worker-Ckb58CUs.js`), which is all a worker that only draws has to show.
        class_getter worker_script : Regex { Utf8.tolerant(/\bimportScripts\s*\(|(?<![\w$.])(?:(?:self|globalThis)\s*\.\s*)?postMessage\s*\(/) }
        # How far past the handler's opening brace to look. Generous — a real message handler with
        # its dispatch table still fits, and over-reaching only makes the rule quieter.
        HANDLER_WINDOW = 2000
        # Window handlers judged per script. Each costs up to HANDLER_WINDOW bytes, and no real
        # bundle has a fraction of this many.
        MAX_HANDLERS = 64
        # An argument that is one plain name, `(e)` / `(t, e)`: the handler hands the event on.
        class_getter plain_argument : Regex { Utf8.tolerant(/[(,]\s*([\w$]+)(?=\s*[,)])/) }
        # postMessage(<data>, "*"): the wildcard target origin as the last argument, or as the
        # `targetOrigin` of an options object. Matched against the call's own text (`call_text`), so
        # a payload spread over several lines, as a formatter leaves it, still reads as one call.
        class_getter post_call : Regex { Utf8.tolerant(/\.postMessage\s*\(/) }
        class_getter wildcard_target : Regex { Utf8.tolerant(/,\s*(?:["'`]\*["'`]|\{[^{}]*\btargetOrigin["'`]?\s*:\s*["'`]\*["'`][^{}]*\})\s*,?\s*\)\z/) }
        CALL_WINDOW = 1000
        # document.domain = … (assignment, not the === comparison).
        class_getter domain_set : Regex { Utf8.tolerant(/\bdocument\.domain\s*=(?!=)/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          scripts = ctx.client_scripts_nocomment # keep string literals, drop comments (no commented-out-code FPs)
          return if scripts.empty?
          emitted = Set(String).new
          scripts.each do |code|
            if unchecked_handler?(code, ctx) && emitted.add?("no_origin")
              acc << pm(ctx, "postmessage_no_origin", "postMessage handler without origin check",
                Store::Severity::Medium, "message listener, no .origin or .source check")
            end
            if !emitted.includes?("wildcard") && wildcard_post?(code) && emitted.add?("wildcard")
              acc << pm(ctx, "postmessage_wildcard", "postMessage to a wildcard target origin",
                Store::Severity::Low, %(postMessage(..., "*")))
            end
            if PostMessage.domain_set.matches?(code) && emitted.add?("domain")
              acc << pm(ctx, "document_domain_set", "document.domain assignment relaxes same-origin",
                Store::Severity::Low, "document.domain =")
            end
          end
        end

        # True when `code` registers an INLINE window message handler that does not check the sender
        # in its parameters or within HANDLER_WINDOW bytes of its opening brace. Scans every handler in
        # the fragment: a bundle can register several, and one that checks its sender must not
        # vouch for one that does not.
        #
        # BYTE offsets: `m.end(0)` and a char slice each re-walk a non-ASCII script from its
        # start, per handler (792ms on one 256 KiB flow). `Utf8.text` repairs a window cut
        # mid-character.
        private def unchecked_handler?(code : String, ctx : Context) : Bool
          bytes = code.to_slice
          worker = ctx.html? ? false : nil # read once per script, and only for a handler it can decide
          judged = 0
          code.scan(PostMessage.listener) do |m|
            receiver = receiver_before(bytes, m.byte_begin(0))
            next unless receiver.nil? || WINDOWS.includes?(receiver)
            if receiver.nil? || receiver.in?("self", "globalThis")
              worker = worker?(code, ctx) if worker.nil?
              next if worker
            end
            next if PostMessage.destructured.matches?(m[0])
            return false if (judged += 1) > MAX_HANDLERS
            return true if unchecked_body?(bytes, m.byte_end(0), m[1]? || m[2]?)
          end
          false
        end

        private def unchecked_body?(bytes : Bytes, at : Int32, param : String?) : Bool
          body = Utf8.text(bytes[at, Math.min(HANDLER_WINDOW, bytes.size - at)])
          !PostMessage.sender_check.matches?(body) && !hands_event_on?(body, param)
        end

        private def worker?(code : String, ctx : Context) : Bool
          file = ctx.detail.row.target.partition('?')[0].rpartition('/')[2]
          file.downcase.includes?("worker") || PostMessage.worker_script.matches?(code)
        end

        # `e=>this.onMessage(e)`: an expression that only passes the event to a function elsewhere
        # is a handler given by name, and like one it cannot be judged here.
        private def hands_event_on?(body : String, param : String?) : Bool
          return false if param.nil? || body.lstrip.starts_with?('{') || body.includes?("#{param}.data")
          body.scan(PostMessage.plain_argument) { |m| return true if m[1] == param }
          false
        end

        private def wildcard_post?(code : String) : Bool
          bytes = code.to_slice
          code.scan(PostMessage.post_call) do |m|
            text = call_text(bytes, m.byte_end(0)) || next
            return true if PostMessage.wildcard_target.matches?(text)
          end
          false
        end

        # A call's text from just after its `(` through the matching `)`, or nil when it does not
        # close within CALL_WINDOW bytes. Parentheses inside a string do not count.
        private def call_text(bytes : Bytes, from : Int32) : String?
          depth = 1
          quote = 0_u8
          i = from
          stop = Math.min(from + CALL_WINDOW, bytes.size)
          while i < stop
            c = bytes[i]
            if quote != 0
              if c == '\\'.ord
                i += 1
              elsif c == quote
                quote = 0_u8
              end
            else
              case c
              when '"'.ord, '\''.ord, '`'.ord then quote = c
              when '('.ord                    then depth += 1
              when ')'.ord
                depth -= 1
                return Utf8.text(bytes[from..i]) if depth == 0
              end
            end
            i += 1
          end
          nil
        end

        # The name in front of `.addEventListener` / `.onmessage` at `pos`: nil for a bare call, ""
        # for something that is not a plain name (`frames[0].`, `port().`). Walks back over bytes, so
        # the listener pattern keeps the literal PCRE skips ahead on.
        private def receiver_before(bytes : Bytes, pos : Int32) : String?
          i = skip_space_back(bytes, pos)
          return nil unless i > 0 && bytes[i - 1] == '.'.ord
          stop = skip_space_back(bytes, i - 1)
          stop -= 1 if stop > 0 && bytes[stop - 1] == '?'.ord # `window?.addEventListener`
          start = stop
          while start > 0 && (bytes[start - 1].unsafe_chr.ascii_alphanumeric? || bytes[start - 1].in?(0x5F_u8, 0x24_u8))
            start -= 1
          end
          String.new(bytes[start, stop - start])
        end

        private def skip_space_back(bytes : Bytes, pos : Int32) : Int32
          while pos > 0 && bytes[pos - 1].unsafe_chr.ascii_whitespace?
            pos -= 1
          end
          pos
        end

        private def pm(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String) : Detection
          Detection.new(code, Category::CLIENT, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
