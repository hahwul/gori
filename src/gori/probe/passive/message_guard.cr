require "./rule"
require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Which code of a message handler runs only for a sender the handler knows: what stands behind
      # `if(e.origin!==A)return`, inside `if(e.origin===A){…}`, or behind `e.origin===A&&`. A handler
      # that only names the origin, to log it, or that checks it after the message was used, has none.
      #
      # Read over STRIPPED code, so no bracket or operator in it stands in a string; what the sender is
      # compared with is read from the script itself. What is not understood is not trusted.
      struct MessageGuard
        # `e.origin`, `e.originalEvent.origin`, or `e.source` in a comparison. Group 1 is the event. The
        # bare name counts in a handler that takes its event apart (`({origin,data})=>`).
        class_getter sender : Regex do
          Utf8.tolerant(/(?<![\w$.])([\w$]+)(?:\s*\??\.\s*originalEvent)?\s*\??\.\s*(?:origin|(source))\b|(?<![\w$.])(origin)\b(?!\s*:)/)
        end
        # The statement a block ends with leaves the handler.
        class_getter leaves : Regex { Utf8.tolerant(/(?<![\w$.])(?:return|throw)\b[^;{}]*+;?\s*+\z/) }
        class_getter leaves_at_once : Regex { Utf8.tolerant(/\A(?:return|throw)\b/) }
        # `A.indexOf(e.origin)===-1` and `<0` say that it is not there; `!==-1`, `>-1` and `>=0` that it is.
        # So do `-1===`, `-1!==`, `0>` and `0<=` in front of it.
        class_getter not_found : Regex { Utf8.tolerant(/(?<![!=])==?=?\s*-\s*1\b|<\s*0\b|-\s*1\s*==|(?<![\w$.])0\s*>(?!=)/) }
        class_getter found : Regex { Utf8.tolerant(/!==?\s*-\s*1\b|>\s*-\s*1\b|>=\s*0\b|-\s*1\s*(?:!=|<(?!=))|(?<![\w$.])0\s*<=/) }

        # What follows the sender when it is compared: `===A`, `.toLowerCase()===A`.
        class_getter compared : Regex { Utf8.tolerant(/\A(?:\s*\.\s*(?:toLowerCase|trim|replace)\s*\([^()]*\))*\s*[!=]==?\s*(\S[\s\S]*)/) }
        # What stands in front of one: `A===`, and `new URL(` for the host of an origin.
        class_getter compared_with : Regex { Utf8.tolerant(/[!=]==?+\s*+\(*+\s*+\z/) }
        class_getter url_open : Regex { Utf8.tolerant(/\A([\s\S]*)(?<![\w$.])new\s+URL\s*\(\s*\z/) }
        class_getter url_host : Regex { Utf8.tolerant(/\A\s*\)\s*\.\s*(?:origin|host|hostname)\b([\s\S]*)/) }
        # The other side when it is no page's name: one the sender or whoever built the address chooses,
        # and `"null"`, the origin of every sandboxed frame. Asked through `chosen?`.
        class_getter chosen : Regex { Utf8.tolerant(/\bnull\b|\bundefined\b|\bvoid\b|\btypeof\b|["'`]{2}|["'`]\*["'`]|\breferrer\b|\bancestorOrigins\b|[sS]earch(?:Params)?\b|\bhash\b|\bquery\b|(?:[pP]aram|[qQ]uery)\w*\s*\(|\.\s*get\s*\(|\.data\b|(?:\A|[^\w$.])data\b/) }
        # A window that whoever framed or opened the page holds.
        class_getter any_window : Regex { Utf8.tolerant(/\A[(\s]*(?:(?:window|self|globalThis)\s*\.\s*)?(?:parent|top|opener|null|undefined)\b(?:\s*\.\s*window\b)?[)\s]*\z/) }
        # A list or a map asked for the origin, `A.includes(`, `A[`, `_.includes(A,`; no string is one.
        class_getter listed : Regex { Utf8.tolerant(/[\w$\])]\s*\??\.\s*(?:includes|indexOf|has)\s*\(\s*\z|[\w$\])]\s*\[\s*\z|(?<![\w$.])(?:_|lodash|R)\s*\.\s*(?:includes|contains)\s*\(\s*[\w$.]+\s*,\s*\z/) }
        class_getter matched : Regex { Utf8.tolerant(/\A(?:\s*+\)?\s*+\??\.\s*endsWith\s*\(\s*["'`]\.[\w\-]+\.\w|\s+in\s+[\w$])/) }
        # A pattern that says all of the origin, `/^https:\/\/acme\.com$/.test(`, `.match(/^…$/)`.
        class_getter tested : Regex { Utf8.tolerant(/\/\^((?:[^\/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*\])*)\$\/i?\s*\.\s*test\s*\(\s*\z/) }
        class_getter match_call : Regex { Utf8.tolerant(/\A\s*\??\.\s*match\s*\(\s*\/\^((?:[^\/\\\n\[]|\\.|\[(?:[^\]\\\n]|\\.)*\])*)\$\/i?\s*\)/) }
        # `.*acme\.com`: what stands in front of the name is anybody's.
        class_getter wildcard : Regex { /(?:(?<!\\)\.|\[\^(?:[^\]\\]|\\.)*\])[*+]\??(?!\\\.)/ }
        # What finds a name anywhere in what a function made of the origin.
        class_getter partly : Regex { Utf8.tolerant(/\A[^()]*\)\s*\??\.\s*(?:indexOf|includes|startsWith|match|search|endsWith\s*\(\s*(?!["'`]\.))/) }
        class_getter quoted : Regex { Utf8.tolerant(/(["'`])(?!(?:null|undefined|\*)?\1)(?:\\.|(?!\1|\$\{)[^\\\n])*\1/) }

        # `var o=e.origin||e.originalEvent.origin`, `h=new URL(e.origin).hostname`: the sender under a name
        # of its own. The groups are the name, the event and what of it.
        class_getter renamed : Regex do
          Utf8.tolerant(/(?<![\w$.])([\w$]+)\s*=(?!=)\s*(?:new\s+URL\s*\(\s*)?([\w$]+)(?:\s*\.\s*originalEvent)?\s*\??\.\s*(origin|source)\b(?:\s*\)\s*\.\s*(?:origin|hostname|host)\b)?(?:\s*\|\|\s*\2\s*\.\s*originalEvent\s*\.\s*\3\b)?\s*(?=[;,\n}]|\z)/)
        end
        # `const {origin,data}=e`, `{origin:t}=e`.
        class_getter taken_apart : Regex { Utf8.tolerant(/\{([^{}]{0,200})\}\s*=\s*([\w$]+)\s*(?=[;,\n}]|\z)/) }
        class_getter member_name : Regex { Utf8.tolerant(/\A\s*(origin|source)\s*(?::\s*([\w$]+)\s*)?\z/) }
        MAX_NAMES = 4

        # What a compiler makes of `r.current?.contentWindow`: `null===(t=r.current)||void 0===t?void 0:t.…`,
        # `(t=r.current)===null||t===void 0?void 0:t.…`. Group 2 is what stands in front of the `?.`.
        class_getter lowered : Regex do
          value = %q(([^()]{1,200}(?:\([^()]{0,100}\)[^()]{0,100})?))
          Utf8.tolerant(/(?:null\s*===?\s*\(\s*([\w$]+)\s*=\s*#{value}\)(?:\s*\|\|\s*void 0\s*===?\s*\1)?|\(\s*([\w$]+)\s*=\s*#{value}\)\s*===?\s*null(?:\s*\|\|\s*\3\s*===?\s*void 0)?)\s*\?\s*void 0\s*:\s*(?:\1|\3)(?![\w$])/)
        end

        # A function of the script's own that is given the origin, unless its name says that it looks at
        # something else.
        # A bundler calls another module's as `(0,r.isTrusted)(e.origin)`.
        class_getter called : Regex { Utf8.tolerant(/(?|(?<![\w$.])([\w$.]++)|\(\s*0\s*,\s*([\w$.]++)\s*\))\s*+\((?:[^()]*,)?\s*+\z/) }
        class_getter no_judge : Regex { /(?:\A|\.)(?:if|while|for|switch|URL|String|Boolean|RegExp|typeof|is(?:String|Object|PlainObject|Array|Function|Number|Nil|Null|Undefined|Defined|Empty)|is(?:Valid|Absolute|WellFormed|Secure)?(?:Ur[il]|Https?)|(?:starts|ends)With|includes|indexOf|lastIndexOf|search|match|test|has|concat|log|debug|info|warn|error|trace|\w*(?:decode|encode)\w*)\z/i }

        # A function that is given the event itself, `isTrusted(e)`, `(0,r.isFromParent)(e)`, and is named for the
        # sender. The groups are the function and what it is given. Not one that answers with a word, `kind(e)==="nav"`.
        class_getter event_given : Regex { Utf8.tolerant(/(?|(?<![\w$.])([\w$.]++)|\(\s*0\s*,\s*([\w$.]++)\s*\))\s*+\((?:[^()]*,)?\s*+([\w$]++)(?=\s*+[,)])(?!\s*+\)\s*+[!=]==?+\s*+["'`])/) }
        class_getter judge_name : Regex { /\A(?!(?:.*\.)?(?:log|set|push|add|track|emit)(?![a-z])|(?-i:(?:.*\.)?(?:log|set|push|add|track|emit)[A-Z]))(?:.*(?:origin(?!al)|sender|(?<!re|data)source[^.]*\z|(?<!un)trust|verif|(?:from|is)_?parent)|(?!(?:.*\.)?[^.]*(?:message|event|type|payload|data|msg|command|action|request|json|schema|input)[^.]*\z).*(?:allow|(?<!in)valid))/i }

        # What makes `known?` read a check the wrong way round: `ALLOWED[e.origin]===undefined`,
        # `A.filter(o=>o===e.origin).length===0`.
        class_getter turned : Regex { Utf8.tolerant(/\.\s*length\b|[!=]==?\s*(?:undefined|null|false|void)\b|(?<![\w$.])(?:undefined|null|false)\s*[!=]==?/) }

        class_getter returned : Regex { Utf8.tolerant(/\A\s*return\b[^;]*\z/) }
        class_getter function_open : Regex { Utf8.tolerant(/(?:\bfunction\s*\([\w$,\s]*\)|=>)\s*\z/) }

        # What an unbraced `if` may hold that ends with its own block.
        class_getter compound : Regex { Utf8.tolerant(/\A(?:if|for|while|do|try|switch|with)\b/) }

        MAX_CHECKS = 16

        # `raw` is the script with its strings, at the offsets of `code`.
        # `limit` is how many checks are still read.
        def initialize(@code : Bytes, @raw : Bytes, @from : Int32, @to : Int32, @param : String?, @limit : Int32 = MAX_CHECKS)
          @known = {} of {Int32, Int32} => Bool? # each check of one condition asks for the same terms
          @base = 0
          undo_lowering
          @names = {} of String => Bool
          @named = nil.as(Regex?)
          @tried = @flags = 0
          @unended = 0
          read_names
        end

        # Reads the lowered `?.` back into one, in a copy of the handler that has the same offsets.
        private def undo_lowering : Nil
          return unless AsciiBytes.index(@code[@from, @to - @from], "void 0".to_slice)
          body = Utf8.text(@code[@from, @to - @from])
          return unless body.bytesize == @to - @from && MessageGuard.lowered.matches?(body)
          code, raw = @code[@from, @to - @from].dup, @raw[@from, @to - @from].dup
          body.scan(MessageGuard.lowered) do |m|
            kept = m[2]? ? 2 : 4
            {code, raw}.each do |bytes|
              bytes[m.byte_begin(0), m.byte_begin(kept) - m.byte_begin(0)].fill(' '.ord.to_u8)
              bytes[m.byte_end(kept), m.byte_end(0) - m.byte_end(kept)].fill(' '.ord.to_u8)
            end
          end
          @code, @raw, @base, @from, @to = code, raw, @from, 0, @to - @from
        end

        # Other names of the sender, true for its window. One given twice, or to a parameter as well, may be
        # something else where it is checked.
        private def read_names : Nil
          return unless (event = @param) && !event.empty?
          body = text(@from, @to)
          body.scan(MessageGuard.renamed) { |m| add_name(body, m[1], m[3]) if m[2] == event }
          body.scan(MessageGuard.taken_apart) do |m|
            next unless m[2] == event
            m[1].split(',') { |member| MessageGuard.member_name.match(member).try { |n| add_name(body, n[2]? || n[1], n[1]) } }
          end
          return if @names.empty?
          @named = Utf8.tolerant(/(?<![\w$.])(?:#{@names.keys.map { |name| Regex.escape(name) }.join('|')})(?![\w$]|\s*:|\s*=(?!=))/)
        end

        private def add_name(body : String, name : String, what : String) : Nil
          return if (@tried += 1) > MAX_NAMES || @names.has_key?(name) || !MessageGuard.one_value?(body, name)
          @names[name] = what == "source"
        end

        # Is `name` given a value `times` over in `body`, and no function in there has a parameter of that name?
        def self.one_value?(body : String, name : String, times : Int32 = 1) : Bool
          word = Regex.escape(name)
          return false if body.scan(Utf8.tolerant(/(?<![\w$.])#{word}\s*=(?![=>])/)).size > times
          !body.matches?(Utf8.tolerant(/(?<![\w$.])#{word}\s*=>|(?:\bfunction\b\s*[\w$]*\s*|(?<=[,(=]))\([^()]{0,200}(?<![\w$.])#{word}(?![\w$])[^()]{0,200}\)\s*(?:=>|\{)/))
        end

        # Where `text` names the sender, in order, and whether it is the sender's window.
        private def senders(text : String) : Array({Int32, Int32, Bool})
          found = [] of {Int32, Int32, Bool}
          text.scan(MessageGuard.sender) do |m|
            found << {m.byte_begin(0), m.byte_end(0), !m[2]?.nil?} if events?(m)
            break if found.size > MAX_CHECKS
          end
          known = found.size
          @named.try do |named|
            text.scan(named) do |m|
              found << {m.byte_begin(0), m.byte_end(0), @names[m[0]]}
              break if found.size > 2 * MAX_CHECKS
            end
          end
          add_events(text, found)
          found.size > known ? found.sort_by!(&.[0]) : found
        end

        private def add_events(text : String, found : Array({Int32, Int32, Bool})) : Nil
          return if (event = @param).nil? || event.empty?
          text.scan(MessageGuard.event_given) do |m|
            next unless m[2] == event && MessageGuard.judge_name.matches?(m[1])
            found << {m.byte_begin(2), m.byte_end(2), false}
            break if found.size > 3 * MAX_CHECKS
          end
        end

        # The guarded spans, in the order of their checks, and how many checks were read.
        def spans : {Array({Int32, Int32}), Int32}
          found = [] of {Int32, Int32}
          checks = 0
          senders(text(@from, @to)).each do |(at, _, _)|
            break if (checks += 1) > @limit
            guarded(@from + at).each { |(b, e)| found << {@base + b, @base + e} if b < e }
          end
          {found, checks}
        end

        private def events?(m : Regex::MatchData) : Bool
          m[3]? ? @param.nil? || @param == "" : @param == m[1]?
        end

        # What the check at `at` guards.
        private def guarded(at : Int32) : Array({Int32, Int32})
          start = at
          loop do
            edge = open_before(start)
            unless edge >= @from && (@code[edge].unsafe_chr.in?('(', '[') || callback?(edge, at))
              if open = condition_around(edge)
                return in_condition(open, edge, at)
              end
              span = behind_operator(edge, at)
              return [span].compact if span || !(edge >= @from && @code[edge] === ',')
              # `_.includes(ORIGINS,e.origin)`: a later argument.
              start = edge
              next
            end
            return in_condition(edge, edge, at) if if_before?(edge)
            start = edge
          end
        end

        # Of the condition that opens at `open`, with the check behind the `(` or `,` at `edge`: the side of the `if`,
        # and what stands behind the check in the condition itself (`if(e.origin===A&&(run(e.data),e.data.close))`).
        private def in_condition(open : Int32, edge : Int32, at : Int32) : Array({Int32, Int32})
          [by_condition(open, at, edge + 1) || by_flag(open, edge, at), behind_operator(edge, at)].compact
        end

        # `A.some(function(o){return o===e.origin})`: is the block that opens at `edge` only that?
        private def callback?(edge : Int32, at : Int32) : Bool
          return false unless @code[edge] === '{'
          MessageGuard.returned.matches?(text(edge + 1, at)) && MessageGuard.function_open.matches?(text({edge - 60, @from}.max, edge))
        end

        # The `(` that is still open at `i`, or the byte in front of the expression `i` is in.
        private def open_before(i : Int32) : Int32
          depth = 0
          while (i -= 1) >= @from
            case @code[i]
            when ')'.ord, ']'.ord then depth += 1
            when '('.ord, '['.ord
              return i if depth == 0
              depth -= 1
            when '{'.ord, '}'.ord, ';'.ord then return i
            when ','.ord                   then return i if depth == 0
            end
          end
          @from - 1
        end

        # `if(n=1,e.origin===A){…}`: the `(` of the condition that the comma at `edge` is in.
        private def condition_around(edge : Int32) : Int32?
          return unless edge >= @from && @code[edge] === ','
          depth = 0
          (@from...edge).reverse_each do |i|
            case @code[i]
            when ')'.ord, ']'.ord, '}'.ord then depth += 1
            when '('.ord, '['.ord, '{'.ord
              return (i if @code[i] === '(' && if_before?(i)) if depth == 0
              depth -= 1
            when ';'.ord then return if depth == 0
            end
          end
        end

        private def if_before?(open : Int32) : Bool
          word_before?(skip_space_back(open), "if")
        end

        # Does the word that ends at `i` read `word`?
        private def word_before?(i : Int32, word : String) : Bool
          start = i - word.bytesize
          start >= @from && @code[start, word.bytesize] == word.to_slice && (start == @from || !name_char?(@code[start - 1]))
        end

        private def skip_space_back(i : Int32) : Int32
          while i > @from && @code[i - 1].unsafe_chr.ascii_whitespace?
            i -= 1
          end
          i
        end

        # Does the statement at `i` run only when something else held (`else …`, `if(x)…`)?
        private def conditional?(i : Int32) : Bool
          i = skip_space_back(i)
          return true if word_before?(i, "else")
          return false unless i > @from && @code[i - 1] === ')'
          open = skip_space_back(open_before(i - 1))
          {"if", "for", "while"}.any? { |word| word_before?(open, word) }
        end

        private def name_char?(byte : UInt8) : Bool
          char = byte.unsafe_chr
          char.ascii_alphanumeric? || char.in?('_', '$', '.')
        end

        # The `if` whose condition opens at `open`. What stands from `from` on decides it, its last operand.
        private def by_condition(open : Int32, at : Int32, from : Int32) : {Int32, Int32}?
          close = expression_end(from, commas: false)
          return unless @code[close]? === ')'
          proves = proven(from, close, at)
          side_of(open, close, proves) unless proves.nil?
        end

        # Does the condition at [from, stop) prove a known sender when it is true, or when it is false? nil for neither.
        private def proven(from : Int32, stop : Int32, at : Int32) : Bool?
          terms, operator = terms(from, stop)
          return true if says?(terms, operator, at, known: true)
          false if says?(terms, operator, at, known: false)
        end

        # What runs only for a known sender, of the `if` whose condition at (open, close) says so by being `known`.
        private def side_of(open : Int32, close : Int32, known : Bool) : {Int32, Int32}?
          body = skip_space(close + 1)
          stop = statement_end(body)
          return {body, stop} if known
          return {stop, block_end(stop)} if leaves?(body, stop) && !conditional?(skip_space_back(open) - 2)
          else_after(stop)
        end

        # `if(i=ORIGINS.includes(e.origin),i){…}`: the check behind `edge` is kept in the name that decides.
        private def by_flag(open : Int32, edge : Int32, at : Int32) : {Int32, Int32}?
          stop = close = expression_end(edge + 1, commas: false)
          last = nil.as(Int32?)
          while @code[close]? === ','
            last = close
            close = expression_end(close + 1, commas: false)
          end
          return unless last && @code[close]? === ')'
          terms, operator = terms(last + 1, close)
          terms.each do |term|
            next unless flag = MessageGuard.flag.match(text(*term))
            known = kept_in?(flag[2], edge + 1, stop, at)
            next if known.nil? || !given_once?(flag[2], close)
            known = known != (flag[1]? == "!")
            # One of two that both have to hold (`i&&e.data`), or of two that both must not (`!i||!e.data`).
            return side_of(open, close, known) if operator.nil? || known == (operator == '&')
          end
        end

        # Is the check all that `name` gets up to `stop`, but for a `false` to begin with? A script may let a sender in for
        # another reason too: `if(cfg.dev&&(ok=!0),e.origin===A&&(ok=!0),ok)`.
        private def given_once?(name : String, stop : Int32) : Bool
          return false if (@flags += 1) > MAX_NAMES
          given = Utf8.tolerant(/(?<![\w$.])#{Regex.escape(name)}\s*(?:\|\||&&|\?\?|[|&^+])?=(?![=>])(?!\s*(?:!1|false|null|void 0|0)\s*(?:[,;)}\n]|\z))/)
          body = text(@from, stop)
          body.scan(given).size == 1 && MessageGuard.one_value?(body, name, MAX_NAMES)
        end

        class_getter flag : Regex { /\A\s*(!!?)?\s*([\w$]{1,40})\s*\z/ }

        # What `name` says of the sender, being true, once `name=CHECK` or `CHECK&&(name=!0)` at [from, stop) has run.
        private def kept_in?(name : String, from : Int32, stop : Int32, at : Int32) : Bool?
          from = skip_space(from)
          eq = skip_space(from + name.bytesize)
          if @code[from, {name.bytesize, stop - from}.min] == name.to_slice && @code[eq]? === '=' && !(@code[eq + 1]? === '=')
            return at > eq ? proven(eq + 1, stop, at) : nil
          end
          return unless span = behind_operator(from - 1, at)
          m = MessageGuard.raised.match(text(span[0], span[1]))
          true if m && m[1] == name
        end

        class_getter raised : Regex { /\A\s*(?:&&|\|\|)\s*\(\s*([\w$]{1,40})\s*=\s*(?:!0|true)\s*\)\s*\z/ }

        # The `else` behind the statement that ends at `stop`.
        private def else_after(stop : Int32) : {Int32, Int32}?
          i = skip_space(stop)
          i = skip_space(i + 1) if @code[i]? === ';'
          return unless i + 4 < @to && @code[i, 4] == "else".to_slice && !name_char?(@code[i + 4])
          body = skip_space(i + 4)
          {body, statement_end(body)}
        end

        # The side of `COND?A:B` that runs for a known sender.
        private def by_ternary(from : Int32, stop : Int32, at : Int32) : {Int32, Int32}?
          mark, colon = ternary_marks(from, stop)
          return unless mark && colon && at < mark
          terms, operator = terms(from, mark)
          return {mark + 1, colon} if says?(terms, operator, at, known: true)
          {colon + 1, stop} if says?(terms, operator, at, known: false)
        end

        # The first `?` of the expression at [from, stop), and the `:` that belongs to it.
        private def ternary_marks(from : Int32, stop : Int32) : {Int32?, Int32?}
          mark = colon = nil
          nested = 0
          each_flat(from, stop) do |i, char|
            if char == '?'
              next if {@code[i + 1]?, @code[i - 1]?}.any?(&.===('?')) || @code[i + 1]? === '.'
              mark ? (nested += 1) : (mark = i)
            elsif char == ':' && mark && colon.nil?
              nested == 0 ? (colon = i) : (nested -= 1)
            end
          end
          {mark, colon}
        end

        private def leaves?(body : Int32, stop : Int32) : Bool
          return MessageGuard.leaves_at_once.matches?(text(body, stop)) unless @code[body]? === '{'
          m = MessageGuard.leaves.match(text(body + 1, stop - 1))
          !m.nil? && !conditional?(body + 1 + m.byte_begin(0))
        end

        # `e.origin===A&&run(e.data)`, `e.origin!==A||run(e.data)`: what follows the check's term.
        private def behind_operator(edge : Int32, at : Int32) : {Int32, Int32}?
          stop = expression_end(edge + 1, commas: false)
          by_ternary(edge + 1, stop, at).try { |span| return span }
          terms, operator = terms(edge + 1, stop)
          return unless operator && (term = terms.find { |(b, e)| b <= at < e })
          {term[1], stop} if known?(term) == (operator == '&')
        end

        # Does the condition prove, when it is true (`known`) or when it is false, that the sender is one
        # the page knows? One term of an `&&` that holds, or of an `||` that does not, is enough; else
        # every term has to.
        private def says?(terms : Array({Int32, Int32}), operator : Char?, at : Int32, *, known : Bool) : Bool
          return false if terms.empty?
          if operator.nil? || operator == (known ? '&' : '|')
            terms.any? { |(b, e)| b <= at < e && known?({b, e}) == known }
          else
            terms.all? { |term| known?(term) == known }
          end
        end

        # True when the term holds for a known sender alone, false when for any other, nil when it asks
        # something else.
        private def known?(term : {Int32, Int32}) : Bool?
          @known.fetch(term) { @known[term] = judge(term) }
        end

        private def judge(term : {Int32, Int32}) : Bool?
          code = text(*term)
          if code.includes?("&&") && (parts = terms(*term)) && parts[1] == '&'
            return true if parts[0].any? { |part| known?(part) == true }
            return parts[0].all? { |part| known?(part) == false } ? false : nil
          end
          return if MessageGuard.turned.matches?(code) || !tests_sender?(*term)
          # `return !A.includes(e.origin)?…`, `box.innerHTML=!known(e.origin)?…`
          negations = code.sub(MessageGuard.led_in, "").lstrip.each_char.take_while(&.in?('!', '(', ' ')).count('!')
          differs = !MessageGuard.found.matches?(code) && (MessageGuard.not_found.matches?(code) || code.includes?("!="))
          differs == negations.odd?
        end

        class_getter led_in : Regex { Utf8.tolerant(/\A\s*+(?:return\b|(?:(?:var|let|const)\s++)?[\w$.]++\s*+=(?![=>]))/) }

        # Does every operand in the term, `(e.origin===A||e.origin===B)`, ask for a sender the page names?
        private def tests_sender?(from : Int32, to : Int32) : Bool
          at = from
          compares = false
          text(from, to).split(/&&|\|\|/).all? do |part|
            stop = at + part.bytesize
            # `e.origin===(cfg.origin||location.origin)`: the rest of what the sender is compared with.
            known = asks_sender?(at, stop) || (compares && !chosen?(Utf8.text(@raw[at, stop - at])))
            compares = known && (part.matches?(/[!=]==?\s*\([^()]*\z/) || (compares && !part.matches?(/[()]/)))
            at = stop + 2
            known
          end
        end

        private def asks_sender?(from : Int32, to : Int32) : Bool
          term = text(from, to)
          senders(term).first(MAX_CHECKS).any? do |(first, last, window)|
            next true if term.byte_slice(first, last - first) == @param # `add_events` asked its name
            before = Utf8.text(@raw[from, first])
            after = Utf8.text(@raw[from + last, to - from - last])
            window ? known_window?(before, after) : known_origin?(before, after)
          end
        end

        private def known_window?(before : String, after : String) : Bool
          other = other_side(before, after)
          !other.nil? && !MessageGuard.any_window.matches?(other) && !chosen?(other)
        end

        # Is the other side one that anybody can name? A string says nothing but itself:
        # `"https://search.acme.com"`.
        private def chosen?(other : String) : Bool
          MessageGuard.chosen.matches?(other.gsub(MessageGuard.quoted, "0"))
        end

        # Does the pattern between `^` and `$` leave no part of the origin open?
        private def exact?(pattern : String) : Bool
          return false if MessageGuard.wildcard.matches?(pattern)
          depth = 0
          i = 0
          bytes = pattern.to_slice
          while i < bytes.size
            case bytes[i]
            when '\\'.ord then i += 1
            when '['.ord  then i = bytes.index(']'.ord.to_u8, i + 1) || i
            when '('.ord  then depth += 1
            when ')'.ord  then depth -= 1
            when '|'.ord  then return false if depth == 0
            end
            i += 1
          end
          true
        end

        private def known_origin?(before : String, after : String) : Bool
          if (host = MessageGuard.url_host.match(after)) && (url = MessageGuard.url_open.match(before))
            before, after = url[1], host[1]
          end
          return !chosen?(before) if MessageGuard.listed.matches?(before)
          return true if MessageGuard.matched.matches?(after)
          if m = MessageGuard.tested.match(before) || MessageGuard.match_call.match(after)
            return exact?(m[1])
          end
          if other = other_side(before, after)
            return !chosen?(other) && !before.matches?(/\btypeof\s*\z/)
          end
          m = MessageGuard.called.match(before)
          !m.nil? && !MessageGuard.no_judge.matches?(m[1]) && after.matches?(/\A\s*[,)]/) && !MessageGuard.partly.matches?(after)
        end

        # What the sender between `before` and `after` is compared with.
        private def other_side(before : String, after : String) : String?
          MessageGuard.compared.match(after).try(&.[1]) || MessageGuard.compared_with.match(before).try(&.pre_match.strip.presence)
        end

        # The terms of [from, to) and the operator between them; none when both operators are in it, or a
        # `?`, whose two sides are told apart no further.
        private def terms(from : Int32, to : Int32) : {Array({Int32, Int32}), Char?}
          terms = [] of {Int32, Int32}
          operator = nil
          start = from
          each_flat(from, to) do |i, char|
            if char == '?'
              return {[] of {Int32, Int32}, nil} unless @code[i + 1]? === '.'
            elsif char.in?('&', '|') && i >= start && @code[i + 1]? === char
              # `A&&x||B&&y`: the `||` parts it, and `judge` the rest.
              return parted(from, to) if operator && operator != char
              operator = char
              terms << {start, i}
              start = i + 2
            end
          end
          terms << {start, to}
          {terms, operator}
        end

        private def parted(from : Int32, to : Int32) : {Array({Int32, Int32}), Char?}
          terms = [] of {Int32, Int32}
          start = from
          each_flat(from, to) do |i, char|
            next unless char == '|' && i >= start && @code[i + 1]? === char
            terms << {start, i}
            start = i + 2
          end
          terms << {start, to}
          {terms, '|'}
        end

        # Each byte of [from, to) that no bracket and no pattern holds.
        private def each_flat(from : Int32, to : Int32, & : Int32, Char ->) : Nil
          depth = 0
          i = from
          while i < to
            case char = @code[i].unsafe_chr
            when '(', '[', '{' then depth += 1
            when ')', ']', '}' then depth -= 1
            when '/'           then i = regex_end(i, to)
            else                    yield i, char if depth == 0
            end
            i += 1
          end
        end

        # The closing `/` of the pattern that opens at `i`, or `i` for a division.
        private def regex_end(i : Int32, to : Int32) : Int32
          return i if @unended > MAX_UNENDED || !operand_at?(i)
          k = i + 1
          in_class = false
          while k < to && (in_class || @code[k] != '/'.ord)
            case @code[k]
            when '\\'.ord then k += 1
            when '['.ord  then in_class = true
            when ']'.ord  then in_class = false
            when '\n'.ord then break
            end
            k += 1
          end
          return k if k < to && @code[k] == '/'.ord
          # The next `/` reads the same bytes again.
          @unended += k - i
          i
        end

        # Does a value start at `i`, where a `/` opens a pattern and does not divide?
        private def operand_at?(i : Int32) : Bool
          before = skip_space_back(i)
          before == @from || word_before?(before, "return") || @code[before - 1].unsafe_chr.in?('(', '!', '&', '|', '=', ',')
        end

        # Bytes of a handler read for patterns that do not end.
        MAX_UNENDED = 16_384

        # Where the expression from `i` ends: at a `;`, a bracket it does not open, or the end of a line that
        # nothing carries on.
        private def expression_end(i : Int32, *, commas : Bool) : Int32
          depth = 0
          while i < @to
            case @code[i]
            when '('.ord, '['.ord, '{'.ord then depth += 1
            when ')'.ord, ']'.ord, '}'.ord
              return i if depth == 0
              depth -= 1
            when '\n'.ord
              if depth == 0
                return i if line_over?(i)
                # Every newline of one run of blank lines gets the same answer.
                i = skip_space(i)
                next
              end
            else return i if depth == 0 && ends_here?(i, commas)
            end
            i += 1
          end
          @to
        end

        private def ends_here?(i : Int32, commas : Bool) : Bool
          case @code[i]
          when ';'.ord then true
          when ','.ord then !commas
          else              false
          end
        end

        private def line_over?(i : Int32) : Bool
          before = i
          while before > @from && @code[before - 1].unsafe_chr.ascii_whitespace?
            before -= 1
          end
          after = skip_space(i)
          return false if before > @from && @code[before - 1].unsafe_chr.in?('&', '|', '+', '=', ',', '?', ':', '>', '(', '[')
          return false if @code[after]? === '!' && @code[after + 1]? === '='
          # A `)` or `]` closes what the line stands in: `if (⏎ e.origin !== A &&⏎ e.origin !== B⏎) return`.
          !(@code[after]?.try(&.unsafe_chr.in?('&', '|', '+', '.', ',', '?', ':', '=', ')', ']')))
        end

        # Where the statement at `i` ends: a block behind its `}`.
        private def statement_end(i : Int32) : Int32
          return {block_end(i + 1) + 1, @to}.min if @code[i]? === '{'
          stop = expression_end(i, commas: true)
          return stop unless MessageGuard.compound.matches?(text(i, stop))
          block = (i...stop).find { |k| @code[k] === '{' }
          block ? {block_end(block + 1) + 1, stop}.min : stop
        end

        # The `}` of the block `i` stands in or its next `case`, or the end of the handler.
        private def block_end(i : Int32) : Int32
          depth = 0
          while i < @to
            case @code[i]
            when '/'.ord then i = regex_end(i, @to)
            when '{'.ord then depth += 1
            when '}'.ord
              return i if depth == 0
              depth -= 1
            when 'e'.ord, 't'.ord
              return i if depth == 0 && !name_char?(@code[i + 1]? || 0_u8) && {"case", "default"}.any? { |word| word_before?(i + 1, word) }
            end
            i += 1
          end
          @to
        end

        private def skip_space(i : Int32) : Int32
          while i < @to && @code[i].unsafe_chr.ascii_whitespace?
            i += 1
          end
          i
        end

        private def text(from : Int32, to : Int32) : String
          Utf8.text(@code[from, {to - from, 0}.max])
        end
      end
    end
  end
end
