require "../../utf8"

module Gori
  module Probe
    module Passive
      # Which patterns of a table a text can match at all.
      #
      # The body tables (`Secrets.patterns`, `BodyLeaks.error_signatures`) hold some 150 patterns, and
      # nearly every one names a literal of its own (`_live_`, `Traceback (most recent call last):`)
      # that nearly no body has. PCRE looks for each of them in a pass of its own, fast as each pass
      # is. `read` makes one pass over the text and notes every run of four bytes it holds in a
      # Bloom filter; a pattern whose literal has a run the text has not is never started
      # (359 MB of captured bodies: 0.14 s against 0.58 s for the secrets alone).
      #
      # It only ever says "not in there" of a text that a pattern cannot match, so what a table reports
      # is the same with it and without. Letters count in either case, which is what a pattern with `/i`
      # asks for and lets few others past. (`/i` also takes `ſ` for an `s` and the Kelvin sign for a `k`.
      # No rule means those, and the sieve does not know them.)
      module TextSieve
        extend self

        # The bit that tells the cases of a letter apart, in each byte of a run. Of other characters it makes
        # a few alike (`[` and `{`), which only lets a pattern through.
        FOLD = 0x20202020_u32

        FOLD_WORD = 0x2020202020202020_u64

        # 2^19 bits in 64 KB. Over the scripts and pages of 60 sites a pattern got past a filter of this
        # size 26 times in 100, against 32 for runs of three bytes in half of it; 18 hold its literal.
        BITS  = 19
        BYTES = 1 << (BITS - 3)
        RUN   = 4
        # A script of a megabyte would fill half of that, so a text past `LONG` gets more room.
        LONG       = 256 * 1024
        LONG_BITS  = 21
        LONG_BYTES = 1 << (LONG_BITS - 3)

        # What a pattern needs of a text: of each entry one literal, given as the hashes of all its runs.
        # Empty when nothing can be told.
        alias Needs = Array(Array(Array(UInt32)))

        # One text's runs. The buffer is shared, so a sieve is good until the next `read`; from then on it
        # admits everything.
        struct Sieve
          def initialize(@bits : Bytes, @size : Int32, @read : UInt64)
          end

          # Is it still the last text that was read?
          def fresh? : Bool
            @read == TextSieve.reads
          end

          # Can a pattern with these needs match? One without any always may.
          def admits?(needs : Needs) : Bool
            return true unless fresh?
            shift = 32 - @size
            needs.all?(&.any?(&.all? { |hash| @bits.unsafe_fetch(hash >> (shift + 3)).bit((hash >> shift) & 7) == 1 }))
          end

          # `admits?` of one pattern, whose needs are read off it once. Also good for a view of the text
          # with blanks in place of some of it.
          def may?(pattern : Regex) : Bool
            admits?(TextSieve.needs_of(pattern))
          end
        end

        @@bits : Bytes = Bytes.new(BYTES)
        @@long_bits : Bytes? = nil
        class_getter reads : UInt64 = 0_u64
        @@needs = Hash(Regex, Needs).new.compare_by_identity

        # The needs of a pattern that is kept for good, as a `class_getter` keeps it. Of a literal with a
        # space in it only the words are asked for: a blank may have become one.
        def needs_of(pattern : Regex) : Needs
          @@needs[pattern] ||= literals(pattern).compact_map do |need|
            words = need.map { |literal| words(literal) }
            words.map(&.flat_map { |word| runs(word) }.uniq!) unless words.any?(&.empty?)
          end
        end

        private def words(literal : Bytes) : Array(Bytes)
          String.new(literal).split(' ').map(&.to_slice).select(&.size.>=(RUN))
        end

        def read(text : String) : Sieve
          @@reads &+= 1
          if text.bytesize > LONG
            bits = @@long_bits ||= Bytes.new(LONG_BYTES)
            mark(text, bits, 32 - LONG_BITS)
            Sieve.new(bits, LONG_BITS, @@reads)
          else
            mark(text, @@bits, 32 - BITS)
            Sieve.new(@@bits, BITS, @@reads)
          end
        end

        private def mark(text : String, bits : Bytes, shift : Int32) : Nil
          bits.fill(0_u8)
          marks, bytes, size = bits.to_unsafe, text.to_unsafe, text.bytesize
          i = 0
          # Eight bytes are loaded for the seven that four runs span: behind the last stands the String's
          # own NUL.
          while i < size - 6
            word = (bytes + i).as(UInt64*).value | FOLD_WORD
            {% for at in [0, 8, 16, 24] %}
              bit = hash_of((word >> {{ at }}).to_u32!) >> shift
              marks[bit >> 3] |= 1_u8 << (bit & 7)
            {% end %}
            i += 4
          end
          while i <= size - RUN
            bit = hash_of((bytes + i).as(UInt32*).value | FOLD) >> shift
            marks[bit >> 3] |= 1_u8 << (bit & 7)
            i += 1
          end
        end

        def needs(pattern : Regex) : Needs
          literals(pattern).map(&.map { |literal| runs(literal) })
        end

        # The literals themselves: one of each entry stands in whatever `pattern` matches.
        def literals(pattern : Regex) : Array(Array(Bytes))
          Reader.new(pattern).required
        end

        private def runs(literal : Bytes) : Array(UInt32)
          (0..literal.size - RUN).map { |i| hash_of(IO::ByteFormat::LittleEndian.decode(UInt32, literal[i, RUN]) | FOLD) }.uniq!
        end

        private def hash_of(word : UInt32) : UInt32
          word &* 0x9E3779B1_u32
        end

        # Reads the literals off a pattern's source: of a sequence every piece that is always there, of an
        # alternation the best of each branch. It knows the syntax the tables use, and gives up (`Unknown`)
        # on anything else, which only leaves the pattern to PCRE.
        private class Reader
          class Unknown < Exception
          end

          MIN  = RUN                # bytes of a literal worth asking for
          alias Need = Array(Bytes) # one of these
          NONE = [] of Need

          def initialize(pattern : Regex)
            @src = pattern.source.as(String).to_slice
            @spaced = pattern.options.extended?.as(Bool)
            @folded = pattern.options.ignore_case?.as(Bool)
            @i = 0
          end

          # The longest first, which few texts have.
          def required : Array(Need)
            needs = alternation
            @i == @src.size ? needs.sort_by! { |need| -need.min_of(&.size) } : NONE
          rescue Unknown
            NONE
          end

          # Up to the `)` that closes it, or the end.
          private def alternation : Array(Need)
            needs = sequence
            return needs unless peek == '|'
            branches = [needs]
            while peek == '|'
              @i += 1
              branches << sequence
            end
            return NONE if branches.any?(&.empty?)
            [branches.flat_map(&.max_by { |need| {need.min_of(&.size), -need.size} })]
          end

          private def sequence : Array(Need)
            needs = [] of Need
            run = IO::Memory.new
            while (ch = peek) && ch != '|' && ch != ')'
              if @spaced && ch.ascii_whitespace?
                skip_space
                next
              end
              if char = literal
                least = repeat
                run.write(char) unless least == 0
                next if least.nil?
                take(run, needs)
              else
                take(run, needs)
                within = piece(ch)
                needs.concat(within) unless repeat == 0
              end
            end
            take(run, needs)
            needs
          end

          # A repeat or a piece ends a run: `ab+c` holds "ab", and "abc" only sometimes.
          private def take(run : IO::Memory, needs : Array(Need)) : Nil
            needs << [run.to_slice.dup] unless run.size < MIN
            run.clear
          end

          private def peek : Char?
            @src[@i]?.try(&.unsafe_chr)
          end

          # The character here when it stands for itself, read past; nil for anything else, left where it is.
          private def literal : Bytes?
            case @src[@i].unsafe_chr
            when '\\'
              escaped = @src[@i + 1]? || raise Unknown.new
              return if escaped.unsafe_chr.ascii_alphanumeric?
              raise Unknown.new unless escaped < 0x80
              @i += 1
            when '(', '[', '.', '^', '$', '*', '+', '?' then return
            when '#'                                    then raise Unknown.new if @spaced
            end
            char = @src[@i, width(@src[@i])]
            # Its cases are not told apart by one bit.
            raise Unknown.new if @folded && char.size > 1
            @i += char.size
            char
          end

          # How many bytes the character takes that opens with this one.
          private def width(lead : UInt8) : Int32
            lead < 0x80 ? 1 : (lead < 0xE0 ? 2 : (lead < 0xF0 ? 3 : 4))
          end

          # Read past the repeat behind what was just read, if there is one: the least it asks for.
          private def repeat : Int32?
            least = case peek
                    when '?', '*' then 0
                    when '+'      then 1
                    when '{'      then counted
                    end
            return if least.nil?
            @i += 1
            @i += 1 if peek.in?('?', '+') # lazy, possessive
            least
          end

          # The `n` of `{n}`, `{n,}` or `{n,m}`, left at its `}`. Any other `{` is one, except that newer
          # PCRE2 allows spaces in there.
          private def counted : Int32?
            from = @i + 1
            stop = from
            while @src[stop]?.try { |byte| byte.unsafe_chr.ascii_number? || byte == ','.ord }
              stop += 1
            end
            raise Unknown.new if @src[stop]?.try(&.unsafe_chr.in?(' ', '\t'))
            return unless stop > from && @src[stop]? == '}'.ord
            @i = stop
            String.new(@src[from, stop - from]).partition(',')[0].to_i? || 0
          end

          # In `x` mode a repeat may stand behind the space too, for what is in front of it.
          private def skip_space : Nil
            while peek.try(&.ascii_whitespace?)
              @i += 1
            end
            raise Unknown.new if peek.in?('?', '*', '+', '{')
          end

          # Anything but a literal, read past.
          private def piece(ch : Char) : Array(Need)
            return group if ch == '('
            case ch
            when '['           then char_class
            when '\\'          then escape
            when '.', '^', '$' then @i += 1
            else                    raise Unknown.new
            end
            NONE
          end

          # A class, an assertion or a control character. A back reference takes its digits along.
          private def escape : Nil
            what = @src[@i + 1].unsafe_chr
            raise Unknown.new unless what.in?('d', 'D', 'w', 'W', 's', 'S', 'b', 'B', 'A', 'z', 'Z', 'K', 'n', 'r', 't') || what.ascii_number?
            @i += 2
            while what.ascii_number? && peek.try(&.ascii_number?)
              @i += 1
            end
          end

          private def char_class : Nil
            @i += 1
            @i += 1 if peek == '^'
            @i += 1 if peek == ']'
            until peek == ']'
              behind = @src[@i + 1]?.try(&.unsafe_chr)
              raise Unknown.new if peek.nil? || (peek == '[' && behind == ':') || (peek == '\\' && behind.in?('Q', 'c'))
              @i += peek == '\\' ? 2 : 1
            end
            @i += 1
          end

          private def group : Array(Need)
            spaced, folded = @spaced, @folded
            @i += 1
            needs = opening ? alternation : skip
            raise Unknown.new unless peek == ')'
            @i += 1
            @spaced, @folded = spaced, folded
            needs
          end

          # Read past what stands behind the `(`: does the group say what the text holds? A negative
          # assertion and a condition do not.
          private def opening : Bool
            raise Unknown.new if peek == '*'
            return true unless peek == '?'
            {"?!", "?<!", "?("}.each { |sign| return false if sign?(sign) }
            {"?:", "?|", "?>", "?=", "?<="}.each { |sign| return true if sign?(sign) }
            sign?("?<") ? name : flags
            true
          end

          private def name : Nil
            while peek.try { |ch| ch.ascii_alphanumeric? || ch == '_' }
              @i += 1
            end
            raise Unknown.new unless peek == '>'
            @i += 1
          end

          # Up to the `)` of a group that says nothing.
          private def skip : Array(Need)
            depth = @src[@i - 1] == '('.ord ? 1 : 0
            until depth == 0 && peek == ')'
              case peek
              when nil then raise Unknown.new
              when '#' then raise Unknown.new if @spaced
              when '('
                raise Unknown.new if @src[@i + 1]? == '*'.ord
                depth += 1
              when ')'  then depth -= 1
              when '\\' then @i += 1
              when '['
                char_class
                next
              end
              @i += 1
            end
            NONE
          end

          private def sign?(sign : String) : Bool
            return false unless @src[@i, {sign.bytesize, @src.size - @i}.min] == sign.to_slice
            @i += sign.bytesize
            true
          end

          # `?i:` or `?-imsx:`. Options for the rest of a pattern are not known.
          private def flags : Nil
            on = true
            while flag = @src[@i += 1]?.try(&.unsafe_chr)
              case flag
              when '-'      then on = false
              when 'i'      then @folded = on
              when 'x'      then @spaced = on
              when 'm', 's' then nil
              when ':'
                @i += 1
                return
              else break
              end
            end
            raise Unknown.new
          end
        end
      end
    end
  end
end
