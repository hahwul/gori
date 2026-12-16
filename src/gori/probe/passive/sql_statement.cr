require "../../ascii_bytes"

module Gori
  module Probe
    module Passive
      # Reads whether a parameter value is one SQL statement, for `SqlInParam`. A hand lexer and
      # a small recursive reading over its tokens, so every step is linear in the value: the
      # regex this replaced backtracked through adjacent optional whitespace runs and held the
      # fiber 1.4 s on `select * from a` padded with 2000 spaces.
      module SqlStatement
        enum Kind
          Word # an identifier or keyword
          Name # a quoted identifier: "x", `x` or [x]
          Str  # a string literal
          Num
          Punct # any other single byte
        end

        # `spaced`: whitespace or a comment came before it. `blank`: a blank line did.
        record Token, kind : Kind, from : Int32, to : Int32, spaced : Bool, blank : Bool

        # What `SqlInParam` decides with. `marked`: the statement carries something no English
        # sentence does. `prose`: sentence text follows it. `determiner`: its table is `the`,
        # `my`, … so it is a sentence that only looks like one.
        record Statement, keyword : String, marked : Bool, prose : Bool, determiner : Bool

        DETERMINERS = Set{"the", "a", "an", "your", "my", "this", "that", "these", "those", "our"}

        # Words that keep SQL from reading as three ordinary words in a row.
        KEYWORDS = Set{"select", "from", "where", "and", "or", "not", "in", "is", "null", "like",
                       "ilike", "between", "join", "inner", "left", "right", "outer", "full",
                       "cross", "natural", "on", "using", "as", "order", "group", "by", "having",
                       "limit", "offset", "fetch", "first", "next", "rows", "row", "only", "union",
                       "all", "distinct", "top", "with", "nolock", "asc", "desc", "case", "when",
                       "then", "else", "end", "exists", "insert", "into", "values", "update", "set",
                       "delete", "returning", "format", "json", "interval", "true", "false", "over",
                       "partition", "window", "collate", "escape", "any", "some", "recursive",
                       "default", "ignore", "replace", "lateral", "filter", "within", "nulls", "last",
                       "cast", "date", "time", "timestamp", "count", "sum", "avg", "min", "max"}

        # Clause marks after the table. A keyword, an optional word, then the word it needs:
        # `IS [NOT] NULL`, `UNION [ALL] SELECT`, `ORDER BY`, `GROUP BY`.
        PAIRS = {"is" => {"not", "null"}, "union" => {"all", "select"}, "order" => {"", "by"}, "group" => {"", "by"}}
        # A keyword and the kinds of token that may follow it: `BETWEEN 1`, `LIKE 'x%'` or
        # `LIKE ?`, `LIMIT 10`. `IN (` is the one that needs a particular byte.
        OPERANDS = {"between" => {Kind::Num, Kind::Str}, "like" => {Kind::Str, Kind::Punct},
                    "ilike" => {Kind::Str, Kind::Punct}, "limit" => {Kind::Num, Kind::Num}}

        def self.parse(value : String) : Statement?
          bytes = value.to_slice
          Reader.new(bytes, lex(bytes)).statement
        end

        def self.lex(b : Bytes) : Array(Token)
          tokens = [] of Token
          i = 0
          spaced = false
          newlines = 0
          while i < b.size
            c = b[i]
            if AsciiBytes.whitespace?(c)
              newlines += 1 if c == '\n'.ord
              spaced = true
              i += 1
            elsif comment = comment_end(b, i)
              spaced = true
              i = comment
            else
              kind, finish = token_at(b, i)
              tokens << Token.new(kind, i, finish, spaced, newlines >= 2)
              spaced = false
              newlines = 0
              i = finish
            end
          end
          tokens
        end

        private def self.comment_end(b : Bytes, i : Int32) : Int32?
          return unless i + 1 < b.size
          if b[i] == '-'.ord && b[i + 1] == '-'.ord
            b.index('\n'.ord.to_u8, i) || b.size
          elsif b[i] == '/'.ord && b[i + 1] == '*'.ord
            (close = AsciiBytes.index(b, "*/".to_slice, i + 2)) ? close + 2 : b.size
          end
        end

        private def self.token_at(b : Bytes, i : Int32) : {Kind, Int32}
          c = b[i]
          if word_byte?(c) && !c.unsafe_chr.ascii_number?
            {Kind::Word, scan(b, i) { |x| word_byte?(x) }}
          elsif c.unsafe_chr.ascii_number?
            {Kind::Num, scan(b, i) { |x| x.unsafe_chr.ascii_number? || x == '.'.ord }}
          elsif c == '\''.ord
            {Kind::Str, string_end(b, i)}
          elsif c == '"'.ord || c == '`'.ord || c == '['.ord
            close = c == '['.ord ? ']'.ord.to_u8 : c
            {Kind::Name, (b.index(close, i + 1).try(&.+(1))) || b.size}
          else
            {Kind::Punct, i + 1}
          end
        end

        private def self.word_byte?(c : UInt8) : Bool
          c.unsafe_chr.ascii_alphanumeric? || c == '_'.ord || c == '$'.ord || c >= 0x80
        end

        private def self.scan(b : Bytes, i : Int32, & : UInt8 -> Bool) : Int32
          i += 1
          while i < b.size && yield b[i]
            i += 1
          end
          i
        end

        # A `'…'` literal, where `''` is an escaped quote; an unterminated one runs to the end.
        private def self.string_end(b : Bytes, i : Int32) : Int32
          i += 1
          while i < b.size
            if b[i] == '\''.ord
              return i + 1 unless i + 1 < b.size && b[i + 1] == '\''.ord
              i += 2
            else
              i += 1
            end
          end
          i
        end

        # One reading of the token list. Every method moves forward over it, so the whole read
        # is linear in the tokens.
        private class Reader
          @words = {} of Int32 => String?

          def initialize(@b : Bytes, @t : Array(Token))
          end

          def statement : Statement?
            i = punct?(0, '(') ? 1 : 0
            case word(i)
            when "select" then select_at(i + 1)
            when "delete" then delete_at(i + 1)
            when "insert" then insert_at(i + 1)
            when "update" then update_at(i + 1)
            when "with"   then with_at(i + 1)
            end
          end

          # SELECT [DISTINCT|ALL] [TOP n] <list> FROM <table or (subquery)> <anything>
          private def select_at(i : Int32) : Statement?
            i += 1 if {"distinct", "all"}.includes?(word(i))
            i = after_top(i)
            return unless (from = top_level_from(i)) && from > i
            list_marked = (i...from).any? { |k| list_mark?(k) }
            return unless table = table_at(from + 1)
            stop, table_marked, determiner = table
            marked = list_marked || table_marked || tail_marked?(stop)
            Statement.new("SELECT", marked, prose?(stop), determiner)
          end

          # DELETE FROM <table> <anything>
          private def delete_at(i : Int32) : Statement?
            return unless word(i) == "from"
            return unless table = name_at(i + 1)
            stop, table_marked, determiner = table
            Statement.new("DELETE", table_marked || tail_marked?(stop), prose?(stop), determiner)
          end

          # INSERT [IGNORE | OR x] INTO <table> [(cols)] VALUES ( | SELECT | SET c = | DEFAULT VALUES
          private def insert_at(i : Int32) : Statement?
            i += 1 if word(i) == "ignore"
            i += 2 if word(i) == "or"
            return unless word(i) == "into"
            return unless table = name_at(i + 1)
            stop, _, determiner = table
            stop = (matching_paren(stop) || return) + 1 if punct?(stop, '(')
            return unless values_head?(stop)
            Statement.new("INSERT", true, prose?(stop), determiner)
          end

          # UPDATE <table> [[AS] alias] SET <column> =
          private def update_at(i : Int32) : Statement?
            return unless table = name_at(i)
            stop, _, determiner = table
            stop += 1 if word(stop) == "as"
            stop += 1 if word(stop) != "set" && @t[stop]?.try(&.kind.word?)
            return unless word(stop) == "set" && (column = name_at(stop + 1)) && punct?(column[0], '=')
            Statement.new("UPDATE", true, prose?(stop), determiner)
          end

          # WITH [RECURSIVE] <name> [(cols)] AS ( SELECT
          private def with_at(i : Int32) : Statement?
            i += 1 if word(i) == "recursive"
            return unless name = name_at(i)
            i = name[0]
            i = (matching_paren(i) || return) + 1 if punct?(i, '(')
            return unless word(i) == "as" && punct?(i + 1, '(') && word(i + 2) == "select"
            Statement.new("WITH", true, prose?(i), false)
          end

          private def after_top(i : Int32) : Int32
            return i unless word(i) == "top"
            return (matching_paren(i + 1) || i) + 1 if punct?(i + 1, '(')
            @t[i + 1]?.try(&.kind.num?) ? i + 2 : i
          end

          private def values_head?(i : Int32) : Bool
            case word(i)
            when "values"  then punct?(i + 1, '(')
            when "select"  then true
            when "default" then word(i + 1) == "values"
            when "set"     then !!((column = name_at(i + 1)) && punct?(column[0], '='))
            else                false
            end
          end

          # The FROM that ends the select list: the first one outside parentheses.
          private def top_level_from(i : Int32) : Int32?
            depth = 0
            (i...@t.size).each do |k|
              if punct?(k, '(')
                depth += 1
              elsif punct?(k, ')')
                depth -= 1
                return if depth < 0
              elsif depth == 0 && word(k) == "from"
                return k
              end
            end
            nil
          end

          private def matching_paren(open : Int32) : Int32?
            depth = 0
            (open...@t.size).each do |k|
              depth += 1 if punct?(k, '(')
              depth -= 1 if punct?(k, ')')
              return k if depth == 0
            end
            nil
          end

          # {index after it, marked, determiner} for a table name or a parenthesised subquery.
          private def table_at(i : Int32) : {Int32, Bool, Bool}?
            return name_at(i) unless punct?(i, '(')
            close = matching_paren(i) || return
            {close + 1, true, false}
          end

          # A dotted name of words and quoted identifiers. Marked when qualified, quoted or
          # underscored, since an English word is none of those.
          private def name_at(i : Int32) : {Int32, Bool, Bool}?
            return unless ident?(i)
            start = i
            marked = false
            loop do
              tok = @t[i]
              marked ||= tok.kind.name? || @b[tok.from, tok.to - tok.from].includes?('_'.ord.to_u8)
              i += 1
              break unless punct?(i, '.') && ident?(i + 1)
              marked = true
              i += 1
            end
            determiner = i == start + 1 && DETERMINERS.includes?(word(start))
            {i, marked, determiner}
          end

          private def ident?(i : Int32) : Bool
            tok = @t[i]? || return false
            tok.kind.word? || tok.kind.name?
          end

          private def list_mark?(k : Int32) : Bool
            tok = @t[k]
            case tok.kind
            when .str?, .name? then true
            when .punct?       then {'*', ',', '(', '.'}.any? { |ch| punct?(k, ch) }
            when .word?        then @b[tok.from, tok.to - tok.from].includes?('_'.ord.to_u8)
            else                    false
            end
          end

          # After the table: a comparison, `IS [NOT] NULL`, `IN (`, `BETWEEN` a value, `LIKE` a
          # literal or placeholder, `ORDER`/`GROUP BY`, `LIMIT n`, `UNION SELECT`, or a closing `;`.
          private def tail_marked?(i : Int32) : Bool
            (i...@t.size).any? do |k|
              {'=', '<', '>'}.any? { |ch| punct?(k, ch) } || clause_mark?(k) ||
                (punct?(k, ';') && k == @t.size - 1)
            end
          end

          private def clause_mark?(k : Int32) : Bool
            w = word(k) || return false
            if pair = PAIRS[w]?
              optional, required = pair
              after = word(k + 1) == optional ? k + 2 : k + 1
              word(after) == required
            elsif kinds = OPERANDS[w]?
              !!@t[k + 1]?.try { |x| kinds.includes?(x.kind) }
            else
              w == "in" && punct?(k + 1, '(')
            end
          end

          # Sentence text after the statement: three ordinary words in a row, a word after a
          # blank line, or a question mark against a word (`slow?`; a bind `?` stands apart).
          private def prose?(i : Int32) : Bool
            run = 0
            (i...@t.size).each do |k|
              tok = @t[k]
              if tok.kind.word?
                keyword = KEYWORDS.includes?(word(k))
                return true if tok.blank && !keyword
                run = keyword ? 0 : run + 1
                return true if run >= 3
              else
                run = 0
                return true if punct?(k, '?') && !tok.spaced && @t[k - 1]?.try(&.kind.word?)
              end
            end
            false
          end

          private def punct?(k : Int32, ch : Char) : Bool
            tok = @t[k]? || return false
            tok.kind.punct? && @b[tok.from] == ch.ord
          end

          # The token as a lowercase word, or nil: not a word, non-ASCII, or too long to be a
          # keyword. Memoised, since the readers above ask about the same token more than once.
          private def word(k : Int32) : String?
            return @words[k] if @words.has_key?(k)
            tok = @t[k]?
            @words[k] = if tok && tok.kind.word? && tok.to - tok.from <= 16 &&
                           AsciiBytes.ascii_only?(@b[tok.from, tok.to - tok.from])
                          String.new(@b[tok.from, tok.to - tok.from]).downcase
                        end
          end
        end
      end
    end
  end
end
