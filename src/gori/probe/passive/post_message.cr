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
        # it: `e=>{`, `e=>run(e.data)`, Terser's `(e=>{`). The groups are a function's first
        # parameter and an arrow's sole plain one. A handler
        # passed by NAME is `named_listener`'s.
        class_getter listener : Regex { Utf8.tolerant(/(?:addEventListener\s*\(\s*["'`]message["'`]\s*,|\bonmessage\s*=(?!=))\s*(?:\(\s*)?(?:async\b\s*)?(?:function\b[^(]{0,80}\(\s*([\w$]*)[^)]{0,500}\)\s*\{|(?:\(\s*([\w$]+)\s*\)|\([^)]{0,500}\)|([\w$]+))\s*=>)/) }
        # A handler passed by name, `addEventListener("message", onMsg)`: judged when its definition
        # stands just before, as it does in a component. Any other name stays unjudged, since nothing
        # around the call can tell whether that function checks the origin.
        class_getter named_listener : Regex { Utf8.tolerant(/addEventListener\s*\(\s*["'`]message["'`]\s*,\s*([\w$]+)\s*[,)]/) }
        # `function onMsg(e){`, `onMsg=function(e){`, `onMsg=e=>{`, `onMsg=useCallback(e=>{`. The groups
        # are the name (declared, then assigned) and the parameter (of a function, then of an arrow).
        class_getter named_function : Regex { Utf8.tolerant(/(?:\bfunction\s+([\w$]+)\s*|(?<![\w$.])([\w$]+)\s*=(?!=)\s*(?:(?:\(\s*0\s*,\s*)?[\w$.]*useCallback\s*\)?\s*\(\s*)?(?:async\b\s*)?(?:function\b\s*[\w$]*\s*)?)(?:\(\s*([\w$]+)\s*\)\s*(?:=>\s*)?(?=\{)|([\w$]+)\s*=>\s*(?=\{))/) }
        DEFINITION_WINDOW = 4000
        # Any sender check: `.origin`, `.source` compared or passed to a check (`e.source.postMessage`
        # only replies, `e.data.source` is the sender's own claim and `location.origin` the page's), or
        # either one destructured from the event in the body, however deep the pattern. Searched in the
        # handler's own body, not across the whole fragment: `.origin` is ubiquitous in a bundled SPA,
        # so one unrelated occurrence would vouch for every handler in it.
        # A window is never equal to a string: `d.source==="widget"` reads what the message says.
        class_getter sender_check : Regex do
          compared = /\s*+(?:[!=]==?+\s*+(?!["'`])|[,)])/
          # Not what the message itself holds: `const {data:{source}}=e`, `{source}=e.data`.
          pattern = /\{(?:\bdata\s*:\s*\{[^{}]*+\}|(?!\b(?:origin|source)\b)[^=;]){0,300}+\b(?:origin|source)\b/
          event = /=(?!=)(?!\s*(?:[\w$.]+\.data\b|data\b|JSON\b))/
          Utf8.tolerant(/(?<!\bdata)(?<!\blocation)\.origin\b|(?<!\bdata)\[\s*["'`](?:origin["'`]\s*\]|source["'`]\s*\]#{compared})|(?<!\bdata)\.source#{compared}|\b(?:const|let|var)\s*#{pattern}[^=;]{0,300}?\}\s*#{event}|[^"'`\s!=]\s*[!=]==?\s*[\w$]+\.source\b|\{[^{}]*\b(?:origin|source)\b[^{}]*\}\s*#{event}/)
        end
        # `t=e.source;if(t!==window)`: the source compared under a name of its own.
        class_getter source_named : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]+)\s*=\s*[\w$]+(?<!\bdata)\.source\b[\s\S]{0,600}?(?:(?<![\w$.])\1\s*[!=]==?+\s*+(?!["'`])|[^"'`\s!=]\s*[!=]==?\s*\1(?![\w$]))/) }
        # The consent frameworks' messages (IAB TCF, GPP, US Privacy), which any frame may send by
        # design: the caller finds its own by a call id.
        class_getter consent_protocol : Regex { Utf8.tolerant(/__(?:tcfapi|cmp|gpp|uspapi)(?:Return|Call)\b/) }
        # …or in the handler's own parameter list: `({origin, data}) => {`.
        class_getter destructured : Regex { Utf8.tolerant(/\(\s*\{(?:\bdata\s*:\s*\{[^{}]*+\}|(?!\b(?:origin|source)\b)[^)]){0,500}+\b(?:origin|source)\b/) }
        # `self`, `globalThis` and a bare call are the window in a page and the worker's own scope in a worker
        # script, where the only sender is the page that started it. A worker gives itself away by
        # answering with a bare `postMessage(…)`, loading with `importScripts(…)`, its file name
        # (`confetti-worker-Ckb58CUs.js`), which is all a worker that only draws has to show, or how the
        # browser asked for it. A service worker also claims its pages.
        class_getter worker_script : Regex { Utf8.tolerant(/\bimportScripts\s*\(|(?<![\w$.])(?:(?:self|globalThis)\s*\.\s*)?postMessage\s*\(|(?<![\w$.])(?:(?:self|globalThis)\s*\.\s*)?skipWaiting\s*\(|\bclients\s*\.\s*(?:claim|matchAll|openWindow)\s*\(/) }
        # A page's `var self=this` has a `registration` of its own.
        class_getter worker_registration : Regex { Utf8.tolerant(/\bself\s*\.\s*registration\b(?!\s*=(?!=))/) }
        class_getter self_assigned : Regex { Utf8.tolerant(/(?<![\w$.])self\s*=(?!=)/) }
        class_getter worker_name : Regex { /worker|(?:^|[-_])sw(?:[-_.]|$)/i }
        class_getter worker_request : Regex { /^(?:sec-fetch-dest:[ \t]*(?:shared|service)?worker|service-worker:[ \t]*script)[ \t]*\r?$/im }
        # Window handlers judged per script. Each costs up to `JsScan::HANDLER_WINDOW` bytes, and no real
        # bundle has a fraction of this many.
        MAX_HANDLERS = 64
        # An argument that is one plain name, `(e)` / `(t, e)`: the handler hands the event on.
        class_getter plain_argument : Regex { Utf8.tolerant(/[(,]\s*([\w$]+)(?=\s*[,)])/) }
        # The event itself given to a function that decides whether to go on: `if(!trusted(e))return`,
        # `ours(e)&&run(e.data)`, `if(!J(hosts,e))`. That function is elsewhere, so the handler cannot
        # be judged here. Looked for where such a check sits, at the start. A type check
        # (`if(isString(e))return`) judges no sender.
        class_getter event_judged : Regex { Utf8.tolerant(/\bif\s*\(\s*!?\s*(?!(?:[\w$]+\.)*(?:is(?:String|Object|PlainObject|Array|Function|Number|Nil|Null|Undefined|Defined|Empty)|Boolean|String)\s*\()([\w$.]+)\s*\((?:[^()]{0,100},)?\s*([\w$]+)\s*[,)]|([\w$.]+)\s*\((?:[^()]{0,100},)?\s*([\w$]+)\s*\)\s*(?:&&|\|\||\?(?!\.))/) }
        # `debug&&console.log("msg",e)||0` decides nothing.
        class_getter logger : Regex { /(?:\A|\.)(?:log|debug|info|warn|error|trace)\z/i }
        CHECK_WINDOW = 300
        # postMessage(<data>, "*"): the wildcard target origin as the second argument (a transfer
        # list may follow), as the fallback of one (`o||"*"`), or as the `targetOrigin` of an options
        # object. Matched against the call's own text (`call_text`), so a payload spread over
        # several lines, as a formatter leaves it, still reads as one call.
        class_getter post_call : Regex { Utf8.tolerant(/\.postMessage\s*(?:\?\.\s*)?\(/) }
        class_getter wildcard_target : Regex { Utf8.tolerant(/,(?:(?:[^,(){}]*(?:\|\||\?\?|:))?\s*["'`]\*["'`]|\s*\{[^{}]*\btargetOrigin["'`]?\s*:\s*["'`]\*["'`][^{}]*\})\s*(?:,\s*(?:\[[^\]]*\]|[\w$.]+)\s*)?,?\s*\)\z/) }
        CALL_WINDOW = 1000
        # A payload the script spells out in full (`"ready"`, `{type:"ready"}`) tells nobody anything,
        # unless a server wrote it into the page: the popup of a sign-in posts its token that way.
        class_getter literal_payload : Regex do
          value = /(?:"(?:[^"\\\n]|\\.)*+"|'(?:[^'\\\n]|\\.)*+'|`[^`$\\]*+`|-?[\d.]++|![01]|true|false|null|void 0)/
          object = /\{\s*(?:(?:[\w$]++|"[^"\\\n]*+"|'[^'\\\n]*+')\s*:\s*#{value}\s*,?\s*)*+\}/
          Utf8.tolerant(/\A\s*(?:#{value}|#{object}|JSON\.stringify\(\s*#{object}\s*\))\s*(?=,)/)
        end
        class_getter private_literal : Regex { Utf8.tolerant(/\b\w*(?:token|code|secret|session|sid|user|e?mail|auth|jwt|otp|key|state)\w*["']?\s*:\s*["'`]\w|["'`][^"'`]*\{|@|\d{5}|[\w\-]{24}/i) }
        CONSENT_WINDOW = 300
        # A window that posts to itself (a scheduler, a `setImmediate` shim) hands the message to
        # nobody else. It is `window`, or a name that listens for messages close by.
        OWN_WINDOW  = {"window", "self", "globalThis"}
        NEAR_WINDOW = 3000
        # Wildcard posts weighed against the listeners around them, per script.
        MAX_POSTS = 64
        class_getter own_listener : Regex { Utf8.tolerant(/([\w$]+)\s*\.\s*(?:addEventListener\s*\(\s*["'`]message["'`]|attachEvent\s*\(\s*["'`]onmessage["'`]|onmessage\s*=(?!=))/) }
        # document.domain = … (assignment, not the === comparison).
        class_getter domain_set : Regex { Utf8.tolerant(/\bdocument\.domain\s*=(?!=)/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          scripts = ctx.client_scripts_nocomment # keep string literals, drop comments (no commented-out-code FPs)
          return if scripts.empty?
          emitted = Set(String).new
          scripts.each_with_index do |code, i|
            if !emitted.includes?("no_origin") && unchecked_handler?(code, ctx, ctx.client_code[i]) && emitted.add?("no_origin")
              acc << pm(ctx, "postmessage_no_origin", "postMessage handler without origin check",
                Store::Severity::Medium, "message listener, no .origin or .source check")
            end
            if !emitted.includes?("wildcard") && wildcard_post?(code, ctx.client_code[i], ctx.html?) && emitted.add?("wildcard")
              acc << pm(ctx, "postmessage_wildcard", "postMessage to a wildcard target origin",
                Store::Severity::Low, %(postMessage(..., "*")))
            end
            if PostMessage.domain_set.matches?(ctx.client_code[i]) && emitted.add?("domain")
              acc << pm(ctx, "document_domain_set", "document.domain assignment relaxes same-origin",
                Store::Severity::Low, "document.domain =")
            end
          end
        end

        # `stripped` when its offsets are `code`'s, for telling a match in a string from a live one.
        private def live_bytes(code : String, stripped : String) : Bytes
          (stripped.bytesize == code.bytesize ? stripped : code).to_slice
        end

        # True when `code` registers an INLINE window message handler that does not check the sender
        # in its parameters or its body. Scans every handler in
        # the fragment: a bundle can register several, and one that checks its sender must not
        # vouch for one that does not.
        #
        # BYTE offsets: `m.end(0)` and a char slice each re-walk a non-ASCII script from its
        # start, per handler (792ms on one 256 KiB flow). `Utf8.text` repairs a window cut
        # mid-character.
        #
        # `stripped` is the same script with string contents blanked: a handler that is blank there
        # is text, such as the source of a worker the page starts from a `Blob`.
        private def unchecked_handler?(code : String, ctx : Context, stripped : String) : Bool
          bytes = code.to_slice
          live = live_bytes(code, stripped)
          worker = nil # read once per script, and only for a handler it can decide
          judged = 0
          code.scan(PostMessage.listener) do |m|
            next if live[m.byte_begin(0)] == ' '.ord || PostMessage.destructured.matches?(m[0])
            receiver = JsScan.receiver_before(bytes, m.byte_begin(0))
            next unless JsScan.window?(receiver)
            next if PostMessage.own_scope?(receiver) && (worker = PostMessage.worker?(stripped, ctx) if worker.nil?; worker)
            return false if (judged += 1) > MAX_HANDLERS
            # A function's match ends past its `{`, an arrow's before its body.
            open = code.byte_at(m.byte_end(0) - 1) == '{'.ord ? m.byte_end(0) - 1 : m.byte_end(0)
            return true if unchecked_body?(Utf8.text(bytes[open, JsScan.handler_end(live, open) - open]), m[1]? || m[2]? || m[3]?)
          end
          unchecked_named?(code, ctx, stripped, live)
        end

        # The same for a handler given by name. Unlike one written in place it counts only when it
        # reads the message, and up to its own end.
        private def unchecked_named?(code : String, ctx : Context, stripped : String, live : Bytes) : Bool
          bytes = code.to_slice
          judged = 0
          code.scan(PostMessage.named_listener) do |m|
            at = m.byte_begin(0)
            next if live[at] == ' '.ord
            receiver = JsScan.receiver_before(bytes, at)
            next unless JsScan.window?(receiver)
            return false if (judged += 1) > MAX_NAMED
            next unless found = definition(bytes, live, at, m[1])
            body, param = found
            next if !body.includes?("#{param}.data") || checks_sender?(body) || event_judged?(body, param)
            return !(PostMessage.own_scope?(receiver) && PostMessage.worker?(stripped, ctx))
          end
          false
        end

        MAX_NAMED = 16

        # The body and the parameter of the function called `name` at `at`, or nil. A minifier gives
        # every scope's first function the same name, so it must be in scope there: the last one before
        # `at`, or the only one behind it.
        private def definition(bytes : Bytes, live : Bytes, at : Int32, name : String) : {String, String}?
          from = {at - DEFINITION_WINDOW, 0}.max
          found = nil
          Utf8.text(live[from, {at + DEFINITION_WINDOW, live.size}.min - from]).scan(PostMessage.named_function) do |m|
            next unless (m[1]? || m[2]?) == name && (param = m[3]? || m[4]?)
            start = from + m.byte_begin(0)
            next unless JsScan.in_scope?(live, start, at)
            return nil if found && start > at
            found = {from + m.byte_end(0), param}
          end
          return nil unless found
          open, param = found
          {Utf8.text(bytes[open, JsScan.handler_end(live, open) - open]), param}
        end

        # The names a worker has too: `window`, `parent` and the rest exist only in a page.
        def self.own_scope?(receiver : String?) : Bool
          receiver.nil? || receiver.in?("self", "globalThis")
        end

        private def unchecked_body?(body : String, param : String?) : Bool
          !checks_sender?(body) && !hands_event_on?(body, param) && !event_judged?(body, param)
        end

        private def checks_sender?(body : String) : Bool
          PostMessage.sender_check.matches?(body) || PostMessage.source_named.matches?(body) ||
            PostMessage.consent_protocol.matches?(body)
        end

        private def event_judged?(body : String, param : String?) : Bool
          return false if param.nil? || param.empty?
          start = Utf8.text(body.to_slice[0, {CHECK_WINDOW, body.bytesize}.min])
          start.scan(PostMessage.event_judged) do |m|
            callee, given = m[1]? ? {m[1], m[2]} : {m[3], m[4]}
            return true if given == param && !PostMessage.logger.matches?(callee)
          end
          false
        end

        # Is the script, given without its strings, a worker's? Never one inside a page.
        def self.worker?(stripped : String, ctx : Context) : Bool
          return false if ctx.html?
          file = ctx.detail.row.target.partition('?')[0].rpartition('/')[2]
          worker_name.matches?(file.scrub) || worker_script.matches?(stripped) ||
            (worker_registration.matches?(stripped) && !self_assigned.matches?(stripped)) ||
            worker_request.matches?(String.new(ctx.detail.request_head).scrub)
        end

        # `e=>this.onMessage(e)`: an expression that only passes the event to a function elsewhere
        # is a handler given by name, and like one it cannot be judged here.
        private def hands_event_on?(body : String, param : String?) : Bool
          return false if param.nil? || body.lstrip.starts_with?('{') || body.includes?("#{param}.data")
          body.scan(PostMessage.plain_argument).any? { |m| m[1] == param }
        end

        private def wildcard_post?(code : String, stripped : String, html : Bool) : Bool
          bytes = code.to_slice
          live = live_bytes(code, stripped)
          posts = 0
          code.scan(PostMessage.post_call) do |m|
            next if live[m.byte_begin(0)] == ' '.ord # an example in a string
            text = call_text(bytes, m.byte_end(0)) || next
            next if !PostMessage.wildcard_target.matches?(text) || tells_nothing?(text, html)
            next if consent?(bytes, m.byte_begin(0))
            return true if (posts += 1) > MAX_POSTS || !own_window?(bytes, live, m.byte_begin(0))
          end
          false
        end

        private def tells_nothing?(text : String, html : Bool) : Bool
          return false unless m = PostMessage.literal_payload.match(text)
          !(html && PostMessage.private_literal.matches?(m[0]))
        end

        # A consent request, on its way up to whichever frame holds the framework.
        private def consent?(bytes : Bytes, pos : Int32) : Bool
          from = {pos - CONSENT_WINDOW, 0}.max
          PostMessage.consent_protocol.matches?(Utf8.text(bytes[from, {pos + CONSENT_WINDOW, bytes.size}.min - from]))
        end

        # Does the `.postMessage` at `pos` post to the window the script runs in?
        private def own_window?(bytes : Bytes, live : Bytes, pos : Int32) : Bool
          receiver = JsScan.receiver_before(bytes, pos + 1) || return false
          # `f.contentWindow.` and `parent.window.` are other windows, whatever listens under that name.
          return false if receiver.empty? || bytes[{pos - receiver.bytesize - 1, 0}.max] == '.'.ord
          return true if OWN_WINDOW.includes?(receiver)
          return false if receiver.in?("parent", "top", "opener")
          from = {pos - NEAR_WINDOW, 0}.max
          near = Utf8.text(bytes[from, {pos + NEAR_WINDOW, bytes.size}.min - from])
          declared = nil
          near.scan(PostMessage.own_listener) do |m|
            next unless m[1] == receiver
            declared ||= declared_at(live, from, pos, receiver)
            return true if declared_at(live, from, from + m.byte_begin(0), receiver) == declared
          end
          false
        end

        # Where the innermost function around `pos` with a parameter `name` begins its body, looking
        # back to `from`, or `from` itself. A minifier calls every first parameter `e`, so the same
        # name in two functions is two objects.
        private def declared_at(code : Bytes, from : Int32, pos : Int32, name : String) : Int32
          depth = 0
          i = pos
          while (i -= 1) > from
            case code[i]
            when ')'.ord, ']'.ord, '}'.ord then depth += 1
            when '('.ord, '['.ord, '{'.ord
              return i if depth == 0 && code[i] == '{'.ord && takes?(code, from, i, name)
              depth -= 1 if depth > 0
            when '>'.ord
              return i if depth == 0 && code[i - 1] == '='.ord && takes?(code, from, i - 1, name)
            end
          end
          from
        end

        # Does the function head that ends at `at` have a parameter `name`: `function(e,t)`, `(e,t)=>`,
        # `e=>`? Not an `if (e)`.
        private def takes?(code : Bytes, from : Int32, at : Int32, name : String) : Bool
          stop = at
          while stop > from && code[stop - 1].unsafe_chr.ascii_whitespace?
            stop -= 1
          end
          head = Utf8.text(code[{stop - HEAD_WINDOW, from}.max...stop])
          m = PostMessage.parameters.match(head)
          return false if m.nil? || m[1]?.in?("if", "for", "while", "switch")
          (m[2]? || m[3]).split(',').any? { |word| word.strip == name }
        end

        HEAD_WINDOW = 200
        class_getter parameters : Regex { Utf8.tolerant(/([\w$]*)\s*\(([^()]*)\)\z|([\w$]+)\z/) }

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

        private def pm(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String) : Detection
          Detection.new(code, Category::CLIENT, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
