require "./rule"
require "./js_scan"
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
        KEY_ASSIGNMENT   = "__proto__ key assignment"
        DEEP_MERGE       = "$.extend(true) deep merge"

        # The class-inheritance helper Babel and TypeScript put in every bundle: a function that
        # links its two parameters (`function (d, b) { d.__proto__ = b; }`, or `check(d, b).__proto__ = b`
        # in a shim). It sets the prototype of the one object it was given. Read back from each assignment
        # over a bounded window, which holds the longest of them (Babel 6's `_inherits`). An obfuscator
        # quotes the key.
        class_getter proto_assignment : Regex { Utf8.tolerant(/\.__proto__\s*=(?!=)\s*([\w$]*)/) }
        class_getter key_assignment : Regex { Utf8.tolerant(/\[\s*["'`]__proto__["'`]\s*\]\s*=(?!=)\s*([\w$]*)/) }
        # Told in two steps, the link at its end first: read as one, every head in the window is tried
        # against all that follows it.
        class_getter helper_link : Regex { Utf8.tolerant(/(?<![\w$.])(?:([\w$]++)|[\w$]++\(\s*([\w$]++)\s*,\s*([\w$]++)\s*\))\s*(?:\.__proto__|\[\s*["'`]__proto__["'`]\s*\])\s*=\s*([\w$]++)\z/) }
        class_getter helper_head : Regex { Utf8.tolerant(/\(\s*([\w$]++)\s*,\s*([\w$]++)\s*\)\s*(?:=>|\{)/) }
        HELPER_WINDOW = 800
        # Assignments read before the script is reported as it stands.
        MAX_ASSIGNMENTS = 64

        # What else only links one object to a prototype the code names: a class's own (`e.__proto__ =
        # Buffer.prototype`, Zepto's `t.__proto__=$.fn`), a built-in (`c.__proto__=Uint8Array`), a literal (`t.__proto__ = null`,
        # `t.__proto__={__proto__:u}`), an object made on the spot, the bound function that a JavaScript
        # obfuscator gives a console method (`c["__proto__"]=f["bind"](f)`), the fallback of `Object.setPrototypeOf`
        # or of `new.target`, and Babel's `_inheritsLoose` written in place
        # (`(s=c).prototype=…,s.prototype.constructor=s,s.__proto__=u`) or shortened by Terser
        # (`(t.prototype.constructor=t).__proto__=e`), or asks whether the browser can
        # (Closure's `try{return b.__proto__=a,b.a}`, a shim's `"__proto__"in c?c.__proto__=b:…`).
        class_getter named_prototype : Regex { Utf8.tolerant(/\A\s*(?:(?:[\w$]+(?:\.[\w$]+)*\.prototype|(?:(?:window\.)?(?:[\w$]|jQuery|Zepto)|angular\.element)\.fn)\b(?!\s*[.\[(])|new\s+[\w$]|[\w$]+\s*(?:\.bind|\[\s*["'`]bind["'`]\s*\])\(|(?:null|true|false|void 0|![01]|\{\s*\}|Uint8Array|Array|Object|Function|Error|EventTarget|HTMLElement)\s*(?:[;,)}\n]|\z)|\{\s*(?:__proto__\s*:|["']?[\w$]+["']?\s*:\s*\d+\s*\}))/) }
        class_getter link_fallback : Regex { Utf8.tolerant(/\bsetPrototypeOf\b|\bnew\.target\b|\.prototype\.constructor\s*=\s*[\w$]+\s*(?:[,;]\s*[\w$]+|\))\z|\.prototype\s*=\s*[\w$]+\.prototype\s*[,;]\s*[\w$]+\z|\btry\s*\{\s*return\s+[\w$]+\z|["'`]__proto__["'`]\s*in\s+([\w$]++)\s*(?:\?|\)\s*\{?)\s*\1\z/) }
        FALLBACK_WINDOW = 200
        # A link made when there is one to make (`e&&(t.__proto__=e)`, `if(e)t.__proto__=e`), or when a
        # flag says the browser can (Vue's `if(hasProto)value.__proto__=arrayMethods`).
        class_getter guarded_link : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]+)\s*&&\s*\(?\s*[\w$]+\s*\.__proto__\s*=\s*\1\z|\bif\s*\(\s*[\w$]+\s*\)\s*\{?\s*[\w$]+\s*\.__proto__\s*=\s*[\w$]+\z/) }

        # Vue 2's again as its minified build has it, `x?(t=arrayMethods,e.__proto__=t):function(e,t,n){…}(…)`: the
        # function links by hand where the browser cannot.
        class_getter flagged_link : Regex { Utf8.tolerant(/[\w$]\s*\?\s*\(\s*([\w$]++)\s*=\s*[\w$]++\s*,\s*[\w$]++\.__proto__\s*=\s*\1\z/) }
        class_getter by_hand : Regex { Utf8.tolerant(/\A\s*\)\s*:\s*function\b/) }

        # What a link stands beside that is made for one object and one prototype: the `prototype` of the
        # same class (`F.__proto__=C;F.prototype=C.prototype`), the function that does it where
        # `__proto__` does not (core-js's `o?e.__proto__=r:n(e,r)`), and regenerator's
        # `e.__proto__=h,s(e,t,"GeneratorFunction")`. Or the object itself, which a function links and gives
        # back (RSVP's `return n.__proto__=e,n}`).
        class_getter paired_link : Regex { Utf8.tolerant(/\A([\w$]++)\s*\.__proto__\s*=\s*([\w$]++)\s*(?:[;,]\s*\1\.prototype\s*=\s*(?:\2\.prototype\b|Object\.create\(\s*\2\b)|(?::|;?\s*else\b)\s*[\w$.]++\(\s*\1\s*,\s*\2\s*\)|,\s*[^;{}]{0,60}["'`]GeneratorFunction["'`])|\A([\w$]++)\s*\.__proto__\s*=\s*[\w$]++\s*,\s*\3\s*(?:[;}]|\z)/) }
        PAIR_WINDOW = 160

        # A prototype put back where it was read (`a=t.__proto__,t.__proto__=e,…,t.__proto__=a`, how the
        # `defineProperty` shims and JSON 3 step around an inherited setter), and the accessor that
        # Swiper gives an array in place of the one it hides
        # (`defineProperty(e,"__proto__",{get:()=>t,set(e){t.__proto__=e}})`).
        class_getter borrowed_link : Regex { Utf8.tolerant(/(?<![\w$.])([\w$]++)\s*=\s*([\w$]++)\.__proto__\s*[,;](?:\s*\2\.__proto__\s*=\s*[\w$]+\z|[\s\S]*(?<![\w$.])\2\.__proto__\s*=\s*\1\z)|__proto__["'`]\s*,\s*\{[\s\S]{0,120}?\bset\s*(?::\s*(?:function\b\s*)?)?\(\s*([\w$]+)\s*\)\s*(?:=>\s*)?\{\s*[\w$]+\.__proto__\s*=\s*\3\z/) }
        # A shim that tries whether the browser links at all:
        # `t.__proto__=r,Object.getPrototypeOf(t)===r`, `(t={}).__proto__=r,Object.getPrototypeOf(t)===r`.
        class_getter tried_link : Regex { Utf8.tolerant(/\A\s*\.__proto__\s*=\s*[\w$]+\s*\)?\s*(?:,|&&)\s*Object\.getPrototypeOf\(\s*([\w$]++)/) }
        class_getter linked_name : Regex { Utf8.tolerant(/([\w$]++)\s*(?:(?:=\s*(?:\{\s*\}|\[\s*\]|new\s[\w$]+(?:\(\s*\))?)\s*)?\)\s*)?\z/) }

        private def self.shim?(bytes : Bytes, near : Int32, at : Int32, stop : Int32) : Bool
          return true if borrowed_link.matches?(Utf8.text(bytes[near, stop - near]))
          return false unless m = tried_link.match(Utf8.text(bytes[at, {PAIR_WINDOW, bytes.size - at}.min]))
          linked_name.match(Utf8.text(bytes[near, at - near])).try(&.[1]) == m[1]
        end

        # Is every `x.__proto__ =` (or `x["__proto__"] =`, by `assignment`) in `code` one of these?
        def self.only_links?(code : String, assignment : Regex = proto_assignment) : Bool
          bytes = code.to_slice
          count = 0
          code.scan(assignment) do |m|
            return false if (count += 1) > MAX_ASSIGNMENTS || !links?(bytes, m.byte_begin(0), m.byte_begin(1), m.byte_end(0))
          end
          true
        end

        # Does the assignment at [at, stop), whose value starts at `value`, only link?
        private def self.links?(bytes : Bytes, at : Int32, value : Int32, stop : Int32) : Bool
          return true if named_prototype.matches?(Utf8.text(bytes[value, {FALLBACK_WINDOW, bytes.size - value}.min]))
          near = {at - FALLBACK_WINDOW, 0}.max
          return true if link_fallback.matches?(Utf8.text(bytes[near, at - near]))
          return false if (bytes[stop]?.try(&.unsafe_chr) || ';').in?('.', '[', '(')
          front = Utf8.text(bytes[near, stop - near])
          return true if guarded_link.matches?(front) || shim?(bytes, near, at, stop)
          return true if flagged_link.matches?(front) && by_hand.matches?(Utf8.text(bytes[stop, {FALLBACK_WINDOW, bytes.size - stop}.min]))
          name = name_start(bytes, at, near)
          return true if paired_link.matches?(Utf8.text(bytes[name, {PAIR_WINDOW, bytes.size - name}.min]))
          from = {at - HELPER_WINDOW, 0}.max
          inherits?(Utf8.text(bytes[from, stop - from]))
        end

        private def self.name_start(bytes : Bytes, at : Int32, floor : Int32) : Int32
          while at > floor && (bytes[at - 1].unsafe_chr.ascii_alphanumeric? || bytes[at - 1].in?('_'.ord, '$'.ord))
            at -= 1
          end
          at
        end

        private def self.inherits?(window : String) : Bool
          return false unless link = helper_link.match(window)
          child, parent = link[1]? || link[2], link[4]
          return false if link[3]?.try(&.!=(parent))
          link.pre_match.scan(helper_head).any? { |m| m[1] == child && m[2] == parent }
        end

        LODASH            = "lodash deep merge/set"
        CONSTRUCTOR_WRITE = "constructor.prototype[] write"

        # A method that is added to the elements of the page: `document.createElement("a").constructor.prototype[n]=…`.
        class_getter element_made : Regex { Utf8.tolerant(/\bcreate(?:Element|DocumentFragment)\([^()]{0,30}\)\.\z/) }
        ELEMENT_WINDOW = 60

        def self.only_elements?(re : Regex, code : String) : Bool
          code.scan(re) do |m|
            at = m.byte_begin(0)
            from = {at - ELEMENT_WINDOW, 0}.max
            return false unless element_made.matches?(Utf8.text(code.to_slice[from, at - from]))
          end
          true
        end

        # An assignment to `_`. Group 1 when the value is something of the script's own, which a
        # minifier called that (`_=new Map`, `_={}`, `_=0`, `_=e=>`).
        class_getter underscore_assigned : Regex { Utf8.tolerant(/(?<![\w$.#])_\s*=(?!=)\s*(new\b|[\d"'`\[{!]|-\d|(?:async|function|null|void|true|false|document|class)\b|[\w$]+\s*=>|\([\w$,\s]*\)\s*=>)?/) }

        # A parameter called `_`: whatever the caller gives (`define(["lodash"],function(_){`), so nothing of
        # the script's own. Its default is no assignment either.
        class_getter underscore_param : Regex { Utf8.tolerant(/[(,]\s*_\s*(?:=(?!=)[^,;(){}]{0,80})?(?:,[^;(){}]{0,200})?\)\s*(?:=>\s*)?\{|(?<![\w$.])_\s*=>\s*\{/) }
        class_getter underscore_default : Regex { Utf8.tolerant(/[(,]\s*_\s*=(?!=)[^,;(){}]{0,80}(?:,[^;(){}]{0,200})?\)\s*(?:=>|\{)/) }

        # What a minifier called `_` and has a `set` may be a hook (`_=jQuery.attrHooks[k],…"set"in _`), a cookie jar
        # (`_.remove(name,options)`, where lodash takes a function, and then `_.set(name,options,v)`) or a store
        # (`_.set({open:true})`).
        class_getter other_set : Regex { Utf8.tolerant(/["'`]set["'`]\s*in\s+_(?![\w$])|(?<![\w$.#])_\s*\.\s*(?:remove\s*\(\s*([\w$.]++)\s*(?:\)|(,\s*[\w$.]++)\s*\)[\s\S]{0,400}?(?<![\w$.#])_\s*\.\s*set\s*\(\s*\1\2(?![\w$.]))|set\s*\(\s*(?:([\w$.]++\s*,\s*[\w$.]++)\s*,[\s\S]{0,200}?(?<![\w$.#])_\s*\.\s*remove\s*\(\s*\3\s*\)|\{\s*+(?!\})(?:[^{}]|\{[^{}]{0,200}+\}){1,600}+\}\s*(?:,[^(),]{0,80})?\)))/) }
        class_getter lodash_call : Regex { Utf8.tolerant(/(?<![\w$.#])_\s*\.\s*(?:merge|mergeWith|defaultsDeep|defaults|cloneDeep|clone|is[A-Z]\w{2,20}|map|filter|each|forEach|find|reduce|extend|assign|debounce|throttle|pick|omit|uniq|unset|get|has|keys|values|includes|sortBy|groupBy|chain|noop)\s*\(/) }

        def self.lodash?(code : String) : Bool
          !other_set.matches?(code) || lodash_call.matches?(code)
        end

        # Is the `_` of every lodash call in `code` the script's own? The assignment that counts is the
        # last one in scope before the call, or else the first behind it (`function` and `var` are
        # hoisted), in the call's block or one around it.
        def self.own_underscore?(re : Regex, kept : String, stripped : String) : Bool
          return false unless kept.bytesize == stripped.bytesize
          live = stripped.to_slice
          marks = [] of {Int32, Bool?} # where, and whether the assignment is the script's own; nil for a call
          stripped.scan(underscore_assigned) { |m| marks << {m.byte_begin(0), !m[1]?.nil?} }
          return false if marks.none?(&.[1])
          marks = without_defaults(marks, stripped)
          stripped.scan(underscore_param) { |m| marks << {m.byte_end(0), false} if parameters?(live, m) }
          kept.scan(re) do |m|
            at = m.byte_begin(0)
            marks << {at, nil} unless live[at] == ' '.ord
          end
          marks.sort_by!(&.[0])
          calls_own_only?(live, marks)
        end

        # `marks` without those in a parameter list. Both are in the order of the script.
        private def self.without_defaults(marks : Array({Int32, Bool?}), code : String) : Array({Int32, Bool?})
          lists = [] of {Int32, Int32}
          code.scan(underscore_default) { |m| lists << {m.byte_begin(0), m.byte_end(0)} }
          i = 0
          marks.reject do |(at, _)|
            while i < lists.size && lists[i][1] <= at
              i += 1
            end
            i < lists.size && lists[i][0] <= at
          end
        end

        # Is what `underscore_param` found the parameters of a function, and not the head of an
        # `if(_){`? Its `(` is looked for as far back as a long list goes.
        private def self.parameters?(code : Bytes, m : Regex::MatchData) : Bool
          return true if m[0].includes?("=>")
          open = m.byte_begin(0)
          stop = {open - 200, 0}.max
          while code[open] != '('.ord
            return true if open <= stop || code[open].unsafe_chr.in?(')', ';', '{', '}')
            open -= 1
          end
          word = Utf8.text(code[{open - 12, 0}.max, {open, 12}.min])
          !word.matches?(/(?<![\w$.])(?:if|while|for|switch|with|catch)\s*\z/)
        end

        # A block of the script: whether the last assignment that holds in it is the script's own (nil:
        # none yet), and whether a call in it still waits for one.
        private alias Block = {Bool?, Bool}

        # One walk over `live`, whatever the number of marks: jQuery alone has fourteen calls, and the
        # assignment they all read stands 40 KB in front of the last.
        private def self.calls_own_only?(live : Bytes, marks : Array({Int32, Bool?})) : Bool
          blocks = [{nil, false}] of Block
          pos = 0
          marks.each do |(at, own)|
            pos = walk_blocks(live, pos, at, blocks)
            assigned, waiting = blocks[-1]
            if own.nil?
              return false if assigned == false
              blocks[-1] = {nil, true} if assigned.nil?
            else
              return false if waiting && !own
              blocks[-1] = {own, false}
            end
          end
          blocks.none?(&.[1])
        end

        # Opens and closes the blocks of [pos, to). What a block has assigned is gone behind it, and a
        # call still waiting in it waits in the one around it.
        private def self.walk_blocks(live : Bytes, pos : Int32, to : Int32, blocks : Array(Block)) : Int32
          while pos < to
            case live[pos]
            when '\\'.ord then pos += 1 # escaped, in a regex literal
            when '{'.ord  then blocks << {blocks[-1][0], false}
            when '}'.ord
              if blocks.size > 1 && blocks.pop[1]
                blocks[-1] = {blocks[-1][0], true}
              end
            end
            pos += 1
          end
          pos
        end

        # The end of a quoted `__proto__` key.
        class_getter key_end : Regex { /__proto__["'`]\s*\]/ }

        # Assignment into a prototype key, dot or (possibly quoted) bracket form, plus the
        # deep-merge/assign APIs most commonly behind real CVEs. The third field is a prefilter for a
        # pattern that opens on what every script is full of (`[`, `con`).
        class_getter sink_patterns : Array({Regex, String, Regex?}) do
          ([
            {/\.__proto__\s*=(?!=)/, PROTO_ASSIGNMENT, nil},
            {/\[\s*["'`]__proto__["'`]\s*\]\s*=(?!=)/, KEY_ASSIGNMENT, key_end},
            # `o.__proto__[k] = v` writes into the prototype itself. Adding a method is a polyfill, and a
            # name spelled out (`o.__proto__.ready = 1`) is nobody else's to choose.
            {/\.__proto__\s*\[(?!\s*["'`])(?:[^\[\]=;{}]|\[[^\[\]=;{}]{0,40}\]){1,80}\]\s*=(?!=)(?!\s*(?:async\b\s*)?(?:function\b|\([^()]{0,200}\)\s*=>|[\w$]+\s*=>))/, "write through __proto__", nil},
            {/\[\s*["'`]__proto__["'`]\s*\]\s*\[(?!\s*["'`])(?:[^\[\]=;{}]|\[[^\[\]=;{}]{0,40}\]){1,80}\]\s*=(?!=)(?!\s*(?:async\b\s*)?(?:function\b|\([^()]{0,200}\)\s*=>|[\w$]+\s*=>))/, "write through __proto__", key_end},
            {/\bconstructor\s*\.\s*prototype\s*\[[^=;{}]{0,80}\]\s*(?:\|\||&&|\?\?|\+)?=(?!=)/, CONSTRUCTOR_WRITE, /prototype\s*\[/},
            {/\bObject\s*\.\s*prototype\s*\[(?:[^\[\]=;{}]|\[[^\[\]=;{}]{0,40}\]){0,80}\]\s*(?:\|\||&&|\?\?|\+)?=(?!=)/, "Object.prototype[] write", nil},
            # Not the copy jQuery UI's date picker makes of its own texts, nor that of every plugin,
            # `$.extend(true,{},defaults,options)`.
            {/\$\s*\.\s*extend\s*\(\s*true\b(?!\s*,\s*\{\s*\}\s*,\s*this\.regional(?:\.[\w$]{1,40}|\[[^\[\]]{0,40}\])?\s*\))(?!\s*,\s*\{\s*\}\s*(?:,\s*(?:[\w$]{1,40}\.){0,4}[\w$]{0,40}(?:[dD]efaults?|[oO]pt(?:ion)?s|[sS]ettings|[cC]onfig)\s*){2,4}\))/, DEEP_MERGE, nil},
            # A minifier's `e.extend(!0,…)`, and `jQuery.extend(true,…)`, where they merge what the page is given.
            {/\.extend\s*\(\s*(?:true|!0)\s*,(?:[^;{}()]|\{\s*\}|\([^()]*+\)){0,200}?(?:[\w$.,]\s*\(\s*){0,3}(?:\bJSON\.parse\((?!\s*JSON\.stringify\()|\bdecodeURIComponent\(|\blocation\.(?:hash|search)\b)/, DEEP_MERGE, nil},
            # `set` with its path spelled out (`_.set(o, "a.b", v)`) takes no key from outside, and one
            # of two arguments is a Map's or a header list's.
            # A path is never an object (`_.set(e,{secure:!0})` of a store). A single argument is another
            # object's `set` or `merge` (`_.set(!0)` of a signal), and a
            # name in front that of a header list or a cookie jar (`_.set("User-Agent",v,!1)`).
            {/(?=_\.merge|_\.defaultsDeep|_\.set)_\.(?<=[^\w$.#]_\.|^_\.|\bwindow\._\.|\bself\._\.|\bglobalThis\._\.)(?:(?:merge|mergeWith|defaultsDeep)\s*\((?!\s*+(?!\.{3})(?:[^(),]{1,200}+|\((?:[^()]|\([^()]*+\))*+\)){0,8}+\)(?!\s*+\())|(?:set|setWith)\s*\((?!\s*(?:"[^"\\\n]{0,200}"|'[^'\\\n]{0,200}'|`[^`\\]{0,200}`)\s*,)(?![^,()"'`]{0,120}+,\s*(?:\{|(?:"[^"\\\n]{0,200}"|'[^'\\\n]{0,200}'|`[^`$\\]{0,200}`)\s*,))(?!\s*+(?!\.{3})(?:[^(),]{1,200}+|\((?:[^()]|\([^()]*+\))*+\)){0,8}+(?:,(?:[^(),]{1,200}+|\((?:[^()]|\([^()]*+\))*+\)){0,8}+)?+\)(?!\s*+\()))/, LODASH, nil},
            {/(?<![\w$.#])_\s+\.\s*(?:merge|mergeWith|defaultsDeep)\s*\(/, LODASH, nil}, # `_` and its chain on lines of their own
          ] of {Regex, String, Regex?}).map { |(re, label, gate)| {Utf8.tolerant(re), label, gate.try { |g| Utf8.tolerant(g) }} }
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
          ctx.client_scripts_nocomment.each_with_index do |code, i| # keep string keys, drop comments (no commented-out-code FPs)
            PrototypePollution.sink_patterns.each do |(re, label, gate)|
              next if seen.includes?(label) || !ctx.sieve.may?(re)
              next if gate.try(&.matches?(code)) == false || !re.matches?(code)
              next unless JsScan.live_match?(re, code, ctx.client_code[i])
              next if harmless?(label, re, code, ctx.client_code[i])
              seen << label
              acc << Detection.new("prototype_pollution", Category::CLIENT, ctx.host, ctx.url,
                "Prototype-pollution sink in client script", Store::Severity::Low, label, ctx.fid)
            end
          end
        end

        # Does what the pattern of `label` found do something else in this script?
        private def harmless?(label : String, re : Regex, code : String, live : String) : Bool
          case label
          when PROTO_ASSIGNMENT  then PrototypePollution.only_links?(code)
          when KEY_ASSIGNMENT    then PrototypePollution.only_links?(code, PrototypePollution.key_assignment)
          when LODASH            then PrototypePollution.own_underscore?(re, code, live) || !PrototypePollution.lodash?(code)
          when CONSTRUCTOR_WRITE then PrototypePollution.only_elements?(re, code)
          else                        false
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
