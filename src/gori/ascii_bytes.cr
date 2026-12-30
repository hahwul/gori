module Gori
  # Small, allocation-free ASCII byte helpers for the per-response hot paths (fuzz
  # matcher, content-decode gate). Folds ONLY A-Z → a-z, matching `String#downcase`
  # for ASCII header names/values (HTTP header field tokens are ASCII); a non-ASCII
  # byte is compared verbatim. Keeps the case-folding semantics in one reviewed place.
  module AsciiBytes
    # True for bytes in 0x20..0x7e only. No UTF-8, control or DEL bytes.
    def self.printable?(bytes : Bytes) : Bool
      # Test eight cells at once, even on an unaligned slice of a scrolled line.
      # A high bit marks non-ASCII, subtracting 0x20 flags controls, and adding
      # one flags DEL. A borrow or carry can only start at an invalid byte, so
      # it cannot change the answer for the whole word.
      while bytes.size >= 8
        word = IO::ByteFormat::SystemEndian.decode(UInt64, bytes)
        flags = word | (word &- 0x2020202020202020_u64) | (word &+ 0x0101010101010101_u64)
        return false unless (flags & 0x8080808080808080_u64).zero?
        bytes += 8
      end
      bytes.all? { |b| b >= 0x20_u8 && b <= 0x7e_u8 }
    end

    # `b` with A-Z folded to a-z, every other byte unchanged.
    @[AlwaysInline]
    def self.downcase(b : UInt8) : UInt8
      b >= 0x41_u8 && b <= 0x5a_u8 ? b | 0x20_u8 : b
    end

    # For default Unicode downcase, only İ (i + combining dot) and
    # K (k) can contribute an ASCII letter from outside ASCII. Keep
    # those two needles on the Unicode path when a byte search misses.
    def self.unicode_lowercase_source?(letter : UInt8) : Bool
      !unicode_lowercase_source(letter).nil?
    end

    def self.unicode_lowercase_source(letter : UInt8) : String?
      case letter
      when 'i'.ord then "İ"
      when 'k'.ord then "K"
      end
    end

    # The last letter typed can rule out both a substring and a
    # subsequence before we downcase a whole name, path or tag. Only
    # answer for a letter with no possible non-ASCII source.
    def self.missing_letter?(bytes : Bytes, letter : UInt8) : Bool
      0x61 <= letter <= 0x7a && !unicode_lowercase_source?(letter) &&
        !bytes.index(letter) && !bytes.index(letter - 0x20_u8)
    end

    # Does `hay` contain `needle` (ASCII case-insensitive)? `needle` MUST already be
    # lowercase. Non-allocating, and allocation-free callers lean on that.
    #
    # Probe's passive scan runs this over whole request bodies (the GraphQL and
    # prototype-pollution gates), where a byte-at-a-time compare was 80% of a 27 KiB JSON
    # POST's scan (bench/probe_passive_bench, `JSON API POST flow`). So candidate starts are
    # found CI_BLOCK at a time on the needle's first TWO bytes, with no early exit inside a
    # block and wrapping arithmetic, which LLVM vectorizes; only a block holding a candidate
    # is walked position by position. `b | fold == lower` is `downcase(b) == lower` exactly:
    # for a lowercase letter only it and its capital OR to it, and any other byte has no fold.
    def self.contains_ci?(hay : Bytes, needle : Bytes) : Bool
      !index_ci(hay, needle).nil?
    end

    # The first byte offset at or after `offset` where `hay` holds `needle` (ASCII
    # case-insensitive), or nil. `needle` MUST already be lowercase. The scan `contains_ci?`
    # describes, for a caller that needs every occurrence rather than the first.
    def self.index_ci(hay : Bytes, needle : Bytes, offset : Int32 = 0) : Int32?
      n = needle.size
      return offset if n == 0 && offset <= hay.size
      return nil if hay.size < n
      ptr = hay.to_unsafe
      f0 = letter_fold(needle.unsafe_fetch(0))
      f1 = n >= 2 ? letter_fold(needle.unsafe_fetch(1)) : 0_u8
      each_start(hay, needle, offset, f0, f1) { |at| return at if match_ci_at?(ptr, at, needle) }
      nil
    end

    # Yields the start positions `needle` could match at, from `offset` on, skipping every block
    # that holds none (see `contains_ci?`). `f0`/`f1` are OR-ed into the first two hay bytes
    # before the compare: a case fold, or 0 for an exact scan. The caller verifies each one.
    def self.each_start(hay : Bytes, needle : Bytes, offset : Int32, f0 : UInt8, f1 : UInt8, &) : Nil
      ptr = hay.to_unsafe
      limit = hay.size - needle.size # the last start position
      i = offset
      if needle.size >= 2
        first = needle.unsafe_fetch(0)
        second = needle.unsafe_fetch(1)
        while i &+ CI_BLOCK &- 1 <= limit
          hit = 0
          k = 0
          while k < CI_BLOCK
            hit |= (((ptr[i &+ k] | f0) == first) & ((ptr[i &+ k &+ 1] | f1) == second)).to_unsafe
            k &+= 1
          end
          if hit != 0
            k = 0
            while k < CI_BLOCK
              yield i &+ k
              k &+= 1
            end
          end
          i &+= CI_BLOCK
        end
      end
      while i <= limit
        yield i
        i &+= 1
      end
    end

    # The first offset at or after `from` of any of two to four bytes, or `hay.size`. For a lexer that
    # skips to its next delimiter (`JsScan`): eight bytes at a time, where one test per byte was
    # most of the lex (12.7µs against 2.7µs over an 11 KB script). `x - ONES & ~x & HIGHS` is
    # non-zero exactly when `x` holds a zero byte, and its LOWEST set bit marks the first one.
    # Bytes load little-endian, as on every target gori builds for, so that is the first in memory.
    def self.index_any(hay : Bytes, from : Int32, a : UInt8, b : UInt8, c : UInt8 = a, d : UInt8 = b) : Int32
      ptr = hay.to_unsafe
      n = hay.size
      wa, wb, wc, wd = ONES &* a, ONES &* b, ONES &* c, ONES &* d
      i = from
      while i <= n - 8
        word = uninitialized UInt64
        (ptr + i).copy_to(pointerof(word).as(UInt8*), 8)
        found = (zero_bytes(word ^ wa) | zero_bytes(word ^ wb) | zero_bytes(word ^ wc) | zero_bytes(word ^ wd))
        return i &+ (found.trailing_zeros_count.to_i >> 3) unless found == 0
        i &+= 8
      end
      while i < n
        x = ptr[i]
        return i if x == a || x == b || x == c || x == d
        i &+= 1
      end
      n
    end

    private ONES  = 0x0101010101010101_u64
    private HIGHS = 0x8080808080808080_u64

    @[AlwaysInline]
    private def self.zero_bytes(x : UInt64) : UInt64
      (x &- ONES) & ~x & HIGHS
    end

    # First quote, backslash, C0 control or DEL in a stored JSON string.
    # Only skip whole words when no byte needs a closer look. A borrow
    # between lanes can only originate at a byte below the threshold.
    def self.json_string_stop(bytes : Bytes, start : Int32) : Int32
      rest = bytes + start
      while rest.size >= 8
        word = IO::ByteFormat::SystemEndian.decode(UInt64, rest)
        control = (word &- (ONES &* 0x20)) & ~word & HIGHS
        special = zero_bytes(word ^ (ONES &* 0x22)) | zero_bytes(word ^ (ONES &* 0x5c)) | zero_bytes(word ^ (ONES &* 0x7f))
        break unless (control | special).zero?
        rest += 8
      end
      i = bytes.size - rest.size
      while i < bytes.size
        b = bytes[i]
        break if b < 0x20 || b == 0x22 || b == 0x5c || b == 0x7f
        i += 1
      end
      i
    end

    private CI_BLOCK = 32

    @[AlwaysInline]
    private def self.letter_fold(lower : UInt8) : UInt8
      lower >= 0x61_u8 && lower <= 0x7a_u8 ? 0x20_u8 : 0x00_u8
    end

    @[AlwaysInline]
    private def self.match_ci_at?(ptr : Pointer(UInt8), at : Int32, needle : Bytes) : Bool
      j = 0
      while j < needle.size
        return false unless downcase(ptr[at &+ j]) == needle.unsafe_fetch(j)
        j &+= 1
      end
      true
    end

    # First byte offset of `needle` in `hay` at or after `offset` (exact, no folding), or nil;
    # an empty needle never matches. Byte-level because a head or body need not be valid
    # UTF-8, and `String#index` would count CHARACTERS where the caller wants an offset into
    # the bytes. Scanned as `index_ci` is, two needle bytes at a time: anchoring on the first
    # one alone stopped at every `<` or `e` of a page, and a body made of that byte cost 7 ms
    # a MiB (26 µs against 340-550 µs over ordinary HTML). A one-byte needle is one memchr.
    # Allocates nothing: `"…".to_slice` on a literal points at static data.
    def self.index(hay : Bytes, needle : Bytes, offset : Int32 = 0) : Int32?
      n = needle.size
      return nil if n == 0 || offset > hay.size - n
      first = needle.unsafe_fetch(0)
      return hay.index(first, offset) if n == 1
      ptr = hay.to_unsafe
      each_start(hay, needle, offset, 0_u8, 0_u8) do |at|
        return at if ptr[at] == first && at?(hay, at, needle)
      end
      nil
    end

    # Does `hay` hold `needle` at offset `at`, which must leave room for it?
    #
    # A long needle's last bytes are compared first. In a run of one symbol that a page echoed
    # cut short (half of `[` × 100,000), every offset agrees with the needle up to the cut, and
    # comparing from the front read the rest of the run at each one.
    @[AlwaysInline]
    def self.at?(hay : Bytes, at : Int32, needle : Bytes) : Bool
      n = needle.size
      ptr = hay.to_unsafe + at
      from = needle.to_unsafe
      return false if n > TAIL && (ptr + (n - TAIL)).memcmp(from + (n - TAIL), TAIL) != 0
      ptr.memcmp(from, n) == 0
    end

    private TAIL = 16

    # Does `hay` START WITH `needle` (ASCII case-insensitive)? `needle` MUST already be
    # lowercase. Exists so a prefix test over bytes that MIGHT NOT BE VALID UTF-8 — a wire
    # request line, a captured target — never has to reach for a Regex: PCRE2 raises
    # `ArgumentError: UTF-8 error` on an invalid byte, and that raise took down a whole fuzz
    # worker fiber the first time a payload carried one.
    def self.starts_with_ci?(hay : Bytes, needle : Bytes) : Bool
      n = needle.size
      return true if n == 0
      return false if hay.size < n
      j = 0
      while j < n
        return false unless downcase(hay.unsafe_fetch(j)) == needle.unsafe_fetch(j)
        j += 1
      end
      true
    end

    # Every byte < 0x80. The gate for a byte-scan fast path that must answer exactly what a
    # `String`-based scan answers: on pure ASCII there is nothing for `scrub` to replace, no
    # Unicode whitespace for `strip` to remove and no Unicode case folding, so the two agree
    # by construction and anything else goes to the `String` path.
    #
    # An OR over every byte with no early exit, so LLVM vectorizes it: a head is a few hundred
    # bytes and nearly always ASCII, where an early exit would buy nothing.
    def self.ascii_only?(bytes : Bytes) : Bool
      acc = 0_u8
      ptr = bytes.to_unsafe
      i = 0
      while i < bytes.size
        acc |= ptr[i]
        i += 1
      end
      acc < 0x80_u8
    end

    # `bytes[a, z - a]` equals `lower` (ASCII case-insensitive)? `lower` MUST already be
    # lowercase.
    def self.range_eq_ci?(bytes : Bytes, a : Int32, z : Int32, lower : Bytes) : Bool
      return false unless z - a == lower.size
      j = 0
      while j < lower.size
        return false unless downcase(bytes.unsafe_fetch(a + j)) == lower.unsafe_fetch(j)
        j += 1
      end
      true
    end

    # `String#strip`'s whitespace on an ASCII string (`Char#ascii_whitespace?`): space and
    # \t \n \v \f \r.
    @[AlwaysInline]
    def self.whitespace?(b : UInt8) : Bool
      b == 0x20_u8 || (b >= 0x09_u8 && b <= 0x0d_u8)
    end

    # The header fields of a message head, as byte offsets, WITHOUT building a `String` per
    # line: yields the name and value of each line that has a colon, both trimmed, as
    # `{name_start, name_end, value_start, value_end}`.
    #
    # It is the byte-for-byte twin of the scan the head readers wrote first,
    #
    #     String.new(head).each_line { |raw| line = raw.chomp; break if line.empty?; … }
    #
    # and every rule here is one of that scan's, not a tidier reading of HTTP: lines split on
    # LF alone; a line ended by LF loses up to TWO trailing CRs (`each_line` takes the one
    # before the LF, `chomp` one more), the unterminated last line only one; the first line
    # that is then empty ends the head; a trailing LF opens no extra line; the FIRST colon
    # splits; both halves are trimmed of `whitespace?`. The request line is a line like any
    # other (`GET http://h/ HTTP/1.1` has a colon). Callers use it only behind `ascii_only?`,
    # the range on which the `String` scan's `scrub`, `strip` and case folding are all
    # ASCII-only too; `spec/media_type_spec.cr` and `spec/store/head_markers_spec.cr` hold it
    # to that scan differentially.
    def self.each_head_field(head : Bytes, & : Int32, Int32, Int32, Int32 ->) : Nil
      n = head.size
      pos = 0
      while pos < n
        i = head.index(0x0a_u8, pos) || n # memchr
        e = i
        e -= 1 if e > pos && head.unsafe_fetch(e - 1) == 0x0d_u8
        e -= 1 if i < n && e > pos && head.unsafe_fetch(e - 1) == 0x0d_u8
        return if e == pos
        if c = head[pos, e - pos].index(0x3a_u8)
          colon = pos + c
          na, nz = trim(head, pos, colon)
          va, vz = trim(head, colon + 1, e)
          yield na, nz, va, vz
        end
        pos = i + 1
      end
    end

    # `bytes` with `whitespace?` taken off both ends, as a VIEW (no copy). Every octet in the
    # set is below 0x80, so it never trims a UTF-8 continuation octet.
    def self.trim(bytes : Bytes) : Bytes
      a, z = trim(bytes, 0, bytes.size)
      bytes[a, z - a]
    end

    private def self.trim(bytes : Bytes, a : Int32, z : Int32) : {Int32, Int32}
      while a < z && whitespace?(bytes.unsafe_fetch(a))
        a += 1
      end
      while z > a && whitespace?(bytes.unsafe_fetch(z - 1))
        z -= 1
      end
      {a, z}
    end
  end
end
