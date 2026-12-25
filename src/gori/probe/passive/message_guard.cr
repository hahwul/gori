require "./rule"

module Gori
  module Probe
    module Passive
      # Which code of a message handler runs only for a sender the handler knows: what stands behind
      # `if(e.origin!==A)return`, inside `if(e.origin===A){…}`, or behind `e.origin===A&&`. A handler
      # that only names the origin, to log it, or that checks it after the message was used, has none.
      #
      # Read over STRIPPED code, so no bracket or operator in it stands in a string. What is not
      # understood is not trusted.
      struct MessageGuard
        # `e.origin`, `e.originalEvent.origin`, or `e.source` in a comparison. Group 1 is the event. The
        # bare name counts in a handler that takes its event apart (`({origin,data})=>`).
        class_getter sender : Regex do
          Utf8.tolerant(/(?<![\w$.])([\w$]+)(?:\s*\??\.\s*originalEvent)?\s*\??\.\s*(?:origin\b|source\b(?=\s*[!=]==?))|(?<![\w$.])(origin)\b(?!\s*:)|[!=]==?\s*([\w$]+)\.source\b/)
        end
        # The last statement of a block leaves the handler.
        class_getter leaves : Regex { Utf8.tolerant(/(?:\A|[;{}\n])\s*(?:return|throw)\b[^;{}]*;?\s*\z/) }
        class_getter leaves_at_once : Regex { Utf8.tolerant(/\A(?:return|throw)\b/) }
        # `A.indexOf(e.origin)===-1` and `<0` say that it is not there; `!==-1`, `>-1` and `>=0` that it is.
        class_getter not_found : Regex { Utf8.tolerant(/(?<![!=])==?=?\s*-\s*1\b|<\s*0\b/) }
        class_getter found : Regex { Utf8.tolerant(/!==?\s*-\s*1\b|>\s*-\s*1\b|>=\s*0\b/) }
        class_getter judged : Regex { Utf8.tolerant(/[!=]=|\(/) }

        MAX_CHECKS = 16

        def initialize(@code : Bytes, @from : Int32, @to : Int32, @param : String?)
        end

        # The guarded spans, in the order of their checks.
        def spans : Array({Int32, Int32})
          found = [] of {Int32, Int32}
          checks = 0
          Utf8.text(@code[@from, @to - @from]).scan(MessageGuard.sender) do |m|
            next unless events?(m)
            break if (checks += 1) > MAX_CHECKS
            span = guarded(@from + m.byte_begin(0)) || next
            found << span if span[0] < span[1]
          end
          found
        end

        private def events?(m : Regex::MatchData) : Bool
          return @param.nil? || @param == "" if m[2]?
          @param == (m[1]? || m[3]?)
        end

        # What the check at `at` guards.
        private def guarded(at : Int32) : {Int32, Int32}?
          start = at
          loop do
            edge = open_before(start)
            return behind_operator(edge, at) unless edge > @from - 1 && @code[edge]? === '('
            return by_condition(edge, at) if if_before?(edge)
            start = edge
          end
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
          i = open
          while i > @from && @code[i - 1].unsafe_chr.ascii_whitespace?
            i -= 1
          end
          i - 2 >= @from && @code[i - 2, 2] == "if".to_slice && (i - 3 < @from || !name_char?(@code[i - 3]))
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
          elsif says?(terms, operator, at, known: false) && leaves?(body, stop)
            {stop, block_end(stop)}
          end
        end

        private def leaves?(body : Int32, stop : Int32) : Bool
          return MessageGuard.leaves_at_once.matches?(text(body, stop)) unless @code[body]? === '{'
          MessageGuard.leaves.matches?(text(body + 1, stop - 1))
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
          code = text(*term)
          return unless code.split(/&&|\|\|/).all? { |part| asks_sender?(part) }
          negations = code.lstrip.each_char.take_while(&.in?('!', '(', ' ')).count('!')
          differs = !MessageGuard.found.matches?(code) && (MessageGuard.not_found.matches?(code) || code.includes?("!="))
          differs == negations.odd?
        end

        # A comparison or a call that is given the sender. `!e.origin` asks only whether there is one.
        private def asks_sender?(part : String) : Bool
          return false unless MessageGuard.judged.matches?(part)
          part.scan(MessageGuard.sender).any? { |m| events?(m) }
        end

        # The terms of [from, to) and the operator between them; none when both operators are in it, or a
        # `?`, whose two sides are told apart no further.
        private def terms(from : Int32, to : Int32) : {Array({Int32, Int32}), Char?}
          terms = [] of {Int32, Int32}
          operator = nil
          depth = 0
          start = i = from
          while i < to
            case char = @code[i].unsafe_chr
            when '(', '[', '{' then depth += 1
            when ')', ']', '}' then depth -= 1
            when '?'
              return {[] of {Int32, Int32}, nil} if depth == 0 && !(@code[i + 1]? === '.')
            when '&', '|'
              if depth == 0 && @code[i + 1]? === char
                return {[] of {Int32, Int32}, nil} if operator && operator != char
                operator = char
                terms << {start, i}
                start = (i += 1) + 1
              end
            end
            i += 1
          end
          terms << {start, to}
          {terms, operator}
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
          @code[i]? === '{' ? {block_end(i + 1) + 1, @to}.min : expression_end(i, commas: true)
        end

        # The `}` of the block `i` stands in, or the end of the handler.
        private def block_end(i : Int32) : Int32
          depth = 0
          while i < @to
            case @code[i]
            when '{'.ord then depth += 1
            when '}'.ord
              return i if depth == 0
              depth -= 1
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
