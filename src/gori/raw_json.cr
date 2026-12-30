require "json"

module Gori
  # JSON read WITHOUT converting its numbers. `JSON.parse` turns every number into an Int64 or
  # a Float64 and raises on one that fits neither — an unsigned 64-bit id
  # (`18446744073709551615`), an exponent past Float64 (`1.5e400`) — so a single such number
  # anywhere made the whole document unreadable: a JWT segment lost every claim and a re-sign
  # that started over from `{}` dropped them (#1169), and a captured response body read as "not
  # JSON" to every tool asking it for one unrelated field (#1200). The pull parser keeps a
  # number as the digits it arrived as, and walks an object member by member, so this also
  # keeps a duplicated key (`{"sub":"a","sub":"admin"}`, a parser-differential probe) instead of
  # folding it away.
  #
  # Two kinds of reader: `reformat`/`members`/`object` hand back JSON TEXT, numbers verbatim,
  # and are safe to re-emit; `parse`/`claims`/`member` hand back `JSON::Any` for READING, where
  # a number `JSON::Any` cannot hold is carried as its literal text, a String. Never serialize
  # the second kind back out — that turns such a number into a string.
  module RawJson
    extend self

    # The whole document as `JSON.parse` would give it, except that a number past
    # Int64/Float64 is carried as its literal text (a String) instead of failing the document,
    # so every OTHER value stays readable. The last occurrence of a duplicated key wins, as with
    # `JSON.parse`. Raises JSON::ParseException when `json` is not exactly one JSON value. For
    # reading only — see the module comment.
    def parse(json : String) : JSON::Any
      json = tolerant(json)
      pull = JSON::PullParser.new(json)
      value = read_any(pull)
      finish(pull, json)
      value
    end

    # `parse` for a reader that asks a node's TYPE — `as_s?` meaning "is this a JSON string?".
    # In `parse`'s tree a number past Int64/Float64 is carried as its text, a String, so it
    # passes for one: `a[18446744073709551615]` read as a SockJS message the wire never sent.
    # Here such a number is read as the nearest Float64 (±Infinity past the range), so a String
    # node is always a JSON string and a number stays a number. For a document's SHAPE only:
    # its digits are not kept, so a number anyone is shown is taken from the raw text
    # (`members`/`elements`, `JsonPath.raw_at`). Raises JSON::ParseException as `parse` does.
    def parse_typed(json : String) : JSON::Any
      json = tolerant(json)
      pull = JSON::PullParser.new(json)
      value = read_any(pull, typed: true)
      finish(pull, json)
      value
    end

    # `json` with every UNPAIRED surrogate escape (`"\ud83d"` alone, what `JSON.stringify` emits
    # for a cut emoji) respelled `�`, for the stdlib lexer, which raises on one although
    # the grammar allows it. `valid?` accepts such a body, so every reader here that goes through
    # the pull parser must too, or the body reads as JSON and then yields nothing. A paired
    # escape and an escaped backslash (`\\ud83d`, literal text) are left alone. Returns `json`
    # itself when it has no `\u` at all.
    def tolerant(json : String) : String
      bytes = json.to_slice
      return json unless escape_u?(bytes)
      fixes = unpaired_surrogate_escapes(bytes)
      return json if fixes.empty?
      String.build(json.bytesize) do |io|
        pos = 0
        fixes.each do |at|
          io.write(bytes[pos, at - pos])
          io << "\\ufffd"
          pos = at + 6
        end
        io.write(bytes[pos..])
      end
    end

    # `json.includes?("\\u")`, by memchr: `String#includes?` was ~1 ms of a 1 MB body's parse.
    private def escape_u?(bytes : Bytes) : Bool
      i = 0
      while j = bytes.index(0x5c_u8, i)
        return true if bytes[j + 1]? == 0x75_u8
        i = j + 1
      end
      false
    end

    # Byte offsets of every `\uXXXX` naming a surrogate that is not half of a high+low pair.
    # Every other escape is stepped over whole, so an escaped backslash never opens one.
    private def unpaired_surrogate_escapes(bytes : Bytes) : Array(Int32)
      fixes = [] of Int32
      i = 0
      while i < bytes.size
        unless bytes[i] == '\\'.ord
          i += 1
          next
        end
        cp = bytes[i + 1]? == 'u'.ord ? hex4(bytes, i + 2) : nil
        unless cp && 0xd800 <= cp <= 0xdfff
          i += 2
          next
        end
        low = bytes[i + 6]? == '\\'.ord && bytes[i + 7]? == 'u'.ord ? hex4(bytes, i + 8) : nil
        if cp <= 0xdbff && low && 0xdc00 <= low <= 0xdfff
          i += 12
        else
          fixes << i
          i += 6
        end
      end
      fixes
    end

    private def hex4(bytes : Bytes, at : Int32) : Int32?
      return nil if at + 4 > bytes.size
      bytes[at, 4].reduce(0) do |acc, b|
        d = b.unsafe_chr.to_i?(16) || return nil
        acc * 16 + d
      end
    end

    # Whether `json` is exactly one JSON value, numbers of any magnitude included — the
    # question `JSON.parse` answers "no" to for `{"id":18446744073709551615}`. The `reindent`
    # lexer in check-only mode: it builds nothing, and it accepts an unpaired surrogate escape
    # (`"\ud83d"`, RFC 8259 grammar, what `JSON.stringify` emits for a cut emoji) that the
    # stdlib lexer raises on — so such a body is still JSON to every tool that asks. A caller
    # that then DECODES a string must survive that one shape (`JsonSpans.decode_string`).
    #
    # It also answers without raising. A reader offered one remote-chosen record after another
    # (an SSE event, a WebSocket frame) asks this before it parses: a raise costs tens of
    # microseconds, and 100,000 broken records were seconds of a stopped scheduler.
    def valid?(json : String) : Bool
      !Reindenter.new(json.to_slice, "", nil, check_only: true).run.nil?
    end

    # `json` re-emitted — pretty when `indent` is given, compact otherwise — with every number
    # as its literal text and every member in order. Raises JSON::ParseException when `json`
    # is not exactly one JSON value.
    def reformat(json : String, indent : String? = nil) : String
      pull = JSON::PullParser.new(json)
      text = JSON.build(indent) { |j| pull.read_raw(j) }
      finish(pull, json)
      text
    end

    # `json` pretty-printed to be READ, or compact when the indentation would pass
    # `DISPLAY_CAP`. Indentation costs every element its depth, so a target's 1 KB compressed
    # cookie came out as 383 MB of spaces, built on the thread the proxy runs on. Raises as
    # `reformat` does.
    def display(json : String) : String
      pull = JSON::PullParser.new(json)
      io = DisplayBuffer.new
      JSON.build(io, "  ") { |j| pull.read_raw(j) }
      finish(pull, json)
      io.to_s
    rescue DisplayBuffer::Full
      reformat(json)
    end

    DISPLAY_CAP = 4 * 1024 * 1024

    private class DisplayBuffer < IO
      class Full < Exception
      end

      @text = IO::Memory.new

      def read(slice : Bytes) : NoReturn
        raise IO::Error.new("write-only")
      end

      def write(slice : Bytes) : Nil
        raise Full.new if @text.size + slice.size > DISPLAY_CAP
        @text.write(slice)
      end

      def to_s : String
        @text.to_s
      end
    end

    # Re-indent a JSON document by changing whitespace only. Strings (including their escape
    # spellings), numbers, duplicate members and invalid UTF-8 bytes inside strings are copied
    # directly from the source. Invalid JSON and output past `max_output_bytes` return nil.
    # Unlike `reformat`, this is safe for a request editor's write-back path (P7).
    def reindent(json : String | Bytes, indent : String = "  ", max_output_bytes : Int32? = nil) : String?
      Reindenter.new(json.to_slice, indent, max_output_bytes).run
    end

    # A streaming JSON lexer/parser that also writes the pretty whitespace. It does not build a
    # value tree or decode strings/numbers, so parser differentials stay available to the user.
    private class Reindenter
      # Keep object and array states disjoint so the top state also
      # identifies the current container. One byte per nesting level.
      OBJECT_KEY_OR_END = 0_u8
      OBJECT_KEY        = 1_u8
      OBJECT_COLON      = 2_u8
      OBJECT_VALUE      = 3_u8
      OBJECT_END        = 4_u8

      ARRAY_VALUE_OR_END = 5_u8
      ARRAY_VALUE        = 6_u8
      ARRAY_END          = 7_u8
      MAX_DEPTH          =  256
      # `valid?`'s cap: the stdlib pull parser's default `max_nesting`, which it answered before.
      CHECK_MAX_DEPTH = 512

      @source : Bytes
      @indent : Bytes
      @out : String::Builder
      @max_output_bytes : Int32?
      @states : Array(UInt8)
      @index : Int32
      @root_done : Bool
      @overflow : Bool
      @check_only : Bool

      # `check_only`: validate without writing anything; `run` then returns "" for valid input.
      def initialize(@source : Bytes, indent : String, @max_output_bytes : Int32?, @check_only : Bool = false)
        @indent = indent.to_slice
        @default_indent = indent == "  "
        # This buffer is handed off once at the end of a valid document.
        @out = String::Builder.new
        @states = [] of UInt8
        @index = 0
        @root_done = false
        @overflow = false
      end

      def run : String?
        first = skip_space(0)
        return nil if first >= @source.size
        return nil unless append_slice(0, first)
        @index = first

        loop do
          return finish_document if @states.empty? && @root_done
          return nil unless step
          return nil if @overflow
        end
      end

      private def step : Bool
        @index = skip_space(@index)
        return false if @index >= @source.size
        return value if @states.empty?

        @states[-1] <= OBJECT_END ? object_step : array_step
      end

      private def finish_document : String?
        tail = skip_space(@index)
        return nil unless tail == @source.size
        return "" if @check_only
        return nil unless append_slice(@index, @source.size)
        return nil if @overflow
        @out.to_s
      end

      private def object_step : Bool
        depth = @states.size
        case @states[-1]
        when OBJECT_KEY_OR_END then object_key_or_end(depth)
        when OBJECT_KEY
          return false unless byte?('"')
          object_key
        when OBJECT_COLON
          return false unless byte?(':')
          append_byte(0x3a_u8)
          append_byte(0x20_u8)
          @index += 1
          @states[-1] = OBJECT_VALUE
          true
        when OBJECT_VALUE
          value
        when OBJECT_END then object_end(depth)
        else
          false
        end
      end

      private def object_key_or_end(depth : Int32) : Bool
        if byte?('}')
          append_byte(0x7d_u8)
          @index += 1
          close_container
        elsif byte?('"')
          return false unless newline_indent(depth)
          object_key
        else
          false
        end
      end

      private def object_end(depth : Int32) : Bool
        if byte?(',')
          append_byte(0x2c_u8)
          @index += 1
          return false unless newline_indent(depth)
          @states[-1] = OBJECT_KEY
          true
        elsif byte?('}')
          return false unless newline_indent(depth - 1)
          append_byte(0x7d_u8)
          @index += 1
          close_container
        else
          false
        end
      end

      private def object_key : Bool
        ending = string_end(@index) || return false
        append_slice(@index, ending)
        @index = ending
        @states[-1] = OBJECT_COLON
        !@overflow
      end

      private def array_step : Bool
        depth = @states.size
        case @states[-1]
        when ARRAY_VALUE_OR_END
          if byte?(']')
            append_byte(0x5d_u8)
            @index += 1
            close_container
          else
            return false unless newline_indent(depth)
            value
          end
        when ARRAY_VALUE
          value
        when ARRAY_END
          if byte?(',')
            append_byte(0x2c_u8)
            @index += 1
            return false unless newline_indent(depth)
            @states[-1] = ARRAY_VALUE
            true
          elsif byte?(']')
            return false unless newline_indent(depth - 1)
            append_byte(0x5d_u8)
            @index += 1
            close_container
          else
            false
          end
        else
          false
        end
      end

      # Emit one value and mark its parent complete before pushing a nested container. The
      # parent's end/comma state then remains parked underneath the child until it closes.
      private def value : Bool
        return false if @index >= @source.size
        case @source[@index]
        when 0x7b_u8 then container_value(OBJECT_KEY_OR_END, 0x7d_u8)
        when 0x5b_u8 then container_value(ARRAY_VALUE_OR_END, 0x5d_u8)
        when 0x22_u8 then string_value
        when 0x74_u8 then literal_value("true")
        when 0x66_u8 then literal_value("false")
        when 0x6e_u8 then literal_value("null")
        else              number_value
        end
      end

      private def container_value(initial_state : UInt8, closing : UInt8) : Bool
        append_byte(@source[@index])
        @index += 1
        @index = skip_space(@index)
        if @index < @source.size && @source[@index] == closing
          append_byte(closing)
          @index += 1
          complete_parent
          return !@overflow
        end
        return false if @states.size >= (@check_only ? CHECK_MAX_DEPTH : MAX_DEPTH)
        complete_parent
        @states << initial_state
        !@overflow
      end

      private def string_value : Bool
        ending = string_end(@index) || return false
        return false unless append_slice(@index, ending)
        @index = ending
        complete_parent
        !@overflow
      end

      private def literal_value(word : String) : Bool
        return false unless literal(word)
        complete_parent
        !@overflow
      end

      private def number_value : Bool
        ending = number_end(@index) || return false
        return false unless append_slice(@index, ending)
        @index = ending
        complete_parent
        !@overflow
      end

      private def complete_parent : Nil
        if @states.empty?
          @root_done = true
        elsif @states[-1] == OBJECT_VALUE
          @states[-1] = OBJECT_END
        else
          @states[-1] = ARRAY_END
        end
      end

      private def close_container : Bool
        @states.pop
        !@overflow
      end

      private def literal(word : String) : Bool
        bytes = word.to_slice
        return false if @index + bytes.size > @source.size
        bytes.each_with_index do |b, i|
          return false unless @source[@index + i] == b
        end
        append_slice(@index, @index + bytes.size)
        @index += bytes.size
        !@overflow
      end

      # Returns the end of a JSON string token. Raw bytes >= 0x20 are deliberately not decoded
      # or UTF-8 validated; the captured bytes inside the string are the operator's payload.
      private def string_end(start : Int32) : Int32?
        return nil unless start < @source.size && @source[start] == 0x22_u8
        i = start + 1
        while i < @source.size
          b = @source[i]
          if b == 0x22_u8
            return i + 1
          elsif b == 0x5c_u8
            i += 1
            return nil if i >= @source.size
            escaped = @source[i]
            case escaped
            when 0x22_u8, 0x5c_u8, 0x2f_u8, 0x62_u8, 0x66_u8, 0x6e_u8, 0x72_u8, 0x74_u8
              i += 1
            when 0x75_u8 # \uXXXX; retain even an unpaired surrogate exactly as typed
              return nil if i + 4 >= @source.size
              4.times do |n|
                return nil unless hex?(@source[i + 1 + n])
              end
              i += 5
            else
              return nil
            end
          elsif b < 0x20_u8
            return nil
          else
            i += 1
          end
        end
        nil
      end

      # JSON number grammar, kept as source digits. A suffix such as `01` or `1x` is left for
      # the enclosing state to reject rather than being folded into this token.
      private def number_end(start : Int32) : Int32?
        integer_end = integer_end(start) || return nil
        fraction_end = fraction_end(integer_end) || return nil
        exponent_end(fraction_end)
      end

      private def integer_end(start : Int32) : Int32?
        i = start
        i += 1 if @source[i] == 0x2d_u8 # -
        return nil if i >= @source.size
        if @source[i] == 0x30_u8
          i += 1
        elsif digit_nonzero?(@source[i])
          while i < @source.size && digit?(@source[i])
            i += 1
          end
        else
          return nil
        end
        i
      end

      private def fraction_end(at : Int32) : Int32?
        return at if at >= @source.size || @source[at] != 0x2e_u8 # .
        i = at + 1
        return nil if i >= @source.size || !digit?(@source[i])
        while i < @source.size && digit?(@source[i])
          i += 1
        end
        i
      end

      private def exponent_end(at : Int32) : Int32?
        return at if at >= @source.size || (@source[at] != 0x65_u8 && @source[at] != 0x45_u8)
        i = at + 1
        i += 1 if i < @source.size && (@source[i] == 0x2b_u8 || @source[i] == 0x2d_u8)
        return nil if i >= @source.size || !digit?(@source[i])
        while i < @source.size && digit?(@source[i])
          i += 1
        end
        i
      end

      private def skip_space(at : Int32) : Int32
        while at < @source.size && whitespace?(@source[at])
          at += 1
        end
        at
      end

      # A default indentation fits in one slice even at maximum depth.
      private NEWLINE_SPACES = ("\n" + "  " * MAX_DEPTH).to_slice

      private def newline_indent(depth : Int32) : Bool
        return true if @check_only
        return false unless ensure_capacity(1 + depth * @indent.size)
        if @default_indent
          @out.write(NEWLINE_SPACES[0, 1 + depth * 2])
        else
          @out.write_byte(0x0a_u8)
          depth.times { @out.write(@indent) }
        end
        !@overflow
      end

      private def append_slice(start : Int32, stop : Int32) : Bool
        return true if @check_only
        return false unless ensure_capacity(stop - start)
        @out.write(@source[start, stop - start]) if stop > start
        !@overflow
      end

      private def append_byte(byte : UInt8) : Nil
        return if @check_only
        return unless ensure_capacity(1)
        @out.write_byte(byte)
      end

      private def ensure_capacity(additional : Int32) : Bool
        if limit = @max_output_bytes
          if @out.bytesize + additional > limit
            @overflow = true
            return false
          end
        end
        true
      end

      private def byte?(char : Char) : Bool
        @index < @source.size && @source[@index] == char.ord.to_u8
      end

      private def whitespace?(byte : UInt8) : Bool
        byte == 0x20_u8 || byte == 0x09_u8 || byte == 0x0a_u8 || byte == 0x0d_u8
      end

      private def digit?(byte : UInt8) : Bool
        byte >= 0x30_u8 && byte <= 0x39_u8
      end

      private def digit_nonzero?(byte : UInt8) : Bool
        byte >= 0x31_u8 && byte <= 0x39_u8
      end

      private def hex?(byte : UInt8) : Bool
        digit?(byte) || (byte >= 0x41_u8 && byte <= 0x46_u8) || (byte >= 0x61_u8 && byte <= 0x66_u8)
      end
    end

    # A JSON object's members as {key, compact value}, in order and with duplicates kept; nil
    # when `json` is valid JSON that is not an object. Raises JSON::ParseException on bad
    # syntax.
    def members(json : String) : Array({String, String})?
      pull = JSON::PullParser.new(json)
      unless pull.kind.begin_object?
        pull.read_raw
        finish(pull, json)
        return nil
      end
      acc = [] of {String, String}
      pull.read_object { |key| acc << {key, pull.read_raw} }
      finish(pull, json)
      acc
    end

    # A JSON array's elements as compact JSON text, in order — the `members` of an array: every
    # number as its literal digits, every duplicated member inside kept. nil when `json` is
    # valid JSON that is not an array. Raises JSON::ParseException on bad syntax.
    def elements(json : String) : Array(String)?
      pull = JSON::PullParser.new(json)
      unless pull.kind.begin_array?
        pull.read_raw
        finish(pull, json)
        return nil
      end
      acc = [] of String
      pull.read_array { acc << pull.read_raw }
      finish(pull, json)
      acc
    end

    # The members of a root object — or of each element of a root array, nil for an element
    # that is not an object — in ONE pull pass: no element is materialised as text only to be
    # lexed again. The block reads each member's value off the parser (`pull.read_raw` for the
    # compact text `members` gives; a pretty `JSON.build` to skip a later `reformat`). A root
    # that is neither yields `[nil]`. Raises JSON::ParseException on bad syntax.
    def object_members(json : String, & : String, JSON::PullParser -> String) : Array(Array({String, String})?)
      pull = JSON::PullParser.new(json)
      objects = [] of Array({String, String})?
      if pull.kind.begin_array?
        pull.read_array do
          if pull.kind.begin_object?
            acc = [] of {String, String}
            pull.read_object { |key| acc << {key, yield(key, pull)} }
            objects << acc
          else
            pull.read_raw
            objects << nil
          end
        end
      elsif pull.kind.begin_object?
        acc = [] of {String, String}
        pull.read_object { |key| acc << {key, yield(key, pull)} }
        objects << acc
      else
        pull.read_raw
        objects << nil
      end
      finish(pull, json)
      objects
    end

    # A raw value from `members`/`elements` read as the string it holds; nil for any other
    # kind of value (or none). The one decoding a raw-text reader needs to name a thing.
    def string?(raw : String?) : String?
      raw.try { |r| String.from_json(r) if r.starts_with?('"') }
    end

    # The compact object for `members`, values spliced in as the raw JSON they already are.
    def object(members : Array({String, String})) : String
      JSON.build { |j| j.object { members.each { |(k, v)| j.field(k) { j.raw(v) } } } }
    end

    # Set `key` to the raw JSON `raw`: EVERY occurrence of a duplicated key, so no parser reads
    # the old value, else appended. The one rule a re-signed header and an attack payload share.
    def set_member(members : Array({String, String}), key : String, raw : String) : Nil
      if members.any? { |(k, _)| k == key }
        members.map! { |(k, v)| k == key ? {k, raw} : {k, v} }
      else
        members << {key, raw}
      end
    end

    # One member's value, parsed — the LAST occurrence, which is what `JSON.parse` reports
    # for a duplicated key. nil when absent or when that one value is itself unrepresentable,
    # so an oversized `uid` no longer hides the `exp` beside it.
    def member(json : String, key : String) : JSON::Any?
      # `tolerant` here and not in `members`, whose values are re-emitted (a re-signed JWT):
      # respelling an operator's `\ud83d` there would change the bytes it sends.
      pair = members(tolerant(json)).try(&.reverse_each.find { |(k, _)| k == key })
      return nil unless pair
      JSON.parse(pair[1])
    rescue JSON::ParseException
      nil
    end

    # A JSON object as a Hash for READING claims: `parse`, narrowed to an object. So a key whose
    # value is an oversized number stays present (`has_key?("exp")`) and every OTHER claim is
    # readable. nil when `json` is not a JSON object or not JSON at all.
    def claims(json : String) : Hash(String, JSON::Any)?
      parse(json).as_h?
    rescue JSON::ParseException
      nil
    end

    # `JSON::Any.new(pull)` with the number arms swapped: the lexer has already vetted the
    # number's syntax, so a failed conversion can only mean it is out of range.
    private def read_any(pull : JSON::PullParser, typed = false) : JSON::Any
      case pull.kind
      when .int?
        raw = pull.raw_value
        pull.read_next
        i = raw.to_i64?
        i ? JSON::Any.new(i) : carried(raw, typed)
      when .float?
        raw = pull.raw_value
        pull.read_next
        f = raw.to_f64?
        f && f.finite? ? JSON::Any.new(f) : carried(raw, typed)
      when .begin_array?
        ary = [] of JSON::Any
        pull.read_array { ary << read_any(pull, typed) }
        JSON::Any.new(ary)
      when .begin_object?
        hash = {} of String => JSON::Any
        pull.read_object { |key| hash[key] = read_any(pull, typed) }
        JSON::Any.new(hash)
      when .null?, .bool?, .string?
        JSON::Any.new(pull)
      else
        raise JSON::ParseException.new("unexpected #{pull.kind}", pull.line_number, pull.column_number)
      end
    end

    # A number no Int64/finite Float64 holds: its text for `parse`, a Float64 for `parse_typed`.
    private def carried(raw : String, typed : Bool) : JSON::Any
      return JSON::Any.new(raw) unless typed
      f = raw.to_f64?
      JSON::Any.new(f || (raw.starts_with?('-') ? -Float64::INFINITY : Float64::INFINITY))
    end

    # A value followed by anything but end-of-input is not one JSON document.
    #
    # The pull parser's EOF is not that answer at the top level: past a root SCALAR it reports
    # EOF whatever follows (`1[,]`, `1 2`), and past a root array or object it accepts a comma
    # and one more scalar (`[1],2`). A walker trusting it popped an empty stack. So the
    # tokens are counted here: the one after the root value closes must be the end.
    private def finish(pull : JSON::PullParser, json : String) : Nil
      return if pull.kind.eof? && one_value?(json)
      raise JSON::ParseException.new("unexpected trailing data", pull.line_number, pull.column_number)
    end

    private def one_value?(json : String) : Bool
      bytes = json.to_slice
      root = skip_json_space(bytes, 0)
      # A container or string root has already been read whole by the pull parser, so its end
      # is a byte scan away: re-lexing the document to find it cost a second full pass (and a
      # third of `parse`'s allocation) on every body. Only JSON whitespace may follow it.
      if close = root_end(bytes, root)
        return skip_json_space(bytes, close) == bytes.size
      end
      # A scalar root (a number, `true`…): the lexer decides where it ends, and it is short.
      lexer = JSON::Lexer.new(json)
      depth = 0
      loop do
        case lexer.next_token.kind
        when .begin_array?, .begin_object? then depth += 1
        when .end_array?, .end_object?     then depth -= 1
        when .eof?                         then return false
        else # a scalar, a key, `:` or `,`
        end
        break if depth <= 0
      end
      depth == 0 && lexer.next_token.kind.eof?
    end

    # The offset just past the root array, object or string that opens at `i`, or nil for any
    # other root. Only called on a root the pull parser accepted, so brackets balance and every
    # string is closed: an escape skips the byte after it, and a bracket inside a string is text.
    private def root_end(bytes : Bytes, i : Int32) : Int32?
      first = bytes[i]?
      return string_end(bytes, i) if first === '"'
      return nil unless first === '[' || first === '{'
      depth = 0
      while i < bytes.size
        b = bytes[i]
        if b === '"'
          i = string_end(bytes, i) || return nil
          next
        elsif b === '[' || b === '{'
          depth += 1
        elsif b === ']' || b === '}'
          depth -= 1
          return i + 1 if depth == 0
        end
        i += 1
      end
      nil
    end

    # The offset just past the string whose opening quote is at `i`.
    private def string_end(bytes : Bytes, i : Int32) : Int32?
      i += 1
      while i < bytes.size
        b = bytes[i]
        return i + 1 if b === '"'
        i += b === '\\' ? 2 : 1
      end
      nil
    end

    # `i` advanced past JSON whitespace (the four bytes the stdlib lexer skips).
    private def skip_json_space(bytes : Bytes, i : Int32) : Int32
      while (b = bytes[i]?) && (b === ' ' || b === '\n' || b === '\r' || b === '\t')
        i += 1
      end
      i
    end
  end
end
