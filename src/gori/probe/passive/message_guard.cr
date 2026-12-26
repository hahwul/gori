require "./rule"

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
        class_getter not_found : Regex { Utf8.tolerant(/(?<![!=])==?=?\s*-\s*1\b|<\s*0\b/) }
        class_getter found : Regex { Utf8.tolerant(/!==?\s*-\s*1\b|>\s*-\s*1\b|>=\s*0\b/) }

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
        class_getter quoted : Regex { Utf8.tolerant(/(["'])(?!(?:null|undefined|\*)?\1)(?:\\.|(?!\1)[^\\\n])*\1/) }

        # A function of the script's own that is given the origin, unless its name says that it looks at
        # something else.
        class_getter called : Regex { Utf8.tolerant(/(?<![\w$.])([\w$.]++)\s*+\((?:[^()]*,)?\s*+\z/) }
        class_getter no_judge : Regex { /(?:\A|\.)(?:if|while|for|switch|URL|String|Boolean|RegExp|typeof|is(?:String|Object|PlainObject|Array|Function|Number|Nil|Null|Undefined|Defined|Empty)|is(?:Valid|Absolute|WellFormed|Secure)?(?:Ur[il]|Https?)|(?:starts|ends)With|includes|indexOf|lastIndexOf|search|match|test|has|concat|log|debug|info|warn|error|trace|\w*(?:decode|encode)\w*)\z/i }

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
        end

        # The guarded spans, in the order of their checks, and how many checks were read.
        def spans : {Array({Int32, Int32}), Int32}
          found = [] of {Int32, Int32}
          checks = 0
          Utf8.text(@code[@from, @to - @from]).scan(MessageGuard.sender) do |m|
            next unless events?(m)
            break if (checks += 1) > @limit
            span = guarded(@from + m.byte_begin(0)) || next
            found << span if span[0] < span[1]
          end
          {found, checks}
        end

        private def events?(m : Regex::MatchData) : Bool
          m[3]? ? @param.nil? || @param == "" : @param == m[1]?
        end

        # What the check at `at` guards.
        private def guarded(at : Int32) : {Int32, Int32}?
          start = at
          loop do
            edge = open_before(start)
            unless edge >= @from && (@code[edge].unsafe_chr.in?('(', '[') || callback?(edge, at))
              span = behind_operator(edge, at)
              return span if span || !(edge >= @from && @code[edge] === ',')
              # `_.includes(ORIGINS,e.origin)`: a later argument.
              start = edge
              next
            end
            return by_condition(edge, at) if if_before?(edge)
            start = edge
          end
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

        # The `if` whose condition opens at `open`.
        private def by_condition(open : Int32, at : Int32) : {Int32, Int32}?
          close = expression_end(open + 1, commas: true)
          return unless @code[close]? === ')'
          terms, operator = terms(open + 1, close)
          body = skip_space(close + 1)
          stop = statement_end(body)
          if says?(terms, operator, at, known: true)
            {body, stop}
          elsif says?(terms, operator, at, known: false) && leaves?(body, stop) && !conditional?(skip_space_back(open) - 2)
            {stop, block_end(stop)}
          end
        end

        private def leaves?(body : Int32, stop : Int32) : Bool
          return MessageGuard.leaves_at_once.matches?(text(body, stop)) unless @code[body]? === '{'
          m = MessageGuard.leaves.match(text(body + 1, stop - 1))
          !m.nil? && !conditional?(body + 1 + m.byte_begin(0))
        end

        # `e.origin===A&&run(e.data)`, `e.origin!==A||run(e.data)`: what follows the check's term.
        private def behind_operator(edge : Int32, at : Int32) : {Int32, Int32}?
          stop = expression_end(edge + 1, commas: false)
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
          return if MessageGuard.turned.matches?(code) || !tests_sender?(*term)
          negations = code.lstrip.each_char.take_while(&.in?('!', '(', ' ')).count('!')
          differs = !MessageGuard.found.matches?(code) && (MessageGuard.not_found.matches?(code) || code.includes?("!="))
          differs == negations.odd?
        end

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
          senders = 0
          text(from, to).scan(MessageGuard.sender) do |m|
            next unless events?(m)
            break if (senders += 1) > MAX_CHECKS
            before = Utf8.text(@raw[from, m.byte_begin(0)])
            after = Utf8.text(@raw[from + m.byte_end(0), to - from - m.byte_end(0)])
            return true if m[2]? ? known_window?(before, after) : known_origin?(before, after)
          end
          false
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
              return {[] of {Int32, Int32}, nil} if operator && operator != char
              operator = char
              terms << {start, i}
              start = i + 2
            end
          end
          terms << {start, to}
          {terms, operator}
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
          before = skip_space_back(i)
          return i unless before == @from || word_before?(before, "return") || @code[before - 1].unsafe_chr.in?('(', '!', '&', '|', '=', ',')
          k = i + 1
          in_class = false
          while k < to && (in_class || @code[k] != '/'.ord)
            case @code[k]
            when '\\'.ord then k += 1
            when '['.ord  then in_class = true
            when ']'.ord  then in_class = false
            when '\n'.ord then return i
            end
            k += 1
          end
          k < to ? k : i
        end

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
            else return i if depth == 0 && ends_here?(i, commas)
            end
            i += 1
          end
          @to
        end

        private def ends_here?(i : Int32, commas : Bool) : Bool
          case @code[i]
          when ';'.ord  then true
          when ','.ord  then !commas
          when '\n'.ord then line_over?(i)
          else               false
          end
        end

        private def line_over?(i : Int32) : Bool
          before = i
          while before > @from && @code[before - 1].unsafe_chr.ascii_whitespace?
            before -= 1
          end
          after = skip_space(i)
          return false if before > @from && @code[before - 1].unsafe_chr.in?('&', '|', '+', '=', ',', '?', ':', '>')
          !(@code[after]?.try(&.unsafe_chr.in?('&', '|', '+', '.', ',', '?', ':', '=')))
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
