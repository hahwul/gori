module Gori
  # Turning wire bytes into a String a PCRE2 subject can be run over, without paying for the
  # repair on the bodies that do not need one.
  #
  # `String.new` validates NOTHING, and a `Regex` over invalid UTF-8 does not simply fail to
  # match — PCRE2 RAISES `ArgumentError: UTF-8 error: illegal byte`, which on a fuzz worker or
  # a proxy hold gate is a dead fiber, not a false negative. So a scrub is mandatory before any
  # regex touches a captured body.
  #
  # `String#scrub` is the obvious spelling and the expensive one: it walks the whole string a
  # CHARACTER at a time through a `Char::Reader` and returns `self` at the end, so a body that
  # was already valid — which is nearly all of them — pays the full decode to be told there was
  # nothing to fix. `String#valid_encoding?` answers the same question with `Unicode.valid?`, an
  # unrolled DFA over the raw bytes, and `valid?` below skips that DFA over ASCII. Measured on a
  # valid 216 KB response body: 681µs for `scrub`, 81µs for `valid_encoding?` — 8.4x, per
  # response, on every path that sets a regex.
  #
  # So: ask the cheap question first, and scrub only what needs it — and scrub with `scrub`
  # below, not `String#scrub`. The stdlib one also decodes char by char into a doubling
  # builder, so a 2 MB binary body cost 7.6 ms and 8 MB to repair; this one counts, allocates
  # the exact size once and copies valid runs whole, byte-identical output.
  #
  # This lived as a private helper inside `Discover::Extract` while the fuzz matcher and the
  # intercept filter each carried the slow spelling; one home is what keeps the reasoning
  # attached to every caller.
  module Utf8
    # A response/message body as a String safe to hand to PCRE2. One copy when the bytes are
    # valid, one exact-size scrub when they are not — never both.
    #
    # The valid copy carries its character count. A `String.new(bytes)` leaves `size` unknown,
    # and `Regex#match`/`#matches?` ask for it (`char_index_to_byte_index`, even at offset 0),
    # so the first regex over each body decoded it char by char: ~7% of a passive scan's time
    # over an HTML page, 15% over a 200 KiB one (bench/probe_passive_bench). Valid UTF-8 has one
    # character per non-continuation byte, which a flat byte loop counts far faster.
    def self.text(bytes : Bytes) : String
      return scrub(bytes) unless valid?(bytes)
      String.new(bytes.size) do |buf|
        buf.copy_from(bytes.to_unsafe, bytes.size)
        {bytes.size, char_count(bytes)}
      end
    end

    # `Unicode.valid?`, which runs its DFA over every byte, with ASCII blocks skipped: `text` over
    # an 11 KB script went from 4.1µs to 1.8µs. The rest is judged a block at a time, each cut
    # where a character starts. A cut there cannot change the answer: a sequence still open at a byte
    # that is no continuation is invalid either way.
    def self.valid?(bytes : Bytes) : Bool
      n = bytes.size
      i = 0
      while i < n
        stop = n
        if i <= n - ASCII_BLOCK
          stop = i + ASCII_BLOCK
          if ascii_block?(bytes.to_unsafe + i)
            i = stop
            next
          end
        end
        # A character crossing this cut can have at most three
        # continuation bytes. Never chase an unbounded malformed tail.
        while stop < n && (bytes.unsafe_fetch(stop) & 0xC0) == 0x80
          return false if stop - i >= ASCII_BLOCK + 3
          stop &+= 1
        end
        return false unless Unicode.valid?(bytes[i, stop - i])
        i = stop
      end
      true
    end

    private ASCII_BLOCK = 64

    # Copy only complete blocks. The input may start at any byte offset,
    # so a direct UInt64 pointer cast would assume too much alignment.
    @[AlwaysInline]
    private def self.ascii_block?(ptr : UInt8*) : Bool
      words = uninitialized UInt64[8]
      ptr.copy_to(words.to_unsafe.as(UInt8*), ASCII_BLOCK)
      seen = words[0] | words[1] | words[2] | words[3] |
             words[4] | words[5] | words[6] | words[7]
      (seen & 0x8080808080808080_u64).zero?
    end

    # Characters in VALID UTF-8: its non-continuation bytes. Wrapping arithmetic and no branch,
    # so the loop vectorizes; a checked `+=` made it slower than the validation pass itself.
    def self.char_count(bytes : Bytes) : Int32
      ptr = bytes.to_unsafe
      n = bytes.size
      count = 0
      i = 0
      while i < n
        count &+= ((ptr[i] & 0xC0) != 0x80).to_unsafe
        i &+= 1
      end
      count
    end

    # The same guarantee for a String that already exists — a haystack assembled from wire
    # bytes somewhere upstream. Returns `str` itself when it is already valid, so the common
    # path allocates nothing at all.
    def self.subject(str : String) : String
      valid?(str.to_slice) ? str : scrub(str.to_slice)
    end

    # `a + b` with a `size` that is true of the result. An editor splicing raw-byte lines
    # back together (a join, a delete, a cut) must use this, not `+` or interpolation.
    #
    # Crystal's `String#+`, interpolation and `Array#join` cache the SUM of the operands'
    # character counts. That holds for valid UTF-8 and breaks at one seam: a left side ending
    # in an incomplete sequence (a lone lead byte, say) joined to a right side that opens with
    # continuation bytes. The bytes fuse into fewer characters than the sum, so the cached
    # `size` is too large and the first `str[str.size - 1]` raises IndexError. A TextArea
    # holding a captured Latin-1 or binary body hit that on a backspace at a line start, and
    # the next caret move took the TUI down.
    #
    # The fused bytes are kept as they are: only the cached count is recomputed, and only when
    # the seam can fuse, so a join of ordinary text costs what `+` costs.
    def self.join(a : String, b : String) : String
      return a + b unless seam_fuses?(a, b)
      String.build(a.bytesize + b.bytesize) { |io| io << a << b }
    end

    def self.join(a : String, b : String, c : String) : String
      join(join(a, b), c)
    end

    # The index of the first character that starts at or after byte offset `byte`: the
    # character count of `str.byte_slice(0, byte)` when `byte` is a boundary, and one past the
    # character straddling it otherwise. A caret placed on a seam `join` fused lands after the
    # character that absorbed it. Counts the way `String#size` does (`width_at`).
    def self.char_index_after(str : String, byte : Int32) : Int32
      return {byte, str.size}.min if str.ascii_only?
      ptr = str.to_unsafe
      len = str.bytesize
      ci = 0
      bi = 0
      while bi < byte && bi < len
        w = width_at(ptr, bi, len)
        bi += w == 0 ? 1 : w
        ci += 1
      end
      ci
    end

    # Whether `a`'s last character could absorb `b`'s first bytes. A continuation byte can
    # only extend a sequence whose last byte is non-ASCII, so anything else decodes the same
    # joined as apart. Conservative: it also answers true for a complete sequence followed by
    # a stray continuation byte, where the rebuild was unnecessary but still correct.
    private def self.seam_fuses?(a : String, b : String) : Bool
      return false if a.empty? || b.empty?
      a.to_unsafe[a.bytesize - 1] >= 0x80 && (b.to_unsafe[0] & 0xC0) == 0x80
    end

    # Drop a trailing sequence that could have been cut mid-codepoint. Keep complete
    # codepoints and malformed bytes so the caller can still detect binary data.
    def self.trim_incomplete_end(bytes : Bytes) : Bytes
      start = bytes.size - 1
      while start >= 0 && (bytes[start] & 0xC0) == 0x80
        start -= 1
        return bytes if bytes.size - start >= 4
      end
      return bytes if start < 0

      first = bytes[start]
      available = bytes.size - start
      return bytes if lead_width(first) <= available
      return bytes if available > 1 && !second_in_range?(first, bytes[start + 1])
      bytes[0, start]
    end

    # `String.new(bytes).scrub`, byte for byte, without the intermediate copy or the builder:
    # one pass counts the invalid bytes (each becomes the three bytes of U+FFFD), the second
    # copies valid runs whole into a String of exactly the right size. "Invalid" is exactly
    # `Char::Reader`'s verdict, which is what `String#scrub` walks: a sequence it would decode
    # is kept at its width, anything else is ONE byte replaced, and a sequence cut off by the
    # end of the buffer is invalid byte by byte. Each of them is one character of the result. `spec/utf8_spec.cr` holds the two together on
    # random input.
    def self.scrub(bytes : Bytes) : String
      ptr = bytes.to_unsafe
      len = bytes.size
      invalid = 0
      chars = each_invalid(bytes) { |_| invalid += 1 }
      return String.new(bytes) if invalid == 0
      String.new(len + invalid * 2) do |buf|
        o = 0
        run = 0
        each_invalid(bytes) do |i|
          # Consecutive invalid bytes have no intervening run to copy.
          # The checked allocation above bounds all three output offsets.
          if i > run
            n = i - run
            (buf + o).copy_from(ptr + run, n)
            o += n
          end
          buf[o] = 0xEF_u8
          buf[o &+ 1] = 0xBF_u8
          buf[o &+ 2] = 0xBD_u8
          o &+= 3
          run = i + 1
        end
        n = len - run
        (buf + o).copy_from(ptr + run, n)
        {o + n, chars}
      end
    end

    # Both passes can skip complete ASCII blocks. Resume probing
    # after the block so mixed text never pays for overlapping checks.
    private def self.each_invalid(bytes : Bytes, & : Int32 ->) : Int32
      ptr = bytes.to_unsafe
      len = bytes.size
      chars = 0
      i = 0
      while i < len
        stop = len
        if i <= len - ASCII_BLOCK
          stop = i + ASCII_BLOCK
          if ascii_block?(ptr + i)
            chars &+= ASCII_BLOCK
            i = stop
            next
          end
        end
        # A multibyte character may end past stop. The next check
        # begins at its actual end, always on a character boundary.
        while i < stop
          width = width_at(ptr, i, len)
          chars &+= 1
          if width.zero?
            yield i
            i &+= 1
          else
            i &+= width
          end
        end
      end
      chars
    end

    # The width of the UTF-8 sequence starting at `i`, or 0 where `Char::Reader` would call it
    # an error (its `decode_char_at`: no overlong forms, no surrogates, nothing past U+10FFFF).
    # A byte past `len` is never a continuation byte, as the reader's NUL terminator is not.
    # Public for `BodyFind`, which maps a scrubbed offset back to the raw byte by the same verdict.
    @[AlwaysInline]
    def self.width_at(ptr : Pointer(UInt8), i : Int32, len : Int32) : Int32
      first = ptr[i]
      return 1 if first < 0x80
      need = lead_width(first)
      return 0 if need == 0 || i + need > len
      (1...need).each { |k| return 0 unless (ptr[i + k] & 0xC0) == 0x80 }
      second_in_range?(first, ptr[i + 1]) ? need : 0
    end

    # The sequence length a non-ASCII lead byte announces; 0 for a byte that cannot lead
    # (a continuation byte, the overlong C0/C1, or F5 and up).
    @[AlwaysInline]
    private def self.lead_width(first : UInt8) : Int32
      return 0 if first < 0xC2
      return 2 if first < 0xE0
      return 3 if first < 0xF0
      first < 0xF5 ? 4 : 0
    end

    # The four lead bytes whose SECOND byte is narrower than any continuation byte: E0 and F0
    # (overlong forms), ED (UTF-16 surrogates), F4 (past U+10FFFF).
    @[AlwaysInline]
    private def self.second_in_range?(first : UInt8, second : UInt8) : Bool
      case first
      when 0xE0 then second >= 0xA0
      when 0xED then second < 0xA0
      when 0xF0 then second >= 0x90
      when 0xF4 then second < 0x90
      else           true
      end
    end

    # The compile option `tolerant` adds: PCRE2_MATCH_INVALID_UTF, or nothing where it is not
    # safe to use. It was introduced in PCRE2 10.34 and could loop forever until 10.36; the
    # legacy PCRE1 engine (`-Duse_pcre` / `USE_PCRE1`) rejects it outright. Every package gori
    # ships links a newer PCRE2 (Alpine for the static builds, Ubuntu 24.04 for the snap,
    # Homebrew, nixpkgs), so the fallback only covers a hand-built binary — which then keeps
    # today's validate-per-match behaviour instead of failing to boot.
    TOLERANT_OPTION =
      {% if flag?(:use_pcre) || !(env("USE_PCRE1") || "").empty? %}
        Regex::CompileOptions::None
      {% else %}
        begin
          major, minor = Regex::PCRE2.version_number
          major > 10 || (major == 10 && minor >= 36) ? Regex::CompileOptions::MATCH_INVALID_UTF : Regex::CompileOptions::None
        end
      {% end %}

    # A rule regex that is run over body-sized text, recompiled so PCRE2 does not validate
    # the whole subject as UTF-8 on every call.
    #
    # Without it, each `matches?` / `match` walks the ENTIRE subject once before matching, even
    # when the pattern's literal prefix would have skipped the body in memchr time — and a
    # passive scan runs dozens of patterns over the same 64-256 KiB body. A `sample` of `gori
    # run probe` put ~80% of its time in `_pcre2_valid_utf_8`. The subjects are already repaired
    # (`text` / `subject` above), so every one of those walks answered a settled question.
    #
    # MATCH_INVALID_UTF is the safe way to skip it, where a per-call `NO_UTF_CHECK` is not: that
    # one is undefined behaviour on an invalid subject, while this one still matches it memory-
    # safely (invalid bytes simply never match). A caller that forgets to repair gets a miss
    # where the default would have raised. On valid UTF-8 — every subject the callers hand it —
    # matching is unchanged.
    def self.tolerant(rx : Regex) : Regex
      return rx if TOLERANT_OPTION == Regex::CompileOptions::None
      Regex.new(rx.source, rx.options | TOLERANT_OPTION)
    end

    # The optional prefilter slot of a rule table.
    def self.tolerant(rx : Nil) : Nil
      nil
    end
  end
end
