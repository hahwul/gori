require "sqlite3"
require "./safe_regexp"
require "./scope_match"
require "../body_text"

lib LibSQLite3
  fun value_blob = sqlite3_value_blob(SQLite3Value) : UInt8*
end

module Gori
  class Store
    # The search index of one flow's bodies: a Bloom filter over every run of three characters in
    # them, one byte per distinct run. It can only say "maybe" or "no", so a query asks it which
    # flows are worth reading and `BodyMatchFn` reads those. Two things follow. A flow with no
    # signature yet is simply read, so nothing a query answers depends on how far the indexer has
    # got. And the index can cover whole decoded bodies: building it is one pass over the text,
    # where the FTS5 trigram table it replaced cost 7-10x that and so stopped at 8 KiB of the
    # uncompressed ones (DESIGN.md §7, 2026-12-25).
    #
    # Layout: empty = no body text; else a flags byte and the filter's bits.
    module BodySignature
      extend self

      # `maybe` whatever is asked: a coding gori could not undo here (another build might), or a
      # body past SCAN_MAX / with more than GRAMS_MAX runs.
      ALWAYS = 1_u8
      # A side is binary. Its bytes are not in the filter: `body:` never reads them and `body~`
      # always does.
      BINARY = 2_u8

      SCAN_MAX  = 4 * 1024 * 1024
      GRAMS_MAX = 1 << 18

      # Runs of a needle that are looked up. Each one lets about 5% of unrelated flows through, so
      # a few already leave next to nothing.
      LOOKUPS_MAX = 24

      # The head, the body and the `content_type` column (nil: the head says) of one side.
      alias Side = {Bytes, Bytes, String?}

      def build(sides : Enumerable(Side)) : Bytes
        flags = 0_u8
        grams = Grams.new
        begin
          sides.each do |(head, body, type)|
            next if body.empty?
            reading = BodyText.read(head, body, SCAN_MAX + 1)
            return Bytes[ALWAYS] if reading.opaque || reading.capped
            next flags |= BINARY unless BodyText.text?(reading, type || MediaType.of(head))
            return Bytes[ALWAYS] if reading.entity.size + (reading.extra.try(&.size) || 0) > SCAN_MAX
            grams.add(reading.entity)
            reading.extra.try { |extra| grams.add(extra) }
          end
          return Bytes[ALWAYS] if grams.keys.size > GRAMS_MAX
          pack(flags, grams.keys)
        ensure
          grams.reset
        end
      end

      private def pack(flags : UInt8, keys : Array(UInt64)) : Bytes
        return flags == 0 ? Bytes.empty : Bytes[flags] if keys.empty?
        sig = Bytes.new(1 + Math.max(keys.size, 8))
        sig[0] = flags
        bits = (sig.size - 1).to_u64 * 8
        keys.each do |key|
          a, b = positions(mix(key), bits)
          sig[1 + (a >> 3)] |= 1_u8 << (a & 7)
          sig[1 + (b >> 3)] |= 1_u8 << (b & 7)
        end
        sig
      end

      # What a query looks up, for `gori_body_maybe`: a flags byte and the hashes of the runs every
      # match must contain. `runs` are the literals a match cannot do without; with none of three
      # characters there is nothing to look up and nil says so. `binary` for a query that reads
      # binary bodies too.
      def lookup(runs : Enumerable(String), binary : Bool) : Bytes?
        grams = Grams.new
        runs.each do |run| # as typed: an escape in a needle is itself
          run.each_char.each_cons(3) { |three| grams.scan(three.join.to_slice) unless beside_escape?(three) }
        end
        keys = grams.keys.first(LOOKUPS_MAX)
        return nil if keys.empty?
        io = IO::Memory.new(1 + keys.size * 8)
        io.write_byte(binary ? BINARY : 0_u8)
        keys.each { |key| io.write_bytes(mix(key), IO::ByteFormat::LittleEndian) }
        io.to_slice
      ensure
        grams.try(&.reset)
      end

      # May a body hold these three characters in no form `Grams#add` reads? A character with an
      # escaped spelling is only there once that is undone, and undoing can take a neighbour along:
      # in `%c3%a9%C3%89`, which `a9É` matches, the `a9` belongs to the escape before it.
      private def beside_escape?(three : Array(Char)) : Bool
        spelled = three.index { |c| c == '/' || !c.ascii? } || return false
        return true if spelled > 0 && (three[0].hex? || three[0] == '\\')
        three[spelled + 1..].any?(&.in?('%', '\\'))
      end

      def maybe?(sig : Bytes, lookup : Bytes) : Bool
        return false if sig.empty?
        return true if sig.size > 1 + GRAMS_MAX # not one `pack` makes
        return true if sig[0] & (ALWAYS | (lookup[0] & BINARY)) != 0
        return false if sig.size == 1
        bits = (sig.size - 1).to_u64 * 8
        at = 1
        while at + 8 <= lookup.size
          a, b = positions(IO::ByteFormat::LittleEndian.decode(UInt64, lookup[at, 8]), bits)
          return false if sig[1 + (a >> 3)] & (1_u8 << (a & 7)) == 0 || sig[1 + (b >> 3)] & (1_u8 << (b & 7)) == 0
          at += 8
        end
        true
      end

      # splitmix64's finalizer: the keys are packed characters, nowhere near uniform.
      private def mix(key : UInt64) : UInt64
        key = (key ^ (key >> 30)) &* 0xBF58476D1CE4E5B9_u64
        key = (key ^ (key >> 27)) &* 0x94D049BB133111EB_u64
        key ^ (key >> 31)
      end

      # Two bit positions from the two halves of one hash, scaled into `bits` without a division.
      private def positions(hash : UInt64, bits : UInt64) : {Int32, Int32}
        {(((hash >> 32) &* bits) >> 32).to_i32, (((hash & 0xFFFFFFFF_u64) &* bits) >> 32).to_i32}
      end

      # Every distinct run of three characters `add` was given, folded the way `(?i)` folds.
      private class Grams
        # Distinct runs, each its three characters packed into 63 bits.
        getter keys : Array(UInt64) = [] of UInt64

        # Which all-ASCII runs were seen: one bit per 21-bit key. Shared and cleared through the
        # list of bytes it touched, because a 256 KiB clear per flow would be most of the work. The
        # writer fiber and a query's compile both use it, each start to finish without yielding.
        SEEN = Bytes.new(1 << 18)
        @touched = [] of Int32
        @wide : Set(UInt64)?

        def reset : Nil
          @touched.each { |at| SEEN[at] = 0_u8 }
          @touched.clear
        end

        # The runs of `text`, then those of what its escapes spell. JSON writes `로` as `\ub85c`
        # and `/` as `\/`, a form writes it as `%EB%A1%9C`, and `body:` finds all of them
        # (`QL.body_pattern`), so the filter holds them all.
        def add(text : Bytes) : Nil
          scan(text)
          Escapes.undo(text).try { |plain| scan(plain) }
        end

        # Stops soon after GRAMS_MAX, past which the answer is ALWAYS whatever else there is.
        def scan(text : Bytes) : Nil
          ptr = text.to_unsafe
          n = text.size
          a = b = 0_u32 # the two characters before this one
          run = 0
          i = stop = 0
          while i < n
            if i >= stop
              break if @keys.size > GRAMS_MAX
              stop = i &+ 16 * 1024
            end
            byte = ptr[i]
            if byte < 0x80
              c = AsciiBytes.downcase(byte).to_u32
              i &+= 1
            else
              ord, width = Escapes.char_at(ptr + i, n &- i)
              i &+= width
              folded = Fold.char(ord)
              next run = 0 unless folded
              c = folded
            end
            run &+= 1
            note(a, b, c) if run >= 3
            a = b
            b = c
          end
        end

        @[AlwaysInline]
        private def note(a : UInt32, b : UInt32, c : UInt32) : Nil
          if (a | b | c) < 0x80
            key = (a << 14) | (b << 7) | c
            at = (key >> 3).to_i32!
            held = SEEN.unsafe_fetch(at)
            bit = 1_u8 << (key & 7)
            return if held & bit != 0
            @touched << at if held == 0
            SEEN.to_unsafe[at] = held | bit
          else
            wide = @wide ||= Set(UInt64).new
            return unless wide.add?(packed(a, b, c))
          end
          @keys << packed(a, b, c)
        end

        @[AlwaysInline]
        private def packed(a : UInt32, b : UInt32, c : UInt32) : UInt64
          (a.to_u64 << 42) | (b.to_u64 << 21) | c
        end
      end

      # One value per set of characters `(?i)` treats as equal, or nil for a character no run may
      # cross. `spec/store/body_signature_spec.cr` holds it to PCRE2 over every cased character.
      module Fold
        # Everything below Hebrew, folded once: Latin, Greek and Cyrillic text is made of it. 0 is nil.
        LOW = Slice(UInt32).new(0x590) { |ord| fold(ord.to_u32) || 0_u32 }

        def self.char(ord : UInt32) : UInt32?
          return fold(ord) if ord >= LOW.size
          low = LOW.unsafe_fetch(ord)
          low == 0 ? nil : low
        end

        private def self.fold(ord : UInt32) : UInt32?
          return ord if uncased?(ord)
          return 0x73_u32 if ord == 0x17F  # ſ, which `(?i)s` matches
          return 0x6B_u32 if ord == 0x212A # K, which `(?i)k` matches
          # An invalid byte, and the characters Crystal's fold and PCRE2's disagree on.
          return nil if ord == 0xFFFD || ord == 0xDF || ord == 0x1E9E || 0x1F80 <= ord <= 0x1FAF ||
                        ord.in?(0x1FB3, 0x1FBC, 0x1FC3, 0x1FCC, 0x1FF3, 0x1FFC) ||
                        ord.in?(0x390, 0x1FD3, 0x3B0, 0x1FE3, 0xFB05, 0xFB06)
          ord.to_i32.unsafe_chr.downcase(Unicode::CaseOptions::Fold).ord.to_u32
        end

        # Hebrew to Myanmar, CJK, Hangul, and the symbols and emoji: no case, so no lookup.
        private def self.uncased?(ord : UInt32) : Bool
          0x590 <= ord <= 0x109F || 0x2E80 <= ord <= 0xA63F || 0xAC00 <= ord <= 0xD7FF || 0x1F000 <= ord <= 0x1FAFF
        end
      end

      # The three spellings of one character that `QL.body_pattern` matches beside the plain one.
      module Escapes
        # The characters `text` spells that way, each with the two on either side of it: the runs
        # `text` itself does not hold. nil when there are none.
        def self.undo(text : Bytes) : Bytes?
          ptr = text.to_unsafe
          n = text.size
          plain = nil.as(IO::Memory?)
          copied = 0
          i = 0
          while (i = AsciiBytes.index_any(text, i, 0x5C_u8, 0x25_u8, 0x5C_u8, 0x25_u8)) < n
            ord, width = ptr[i] == 0x25 ? percent(ptr + i, n - i) : backslash(ptr + i, n - i)
            next i += 1 if width == 0
            plain ||= IO::Memory.new
            copy_ends(text[copied, i - copied], plain)
            ord.to_i32.unsafe_chr.to_s(plain)
            i += width
            copied = i
          end
          return nil unless plain
          copy_ends(text[copied, n - copied], plain)
          plain.to_slice
        end

        # Two characters are at most 8 bytes. 0xFF starts no character, so no run crosses the cut.
        private def self.copy_ends(gap : Bytes, plain : IO::Memory) : Nil
          return plain.write(gap) if gap.size <= 16
          plain.write(gap[0, 8])
          plain.write_byte(0xFF_u8)
          plain.write(gap[gap.size - 8, 8])
        end

        NONE = {0_u32, 0}

        # `\/`, or `\uXXXX` (a surrogate pair is one character) from U+0080 up.
        private def self.backslash(ptr : Pointer(UInt8), n : Int32) : {UInt32, Int32}
          return NONE if n < 2
          return {0x2F_u32, 2} if ptr[1] == 0x2F
          return NONE unless high = unit(ptr, n)
          return NONE if high < 0x80 || 0xDC00 <= high <= 0xDFFF
          return {high, 6} unless 0xD800 <= high <= 0xDBFF
          low = unit(ptr + 6, n - 6)
          return NONE unless low && 0xDC00 <= low <= 0xDFFF
          {0x10000_u32 + ((high - 0xD800) << 10) + (low - 0xDC00), 12}
        end

        private def self.unit(ptr : Pointer(UInt8), n : Int32) : UInt32?
          return nil if n < 6 || ptr[0] != 0x5C || ptr[1] | 0x20 != 0x75 # `(?i)` takes `\U` too
          value = 0_u32
          4.times do |k|
            digit = ptr[2 + k].unsafe_chr.to_i?(16) || return nil
            value = (value << 4) | digit
          end
          value
        end

        # `%EB%A1%9C`: the UTF-8 of one character from U+0080 up.
        private def self.percent(ptr : Pointer(UInt8), n : Int32) : {UInt32, Int32}
          raw = uninitialized UInt8[4]
          size = 0
          while size < 4 && n >= (size + 1) * 3 && ptr[size * 3] == 0x25
            hi = ptr[size * 3 + 1].unsafe_chr.to_i?(16) || break
            lo = ptr[size * 3 + 2].unsafe_chr.to_i?(16) || break
            break if hi < 8 # ASCII
            raw[size] = ((hi << 4) | lo).to_u8
            size += 1
          end
          return NONE if size == 0
          ord, width = char_at(raw.to_unsafe, size)
          width == 1 ? NONE : {ord, width * 3}
        end

        # The character at `ptr` and its width, or U+FFFD and 1 for a byte that starts none.
        def self.char_at(ptr : Pointer(UInt8), n : Int32) : {UInt32, Int32}
          first = ptr[0]
          return {first.to_u32, 1} if first < 0x80
          width = first < 0xE0 ? 2 : (first < 0xF0 ? 3 : 4)
          return INVALID if first < 0xC2 || first > 0xF4 || n < width
          ord = (first & (0x7F_u8 >> width)).to_u32
          (1...width).each do |k|
            return INVALID if ptr[k] & 0xC0 != 0x80
            ord = (ord << 6) | (ptr[k] & 0x3F)
          end
          return INVALID if ord < SMALLEST[width - 2] || ord > 0x10FFFF || 0xD800 <= ord <= 0xDFFF
          {ord, width}
        end

        INVALID  = {0xFFFD_u32, 1}
        SMALLEST = {0x80, 0x800, 0x10000} # of a character 2, 3 and 4 bytes wide
      end

      # `gori_body_maybe(signature, lookup)`. NULL is a flow the indexer has not reached: maybe.
      FN = ->(context : LibSQLite3::SQLite3Context, _argc : Int32, argv : LibSQLite3::SQLite3Value*) do
        args = Slice.new(argv, 2)
        sig = LibSQLite3.value_blob(args[0])
        size = LibSQLite3.value_bytes(args[0])
        found = if sig.null?
                  LibSQLite3.value_type(args[0]) == 5 # SQLITE_NULL; a zero-length blob is null here too
                else
                  want = LibSQLite3.value_blob(args[1])
                  BodySignature.maybe?(Bytes.new(sig, size, read_only: true),
                    Bytes.new(want, LibSQLite3.value_bytes(args[1]), read_only: true))
                end
        LibSQLite3.result_int(context, found ? 1 : 0)
        nil
      end
    end

    # `gori_body_match(pattern, head, body, content_type, mode)`: whether `pattern` (as REGEXP takes
    # it) matches the body as `BodyText` reads it. `mode` is `MODE_TEXT` for a search that leaves
    # binary bodies out, plus the most decoded bytes to read, shifted left one (0 = `DECODE_MAX`).
    module BodyMatchFn
      NAME      = "gori_body_match"
      MODE_TEXT = 1_i64

      def self.match?(slot : SafeRegexp::Slot, head : Bytes, body : Bytes, type : String?, mode : Int64) : Bool
        max = (mode >> 1).to_i32
        reading = BodyText.read(head, body, max == 0 ? BodyText::DECODE_MAX : max)
        return false if mode & MODE_TEXT != 0 && !BodyText.text?(reading, type || MediaType.of(head))
        return true if SafeRegexp.hit?(slot, reading.entity)
        reading.extra.try { |extra| SafeRegexp.hit?(slot, extra) } || false
      rescue
        false # never a raise out of a C callback (see SafeRegexp)
      end

      private def self.blob(value : LibSQLite3::SQLite3Value) : Bytes
        ptr = LibSQLite3.value_blob(value)
        ptr.null? ? Bytes.empty : Bytes.new(ptr, LibSQLite3.value_bytes(value), read_only: true)
      end

      # :nodoc: — FN cannot call a private method.
      def self.call(args : Slice(LibSQLite3::SQLite3Value)) : Bool
        type = blob(args[3])
        match?(SafeRegexp.slot(LibSQLite3.value_text(args[0]), LibSQLite3.value_bytes(args[0])),
          blob(args[1]), blob(args[2]), type.empty? ? nil : String.new(type), LibSQLite3.value_int64(args[4]))
      end

      FN = ->(context : LibSQLite3::SQLite3Context, argc : Int32, argv : LibSQLite3::SQLite3Value*) do
        LibSQLite3.result_int(context, BodyMatchFn.call(Slice.new(argv, argc)) ? 1 : 0)
        nil
      end

      def self.install(db : LibSQLite3::SQLite3) : Nil
        LibSQLite3.create_function(db, "gori_body_maybe", 2, 1, nil, BodySignature::FN, nil, nil)
        LibSQLite3.create_function(db, NAME, 5, 1, nil, FN, nil, nil)
      end
    end
  end
end
