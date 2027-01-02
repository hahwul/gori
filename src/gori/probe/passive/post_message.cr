require "./rule"
require "./message_guard"
require "./message_event"

module Gori
  module Probe
    module Passive
      # Cross-origin messaging weaknesses (category "client") — the "other client-side sink
      # points" family, centred on window.postMessage. Four signals, over the comment-stripped
      # fragments (Context#client_scripts_nocomment): string literals ("message", "*") stay
      # visible for the string-key form, but commented-out example code no longer false-matches:
      #   * a WINDOW message handler that consults neither the origin nor the source of the
      #     message — the classic missing sender check that lets any frame drive the handler;
      #   * one whose check a host of the attacker's own passes (`e.origin.indexOf("acme.com")`);
      #   * postMessage(data, "*") — a wildcard target origin, leaking the message to any
      #     document that happens to occupy the target window; and
      #   * document.domain = … — a same-origin relaxation that widens the trust boundary.
      class PostMessage < Rule
        def info : RuleInfo
          RuleInfo.new("post_message", "Cross-origin messaging (postMessage)",
            "Flags message handlers with no origin check or one that a look-alike host passes, postMessage(...) to a wildcard target origin, and document.domain relaxation.",
            Category::CLIENT)
        end

        # A window message handler whose body we can actually SEE: the listener must be followed
        # by an inline function literal (`function (e) {`, `(e) => {`, or what a minifier makes of
        # it: `e=>{`, `e=>run(e.data)`, Terser's `(e=>{`). The groups are a function's first
        # parameter and an arrow's sole plain one. A handler
        # passed by NAME is `named_listener`'s.
        #
        # Behind the two usual ways to register stand old IE's, the `eventer(messageEvent, …)` of a snippet
        # that a great many embeds copied, and jQuery's on its window. One pattern each, so that PCRE keeps
        # a literal to skip ahead on: all in one cost 5x the first.
        class_getter listeners : Array({Regex, Regex?}) do
          [{/addEventListener\s*(?:\?\.\s*)?\(\s*["'`]message["'`]\s*,/, nil}, {/\bonmessage\s*=(?!=)/, JsScan.on_message},
           {/\battachEvent\s*\(\s*["'`]onmessage["'`]\s*,/, JsScan.old_event}, {/\bmessageEvent\s*,/, JsScan.old_event},
           {/\bwindow\s*\)\s*\.\s*(?:on|bind)\s*\(\s*["'`](?:onmessage\s+)?message(?:\.[\w.\-]+)?(?:\s+onmessage)?["'`]\s*,/, nil},
           # A helper's `on(window,"message",function(e){`, and RxJS's `fromEvent(window,"message").subscribe(e=>{`.
           {/\bwindow(?<=\(window|\(\swindow)\s*,\s*["'`]message["'`]\s*(?:,|\)\s*\.\s*subscribe\s*\()/, nil}].map { |(re, gate)| {listener_for(re), gate} }
        end

        private def self.listener_for(registration : Regex) : Regex
          Utf8.tolerant(/#{registration}\s*(?:\(\s*)?(?:async\b\s*)?(?:function\b[^(]{0,80}\(\s*+([\w$]++|(?=\)))?+[^)]{0,500}\)\s*+\{|(?:\(\s*+([\w$]++)\s*+\)|\([^)]{0,500}\)|([\w$]++))\s*+=>)/)
        end

        # A handler passed by name, `addEventListener("message", onMsg)`: judged when its definition
        # stands just before, as it does in a component. Any other name stays unjudged, since nothing
        # around the call can tell whether that function checks the origin. Nor can a method (group 1), when
        # the script has two of that name.
        # `t.onMessage`, for what TypeScript writes in a constructor.
        class_getter named_listener : Regex do
          bound = /\s*(?:\.\s*bind\s*\([^()]{0,80}\)\s*)?/
          Utf8.tolerant(/addEventListener\s*(?:\?\.\s*)?\(\s*["'`]message["'`]\s*,\s*(?:(?:\$|jQuery)\s*\.\s*proxy\s*\(\s*)?([\w$]+\s*\.\s*)?([\w$]+)#{bound}[,)]/)
        end
        # `function onMsg(e){`, `onMsg=function(e){`, `onMsg=e=>{`, `onMsg=useCallback(e=>{`. The groups
        # are the name (declared, then assigned) and the parameter (of a function, which may take the event
        # apart, `{data:t}`, then of an arrow).
        class_getter named_function : Regex { Utf8.tolerant(/(?:\bfunction\s++([\w$]++)\s*+|(?<![\w$.])([\w$]++)\s*+=(?!=)\s*+(?:(?:\(\s*+0\s*+,\s*+)?[\w$.]*useCallback\s*+\)?\s*+\(\s*+)?(?:async\b\s*+)?(?:function\b\s*+[\w$]*+\s*+)?)(?:\(\s*+([\w$]++|\{[^{}()]{0,160}+\})\s*+(?:,[^(){}]{0,80}+)?\)\s*+(?:=>\s*+)?(?=\{)|([\w$]++)\s*+=>\s*+(?=\{))/) }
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
          Utf8.tolerant(/(?<!\bdata)(?<!\bdata\?)(?<!\blocation)(?<!\blocation\?)\.origin\b|(?<!\bdata)\[\s*["'`](?:origin["'`]\s*\]|source["'`]\s*\]#{compared})|(?<!\bdata)(?<!\bdata\?)\.source#{compared}|\b(?:const|let|var)\s*#{pattern}[^=;]{0,300}?\}\s*#{event}|[^"'`\s!=]\s*[!=]==?\s*[\w$]+\.source\b|\{[^{}]*\b(?:origin|source)\b[^{}]*\}\s*#{event}/)
        end
        # `t=e.source;if(t!==window)`: the source compared under a name of its own.
        class_getter source_named : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]+)\s*=\s*[\w$]+(?<!\bdata)\.source\b[\s\S]{0,600}?(?:(?<![\w$.])\1\s*[!=]==?+\s*+(?!["'`])|[^"'`\s!=]\s*[!=]==?\s*\1(?![\w$]))/) }
        # A check on the origin that names of the attacker's own pass: the trusted host anywhere in it
        # (`.indexOf("acme.com")`, `/acme\.com/.test(e.origin)`), only in front
        # (`.startsWith("https://acme.com")` lets `https://acme.com.evil.test` in), or behind without the
        # dot (`.endsWith("acme.com")`, `https://evilacme.com`).
        class_getter weak_origin : Regex do
          literal = /["'`](?!["'`])(?!\^[^"'`]*\$["'`])/
          # `location.hostname` and what a script keeps such a name in; `ALLOWED.origin.includes(e.origin)` asks a list.
          own_host = /(?:(?:window|self|document)\s*\.\s*)?location\s*\.\s*hostname\b|document\s*\.\s*domain\b/
          own_name = /(?:#{own_host}|(?:(?:window|self|document)\s*\.\s*)?location\s*\.\s*host\b|(?![\w$.]*\borigin\b)[A-Za-z_$][\w$.]*)\s*\)/
          # `/acme\.com$/`: the end of a host with nothing in front, which `https://evilacme.com` has too.
          # And only where the answer itself is tested: `.match(/…/)[1]`, `(….match(/…/)||[])[1]` and
          # `m=….match(/…/)` take the host out of the origin, to be compared next.
          # Not from an escaped slash, which `/^https:\/\/acme\.com$/` has in it.
          # `(?:$|:)` ends a host as `$` does.
          tail = /(?<!\\)\/(?!\\\.)(?:[\w\-]|\\[.\-])++\$\/i?/
          Utf8.tolerant(/(?<!\blocation\.)(?<!\bself\.)(?<!\bwindow\.)\borigin(?:\s*\)\s*\.\s*host(?:name)?|\s*\.\s*toLowerCase\s*\(\s*\))?\s*\??\.\s*(?:(?:indexOf|includes|search|match)\s*\(\s*#{literal}|(?:indexOf|includes)\s*\(\s*#{own_name}|endsWith\s*\(\s*#{own_host}\s*\)|startsWith\s*\(\s*["'`]https?:\/\/[^"'`\/]+["'`]\s*\)|endsWith\s*\(\s*["'`](?!\.|localhost["'`])[^"'`:\/]+["'`]|(?:match|search)\s*\(\s*\/(?:[^\/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*+\])++(?<!\$)(?<!\$\))(?<!\$\|:\))\/i?\s*\)(?=\s*(?:\)|&&|\|\|(?!\s*\[)|\?(?!\.)|[<>=!]))|(?:match|search)\s*\(\s*#{tail}\s*\))|#{tail}\.test\s*\(\s*(?:[\w$]+\.)?(?<!\blocation\.)origin\s*\)|(?<!\$)(?<!\$\))(?<!\$\|:\))\/i?\.test\s*\(\s*(?:[\w$]+\.)?(?<!\blocation\.)origin\s*\)/)
        end
        # A pattern on the origin or its host, `/…/.test(e.origin)`, `e.origin.match(/…/)`, and one written as text.
        class_getter origin_pattern : Regex do
          literal = /\/((?:[^\/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*+\])++)\/[a-z]{0,3}/
          sender = /(?:new\s++URL\(\s*+)?[\w$]++(?<!\blocation)(?<!\bself)(?<!\bwindow)(?<!\bdata)\.origin\b(?:\s*+\)\s*+\.\s*+host(?:name)?\b)?/
          asked = /(?=\s*+(?:\)|&&|\|\|(?!\s*+\[)|\?(?!\.)|[<>=!]))/
          Utf8.tolerant(/(?|(?|#{literal}|new\s++RegExp\(\s*+["']([^"'\n]{1,200}+)["']\s*+(?:,\s*+["']\w*+["']\s*+)?\))\s*+\.\s*+test\(\s*+#{sender}\s*+\)|#{sender}\s*+\??\.\s*+(?:match|search)\(\s*+#{literal}\s*+\)#{asked})/)
        end
        class_getter tests_pattern : Regex { Utf8.tolerant(/\.\s*+(?:test\(|(?:match|search)\(\s*+\/)/) }
        # What lets a name of the attacker's own in, though it may end in `$`: `^https:\/\/.*acme\.com$`, where
        # anything stands in front of the host, `(.+\.)?acme\.com$`, where nothing says what does, and the first
        # of `^https:\/\/a\.com|https:\/\/b\.com$`, which has no end.
        class_getter loose_pattern : Regex do
          port = /(?:\((?:\?:)?:[^()]*+\)\??|:\\d[+*]|\\\/\??)?/
          anything = /(?:(?<!\\)\.|\\[wSD]|\[(?:[^\]\\]|\\.)++\])[+*]\??/
          Utf8.tolerant(/(?:#{anything}\)?|(?:\A|\|)(?:\((?:\?:)?[^()|]++\)[?*])*+(?:\\\.\?)?)(?:\\\.\?)?#{pattern_host}#{port}\$(?:\z|\|)|\A\^?[^|()$]{0,60}?(?<![\w\-])#{pattern_host}(?:\z|\|)/i)
        end
        # The name of a host in such a pattern: `acme\.com`, `(acme|beta)\.co\.kr`.
        class_getter pattern_host : Regex { /(?:[a-z0-9][\w\-]*+|\((?:\?:)?[a-z0-9][\w\-|]*+\))\\?\.(?:(?:com?|net|org|gov|ac|edu|or|ne|go)\\?\.)?(?:[a-z]{2,}+|\((?:\?:)?[a-z.|\\]++\))/i }

        # Does a name of the attacker's own pass the check of the origin in `body`, whose event is `param`?
        def self.weak?(body : String, param : String? = nil) : Bool
          text = without_addresses(body)
          return true if weak_in?(text, param) && weak_in?(text.gsub(and_source, ""), param)
          host_kept.matches?(text) && weak_by_name?(text, param)
        end

        private def self.weak_in?(text : String, param : String?) : Bool
          weak_origin.matches?(text) || !each_pattern(text, param) { |pattern, at| break at if loose_pattern.matches?(pattern) }.nil?
        end

        # Yields the patterns that the origin of the event `param` is held against, and where.
        private def self.each_pattern(text : String, param : String?, & : String, Int32 ->)
          return unless tests_pattern.matches?(text)
          text.scan(origin_pattern) do |m|
            next if param && param.matches?(/\A[\w$]+\z/) && !m[0].includes?("#{param}.origin") && !m[0].includes?("originalEvent.origin")
            yield m[1].gsub("\\\\", "\\"), m.byte_begin(0)
          end
          nil # what a block that breaks is told from
        end

        # The same of a handler in which the origin, or its host, is written out for a name that it is kept under. Much is
        # asked of a name that is no check (`o.indexOf("//")`, `h.indexOf(".")`, and `o.includes("staging")` once the sender is
        # known), so it has to be looked at for a host, and not behind a check that holds.
        def self.weak_by_name?(body : String, param : String?) : Bool
          text = with_hosts(body)
          at = weak_name_at(text, param) || return false
          !known_before?(text.byte_slice(0, at)) && !weak_name_at(text.gsub(and_source, ""), param).nil?
        end

        private def self.weak_name_at(text : String, param : String?) : Int32?
          named_origin.match(text).try(&.byte_begin(0)) || each_pattern(text, param) do |pattern, at|
            break at if loose_pattern.matches?(pattern) || (pattern_host.matches?(pattern) && !ends_host.matches?(pattern))
          end
        end

        class_getter ends_host : Regex { /\$\)?\z|\$\|:\)\z/ }
        class_getter named_origin : Regex do
          host = /["'`](?!\^[^"'`]*\$["'`]|https?:\/\/[^"'`\/:]+[\/:])(?=[^"'`]*\.[a-zA-Z])/
          name = /(?:[\w$]++\.)*+(?:[A-Z][A-Z_]{2,}|[\w$]*(?i:origin|host|domain|site|trust|allow)[\w$]*)\s*\)/
          own_host = /(?:(?:window|self|document)\s*\.\s*)?(?:location\s*\.\s*hostname|document\s*\.\s*domain)\b/
          tail = /\/(?!\\\.)(?:[\w\-]|\\[.\-])*+\\\.(?:[\w\-]|\\[.\-])++\$\/i?\s*\)/
          # `HOSTS.some(h=>o.includes(h))`
          each = /\.\s*(?:some|find)\(\s*+(?:function\s*+\(\s*+(?<one>[\w$]++)\s*+\)\s*+\{\s*+return\b|\(?\s*+(?<two>[\w$]++)\s*+\)?\s*+=>)\s*+#{origin_taken}\s*\.\s*(?:indexOf|includes|startsWith|endsWith)\(\s*+(?:\k<one>|\k<two>)\s*+\)/
          Utf8.tolerant(/#{each}|#{origin_taken}(?:\s*\.\s*toLowerCase\s*\(\s*\))?\s*\??\.\s*(?:(?:indexOf|includes|search|match)\s*\(\s*#{host}|(?:search|match)\(\s*#{tail}|endsWith\s*\(\s*#{own_host}\s*\)|(?:indexOf|includes)\s*\(\s*#{name}|startsWith\s*\(\s*(?=["'`]https?:\/\/[^"'`\/:]+["'`]\s*\))#{host}|endsWith\s*\(\s*(?!["'`]\.)#{host})/)
        end
        # `e.origin`, `new URL(e.origin).host`. Not one that the message only says.
        class_getter origin_taken : Regex { /(?:\bnew\s++URL\(\s*+)?(?<![\w$.])(?!(?:location|self|window)\b)[\w$]++\.origin\b(?:\s*+\)\s*+\.\s*+(?:host(?:name)?|origin)\b)?/ }

        # Is every sender sent away in front of it that is not a known one: `if(o!==HOST)return`, `if(!ALLOWED.includes(o))return`,
        # or does it stand in an `if(o===HOST){…`?
        private def self.known_before?(text : String) : Bool
          return true if sent_away.matches?(text)
          text.scan(let_in).any? do |m|
            depth = 0
            m.post_match.each_char.none? { |char| (depth += char == '{' ? 1 : char == '}' ? -1 : 0) < 0 }
          end
        end

        class_getter sent_away : Regex do
          list = /(?:[\w$.]++|\[[^\[\]{};]*+\]\s*+\.\s*+\w++)\(\s*+#{origin_taken}\s*+\)/
          other = /(?!null\b|undefined\b|void\b|["'`]{2})[^|&;{}]{1,200}?/
          strict = /(?:#{origin_taken}\s*+!==?\s*+#{other}|(?<![=!])(?!null\b|undefined\b)[\w$."'`:\/\-]++\s*+!==?\s*+#{origin_taken}|!\s*+#{list}|#{list}\s*+(?:<\s*+0|===?\s*+-\s*+1)|-\s*+1\s*+===?\s*+#{list}|(?<![\w$.])[\w$]++\.source\s*+!==?\s*+#{other})/
          Utf8.tolerant(/\bif\s*+\((?:[^{};&]{0,200}?\|\|)?\s*+#{strict}\s*+(?:\|\|[^{};&]{0,200})?\)\s*+(?:\{\s*+)?(?:return|throw)\b/)
        end
        class_getter let_in : Regex do
          Utf8.tolerant(/\bif\s*+\(\s*+(?:#{origin_taken}\s*+===?\s*+(?!null\b|undefined\b|void\b|["'`]{2})[^|;{}]{1,200}?|[\w$."'`:\/\-]++\s*+===?\s*+#{origin_taken}|[\w$.]++\.(?:includes|has)\(\s*+#{origin_taken}\s*+\))\s*+(?:&&[^|;{}]{0,200})?\)\s*+\{/)
        end

        # `u=new URL(e.origin)`, `h=new URL(e.origin).hostname`, `{hostname:h}=new URL(e.origin)`. The groups are
        # the names, the address and what of it.
        class_getter host_kept : Regex do
          address = /(new\s++URL\(\s*+[\w$]++(?<!\blocation)(?<!\bself)(?<!\bwindow)\.origin\s*+\))/
          Utf8.tolerant(/(?|(?<![\w$.])([\w$]++)\s*+=\s*+#{address}(\s*+\.\s*+host(?:name)?)?|\{\s*+(?=host(?:name)?\b)(?:\w++\s*+:\s*+)?([\w$]++)\s*+\}\s*+=\s*+#{address}())\s*+(?=[;,\n}]|\z)/)
        end

        # What the name of an address is asked for its host with: `h.endsWith(`, `u.host.indexOf(`, `/…/.test(h`.
        class_getter host_asked : Regex do
          Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+\??\.\s*+(?:(?:host(?:name)?|origin)\s*+\??\.\s*+)?(?:toLowerCase|indexOf|includes|search|match|startsWith|endsWith)\s*+\(|\.\s*+test\(\s*+([\w$]++)/)
        end

        # `text` with the host of the origin written out where a name stands for it.
        private def self.with_hosts(text : String) : String
          hosts = {} of String => String
          text.scan(host_kept) do |m|
            hosts[m[1]] = m[3]? == "" ? "#{m[2]}.host" : "#{m[2]}#{m[3]?}"
            break if hosts.size >= MAX_ADDRESSES
          end
          return text unless asked?(text, hosts)
          keep_sure(text, hosts)
          return text if hosts.empty?
          named = Utf8.tolerant(/(?<![\w$.])(?:#{hosts.keys.map { |name| Regex.escape(name) }.join('|')})(?![\w$]|\s*+[:=])/)
          text.gsub(named) { |name| hosts[name] }
        end

        # Is one of the names of `hosts` asked for its host?
        private def self.asked?(text : String, hosts : Hash(String, String)) : Bool
          read = 0
          text.scan(host_asked) do |m|
            return true if hosts.has_key?(m[1]? || m[2])
            break if (read += 1) > MAX_ASKED
          end
          false
        end

        # Takes out of `hosts` each name that is given more than one value in `text`, or is a parameter of a function in it.
        private def self.keep_sure(text : String, hosts : Hash(String, String)) : Nil
          given = Set(String).new
          text.scan(name_given) do |m|
            name = m[1]
            hosts.delete(name) if hosts.has_key?(name) && !given.add?(name)
          end
          text.scan(name_taken) do |m|
            (m[1]? || m[2]).scan(/[\w$]+/) { |name| hosts.delete(name[0]) }
            break if hosts.empty?
          end
        end

        class_getter name_given : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=(?![=>])/) }
        class_getter name_taken : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=>|(?:\bfunction\b\s*+[\w$]*+\s*+|(?<=[,(=]))\(([^()]{1,400}+)\)\s*+(?:=>|\{)/) }

        # The window itself is asked for as well, and not one that any site can be: `e.origin.startsWith(HOST)&&e.source===frame.contentWindow`.
        class_getter and_source : Regex { Utf8.tolerant(/\.origin\b[^;{}|]{0,200}&&\s*+[\w$]++(?<!\bdata)\.source\s*+===?+\s*+(?:(?=[^;{}|()]{0,80}(?:contentWindow\b|\bframes\s*+\[|(?i:frame|child|popup|player|embed|widget)))(?![^;{}|()]{0,80}\b(?:parent|top|opener)\b)|(?:window|self)\s*+[&)])[^;{}|]{0,100}/) }
        # The consent frameworks' messages (IAB TCF, GPP, US Privacy), which any frame may send by
        # design: the caller finds its own by a call id.
        class_getter consent_protocol : Regex { Utf8.tolerant(/__(?:tcfapi|cmp|gpp|uspapi)(?:Return|Call)\b/) }
        # What such an answer holds, for a script that keeps the names elsewhere.
        class_getter consent_answer : Regex { Utf8.tolerant(/\breturnValue\b[\s\S]{0,600}?\bcallId\b|\bcallId\b[\s\S]{0,600}?\breturnValue\b/) }
        class_getter consent_name : Regex { Utf8.tolerant(/__(?:tcfapi|cmp|gpp|uspapi)/) }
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
        # Closure gives its own event, whose `h` is the browser's.
        class_getter plain_argument : Regex { Utf8.tolerant(/[(,]\s*([\w$]+)(?:\.[\w$]{1,2})?(?=\s*[,)])/) }
        # The event itself given to a function that decides whether to go on: `if(!trusted(e))return`,
        # `ours(e)&&run(e.data)`, `if(!e.data||!J(hosts,e))`, `const ok=ours(e);if(!ok)return`. That function is
        # elsewhere, so the handler cannot be judged here. Looked for where such a check sits, at the start. A
        # type check (`if(isString(e))return`) judges no sender. A bundler calls what another module exports as
        # `(0,x.trusted)(e)`. The groups are a `!` and the function, then what it is given and the operator behind.
        class_getter event_call : Regex { Utf8.tolerant(/(!\s*+)?(\(\s*+0\s*+,\s*+[\w$.]++\s*+\)|(?<![\w$.])(?!(?:function|if|for|while|switch|catch|return|typeof)\b)[\w$.]++)\s*+\(/) }
        class_getter call_given : Regex do
          text = /"(?:[^"\\\n]|\\.)*+"|'(?:[^'\\\n]|\\.)*+'/
          Utf8.tolerant(/\A((?:#{text}|[^(){};]|\{(?:#{text}|[^{}]|\{[^{}]*+\})*+\}|\((?:#{text}|[^()]|\([^()]*+\))*+\))++)\)\s*+(&&|\|\||\?(?!\.))?/)
        end
        class_getter type_check : Regex { /(?:\A|[.,(\s])(?:is(?:String|Object|PlainObject|Array|Function|Number|Nil|Null|Undefined|Defined|Empty)|Boolean|String)\)?\z/ }
        # `_.get(e,"data.type")` and `hasOwn.call(e,"data")` read the event, `emit(e)` hands it on.
        class_getter event_reader : Regex do
          reads = /has|get|getIn|path|(?:hasOwn|hasOwnProperty)(?:\.call)?|keys|stringify|parse|safeParse|parseInt|Number|is(?:J(?:son|SON)|MessageEvent|Event|Equal|Duplicate|PlainObj)|instanceOf/
          /(?:\A|[.,(\s])(?:#{reads}|emit|trigger|dispatch\w*|cb|callback|next|done|logger)\)?\z/
        end
        # The answer is one of several, `typeOf(e)==="nav"`, and no yes or no.
        class_getter answer_compared : Regex { Utf8.tolerant(/\A\s*+[!=]==?+\s*+(?!true\b|false\b|![01]|null\b|void\b|undefined\b|-1\b|(?:[\w$]++\.)*+[\w$]*(?i:origin|host(?:name)?|contentWindow|popup)\b)/) }
        class_getter compared_answer : Regex { Utf8.tolerant(/(?<!true)(?<!false)(?<!![01])(?<!null)(?<!undefined)(?<!-1)(?<!\borigin)(?<!Origin)(?<!ORIGIN)(?<!\bhost)(?<!hostname)(?<!Host)(?<!HOST)(?<!contentWindow)(?<![=!\s])\s*[!=]==?\s*\z/) }
        class_getter in_condition : Regex { Utf8.tolerant(/\bif\s*+\((?:[^(){};]|\([^(){}]*+\))*+\z/) }
        class_getter kept_answer : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=\s*+\z/) }
        class_getter answer_asked : Regex do
          name = /([\w$]++)/
          nothing = /(?:null|undefined|void 0)/
          Utf8.tolerant(/\A\s*+[;,]\s*+(?|if\s*+\(\s*+(?|!?\s*+#{name}\s*+[)&|]|#{name}\s*+[!=]==?\s*+#{nothing}\s*+\)|#{nothing}\s*+[!=]==?\s*+#{name}\s*+\))|#{name}\s*+(?:&&|(?=\?\.)))/)
        end
        # `debug&&console.log("msg",e)||0` decides nothing.
        class_getter logger : Regex { /(?:\A|\.)(?:log|debug|info|warn|error|trace)\z/i }
        CHECK_WINDOW    =  300
        CHECK_CALL      = 1500
        MAX_CHECK_CALLS =   24
        # postMessage(<data>, "*"): the wildcard target origin as the second argument (a transfer
        # list may follow), as the fallback of one (`o||"*"`), or as the `targetOrigin` of an options
        # object. Matched against the call's own text (`call_text`), so a payload spread over
        # several lines, as a formatter leaves it, still reads as one call.
        class_getter post_call : Regex { Utf8.tolerant(/\.postMessage\s*(?:\?\.\s*)?\(/) }
        class_getter wildcard_target : Regex { Utf8.tolerant(/,(?:(?:[^,(){}]*(?:\|\||\?\?|:))?\s*["'`]\*["'`]|\s*\{[^{}]*\btargetOrigin["'`]?\s*:\s*["'`]\*["'`][^{}]*\})\s*+(?:,\s*+(?:\[[^\]]*\]|[\w$.]+)\s*+)?,?\s*+\)\z/) }
        CALL_WINDOW = 1000
        # Calls with a `*` near them read per script.
        MAX_CALLS = 1024
        # A payload the script spells out in full (`"ready"`, `{type:"ready"}`) tells nobody anything,
        # unless a server wrote it into the page: the popup of a sign-in posts its token that way.
        class_getter literal_payload : Regex do
          value = /(?:"(?:[^"\\\n]|\\.)*+"|'(?:[^'\\\n]|\\.)*+'|`[^`$\\]*+`|-?[\d.]++|![01]|true|false|null|void 0)/
          # And how large the page is, which an embed tells the frame around it.
          size = /(?:[\w$]++\.){1,6}(?:scroll|offset|client|inner|outer)(?:Height|Width)\b(?:\s*[+\-]\s*\d++)?/
          # A name of the script's own, `c.READY`, and no `env.API_TOKEN`. What the message is may be called that.
          constant = /(?:[\w$]++\.)++(?=[A-Z])[A-Z0-9_]{3,}\b(?![.\[(])/
          kind = /["']?(?:type|event|action|kind|name|cmd|command|method|topic|(?:message|event)(?:Type|Name))["']?\s*:\s*#{constant}/
          value = /(?:#{value}|(?!(?:window|self|globalThis)\b)(?:[\w$]++\.)++(?=[A-Z])(?![A-Z0-9_]*(?:TOKEN|SECRET|KEY|JWT|SESSION|AUTH|PASS|USER|MAIL|[CX]SRF|CODE|COOKIE|CREDENTIAL|BEARER|NONCE|SIGNATURE|ACCOUNT|CUSTOMER))(?!(?:[A-Z0-9]*+_)*+(?:OTP|PIN|PWD|SID|UID|PHONE)(?![A-Z0-9]))[A-Z0-9_]{3,}\b(?![.\[(])|`[^`$\\]*+\$\{#{size}\}[^`$\\]*+`)/
          key = /(?:[\w$]++|"[^"\\\n]*+"|'[^'\\\n]*+')\s*:\s*/
          # `height:h`, `width:e[0].contentRect.width+20`, `height`.
          side = /(?:(?:height|width)\s*(?=[,}])|["']?(?:height|width)["']?\s*:\s*(?:Math\.\w++\(\s*)?[\w$]++(?:\.[\w$]++|\[\d++\])*+(?:\s*[+\-]\s*\d++)?\s*\)?(?=\s*[,}]))/
          flat = /(?:#{value}|#{size}|\{\s*(?:(?:#{side}|#{kind}|#{key}(?:#{value}|#{size}))\s*,?\s*)*+\}|\[\s*(?:#{value}\s*,?\s*)*+\])/
          object = /\{\s*(?:(?:#{side}|#{kind}|#{key}#{flat})\s*,?\s*)*+\}/
          given = /(?:#{value}|#{object}|JSON\.stringify\(\s*#{object}\s*\))/
          Utf8.tolerant(/\A\s*(?:#{given}|(?![\w$.!]*(?i:log|auth|admin|user|member|session|premium|paid|role|sign|account|subscri|verif|owner|plan))!?(?:[\w$]++\.){0,4}+[\w$]{3,40}\s*\?\s*#{given}\s*:\s*#{given})\s*(?=,)/)
        end
        class_getter private_literal : Regex { Utf8.tolerant(/\b\w*(?:token|code|secret|session|sid|user|e?mail|auth|jwt|otp|key|state)\w*["']?\s*:\s*["'`]\w|["'`][^"'`]*\{|@|\d{5}|[\w\-]{24}/i) }
        class_getter text_list : Regex { /\[\s*["'`]/ }
        CONSENT_WINDOW = 300
        # A window that posts to itself (a scheduler, a `setImmediate` shim) hands the message to
        # nobody else. It is `window`, or a name that listens for messages close by.
        OWN_WINDOW  = {"window", "self", "globalThis"}
        NEAR_WINDOW = 3000
        # Wildcard posts weighed against the listeners around them, per script.
        MAX_POSTS = 64
        class_getter own_listener : Regex { Utf8.tolerant(/([\w$]+)\s*\.\s*(?:addEventListener\s*(?:\?\.\s*)?\(\s*["'`]message["'`]|attachEvent\s*\(\s*["'`]onmessage["'`]|onmessage\s*=(?!=))/) }
        # document.domain = … (assignment, not the === comparison).
        class_getter domain_set : Regex { Utf8.tolerant(/\bdocument\.domain\s*=(?!=)\s*+([\w$.]*+)/) }

        def check(ctx : Context, acc : Array(Detection)) : Nil
          scripts = ctx.client_scripts_nocomment # keep string literals, drop comments (no commented-out-code FPs)
          return if scripts.empty?
          emitted = Set(String).new
          budget = Budget.new
          scripts.each_with_index do |code, i|
            check_handlers(ctx, code, ctx.client_code[i], budget, emitted, acc)
            if !emitted.includes?("wildcard") && ctx.sieve.may?(PostMessage.post_call) && wildcard_post?(code, ctx.client_code[i], ctx.html?) && emitted.add?("wildcard")
              acc << pm(ctx, "postmessage_wildcard", "postMessage to a wildcard target origin",
                Store::Severity::Low, %(postMessage(..., "*")))
            end
            if ctx.sieve.may?(PostMessage.domain_set) && sets_domain?(ctx.client_code[i]) && emitted.add?("domain")
              acc << pm(ctx, "document_domain_set", "document.domain assignment relaxes same-origin",
                Store::Severity::Low, "document.domain =")
            end
          end
          if emitted.includes?("signal") && !emitted.includes?("no_origin")
            acc << pm(ctx, "postmessage_no_origin", "postMessage handler without origin check",
              Store::Severity::Low, "message listener that takes a fixed signal, no .origin or .source check")
          end
        end

        # A frame of the page's own that is given the page's domain relaxes nothing further
        # (Boomerang's `B.frame.document.domain=B.window.document.domain`).
        private def sets_domain?(code : String) : Bool
          code.scan(PostMessage.domain_set).any? do |m|
            JsScan.window?(JsScan.receiver_before(code.to_slice, m.byte_begin(0))) || !m[1].ends_with?(".document.domain")
          end
        end

        private def check_handlers(ctx : Context, code : String, stripped : String, budget : Budget, emitted : Set(String),
                                   acc : Array(Detection)) : Nil
          return if emitted.includes?("no_origin") && emitted.includes?("weak_origin")
          unchecked, weak, signal = judge_handlers(code, ctx, stripped, budget)
          emitted << "signal" if signal
          if unchecked && emitted.add?("no_origin")
            acc << pm(ctx, "postmessage_no_origin", "postMessage handler without origin check",
              Store::Severity::Medium, "message listener, no .origin or .source check")
          end
          if weak && emitted.add?("weak_origin")
            acc << pm(ctx, "postmessage_weak_origin", "postMessage origin check that a look-alike host passes",
              Store::Severity::Medium, "message listener, .origin checked by a part of it")
          end
        end

        # `stripped` when its offsets are `code`'s, for telling a match in a string from a live one.
        protected def self.live_bytes(code : String, stripped : String) : Bytes
          (stripped.bytesize == code.bytesize ? stripped : code).to_slice
        end

        # Does `code` register a window message handler that does not check the sender in its parameters
        # or its body, one whose check is weak, and one of the first kind that takes only a signal? Scans every handler in
        # the fragment: a bundle can register several, and one that checks its sender must not
        # vouch for one that does not.
        private def judge_handlers(code : String, ctx : Context, stripped : String, budget : Budget) : {Bool, Bool, Bool}
          unchecked = weak = signal = false
          worker = nil # read once per script, and only for a handler it can decide
          names = ConsentNames.new(code)
          PostMessage.each_handler(code, stripped, budget, ctx.sieve) do |handler|
            if PostMessage.own_scope?(handler.receiver)
              worker = PostMessage.worker?(stripped, ctx) if worker.nil?
              next if worker
            end
            weak ||= handler.weak?
            if !unchecked && open_to_all?(names, handler)
              case PostMessage.taken(handler, ctx.html?)
              in .message? then unchecked = true
              in .signal?  then signal = true
              in .nothing?
              end
            end
            break if weak && unchecked
          end
          {unchecked, weak, signal}
        end

        private def open_to_all?(names : ConsentNames, handler : Handler) : Bool
          handler.unchecked? &&
            !(PostMessage.consent_call.matches?(handler.body) && PostMessage.consent?(names, handler.at)) &&
            !PostMessage.answers_consent?(names, handler) && !PostMessage.own_message?(names.code, handler)
        end

        # Whether a script names a consent framework anywhere, read once and only when a post or a handler
        # comes to depend on it.
        class ConsentNames
          getter code : String
          getter? found : Bool { PostMessage.consent_name.matches?(@code) }

          def initialize(@code : String)
          end
        end

        # An answer of a consent framework. Prebid names the one half in a default of the function around it
        # (`callbackArgs:i=["returnValue","success"]`), and takes the API's name for a parameter.
        def self.answers_consent?(names : ConsentNames, handler : Handler) : Bool
          return true if answer?(handler.body) && names.found?
          return false unless consent_call_id.matches?(handler.body)
          from = {handler.at - ANSWER_WINDOW, 0}.max
          near = Utf8.text(names.code.to_slice[from, {handler.to + ANSWER_WINDOW, names.code.bytesize}.min - from])
          answer?(near) && (prebid_answer.matches?(near) || consent_name.matches?(near))
        end

        class_getter prebid_answer : Regex { Utf8.tolerant(/\bcallbackArgs\b[^;()]{0,60}["'`]returnValue["'`]/) }
        class_getter consent_call_id : Regex { Utf8.tolerant(/\bcallId\b/) }
        ANSWER_WINDOW = 1_000

        # A window message handler: its body at [from, to), its parameter (nil when it is taken apart) and
        # what it was registered on, at `at`. `named` is one given by name, which counts only when it reads
        # the message. `relayed` is the function that the one written there gives the event to.
        class Handler
          getter body : String
          getter at : Int32
          getter from : Int32
          getter to : Int32
          getter param : String?
          getter receiver : String?
          # What it takes from its event, written out.
          getter event : MessageEvent { MessageEvent.read(body, param) }

          def initialize(@body, @at, @from, @to, @param, @receiver, @named : Bool, @destructured : Bool, @relayed : Bool)
          end

          # Is the end of it out of sight?
          def cut? : Bool
            to - from >= JsScan::HANDLER_WINDOW
          end

          def weak? : Bool
            return true if PostMessage.weak?(body, param)
            # `{data:t,origin:n}`, `var n=e.origin`: the same check of the origin by another name.
            (@destructured || MessageEvent.keeps_sender?(body)) && event.renamed && PostMessage.weak_by_name?(event.body, event.param)
          end

          def unchecked? : Bool
            return false if PostMessage.never_acts?(body, param) || checks_sender? || PostMessage.event_judged?(body, param)
            return false if @relayed && PostMessage.asks_about?(body, param)
            return false if param == "data" && PostMessage.data_origin.matches?(body)
            @named ? PostMessage.reads_message?(body, param) : !PostMessage.hands_event_on?(body, param)
          end

          private def checks_sender? : Bool
            return !idle_sender? if @destructured
            PostMessage.checks_sender?(body) && !(MessageEvent.keeps_sender?(body) && idle_sender?)
          end

          # Is the origin taken from the event and then only logged, or what an answer is sent to:
          # `({data:t,origin:n,source:r})=>r.postMessage({user:u},n)`? Not where the rest of the handler is
          # out of sight.
          private def idle_sender? : Bool
            return false if param.nil? || cut? || PostMessage.consent_protocol.matches?(body)
            event.known && !PostMessage.asks_sender_of?(event)
          end

          # The code of it that runs only for a sender of the page's own choice (`MessageGuard`). A consent
          # call is anybody's.
          def guarded(live : Bytes, raw : Bytes, limit : Int32) : {Array({Int32, Int32}), Int32}
            return {[] of {Int32, Int32}, 0} if weak? || PostMessage.consent_protocol.matches?(body)
            MessageGuard.new(live, raw, from, to, @destructured ? nil : param, {limit, MessageGuard::MAX_CHECKS}.min).spans
          end
        end

        # What one rule reads of a response at most. The limits per script do not hold a page of several
        # hundred scripts.
        class Budget
          property checks = 512
          @handlers = 256
          @lookups = 64

          def handler? : Bool
            (@handlers -= 1) >= 0
          end

          # May the listener call of another script ask whose name it is made on?
          def lookup? : Bool
            (@lookups -= 1) >= 0
          end
        end

        # Yields the handlers `code` registers on a window, those written in place first.
        #
        # BYTE offsets: `m.end(0)` and a char slice each re-walk a non-ASCII script from its
        # start, per handler (792ms on one 256 KiB flow). `Utf8.text` repairs a window cut
        # mid-character.
        #
        # `stripped` is the same script with string contents blanked: a handler that is blank there
        # is text, such as the source of a worker the page starts from a `Blob`.
        def self.each_handler(code : String, stripped : String, budget : Budget, sieve : TextSieve::Sieve? = nil, & : Handler ->) : Nil
          bytes = code.to_slice
          live = live_bytes(code, stripped)
          windows = Windows.new(bytes, live, budget)
          methods = {} of String => {Int32, String}?
          judged = 0
          listeners.each do |(re, gate)|
            next if JsScan.absent?(sieve, re) || gate.try(&.matches?(code)) == false
            code.scan(re) do |m|
              next unless windows.listens?(m.byte_begin(0))
              return if (judged += 1) > MAX_HANDLERS || !budget.handler?
              yield in_place(bytes, live, m, windows.receiver, methods)
            end
          end
          return if JsScan.absent?(sieve, named_listener)
          judged = 0
          code.scan(named_listener) do |m|
            at = m.byte_begin(0)
            next unless windows.listens?(at)
            return if (judged += 1) > MAX_NAMED || !budget.handler?
            next unless found = named_at(bytes, live, at, m, methods)
            # A method may leave the check to another of its object.
            yield by_name(bytes, live, at, found, windows.receiver, true, !m[1]?.nil?)
          end
        end

        # The method or the function that the call `m` at `at` names, each method looked up once.
        private def self.named_at(bytes : Bytes, live : Bytes, at : Int32, m : Regex::MatchData, methods : Hash(String, {Int32, String}?)) : {Int32, String}?
          return definition(live, at, m[2]) unless owner = m[1]?.try(&.rstrip(". \t\r\n"))
          return assigned(live, at, owner, m[2]) unless owner == "this"
          methods[m[2]] = method(live, bytes, m[2]) unless methods.has_key?(m[2])
          methods[m[2]]
        end

        # `n.onMessage=function(e){`, given to the same object in front of `at`.
        private def self.assigned(live : Bytes, at : Int32, owner : String, name : String) : {Int32, String}?
          needle = "#{owner}.#{name}".to_slice
          i = {at - DEFINITION_WINDOW, 0}.max
          found = nil
          MAX_NAMESAKES.times do
            break unless (i = AsciiBytes.index(live, needle, i)) && i < at
            stop = i + needle.size
            if whole_word?(live, i, stop) && (i == 0 || live[i - 1] != '.'.ord) && JsScan.in_scope?(live, i, at)
              rest = Utf8.text(live[stop, {METHOD_WINDOW, live.size - stop}.min])
              if rest.lstrip.starts_with?('=') && (m = method_head.match(rest))
                found = (m[1]? || m[2]?).try { |param| {stop + m.byte_end(0), param} }
              end
            end
            i = stop
          end
          found
        end

        # Tells the listener calls of one script that stand on a window from the others.
        private class Windows
          # What the call asked about last is made on.
          getter receiver : String?
          @lookups = 0

          def initialize(@bytes : Bytes, @live : Bytes, @budget : Budget)
          end

          # Is the call at `at` code, and made on a window?
          def listens?(at : Int32) : Bool
            return false if @live[at] == ' '.ord
            name = @receiver = JsScan.receiver_before(@bytes, at)
            return true if JsScan.window?(name)
            return false if name.nil? || name.empty? || (@lookups += 1) > MAX_LOOKUPS || !@budget.lookup?
            JsScan.window_named?(@live, at, JsScan.receiver_path(@bytes, at) || name)
          end
        end

        # The handler written in the call that `m` matched, or the function it hands the event to.
        private def self.in_place(bytes : Bytes, live : Bytes, m : Regex::MatchData, receiver : String?,
                                  methods : Hash(String, {Int32, String}?)) : Handler
          at = m.byte_begin(0)
          # A function's match ends past its `{`, an arrow's before its body.
          open = m.byte_end(0)
          open -= 1 if bytes[open - 1] == '{'.ord
          stop = JsScan.handler_end(live, open)
          body = Utf8.text(bytes[open, stop - open])
          param = m[1]? || m[2]? || m[3]? || MessageEvent.taken.match(m[0]).try(&.[1])
          if found = handed_to(bytes, live, body, param, at, methods)
            # Given the message too, it need not read it from the event.
            other = by_name(bytes, live, at, found, receiver, !reads_message?(body, param), true)
            # What goes on with the event itself, or gives the message beside it (`run(e.data,e)`), is judged by
            # that function only if it does check.
            return other if checks_sender?(other.body)
            return other if beside?(body, param) ? event_judged?(other.body, other.param) : !answer_first.matches?(body) || answer_alone.matches?(body)
          end
          Handler.new(body, at, open, stop, param, receiver, false, destructured.matches?(m[0]), false)
        end

        private def self.beside?(body : String, param : String?) : Bool
          return false if param.nil? || !reads_message?(body, param)
          called_with(body, param).try { |(_, place)| place > 0 } || false
        end

        # The handler registered at `at` whose body and parameter are `found` elsewhere.
        private def self.by_name(bytes : Bytes, live : Bytes, at : Int32, found : {Int32, String}, receiver : String?,
                                 named : Bool, relayed : Bool) : Handler
          open, param = found
          stop = JsScan.handler_end(live, open)
          Handler.new(Utf8.text(bytes[open, stop - open]), at, open, stop, param, receiver, named,
            destructured.matches?("(#{param}"), relayed)
        end

        # Where the handlers of `code` act only on a sender they know, in the order they are read.
        def self.trusted_spans(code : String, stripped : String, budget : Budget, sieve : TextSieve::Sieve? = nil) : Array({Int32, Int32})
          live = live_bytes(code, stripped)
          spans = [] of {Int32, Int32}
          left = MAX_SCRIPT_CHECKS
          each_handler(code, stripped, budget, sieve) do |handler|
            limit = {left, budget.checks}.min
            break if limit <= 0
            found, checks = handler.guarded(live, code.to_slice, limit)
            spans.concat(found)
            left -= checks
            budget.checks -= checks
          end
          spans
        end

        MAX_NAMED = 16
        # Receivers looked up per script, for one that is the window under another name.
        MAX_LOOKUPS = 32
        # Sender checks read per script, over all of its handlers.
        MAX_SCRIPT_CHECKS = 128

        # Functions of one name weighed per handler. Telling whether one is in scope walks all that is
        # between it and the handler.
        MAX_NAMESAKES = 64

        # Where the body of the function called `name` at `at` starts, and its parameter, or nil. A
        # minifier gives
        # every scope's first function the same name, so it must be in scope there: the last one before
        # `at`, or the only one behind it.
        private def self.definition(live : Bytes, at : Int32, name : String) : {Int32, String}?
          from = {at - DEFINITION_WINDOW, 0}.max
          found = nil
          declared = from
          seen = 0
          Utf8.text(live[from, {at + DEFINITION_WINDOW, live.size}.min - from]).scan(named_function) do |m|
            next unless (m[1]? || m[2]?) == name && (param = m[3]? || m[4]?)
            return nil if (seen += 1) > MAX_NAMESAKES
            start = from + m.byte_begin(0)
            next unless JsScan.in_scope?(live, start, at)
            return nil if found && start > at
            found = {from + m.byte_end(0), param}
            declared = start
          end
          # `function use(n){addEventListener("message",e=>n(e))}`: there `n` is what the caller gave.
          owner = found ? JsScan.declared_at(live, from, at, name) : from
          # A function declared inside of `use` is nearer than its parameter.
          owner > from && !JsScan.inside?(live, owner, declared) ? nil : found
        end

        # The names a worker has too: `window`, `parent` and the rest exist only in a page.
        def self.own_scope?(receiver : String?) : Bool
          receiver.nil? || receiver.in?("self", "globalThis")
        end

        # What the handler of a consent framework reads of the call, in a stub that is given the names.
        class_getter consent_call : Regex { Utf8.tolerant(/\bcallId\b|(?:Call|Return)\b/) }

        def self.checks_sender?(body : String) : Bool
          checks_origin?(body) || consent_protocol.matches?(body)
        end

        # The sender of an event called `data`, which `sender_check` takes for a member of the message.
        class_getter data_origin : Regex { Utf8.tolerant(/(?<![\w$.])data\??\.(?:origin|source)\b/) }

        # An origin that is only written to the log is not checked.
        class_getter logged : Regex { Utf8.tolerant(/\bconsole\s*\.\s*\w+\s*\((?:[^()]|\((?:[^()]|\([^()]*+\))*+\))*+\)/) }

        # `body` without the origins of addresses that the message names, which say nothing of its sender:
        # `var {href:h}=e.data,u=new URL(h);u.origin.includes(HOST)`.
        def self.without_addresses(body : String) : String
          return body unless address.matches?(body)
          given = nil
          names = [] of String
          body.scan(address) do |m|
            break if names.size >= MAX_ADDRESSES
            given ||= body.scan(from_data).flat_map(&.[1].scan(/[\w$]+/).map(&.[0]))
            names << m[1] if m[2].matches?(/\bdata\b/) || given.includes?(m[2])
          end
          return body if names.empty?
          body.gsub(/(?<![\w$.])(?:#{names.uniq!.join('|') { |name| Regex.escape(name) }})\s*\??\.\s*origin\b/, "0")
        end

        class_getter address : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]{1,40}+)\s*+=\s*+new\s++URL\(\s*+([\w$.?]{1,80}+)/) }
        class_getter from_data : Regex { Utf8.tolerant(/((?<![\w$.])[\w$]{1,40}+|\{[^{}]{0,200}+\})\s*+=\s*+[\w$.?]{1,60}(?<=\.)data\b/) }
        MAX_ADDRESSES =   8
        MAX_ASKED     = 200

        # The origin that an answer is sent to, `e.source.postMessage(x,e.origin)`: whoever asked gets it.
        # Group 1 is what it says.
        class_getter answered : Regex { Utf8.tolerant(/\.\s*postMessage\s*(?:\?\.\s*)?\(((?:[^()]|\([^()]*+\))*?),\s*(?:[\w$]+\s*\??\.\s*origin|\{\s*targetOrigin\s*:\s*[\w$]+\s*\??\.\s*origin\s*\})\s*(?:,[^()]{0,100})?\)/) }
        # A handler that is one statement, `{if("ping"===e.data)` or `"ping"===e.data&&` in front of it.
        # What sends others away in front of it does nothing by itself: `if(!save(e.data))return;` would.
        class_getter only_answers : Regex { Utf8.tolerant(/\A\s*+\{?\s*+(?:if\s*+\((?:[=!]==?+|[<>]=|[^(){};=]|(?:(?<![\w$)\]])|(?<=\.includes|\.indexOf|\.startsWith|\.has))\((?:[=!]==?+|[<>]=|[^(){};=])*+\))*+\)\s*+(?:return\b\s*+;|\{\s*+return\b\s*+;?\s*+\})\s*+)*+(?:if\s*+\((?:[^(){};]|\([^(){};]*+\))*+\)\s*+\{?|(?:[^(){};=&]*+(?:===?[^(){};=&]*+)?&&)++)?\s*+(?:return\b\s*+)?\(?\s*+[\w$.?]*+\s*+\)?\s*+;?[\s}]*+\z/) }

        def self.checks_origin?(body : String) : Bool
          body = without_addresses(body)
          body = body.gsub(logged, "") if logged.matches?(body)
          return true if source_named.matches?(body)
          return false unless sender_check.matches?(body)
          return true unless answered.matches?(body)
          plain = true
          rest = body.gsub(answered) do |_, m|
            plain &&= literal_payload.matches?("#{m[1]},")
            ""
          end
          # `pong` for a `ping` tells nobody anything.
          sender_check.matches?(rest) || (plain && only_answers.matches?(rest))
        end

        def self.asks_sender_of?(event : MessageEvent) : Bool
          rest = without_addresses(event.body).gsub(logged, "").gsub(answered, ".postMessage()")
          rest.scan(sender_read).any?(&.[1].==(event.param)) || checks_origin?(event.body)
        end

        class_getter sender_read : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)(?:\s*+\??\.\s*+originalEvent)?\s*+\??\.\s*+(?:origin|source(?!\s*+\??\.\s*+postMessage\b))\b/) }

        def self.event_judged?(body : String, param : String?) : Bool
          return false if param.nil? || param.empty?
          calls = 0
          bytes = body.to_slice
          start = Utf8.text(bytes[0, {CHECK_WINDOW, bytes.size}.min])
          start.scan(event_call) do |m|
            break if (calls += 1) > MAX_CHECK_CALLS
            next unless asks_sender?(m[2].rstrip(") "))
            open = m.byte_end(0)
            given = call_given.match(Utf8.text(bytes[open, {CHECK_CALL, bytes.size - open}.min]))
            next unless given && given[1].split(',').any?(&.strip.==(param))
            next unless decides?(m, given, start.byte_slice(0, m.byte_begin(0)), Utf8.text(bytes[open + given.byte_end(0)..]), param)
            # The `e` of a callback in there is another.
            return true if JsScan.declared_at(start.to_slice, 0, m.byte_begin(0), param) == 0
          end
          false
        end

        # May the function be one that knows the senders?
        private def self.asks_sender?(callee : String) : Bool
          !logger.matches?(callee) && !type_check.matches?(callee) && !event_reader.matches?(callee)
        end

        # Is the answer of the call `m`, between `before` and `after`, what decides whether to go on?
        private def self.decides?(m : Regex::MatchData, given : Regex::MatchData, before : String, after : String, param : String) : Bool
          return false if one_of_several?(m[2], before, after) || (optional?(m[2], before) && !needed?(before, given[2]?))
          return true if m[1]? || given[2]? || in_condition.matches?(before)
          return false unless name = kept_answer.match(before).try(&.[1])
          return false unless (asked = answer_asked.match(after)) && asked[1] == name
          # `t?.show(e.data)` asks and goes on in one.
          start = asked[0].ends_with?(name) ? asked.byte_begin(1) : asked.byte_end(1)
          !read_again?(after.to_slice[start..], name, param)
        end

        private def self.one_of_several?(callee : String, before : String, after : String) : Bool
          return true if kind_compared.matches?(after) || compared_kind.matches?(before)
          return false if sender_word.matches?(callee)
          answer_compared.matches?(after) || compared_answer.matches?(before)
        end

        # With a word, `getType(e)==="nav"`, and no address.
        class_getter kind_compared : Regex { Utf8.tolerant(/\A\s*+[!=]==?\s*+(?:"[^".\/:]*+"|'[^'.\/:]*+')/) }
        class_getter compared_kind : Regex { Utf8.tolerant(/(?<![\w$.])(?:"[^".\/:]{0,60}"|'[^'.\/:]{0,60}')\s*[!=]==?\s*\z/) }
        class_getter sender_word : Regex { /origin|sender|source|host|frame|trust|verif|allow|valid/i }

        # A hook that need not be there: `if(o.cb&&!1===o.cb(e))return`, `if(!o.cb||o.cb(e))`, `o.cb?.(e)`.
        private def self.optional?(callee : String, before : String) : Bool
          name = callee.rchop(".call").rchop(".apply")
          return true if name.empty? || name == "."
          bytes = before.to_slice
          i = {bytes.rindex(';'.ord.to_u8) || 0, bytes.rindex('{'.ord.to_u8) || 0}.max
          while i = AsciiBytes.index(bytes, name.to_slice, i)
            stop = i + name.bytesize
            return true if whole_word?(bytes, i, stop) && (i == 0 || bytes[i - 1] != '.'.ord) &&
                           asked_whether.matches?(Utf8.text(bytes[stop, {bytes.size - stop, ASKED_WINDOW}.min]))
            i = stop
          end
          false
        end

        # Does nothing go on without the hook, `o.trusted&&o.trusted(e)&&run(e.data)`? Not where a `return` hangs on it.
        private def self.needed?(before : String, operator : String?) : Bool
          operator == "&&" && all_asked.matches?(before)
        end

        class_getter all_asked : Regex { Utf8.tolerant(/(?:\A|[;{}])\s*+(?:(?!\bif\b)[^;{}|!?]|!=|\?\.|\?\z)*+\z/) }

        ASKED_WINDOW = 40
        class_getter asked_whether : Regex { Utf8.tolerant(/\A\s*+\)?\s*+(?:&&|\|\||[!=]==?\s*+["'`])/) }

        # Is the answer `name` data (`const m=parse(e);if(!m)return;go(m.url)`), and not what is asked to go on with the
        # message: `const f=frameOf(e);if(!f)return;f.show(e.data)`?
        private def self.read_again?(rest : Bytes, name : String, param : String) : Bool
          i = 0
          while i = AsciiBytes.index(rest, name.to_slice, i)
            stop = i + name.bytesize
            if whole_word?(rest, i, stop) && (i == 0 || rest[i - 1] != '.'.ord)
              given = given_message.match(Utf8.text(rest[stop, {rest.size - stop, CHECK_WINDOW}.min]))
              return true unless given && given[1] == param
            end
            i = stop
          end
          false
        end

        class_getter given_message : Regex { Utf8.tolerant(/\A\s*+(?:\?\s*+)?\.\s*+[\w$.]++\s*+\([^(){};]*?(?<![\w$.])([\w$]++)(?:\.data\b|\s*+[,)])/) }

        # The message only told apart by what the script knows (`"close"===e.data`, `e.data.type==c.READY`,
        # `switch(e.data)`, `KNOWN.has(e.data.type)`), or asked whether it is there. The groups are the event.
        class_getter signal_read : Regex do
          event = /(?<![\w$.])([\w$]++)/
          data = /#{event}\s*+\??\.\s*+data\b(?:\s*+\??\.\s*+[\w$]++){0,2}+/
          literal = /(?:"[^"\\\n]*+"|'[^'\\\n]*+'|`[^`\\$]*+`|-?\d++|![01]|true\b|false\b|null\b|void 0)/
          known = /(?:#{literal}|[\w$]++(?:\.[\w$]++)*+(?!\s*+[.\[(]))/
          whole = /(?!\s*+(?:[.\[(]|\?\.))/
          Utf8.tolerant(/(?|(?:typeof\s++)?#{data}#{whole}\s*+[!=]==?\s*+#{known}|(?:#{literal}|(?<![\w$.)\]])[\w$]++(?:\.[\w$]++)*+)\s*+[!=]==?\s*+(?:typeof\s++)?#{data}#{whole}|!\s*+#{data}#{whole}|#{data}\s*+&&|#{data}\s*+\?(?![.?])|\b(?:if|switch)\s*+\(\s*+#{data}\s*+\)|(?:[\w$.]++|\[\s*+(?:#{literal}\s*+,?\s*+)++\])\.(?:has|includes|indexOf)\(\s*+#{data}\s*+\)|#{data}\s*+\??\.\s*+(?<=\.)(?:startsWith|endsWith|includes|indexOf)\(\s*+#{literal}\s*+\)|#{literal}\s*+in\s++#{data}#{whole}|#{data}\s*+[<>]=?\s*+\d++|(?:!\s*+)?#{event}\s*+(?:&&|\|\|)|\bif\s*+\(\s*+!?\s*+#{event}\s*+\)|#{event}\s*+\.\s*+(?:preventDefault|stopPropagation|stopImmediatePropagation)\(\s*+\))/)
        end
        class_getter any_event : Regex { Utf8.tolerant(/\b(?:arguments|event)\b/) }
        # What the user would be asked for, or that tells the sender something.
        class_getter sends_out : Regex { Utf8.tolerant(/(?<![\w$])(?:fetch|axios)\s*+\(|\.(?:submit|requestSubmit|send|sendBeacon|ajax|post|put|patch|getJSON)\s*+\(|(?<![\w$])(?:\$|jQuery|axios|\w*[hH]ttp\w*)\.(?:get|delete|request)\s*+\(|\bpostMessage\s*+(?:\?\.\s*+)?\(/) }
        class_getter passed_on : Regex { Utf8.tolerant(/\barguments\b/) }

        private def self.sends_out?(body : String, html : Bool) : Bool
          body.scan(sends_out).any? { |m| !m[0].starts_with?("postMessage") || !tells_nothing?(body.byte_slice(m.byte_end(0)), html) }
        end

        # `html` for a script inside a page, into which a server may have written what it posts.
        def self.tells_nothing?(text : String, html : Bool) : Bool
          return false unless m = literal_payload.match(text)
          !(html && (private_literal.matches?(m[0]) || text_list.matches?(m[0])))
        end

        # What a handler takes from the sender: the message, one of the signals it knows, for each of which it
        # does one thing (`function(e){if(e.data==="close")modal.hide()}`), or nothing, when it only logs the
        # message. Any site may give a signal, and nothing with it.
        enum Taken
          Nothing
          Signal
          Message
        end

        def self.taken(handler : Handler, html : Bool) : Taken
          return Taken::Message if (param = handler.param).nil? || sends_out?(handler.body, html) || passed_on.matches?(handler.body)
          return any_event.matches?(handler.body) ? Taken::Message : Taken::Signal if param.empty?
          event = handler.event
          return Taken::Message if out_of_sight?(handler, param)
          rest = without_signals(event.body, event.param)
          return Taken::Message if names?(rest, event.param)
          rest != event.body && does_nothing.matches?(rest) ? Taken::Nothing : Taken::Signal
        end

        # A name of the message that could not be followed, or the rest of a long handler.
        private def self.out_of_sight?(handler : Handler, param : String) : Bool
          (param.starts_with?('{') && !handler.event.known) || handler.cut?
        end

        # `body` without what asks for a signal, only sets the size of a frame or writes to the log.
        private def self.without_signals(body : String, param : String) : String
          body = body.gsub(logged) { |text| told.matches?(text) ? "" : text }.gsub(caught, "catch").gsub(sized) { |text, m| m[1] == param ? "0()" : text }
          2.times { body = body.gsub(signal_read) { |text, m| m[1] == param ? " " : text } }
          body
        end

        # `console.log("got",JSON.stringify(e.data))`, and not `console.log(run(e.data))`.
        class_getter told : Regex { Utf8.tolerant(/\A[^(]*+\((?:[^()]|(?:(?<![\w$)\]])|(?<=stringify|String|Number|\.parse|\.keys|\.slice|\.join|\.now|Date|ISOString|\.toString|\.substring))\((?:[^()]|\([^()]*+\))*+\))*+\)\z/) }
        class_getter caught : Regex { /\bcatch\s*\(\s*[\w$]+\s*\)/ }
        class_getter does_nothing : Regex { /\A(?:[\s\d{};,!&|?:]|\((?=[^()]*\))|\)|\b(?:if|else|return|var|let|const|void|debug)\b)*+\z/ }

        private def self.names?(text : String, name : String) : Bool
          bytes = text.to_slice
          i = 0
          while i = AsciiBytes.index(bytes, name.to_slice, i)
            return true if whole_word?(bytes, i, i + name.bytesize)
            i += name.bytesize
          end
          false
        end

        # `frame.style.height=e.data.height+"px"`, `f.setAttribute("height",e.data.height)`.
        class_getter sized : Regex do
          read = /(?<![\w$.])([\w$]++)\s*+\??\.\s*+data\b(?:\s*+\??\.\s*+[\w$]++){0,3}+(?!\s*+[.\[(])/
          unit = /["'`](?:px|em|rem|vh|%)?["'`]/
          number = /(?:(?:Number|String|parseInt|parseFloat|Math\.\w++)\(\s*+)?#{read}(?:\s*+(?:,|\|\|)\s*+\d++)?\s*+\)?/
          value = /(?:\d++\s*+\+\s*+)?(?:`\$\{)?+#{number}(?:\}(?:px|%)?`)?+(?:\s*+[+*]\s*+(?:\d++|#{unit}))*+/
          side = /(?:(?:min|max)(?:Height|Width)|(?:min-|max-)?(?:height|width)|zoom)/
          Utf8.tolerant(/(?|\.\s*+#{side}\s*+=(?!=)\s*+#{value}(?=\s*+(?:[;,)}\n]|\z))|\b(?:setAttribute|setProperty|css|attr)\(\s*+["']#{side}["']\s*+,\s*+#{value}\s*+\)|\.(?:height|width)\(\s*+#{value}\s*+\))/)
        end

        # A message that the script made up for itself, or the answer to one that it gave an id:
        # `var n="run-"+Math.random();…e.data===n&&t()`, `const n=crypto.randomUUID();…e.data.id===n&&resolve(e.data)`.
        class_getter compared_name : Regex do
          own = /((?:this\.)?[\w$]++)/
          data = /(?<![\w$.])[\w$]++\s*+\??\.\s*+data(?:\s*+\??\.\s*+[\w$]++)?/
          Utf8.tolerant(/(?|#{data}\s*+[!=]==?\s*+#{own}(?!\s*+[.\[(])|(?<![\w$.])#{own}\s*+[!=]==?\s*+#{data}(?!\s*+[.\[(]))/)
        end
        class_getter random_name : Regex { Utf8.tolerant(/(?<![\w$.])((?:this\.)?[\w$]++)\s*+=(?!=)[^;={}]{0,80}?(?:\bMath\.random|\brandomUUID|\buuid(?:v4)?|\bnanoid|\.v4\)?)\(/) }
        RANDOM_WINDOW = 2_000

        def self.own_message?(code : String, handler : Handler) : Bool
          return false if handler.param.nil? || handler.cut?
          event = handler.event
          return false unless (m = own_comparison(event)) && only_for_own?(event, m)
          bytes = code.to_slice
          from = {handler.at - RANDOM_WINDOW, 0}.max
          Utf8.text(bytes[from, handler.at - from]).scan(random_name).any? do |given|
            next unless given[1] == m[1]
            next true if m[1].starts_with?("this.")
            start = from + given.byte_begin(0)
            JsScan.in_scope?(bytes, start, handler.at) && JsScan.declared_at(bytes, start, handler.at, m[1]) == start
          end
        end

        private def self.own_comparison(event : MessageEvent) : Regex::MatchData?
          event.body.scan(compared_name).find { |m| !m[1].in?("null", "undefined", "true", "false", "void") }
        end

        # Does whatever takes the event stand behind the comparison, `e.data===n&&t(e)`, `if(e.data!==n)return;…`?
        private def self.only_for_own?(event : MessageEvent, m : Regex::MatchData) : Bool
          return false if another_way_in?(m, event.param)
          bytes = event.body.to_slice
          i = at = m.byte_end(0)
          last = nil
          while i = AsciiBytes.index(bytes, event.param.to_slice, i)
            last = i if whole_word?(bytes, i, i + event.param.bytesize)
            i += event.param.bytesize
          end
          return true unless last
          behind = Utf8.text(bytes[at...last])
          return own_branch.matches?(behind) unless m[0].includes?("!=")
          turned_away.matches?(behind) && !ends_block?(behind)
        end

        # `if(a){if(e.data.id!==n)return;…}else …` turns nothing away behind its block.
        private def self.ends_block?(text : String) : Bool
          depth = 0
          text.each_byte do |byte|
            case byte
            when '{'.ord then depth += 1
            when '}'.ord then depth -= 1
            end
            return true if depth < 0
          end
          false
        end

        # Is something done in front of the comparison for a signal of the sender's, or behind it for one that
        # is not the script's own: `e.data.to==="*"||e.data.to===n`?
        private def self.another_way_in?(m : Regex::MatchData, param : String) : Bool
          front = m.pre_match
          return true if m[0].includes?("!=") ? and_first?(front, param) : or_first?(front)
          rest = without_signals(front, param)
          names?(rest, param) || (rest != front && !waits.matches?(rest))
        end

        # `if(a&&e.data.id!==n)return` lets go what is no `a`. `if(e.data&&…)` only looks whether there is a message.
        private def self.and_first?(front : String, param : String) : Bool
          m = and_front.match(front)
          !m.nil? && m[1]? != param
        end

        class_getter and_front : Regex { Utf8.tolerant(/(?:\bif\s*+\(\s*+([\w$]++)(?:\s*+\??\.\s*+data)?\s*+)?&&[\s(]*+\z/) }

        # `a||b&&e.data.id===n`
        private def self.or_first?(front : String) : Bool
          bytes = front.to_slice
          from = {bytes.rindex(';'.ord.to_u8) || 0, bytes.rindex('{'.ord.to_u8) || 0, bytes.rindex('}'.ord.to_u8) || 0}.max
          Utf8.text(bytes[from..]).gsub(in_brackets, "").includes?("||")
        end

        class_getter in_brackets : Regex { Utf8.tolerant(/\((?:[^()]|\((?:[^()]|\([^()]*+\))*+\))*+\)/) }

        # `if(!e.data)return;if(`, without what it asks.
        class_getter waits : Regex { /\A(?:[\s\d{};,!&|?:()]|\b(?:if|else|return|var|let|const|void)\b)*+\z/ }
        class_getter turned_away : Regex { Utf8.tolerant(/\A\s*+(?:\)\s*+\{?\s*+return\s*+(?:!1|!0|void 0|false|true)?\s*+[;}]|\|\|#{ONE_CALL}\z)/) }
        class_getter own_branch : Regex { Utf8.tolerant(/\A\s*+(?:(?:&&[^;{}()]*+)?\)\s*+\{[^{}]*+\z|\)#{ONE_CALL}\z|&&#{ONE_CALL}\z)/) }
        # Up to the event, in the same call: a comma outside of one begins the next expression.
        ONE_CALL = %q<[^;|:{},()]*+(?:\((?:[^;{}()]|\([^;{}()]*+\))*+)*+>

        # Is the script, given without its strings, a worker's? Never one inside a page.
        def self.worker?(stripped : String, ctx : Context) : Bool
          return false if ctx.html?
          file = ctx.detail.row.target.partition('?')[0].rpartition('/')[2]
          worker_name.matches?(file.scrub) || worker_script.matches?(stripped) ||
            (worker_registration.matches?(stripped) && !self_assigned.matches?(stripped)) ||
            worker_request.matches?(String.new(ctx.detail.request_head).scrub)
        end

        # Does the function ask another about the event, which may be where the sender is checked:
        # `if(!e.isTrusted||!this.fromParent(e))return`, or `const t=this.unwrap(e)` where the message is
        # read from the answer alone? One that is only told of it (`this.emit("message",e)`) checks nothing,
        # and the `e` of a `catch(e)` or a callback is another.
        class_getter event_asked : Regex { Utf8.tolerant(/([!&|(=]\s*+)?(?<![\w$.])(?!(?:function|if|for|while|switch|catch|return|typeof)\b)(?|\(\s*+0\s*+,\s*+([\w$.]++)\s*+\)|([\w$.]++))\s*+\((?:[^()]{0,100},)?\s*+([\w$]++)\s*+(?:,[^()]{0,100}+)?\)(\s*+(?:&&|\|\||\?(?!\.)))?/) }

        def self.asks_about?(body : String, param : String?) : Bool
          return false if param.nil? || param.empty?
          reads = reads_message?(body, param)
          body.scan(event_asked) do |m|
            next unless m[3] == param && !logger.matches?(m[2])
            next unless m[4]? || m[1]?.try { |before| !reads || !before.starts_with?('=') }
            return true if JsScan.declared_at(body.to_slice, 0, m.byte_begin(0), param) == 0
          end
          false
        end

        # `e.data`, `e?.data`, `e[key]`, `e.originalEvent` or `let{data:t}=e` of the event `param`.
        class_getter message_read : Regex { Utf8.tolerant(/\{[^{}=]{0,200}?\bdata\b[^{}=]{0,200}+\}\s*+=\s*+([\w$]++)|(?<![\w$.])([\w$]++)\s*+(?:\?\s*+)?(?:\.\s*+(?:data|originalEvent)\b|\[\s*+(?=[A-Za-z_$]|["'`]data\b))/) }

        class_getter param_data : Regex { Utf8.tolerant(/[{,]\s*+data\b/) }

        class_getter waits_until : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\.waitUntil\(/) }

        # An empty handler, and a service worker's, whose event alone has a `waitUntil` and only comes from its
        # own pages.
        def self.never_acts?(body : String, param : String?) : Bool
          body.lstrip.lchop('{').blank? || (!param.nil? && !param.empty? && body.scan(waits_until).any?(&.[1].==(param)))
        end

        def self.reads_message?(body : String, param : String?) : Bool
          return false if param.nil? || param.empty?
          return param_data.matches?(param) if param.starts_with?('{')
          return true if body.includes?("#{param}.data")
          body.scan(message_read).any? { |m| (m[1]? || m[2]?) == param }
        end

        # `e=>this.onMessage(e)`, or the same in braces: a handler that only passes the event to a
        # function elsewhere is one given by name, and like one it cannot be judged here. Nor can one that
        # has another function read the message.
        def self.hands_event_on?(body : String, param : String?) : Bool
          return false if param.nil? || body.includes?("#{param}.data")
          return true if answer_alone.match(body).try(&.[3].==(param))
          call = one_call.match(body)
          # What Babel makes of an `async` handler: `function(e){return t.apply(this,arguments)}`.
          return true if call && call[1].ends_with?(".apply") && passed_on.matches?(call[2])
          if body.lstrip.starts_with?('{')
            return false if call.nil? || logger.matches?(call[1])
            # A callback in there may do anything with it.
            return !called_with(body, param).nil? if call[2].includes?('(')
          end
          body.scan(plain_argument).any? { |m| m[1] == param }
        end

        # A handler's body that is one call, with or without its braces (the closing one is not in it).
        class_getter one_call : Regex { Utf8.tolerant(/\A\s*+\{?\s*+(?:return\b\s*+)?(?|\(\s*+0\s*+,\s*+([\w$.]++)\s*+\)|([\w$.?]++))\s*+\(((?:[^(){};]|\{(?:[^{}]|\{[^{}]*+\})*+\}|\((?:[^()]|\([^()]*+\))*+\))*+)\)\s*+;?\s*+\z/) }
        # One that opens on what a function makes of the event: `var r=read(e,origin);`.
        class_getter answer_first : Regex { Utf8.tolerant(/\A\s*+\{\s*+(?:(?:var|let|const)\s++)?([\w$]++)\s*+=\s*+([\w$]++)\s*+\(\s*+([\w$]++)\s*+(?:,[^(){};]*+)?\)\s*+[;,]/) }
        # One that neither turns to the event again nor takes the message or its sender from the answer
        # (`var o=normalized(e)`).
        class_getter answer_alone : Regex do
          member = /(?:data|origin|source|originalEvent)\b/
          Utf8.tolerant(/#{answer_first}(?![\s\S]*(?:(?<![\w$.])(?:\3(?![\w$])|\1\s*+(?:(?:\?\s*+)?\.\s*+#{member}|\[\s*+["'`]))|\{[^{}=]{0,200}?\b#{member}[^{}=]{0,200}+\}\s*+=\s*+\1(?![\w$])))/)
        end

        # The function that a body which is one call gives the event to, first of its arguments, or the one
        # that reads the message for it: where its body starts, and its parameter. Nil when it is not found.
        # `methods` are those found before.
        private def self.handed_to(bytes : Bytes, live : Bytes, body : String, param : String?, at : Int32,
                                   methods : Hash(String, {Int32, String}?)) : {Int32, String}?
          return if param.nil? || param.empty?
          callee, place = called_with(body, param) || return
          return if logger.matches?(callee)
          return definition(live, at, callee).try { |found| taking(live, found, place) } unless callee.includes?('.')
          return if place > 0
          object, _, name = callee.rpartition('.')
          # What `(0,q.read)(e)` calls is another module's.
          return if imported_call.matches?(body) || !own_object?(live, at, object.chomp('?'))
          return methods[name] if methods.has_key?(name)
          methods.size < MAX_NAMED ? (methods[name] = method(live, bytes, name)) : nil
        end

        # What the body calls with the event, and at which place it gives it.
        private def self.called_with(body : String, param : String) : {String, Int32}?
          if m = one_call.match(body)
            m[2].scan(argument).index(&.[0].strip.==(param)).try { |place| {m[1].chomp("?."), place} } # `this.cb?.(e)`
          elsif m = answer_first.match(body)
            {m[2], 0} if m[3] == param
          end
        end

        class_getter argument : Regex { Utf8.tolerant(/(?:\{[^{}]*+\}|[^,{}])++/) }

        # The function `found`, with its parameter at `place` for the event.
        private def self.taking(live : Bytes, found : {Int32, String}, place : Int32) : {Int32, String}?
          return found if place == 0
          open = found[0]
          head = Utf8.text(live[{open - METHOD_WINDOW, 0}.max...open]).rstrip.rchop("=>").rstrip
          name = JsScan.parameters.match(head).try { |m| (m[2]? || m[3]).split(',')[place]?.try(&.strip) }
          {open, name} if name && !name.empty?
        end

        class_getter imported_call : Regex { Utf8.tolerant(/\(\s*0\s*,/) }

        # Is `name` the object that the handler at `at` stands in: `this`, or what the script keeps it in
        # (`var t=this`), or one written out by name (`var app={init(){…app.onMessage(e)…}`)? The method of another (`this.props.onMessage(e)`) is made elsewhere.
        private def self.own_object?(live : Bytes, at : Int32, name : String) : Bool
          return true if name == "this"
          from = {at - DEFINITION_WINDOW, 0}.max
          Utf8.text(live[from, at - from]).scan(kept_this).any? { |m| m[1] == name }
        end

        class_getter kept_this : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*+=\s*+(?:this\b(?!\s*+[.\[(])|\{)/) }

        # The rest of a method behind its name: `onMessage(e){`, `onMessage=e=>{`, `onMessage:function(e){`.
        class_getter method_head : Regex { Utf8.tolerant(/\A\s*+(?:[=:]\s*+)?(?:async\b\s*+)?(?:function\b[^(){}]{0,80}+)?(?:\(\s*+([\w$]++|\{[^{}()]{0,160}+\})\s*+(?:,[^(){}]{0,80}+)?\)|\([^()]{0,160}+\)|([\w$]++)(?=\s*+=>))\s*+(?:=>\s*+(?!\{)()|(?:=>\s*+)?(?=\{))/) }
        # `this.onMessage=t.onMessage`, but not `this.onMessage=this.onMessage.bind(this)`.
        class_getter method_given : Regex { Utf8.tolerant(/\A\s*+=(?![=>])\s*+([\w$.]++)/) }
        METHOD_WINDOW = 240
        # Places a method's name is read at. A bundle that has it more often is not told apart anyway.
        MAX_MENTIONS = 512

        # Is a value that is given to a method the method: `this.on.bind` or `t.on.bind`?
        private def self.itself?(value : Array(String), name : String) : Bool
          value[1]? == name && (value[2]? == "bind" || (value.size == 2 && value[0] == "this"))
        end

        private def self.whole_word?(live : Bytes, start : Int32, stop : Int32) : Bool
          (start == 0 || !JsScan.ident_char?(live[start - 1].unsafe_chr)) && !JsScan.ident_char?((live[stop]? || 0_u8).unsafe_chr)
        end

        # Where the body of the one method called `name` starts, and its parameter. Of two by that name
        # nobody can tell here which it is.
        private def self.method(live : Bytes, bytes : Bytes, name : String) : {Int32, String}?
          written = [] of {Int32, String}?
          quoted = [] of {Int32, String}?
          mentions = 0
          each_word(bytes, name) do |i, stop|
            return if (mentions += 1) > MAX_MENTIONS || written.size > 1
            if live[i] != bytes[i]
              quoted_member(bytes, i, stop).try { |from| add_quoted(live, from, quoted) }
              next
            end
            rest = method_rest(live, stop)
            if m = method_head.match(rest)
              written << method_parameter(m, stop)
            elsif given = method_given.match(rest)
              return unless itself?(given[1].split('.'), name)
            end
          end
          # A name in quotes may be an event's on some bus.
          found = written.empty? ? quoted : written
          found.first if found.size == 1
        end

        # Webpack names what a module exports, `n.d(t,"onMessage",(function(){return r}))`, and that takes nothing.
        private def self.add_quoted(live : Bytes, from : Int32, quoted : Array({Int32, String}?)) : Nil
          return unless m = method_head.match(method_rest(live, from))
          head = method_parameter(m, from)
          quoted << head if head || m[3]?
        end

        private def self.method_rest(live : Bytes, from : Int32) : String
          Utf8.text(live[from, {METHOD_WINDOW, live.size - from}.min])
        end

        # Where the body begins and the parameter. Nil for one that cannot be read here, `handle([t]){` or
        # `handle=e=>go(e)`, which is one more by its name.
        private def self.method_parameter(m : Regex::MatchData, from : Int32) : {Int32, String}?
          (m[1]? || m[2]?).try { |param| {from + m.byte_end(0), param} } unless m[3]?
        end

        # Yields where each `name` that is a word of its own starts and stops.
        private def self.each_word(bytes : Bytes, name : String, &) : Nil
          i = 0
          while i = AsciiBytes.index(bytes, name.to_slice, i)
            stop = i + name.bytesize
            yield i, stop if whole_word?(bytes, i, stop)
            i = stop
          end
        end

        # What a compiler makes of a method or a field: `{key:"onMessage",value:function(e){…}}`,
        # `(0,o.default)(this,"onMessage",e=>{…})`. Where the function starts, for the name at [i, stop).
        private def self.quoted_member(bytes : Bytes, i : Int32, stop : Int32) : Int32?
          return unless keyed_before.matches?(Utf8.text(bytes[{i - 60, 0}.max...i]))
          m = keyed_behind.match(Utf8.text(bytes[stop, {60, bytes.size - stop}.min]))
          stop + m.byte_end(0) if m
        end

        class_getter keyed_before : Regex { Utf8.tolerant(/(?:\bkey\s*:\s*|\(\s*(?:this|[\w$]+|\([^()]{1,40}\)\s*\([\w$]+\))\s*,\s*)["']\z/) }
        class_getter keyed_behind : Regex { Utf8.tolerant(/\A["']\s*,\s*(?:value\s*:\s*)?\(?(?=\s*(?:async\b\s*)?(?:function\b|\(|[\w$]++\s*=>))/) }

        private def wildcard_post?(code : String, stripped : String, html : Bool) : Bool
          bytes = code.to_slice
          live = PostMessage.live_bytes(code, stripped)
          posts = read = 0
          names = ConsentNames.new(code)
          star = -1
          code.scan(PostMessage.post_call) do |m|
            next if live[m.byte_begin(0)] == ' '.ord # an example in a string
            # No `*` near enough to be in the call, and the call is not read.
            star = bytes.index('*'.ord.to_u8, m.byte_end(0)) || return false if star < m.byte_end(0)
            next if star >= m.byte_end(0) + CALL_WINDOW
            return false if (read += 1) > MAX_CALLS
            text = call_text(bytes, m.byte_end(0)) || next
            next if !PostMessage.wildcard_target.matches?(text) || PostMessage.tells_nothing?(text, html)
            next if PostMessage.consent?(names, m.byte_begin(0))
            return true if (posts += 1) > MAX_POSTS || !own_window?(bytes, live, m.byte_begin(0))
          end
          false
        end

        # A consent request, on its way up to whichever frame holds the framework, or the handler that
        # waits for its answer. A stub is given the names (`}("__tcfapi","__tcfapiCall")`), so they stand
        # near it and not in it.
        def self.consent?(names : ConsentNames, pos : Int32) : Bool
          code = names.code
          from = {pos - CONSENT_WINDOW, 0}.max
          near = Utf8.text(code.to_slice[from, {pos + CONSENT_WINDOW, code.bytesize}.min - from])
          return true if consent_protocol.matches?(near) || (answer?(near) && names.found?)
          return false unless consent_call_id.matches?(near)
          consent_name.matches?(around(code, pos, ANSWER_WINDOW)) || (consent_request.matches?(around(code, pos, CALL_NAMED)) && names.found?)
        end

        private def self.around(code : String, pos : Int32, window : Int32) : String
          from = {pos - window, 0}.max
          Utf8.text(code.to_slice[from, {pos + window, code.bytesize}.min - from])
        end

        # What a call to a framework is made of and nothing else, `{command:"ping",callId:n}`, or the list of it. The
        # other scripts of a page count their calls as well.
        class_getter consent_request : Regex do
          member = /["']?(?:command|parameter|version|callId)\b["']?\s*+(?::[^{},]++)?+/
          Utf8.tolerant(/\{\s*+(?=[^{}]{0,300}?\bcallId\b)(?=[^{}]{0,300}?\bcommand\b)#{member}(?:,\s*+#{member}){1,3},?\s*+\}|["']command["']\s*+,[^\]]{0,60}["'](?:parameter|version)["']/)
        end
        CALL_NAMED = 2_500

        private def self.answer?(text : String) : Bool
          consent_value.matches?(text) && consent_answer.matches?(text)
        end

        class_getter consent_value : Regex { Utf8.tolerant(/\breturnValue\b/) }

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
            declared ||= JsScan.declared_at(live, from, pos, receiver)
            return true if JsScan.declared_at(live, from, from + m.byte_begin(0), receiver) == declared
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

        private def pm(ctx : Context, code : String, title : String, sev : Store::Severity, evidence : String) : Detection
          Detection.new(code, Category::CLIENT, ctx.host, ctx.url, title, sev, evidence, ctx.fid)
        end
      end
    end
  end
end
