require "base64"
require "json"
require "compress/gzip"
require "compress/zlib"
require "compress/deflate"
require "big"
require "uri/punycode"
require "../cookie"
require "../jwt/jwe"
require "../raw_json"
require "../proxy/codec/brotli"
require "../proxy/codec/zstd"

module Gori::Decoder
  # The implementations that have no (or no convenient) stdlib equivalent, plus the
  # thin wrappers that turn stdlib raises (Base64::Error, JSON::ParseException,
  # String#hexbytes? nil) into a DecoderError carrying a human message. Kept apart
  # from the catalog (pure data) so the engine is small and testable.
  module Codecs
    extend self

    # ASCII whitespace test — HT/LF/VT/FF/CR (0x09..0x0d) + space. Matches PCRE2's
    # default `\s` class over the ASCII plane, which is all base64/hex/base32
    # payloads ever contain, so this replaces the per-codec `gsub(/\s/, "")` regex
    # with a plain byte compare on the hot path (recompute runs every keystroke).
    private def ascii_ws?(b : UInt8) : Bool
      b == 0x20_u8 || (0x09_u8 <= b <= 0x0d_u8)
    end

    HEX_LOWER = "0123456789abcdef".to_slice
    HEX_UPPER = "0123456789ABCDEF".to_slice

    # Two hex digits, without the String (and the format parse) `"%02X" % b` costs per byte.
    private def write_hex2(io : IO, b : UInt8, digits : Bytes = HEX_UPPER) : Nil
      io.write_byte(digits.unsafe_fetch(b >> 4))
      io.write_byte(digits.unsafe_fetch(b & 0x0f))
    end

    # ---- base64 / hex: stdlib + raise-wrapping ----

    # Tolerant decode: strips whitespace; Base64.decode accepts BOTH the standard
    # and url-safe alphabets and missing padding (so one decoder serves both). The
    # common (no-whitespace) input decodes with zero extra allocation — the byte
    # scan returns the original string untouched instead of the old regex copy.
    def base64_decode(s : String) : Bytes
      Base64.decode(strip_ascii_ws(s))
    rescue ex : Base64::Error
      raise DecoderError.new("invalid base64: #{ex.message}")
    end

    # Return `s` unchanged when it holds no ASCII whitespace (one pass, no alloc);
    # otherwise a filtered copy. Base64 blobs are usually unwrapped, so the fast
    # path is the norm.
    private def strip_ascii_ws(s : String) : String
      bytes = s.to_slice
      return s unless bytes.any? { |b| ascii_ws?(b) }
      String.build(bytes.size) do |io|
        bytes.each { |b| io.write_byte(b) unless ascii_ws?(b) }
      end
    end

    # Optimistic: already-clean hex decodes in place via `hexbytes?` — no cleaning
    # copy. `hexbytes?` rejects any whitespace/':'/'x', so a direct success PROVES
    # the input had no separators (cleaning would be a no-op) and the result is
    # identical to the old `gsub(/0x/i,"").gsub(/[\s:]/,"")` path. Only separator-
    # laden or malformed input falls to the manual single pass below, which drops a
    # literal adjacent "0x"/"0X" (greedy, non-overlapping — the old regex saw the
    # original string, so whitespace removal never manufactures a new "0x") and
    # skips whitespace and ':' everywhere.
    def hex_decode(s : String) : Bytes
      if direct = s.hexbytes?
        return direct
      end
      bytes = s.to_slice
      cleaned = String.build(bytes.size) do |io|
        i = 0
        while i < bytes.size
          b = bytes[i]
          if b == 0x30_u8 && (nx = bytes[i + 1]?) && (nx == 0x78_u8 || nx == 0x58_u8)
            i += 2                           # drop a literal "0x" / "0X"
          elsif ascii_ws?(b) || b == 0x3a_u8 # whitespace or ':'
            i += 1
          else
            io.write_byte(b)
            i += 1
          end
        end
      end
      cleaned.hexbytes? || raise DecoderError.new("invalid hex (odd length or non-hex char)")
    end

    # ---- base32 (RFC 4648, padded) ----
    B32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

    # Symbol bytes for O(1) byte-indexed encode (the string is pure ASCII).
    B32_ENC = B32.to_slice

    # Byte -> 5-bit value, or 0xFF for "not a base32 symbol". Both letter cases fold
    # to the same value so decode needs no whole-string `upcase` copy, and the O(32)
    # `B32.index(c)` linear scan per char becomes a single table load.
    B32_DEC = begin
      t = StaticArray(UInt8, 256).new(0xff_u8)
      B32.each_char_with_index do |c, i|
        t[c.ord] = i.to_u8
        t[c.downcase.ord] = i.to_u8
      end
      t
    end

    def base32_encode(data : Bytes) : String
      # Exact RFC 4648 output length: ceil(n/5) groups of 8 chars. One allocation,
      # filled in place — no String::Builder growth + `to_s` + `s + pad` copies.
      out_size = ((data.size + 4) // 5) * 8
      buf = Bytes.new(out_size)
      n = 0
      acc = 0_u32
      bits = 0
      data.each do |b|
        acc = (acc << 8) | b.to_u32
        bits += 8
        while bits >= 5
          bits -= 5
          buf[n] = B32_ENC[(acc >> bits) & 0x1f]
          n += 1
        end
      end
      if bits > 0
        buf[n] = B32_ENC[(acc << (5 - bits)) & 0x1f]
        n += 1
      end
      while n < out_size # pad to the 8-char group boundary
        buf[n] = 0x3d_u8 # '='
        n += 1
      end
      String.new(buf)
    end

    def base32_decode(s : String) : Bytes
      bytes = s.to_slice
      # A non-ASCII byte means the input may carry Unicode whitespace (nbsp, line/para
      # separators) that the pre-rewrite char decoder skipped via Char#whitespace?. Take the
      # tolerant char scan then, so a base32 blob pasted from a PDF/doc still decodes rather
      # than raising on the whitespace's UTF-8 lead byte. Pure-ASCII keeps the fast byte loop.
      return base32_decode_chars(s) if bytes.any? { |b| b >= 0x80 }
      buf = Bytes.new((bytes.size * 5) // 8 + 1) # upper bound (padding/ws over-counts)
      n = 0
      acc = 0_u32
      bits = 0
      symbols = 0
      padding = 0
      padding_started = false
      bytes.each do |b|
        next if ascii_ws?(b)
        if b == 0x3d_u8
          padding_started = true
          padding += 1
          next
        end
        raise DecoderError.new("base32 data after padding") if padding_started
        v = B32_DEC[b]
        raise DecoderError.new("invalid base32 char: #{b.chr}") if v == 0xff_u8
        symbols += 1
        acc = (acc << 5) | v.to_u32
        bits += 5
        if bits >= 8
          bits -= 8
          buf[n] = ((acc >> bits) & 0xff).to_u8
          n += 1
        end
      end
      validate_base32_tail(symbols, padding)
      buf[0, n]
    end

    # Unicode-whitespace-tolerant base32 decode (rare path): skips ANY whitespace char, not
    # just ASCII, matching the decoder's behavior before the byte-level rewrite.
    private def base32_decode_chars(s : String) : Bytes
      buf = Bytes.new((s.bytesize * 5) // 8 + 1)
      n = 0
      acc = 0_u32
      bits = 0
      symbols = 0
      padding = 0
      padding_started = false
      s.each_char do |c|
        next if c.whitespace?
        if c == '='
          padding_started = true
          padding += 1
          next
        end
        raise DecoderError.new("base32 data after padding") if padding_started
        o = c.ord
        v = o < 256 ? B32_DEC[o.to_u8] : 0xff_u8
        raise DecoderError.new("invalid base32 char: #{c}") if v == 0xff_u8
        symbols += 1
        acc = (acc << 5) | v.to_u32
        bits += 5
        if bits >= 8
          bits -= 8
          buf[n] = ((acc >> bits) & 0xff).to_u8
          n += 1
        end
      end
      validate_base32_tail(symbols, padding)
      buf[0, n]
    end

    # RFC 4648 base32 tails can carry 0, 1, 2, 3, or 4 bytes. Their symbol counts
    # modulo eight are 0, 2, 4, 5, or 7; every other count leaves an impossible group.
    # Unpadded valid tails remain accepted, but explicit padding must match its quantum.
    # Unused low bits are ignored, like the stdlib's Base64 decoder.
    private def validate_base32_tail(symbols : Int32, padding : Int32) : Nil
      tail = symbols % 8
      expected_padding = case tail
                         when 0 then 0
                         when 2 then 6
                         when 4 then 4
                         when 5 then 3
                         when 7 then 1
                         else        raise DecoderError.new("invalid base32 length")
                         end
      if padding > 0 && padding != expected_padding
        raise DecoderError.new("invalid base32 padding")
      end
    end

    # ---- ascii85 (Adobe; 'z' shortcut for an all-zero quad; no <~ ~> wrap) ----
    def ascii85_encode(data : Bytes) : String
      String.build do |io|
        i = 0
        while i < data.size
          n = Math.min(4, data.size - i)
          v = 0_u32
          4.times { |k| v = (v << 8) | (k < n ? data[i + k] : 0_u8).to_u32 }
          if n == 4 && v == 0
            io << 'z'
          else
            digits = StaticArray(UInt8, 5).new(0_u8)
            tmp = v
            5.times { |k| digits[4 - k] = (tmp % 85).to_u8; tmp //= 85 }
            (0..n).each { |k| io << (33_u8 + digits[k]).unsafe_chr }
          end
          i += 4
        end
      end
    end

    def ascii85_decode(s : String) : Bytes
      # Strip only a leading "<~" / trailing "~>" Adobe wrapper at the BOUNDARIES —
      # '<' (60) and '>' (62) are inside the 33..117 alphabet, so an interior one is
      # real data and must NOT be dropped (else most round-trips corrupt).
      body = s.strip
      body = body[2..] if body.starts_with?("<~")
      body = body[0...-2] if body.ends_with?("~>")
      sink = IO::Memory.new
      group = [] of UInt8
      body.each_char do |c|
        next if c.whitespace?
        if c == 'z' && group.empty?
          4.times { sink.write_byte(0_u8) }
        else
          raise DecoderError.new("invalid ascii85 char: #{c}") unless 33 <= c.ord <= 117
          group << (c.ord - 33).to_u8
          if group.size == 5
            flush_ascii85(sink, group)
            group.clear
          end
        end
      end
      flush_ascii85(sink, group) unless group.empty?
      sink.to_slice
    end

    # A full group of 5 → 4 bytes; a partial group of m chars → m-1 bytes (padded
    # with 'u'=84 for the value).
    private def flush_ascii85(sink : IO, group : Array(UInt8)) : Nil
      return if group.empty?
      # A 1-char trailing group is structurally impossible (a partial group is ≥2 chars → ≥1
      # byte); silently emitting 0 bytes would drop data — surface it like other malformed input.
      raise DecoderError.new("truncated ascii85 group (1 leftover char is not decodable)") if group.size == 1
      # Accumulate WIDE and range-check. A group is five base-85 digits packed into 32 bits, so
      # 0xFFFFFFFF ("s8W-!") is the largest one that exists; the old `&*`/`&+` UInt32 accumulate
      # wrapped an out-of-range group into four plausible-looking bytes instead ("uuuuu" decoded
      # to 08 78 0e c4), which is a decoder inventing data — worse than the overflow raise the
      # wrapping was there to avoid. No VALID group reaches here over the ceiling, the 'u'-padded
      # partial groups included: the worst a real 1/2/3-byte tail pads to is 0xFFFFFF54, which
      # is tight (171 to spare) but under it — so this rejects only input no encoder produced.
      v = 0_u64
      5.times { |k| v = v * 85_u64 + (k < group.size ? group[k] : 84_u8).to_u64 }
      raise DecoderError.new("invalid ascii85 group (value overflows 32 bits)") if v > UInt32::MAX
      bytes = StaticArray(UInt8, 4).new(0_u8)
      bytes[0] = (v >> 24).to_u8!
      bytes[1] = (v >> 16).to_u8!
      bytes[2] = (v >> 8).to_u8!
      bytes[3] = v.to_u8!
      (group.size - 1).times { |k| sink.write_byte(bytes[k]) }
    end

    # ---- bignum radix bases (base58 / base36 / base62) — BigInt, O(n^2), so input is capped ----
    B58           = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    BASE36        = "0123456789abcdefghijklmnopqrstuvwxyz"
    BASE62        = Gori::Cookie::BASE62
    B58_MAX_IN    = 4 * 1024 # base58 is for keys/hashes, not blobs
    BASE_X_MAX_IN = 4 * 1024 # same for base36/62 — short IDs and tokens, not blobs

    # Shared bignum radix codec. Leading zero BYTES carry no value through the bignum, so
    # they are preserved out-of-band as leading zero DIGITS (`alphabet[0]`) and restored on
    # decode — the Bitcoin base58 convention, applied uniformly so all three round-trip
    # byte-exactly instead of silently eating a NUL prefix.
    def base_x_encode(data : Bytes, alphabet : String, label : String, max_in : Int32) : String
      raise DecoderError.new("input too large for #{label} (max #{max_in}B)") if data.size > max_in
      radix = alphabet.size
      zeros = 0
      while zeros < data.size && data[zeros] == 0
        zeros += 1
      end
      num = BigInt.new(0)
      data.each { |b| num = num * 256 + b }
      chars = [] of Char
      while num > 0
        num, rem = num.divmod(radix)
        chars << alphabet[rem.to_i]
      end
      String.build do |io|
        zeros.times { io << alphabet[0] }
        chars.reverse_each { |c| io << c }
      end
    end

    # `fold_case` is per-alphabet, not a convenience: base36 is case-insensitive because its
    # alphabet holds one case, while base58/base62 use BOTH cases as distinct digits and
    # folding them would decode a different number.
    def base_x_decode(s : String, alphabet : String, label : String, max_in : Int32, fold_case : Bool) : Bytes
      s = s.strip
      raise DecoderError.new("input too large for #{label}") if s.size > max_in * 2
      radix = alphabet.size
      num = BigInt.new(0)
      # Count leading zero-digit chars over the SAME whitespace-skipping pass as the value
      # accumulation — a stray space inside the leading run would otherwise desync the two.
      leading = 0
      seen_nonzero = false
      s.each_char do |c|
        next if c.whitespace?
        # ASCII-only fold: `Char#downcase` is full Unicode, so KELVIN SIGN (U+212A) folded
        # to `k` and İ to `i` and both decoded as digits of an alphabet they are not in.
        v = alphabet.index(fold_case && c.ascii_uppercase? ? c.downcase : c) || raise DecoderError.new("invalid #{label} char: #{c}")
        if seen_nonzero || v != 0
          seen_nonzero = true
        else
          leading += 1
        end
        num = num * radix + v
      end
      hex = num == 0 ? "" : num.to_s(16)
      hex = "0" + hex if hex.size.odd?
      body = hex.empty? ? Bytes.empty : hex.hexbytes
      sink = IO::Memory.new
      leading.times { sink.write_byte(0_u8) }
      sink.write(body)
      sink.to_slice
    end

    # ---- unicode \uXXXX (surrogate-pair aware) ----
    def unicode_escape(s : String) : String
      String.build do |io|
        reader = Char::Reader.new(s)
        while reader.has_next?
          c = reader.current_char
          cp = c.ord
          reader.next_char
          # A literal `\` ahead of a `u` would read back as the start of an escape (`\u0041`
          # → `A`), and `unicode_unescape` has no `\\`, so it goes out as its own escape.
          if c == '\\' && reader.current_char == 'u'
            io << "\\u005c"
          elsif cp < 0x80
            io << c
          elsif cp <= 0xFFFF
            write_u16_escape(io, cp)
          else
            v = cp - 0x10000
            write_u16_escape(io, 0xD800 + (v >> 10))
            write_u16_escape(io, 0xDC00 + (v & 0x3FF))
          end
        end
      end
    end

    private def write_u16_escape(io : IO, unit : Int32) : Nil
      io << "\\u"
      write_hex2(io, (unit >> 8).to_u8, HEX_LOWER)
      write_hex2(io, (unit & 0xff).to_u8, HEX_LOWER)
    end

    # Parse EXACTLY 4 hex digits at byte offset `at`, or nil. A short run near
    # end-of-string (e.g. `\uAB`) must NOT decode — it stays literal, matching the
    # mid-string case where `\uABX` is left alone because `X` is not a hex digit.
    private def hex4(bytes : Bytes, at : Int32) : Int32?
      hex_n(bytes, at, 4)
    end

    # `hex4` generalized to any fixed width (the C-string escapes need 2 and 8 as well).
    private def hex_n(bytes : Bytes, at : Int32, width : Int32) : Int32?
      return nil if at + width > bytes.size
      v = 0
      width.times do |k|
        # Per CHAR, never `String#to_i?(16)` over the run: that would take `\u+ABC`'s sign.
        d = bytes[at + k].unsafe_chr.to_i?(16)
        return nil unless d
        v = (v << 4) | d
      end
      v
    end

    # Byte-level scan: `\uXXXX` escapes are pure ASCII, and any non-escape byte
    # (incl. UTF-8 continuation bytes of a real multibyte char) is copied verbatim,
    # so the output stays valid without materializing `s.chars` — and without the
    # old O(n^2) `s[at, 4]` char-index slicing on mixed-multibyte input.
    def unicode_unescape(s : String) : String
      bytes = s.to_slice
      len = bytes.size
      String.build(len) do |io|
        i = 0
        while i < len
          if bytes[i] == 0x5c_u8 && bytes[i + 1]? == 0x75_u8 # "\u"
            hi = hex4(bytes, i + 2)
            if hi && 0xD800 <= hi <= 0xDBFF && bytes[i + 6]? == 0x5c_u8 && bytes[i + 7]? == 0x75_u8 &&
               (lo = hex4(bytes, i + 8)) && 0xDC00 <= lo <= 0xDFFF
              io << (0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)).chr
              i += 12
              next
            elsif hi
              # A lone/unpaired surrogate (0xD800..0xDFFF) is not a scalar value; Int#chr
              # would raise a raw ArgumentError, so surface a clean DecoderError instead.
              raise DecoderError.new("invalid unicode escape: unpaired surrogate \\u#{hi.to_s(16)}") if 0xD800 <= hi <= 0xDFFF
              io << hi.chr
              i += 6
              next
            end
          end
          io.write_byte(bytes[i])
          i += 1
        end
      end
    end

    # ---- rot13 ----
    def rot13(s : String) : String
      s.tr("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", "NOPQRSTUVWXYZABCDEFGHIJKLMnopqrstuvwxyzabcdefghijklm")
    end

    # ---- json string unescape (tolerant of bare, unquoted input) ----
    def json_unescape(s : String) : String
      t = s.strip
      quoted = t.size >= 2 && t.starts_with?('"') && t.ends_with?('"')
      # `JSON.parse`, not `String.from_json`: the latter stops at the first complete value and
      # ignores whatever follows it, so `"a" "b"` decoded to `a` and the second half of the
      # input vanished without a word. A decoder that silently drops what it was handed is
      # worse than one that says the input is not a single JSON string.
      JSON.parse(quoted ? t : %("#{t}")).as_s? ||
        raise DecoderError.new("invalid JSON string: not a string literal")
    rescue ex : JSON::ParseException
      raise DecoderError.new("invalid JSON string: #{ex.message}")
    end

    # ---- JWT (header.payload[.signature]) — decode only, no signature verify ----
    def jwt_decode(data : Bytes) : String
      text = String.new(data).strip
      # A five-part JWE is a JWT too, just an encrypted one — its protected header decodes
      # and is the first thing an operator needs. Checked before the JWS path because the
      # segment positions differ: parts[1] there is a wrapped KEY, not the claims.
      if jwe = Gori::Jwt::Jwe.parse(text)
        return Gori::Jwt::Jwe.render(jwe)
      end
      parts = text.split('.')
      raise DecoderError.new("not a JWT (need 2-3 dot-separated parts)") unless parts.size >= 2
      sig = parts[2]?
      String.build do |io|
        io << "// header\n" << pretty_json_segment(parts[0]) << "\n\n"
        io << "// payload\n" << pretty_json_segment(parts[1])
        if sig && !sig.empty?
          io << "\n\n// signature (not verified)\n" << sig
        else
          io << "\n\n// signature: absent"
        end
        # alg:none is a classic auth-bypass — the token is unsigned and anyone can
        # mint one. Surface it prominently rather than decoding it silently as "ok".
        if (alg = Gori::Jwt.claim_s(parts[0], "alg")) && alg.downcase == "none"
          io << "\n\n// WARNING: alg=none — this token is UNSIGNED and can be forged by anyone; never trust it as authentication."
        end
        # >3 segments isn't a plain JWT (JWS). A real 5-part JWE never reaches here (it is
        # rendered above), so what is left is smuggled/obfuscated data riding after a
        # valid-looking JWS prefix — or a JWE-shaped blob whose header carries no `enc`, which
        # is not a JWE either. Silently decoding only parts[0..2] would hide it; surface the
        # extra segments rather than dropping them.
        if parts.size > 3
          extra = parts[3..]
          shape = parts.size == 5 ? "JWE-shaped (5 parts) but not a decodable JWE — no `enc` in the header, or a segment is not base64url" : "not a standard JWT"
          io << "\n\n// WARNING: #{parts.size} dot-separated parts (#{shape}); #{extra.size} extra segment(s) beyond header.payload.signature, shown raw:\n"
          extra.each_with_index(3) { |seg, i| io << "//   [#{i}] #{seg}\n" }
        end
      end
    end

    # Numbers are shown as the digits the token carries (`RawJson`): one claim past
    # Int64/Float64 (an unsigned 64-bit id) used to make the WHOLE segment undecodable.
    private def pretty_json_segment(seg : String) : String
      bytes = Base64.decode(seg) # urlsafe + missing-pad tolerant
      Gori::RawJson.reformat(String.new(bytes), "  ")
    rescue
      "(undecodable segment)"
    end

    # ---- gzip / zlib compress + bounded, tolerant decompress drains ----
    # Deterministic: the gzip header's modification-time is pinned to the epoch
    # instead of the wall clock, so compressing the same bytes always yields the
    # same output (reproducible fixtures / diffs). zlib has no mtime field.
    def gzip_compress(data : Bytes) : Bytes
      io = IO::Memory.new
      writer = Compress::Gzip::Writer.new(io)
      writer.header.modification_time = Time.unix(0)
      writer.write(data)
      writer.close
      io.to_slice
    end

    def zlib_compress(data : Bytes) : Bytes
      io = IO::Memory.new
      Compress::Zlib::Writer.open(io, &.write(data))
      io.to_slice
    end

    def gzip_decompress(data : Bytes) : Bytes
      refuse_empty_stream(data)
      reader = begin
        Compress::Gzip::Reader.new(IO::Memory.new(data))
      rescue ex
        raise DecoderError.new("decompress failed: #{ex.message}")
      end
      drain(reader)
    end

    def zlib_decompress(data : Bytes) : Bytes
      refuse_empty_stream(data)
      reader = begin
        Compress::Zlib::Reader.new(IO::Memory.new(data))
      rescue ex
        raise DecoderError.new("decompress failed: #{ex.message}")
      end
      drain(reader)
    end

    # Raw DEFLATE (RFC 1951) — no zlib/gzip wrapper. Common on the wire: many servers
    # send `Content-Encoding: deflate` as raw deflate, and websocket permessage-deflate
    # is raw. Mirrors zlib_compress/zlib_decompress; reuses the bounded drain.
    def deflate_raw(data : Bytes) : Bytes
      io = IO::Memory.new
      Compress::Deflate::Writer.open(io, &.write(data))
      io.to_slice
    end

    def inflate_raw(data : Bytes) : Bytes
      refuse_empty_stream(data)
      reader = begin
        Compress::Deflate::Reader.new(IO::Memory.new(data))
      rescue ex
        raise DecoderError.new("decompress failed: #{ex.message}")
      end
      drain(reader)
    end

    # Brotli and zstd, the two `Content-Encoding`s a captured body arrives in that Crystal has
    # no stdlib reader for. DECOMPRESS ONLY, and that is the shape of the dependency rather
    # than an omission: gori links `libbrotlidec` (a decoder library — the encoder is a
    # separate `libbrotlienc`) and wraps only libzstd's decompressor, because what the proxy
    # needs is to READ what an origin sent. The workbench inherits exactly that.
    #
    # Both go through `decode_full`, whose second element is the only honest failure signal
    # either format has. Neither library RAISES on a buffer that was never one of its streams:
    # they hand back what they produced, which for garbage is nothing — and "nothing" also
    # describes a valid stream of an empty payload. Guessing from the output length gets one of
    # those two wrong whichever way it guesses, so the rule is `drain`'s, with the reader's own
    # answer supplying the second half: produced nothing AND did not end cleanly is a failure;
    # anything else is kept, truncated bodies included (which is the ordinary case for a body
    # the capture cap cut short).
    def brotli_decompress(data : Bytes) : Bytes
      native("brotli") { Gori::Proxy::Codec::Brotli.decode_full(data, Gori::Decoder::MAX_OUT) }
    end

    def zstd_decompress(data : Bytes) : Bytes
      native("zstd") { Gori::Proxy::Codec::Zstd.decode_full(data, Gori::Decoder::MAX_OUT) }
    end

    private def native(label : String, &) : Bytes
      out, clean = yield
      raise DecoderError.new("#{label} decompress failed: not a #{label} stream") if out.empty? && !clean
      out
    rescue ex : Gori::Error
      raise ex if ex.is_a?(DecoderError)
      raise DecoderError.new("#{label} decompress failed: #{ex.message}")
    end

    # MessagePack and CBOR rendered as JSON text (`Gori::Msgpack`, `Gori::Cbor`). Both readers
    # never raise and never invent: a type JSON has no room for comes back named (`$bin`,
    # `$ext`, `$tag`, `$bignum`), and a document that runs out of input renders what it read.
    #
    # Tolerance is `drain`'s rule, two formats over: a body that decoded PART of itself keeps
    # what it produced (the ordinary case for a body cut short by the capture cap), and only
    # one that produced nothing at all is a failure. `null` from an incomplete parse IS that
    # nothing — the first byte was not a value the reader could take.
    def msgpack_to_json(data : Bytes) : Bytes
      document(Gori::Msgpack.render(data), "msgpack", "MessagePack")
    end

    def cbor_to_json(data : Bytes) : Bytes
      document(Gori::Cbor.render(data), "cbor", "CBOR")
    end

    # ---- native serialization: Java / .NET ViewState / PHP / Python pickle ----
    #
    # All four take BYTES rather than text, `Php` included: a PHP `s:` payload is a byte count
    # and the bytes behind it are whatever the application put there, so a `text` converter's
    # UTF-8 gate would refuse a perfectly ordinary serialized blob carrying binary.

    def plist_to_json(data : Bytes) : Bytes
      serialized(Gori::Decoder::Serialized::Plist.render(data), "plist-decode", "Apple property list")
    end

    def java_to_json(data : Bytes) : Bytes
      serialized(Gori::Decoder::Serialized::Java.render(data), "java-deserialize", "Java serialized stream")
    end

    def viewstate_to_json(data : Bytes) : Bytes
      serialized(Gori::Decoder::Serialized::DotnetViewState.render(data), "dotnet-viewstate", "ViewState")
    end

    def php_to_json(data : Bytes) : Bytes
      serialized(Gori::Decoder::Serialized::Php.render(data), "php-unserialize", "PHP serialize() value")
    end

    def pickle_to_json(data : Bytes) : Bytes
      serialized(Gori::Decoder::Serialized::Pickle.render(data), "pickle-disasm", "pickle stream")
    end

    # As permissive as `document` and refused on a different test. Three of the four readers
    # write an ENVELOPE (`{"$format": …}`) before they read the first value, so "the whole
    # rendering is one `$partial` marker" — the test `document` makes — can never be true for
    # them. `decoded` is the same question asked where it still has an answer: did the reader
    # make anything at all of these bytes, or only of the header it wrote itself?
    private def serialized(r : Gori::BinaryDocument::Rendering, label : String, name : String) : Bytes
      raise DecoderError.new("#{label} decode failed: not a #{name}") unless r.decoded
      r.json.to_slice
    end

    private def document(r : Gori::BinaryDocument::Rendering, label : String, name : String) : Bytes
      # A converter is the one place the operator has ALREADY decided what the bytes are — they
      # typed the name — so this is far more permissive than the content-type-driven panes: it
      # fails only when the reader could not take the FIRST VALUE at all, and keeps everything
      # else, truncation included.
      #
      # "The whole rendering is one marker" is what that looks like: a document that got
      # anywhere renders a container or a scalar and carries its marker inside. (A body whose
      # own top-level value is a map spelled `{"$partial": …}` renders the same text and is kept
      # — it parsed, so `complete` is true. That collision is the one this projection accepts
      # everywhere, and it errs toward keeping the document here.)
      if !r.complete && r.json.starts_with?(%({"$partial"))
        raise DecoderError.new("#{label} decode failed: not a #{name} document")
      end
      r.json.to_slice
    end

    # No bytes is not a stream. `Compress::Gzip::Reader` does not raise on an empty IO (the
    # zlib and raw readers do), so `base64-decode > gunzip` over a blank value reported Ok
    # with empty output — one of the three said nothing where its siblings said "failed".
    private def refuse_empty_stream(data : Bytes) : Nil
      raise DecoderError.new("decompress failed: empty input") if data.empty?
    end

    # Drain a decompression reader into memory, capped at MAX_OUT (no zip-bombs).
    # Tolerant of a CUT stream: a mid-stream error keeps whatever was decoded; an immediate
    # failure (nothing decoded) raises a DecoderError. Mirrors content_decode.cr's read_all.
    #
    # The CAP is not tolerant, deliberately. Stopping at `>= MAX_OUT` handed the chain a slice
    # whose size depended on where the reader's last 64 KiB chunk happened to land: landing
    # exactly ON the ceiling passed `Chain.run`'s `size > max_out` gate, so the step reported
    # Ok for output that had been silently cut, while one byte over it the same bomb failed
    # with "output exceeds …". Same input, two answers, decided by chunk alignment. One byte
    # PAST the ceiling is what proves the stream had more to give — a stream that decompresses
    # to exactly MAX_OUT is not a bomb and still succeeds — so failing there gives every
    # over-cap decompress the single answer the chain's own guard already gives.
    private def drain(reader : IO, max_out : Int32 = Gori::Decoder::MAX_OUT) : Bytes
      sink = IO::Memory.new
      buf = Bytes.new(64 * 1024)
      begin
        while (n = reader.read(buf)) > 0
          sink.write(buf[0, n])
          raise DecoderError.new("decompress output exceeds #{max_out} bytes (decompression bomb?)") if sink.bytesize > max_out
        end
      rescue ex : DecoderError
        raise ex # the cap, not a stream fault — never softened into a partial result
      rescue ex
        raise DecoderError.new("decompress failed: #{ex.message}") if sink.bytesize == 0
        # A CHECKSUM mismatch is corruption, not a cut: the stream reached its trailer and
        # the trailer disagrees with the bytes, so the output is not what was compressed.
        # Keeping it as an Ok step (the cut-stream tolerance above) called a damaged body
        # a clean decode with nothing on the row to say so.
        raise DecoderError.new("decompress failed: #{ex.message} (corrupt stream)") if checksum_error?(ex)
      end
      sink.to_slice
    end

    # Once a reader is constructed, `Compress::Gzip::Error` / `Compress::Zlib::Error` are raised
    # ONLY by the trailer checks (gzip's CRC-32 and ISIZE, zlib's Adler-32) and by garbage where
    # a further gzip member's header should be — all corruption. A genuine cut surfaces as
    # `IO::EOFError` or `Compress::Deflate::Error`, so the type is the signal, not the message.
    private def checksum_error?(ex : Exception) : Bool
      ex.is_a?(Compress::Gzip::Error) || ex.is_a?(Compress::Zlib::Error)
    end

    # ---- byte-oriented number bases (space-separated, matches CyberChef To/From) ----
    # The buffer to open with for `per_byte` characters a byte. Past `MAX_OUT` the step fails on
    # its size anyway, and the product may not fit an Int32.
    private def room_for(size : Int32, per_byte : Int32) : Int32
      {size.to_i64 * per_byte, Gori::Decoder::MAX_OUT.to_i64}.min.to_i
    end

    def decimal_encode(data : Bytes) : String
      String.build do |io|
        data.each_with_index do |b, i|
          io << ' ' if i > 0
          io << b
        end
      end
    end

    def binary_encode(data : Bytes) : String
      String.build(room_for(data.size, 9)) do |io|
        data.each_with_index do |b, i|
          io.write_byte(0x20_u8) if i > 0
          7.downto(0) { |k| io.write_byte(0x30_u8 + ((b >> k) & 1)) }
        end
      end
    end

    def octal_encode(data : Bytes) : String
      String.build(room_for(data.size, 4)) do |io|
        data.each_with_index do |b, i|
          io.write_byte(0x20_u8) if i > 0
          io.write_byte(0x30_u8 + (b >> 6)) if b >= 0o100
          io.write_byte(0x30_u8 + ((b >> 3) & 7)) if b >= 0o10
          io.write_byte(0x30_u8 + (b & 7))
        end
      end
    end

    # Split on whitespace/commas; every token must parse in `base` and fit a byte.
    def parse_numbers(s : String, base : Int32) : Bytes
      if plain = parse_plain_numbers(s.to_slice, base)
        return plain
      end
      toks = s.split(/[\s,]+/).reject(&.empty?)
      out = Bytes.new(toks.size)
      toks.each_with_index do |t, i|
        v = t.to_i?(base)
        raise DecoderError.new("invalid base-#{base} value: #{t.inspect}") unless v && 0 <= v <= 255
        out[i] = v.to_u8
      end
      out
    end

    # `parse_numbers` over a list of bare digits, the only thing the encoders above write: no
    # String per number. nil for anything else — a sign, a value past 255, Unicode whitespace,
    # a stray character — which the general path reads or names in its error.
    private def parse_plain_numbers(bytes : Bytes, base : Int32) : Bytes?
      count = 0
      inside = false
      bytes.each do |b|
        separator = ascii_ws?(b) || b == 0x2c_u8 # ','
        count += 1 if !separator && !inside
        inside = !separator
      end
      out = Bytes.new(count)
      at = 0
      value = -1 # no digit of the current number read yet
      bytes.each do |b|
        if ascii_ws?(b) || b == 0x2c_u8
          next if value < 0
          out[at] = value.to_u8
          at += 1
          value = -1
          next
        end
        digit = b.to_i - 0x30
        return nil unless 0 <= digit < base
        value = {value, 0}.max * base + digit
        return nil if value > 255
      end
      out[at] = value.to_u8 if value >= 0
      out
    end

    # Percent-encode EVERY byte (%XX, uppercase) — WAF-bypass style. Contrast with the
    # url-encode converter (URI.encode_www_form), which only escapes reserved chars.
    def url_encode_all(data : Bytes) : String
      String.build(data.size * 3) do |io|
        data.each do |b|
          io.write_byte(0x25_u8) # '%'
          write_hex2(io, b)
        end
      end
    end

    # Numeric entity-encode EVERY code point (&#xNN;, lowercase hex) — WAF-bypass style.
    def html_encode_all(s : String) : String
      String.build(s.bytesize * 6) do |io|
        s.each_char do |ch|
          io << "&#x"
          ch.ord.to_s(io, 16)
          io << ";"
        end
      end
    end

    # ROT47: rotate printable ASCII 33..126 by 47 (mod 94); all else passes through.
    # Self-inverse — applying it twice restores the original.
    ROT47_FROM = String.new(Bytes.new(94) { |i| (33 + i).to_u8 })
    ROT47_TO   = ROT47_FROM[47..] + ROT47_FROM[...47]

    def rot47(s : String) : String
      s.tr(ROT47_FROM, ROT47_TO)
    end

    # ---- quoted-printable (RFC 2045) ----
    # Break budget. A line-final space is promoted to "=20" (+2 chars) and a soft break
    # adds the trailing '=', so 73 is the largest width that still fits the RFC's 76.
    QP_SOFT_LIMIT = 73

    # CR and LF are encoded rather than emitted literally, which is what makes the encoder
    # byte-exact: a hard line break in the data survives as =0D=0A and can never be mistaken
    # for one of the soft breaks the encoder itself inserts.
    def quoted_printable_encode(data : Bytes) : String
      String.build(data.size) do |io|
        width = 0
        blank = nil.as(UInt8?) # a space or tab read last: how it is written depends on what follows
        data.each do |b|
          literal = b == 0x20_u8 || b == 0x09_u8 || (33_u8 <= b <= 126_u8 && b != 0x3d_u8)
          size = literal ? 1 : 3
          if width + size > QP_SOFT_LIMIT
            blank = qp_line_end(io, blank)
            io << "=\r\n"
            width = 0
          end
          width += size
          if held = blank
            io.write_byte(held)
            blank = nil
          end
          if b == 0x20_u8 || b == 0x09_u8
            blank = b
          elsif literal
            io.write_byte(b)
          else
            io.write_byte(0x3d_u8)
            write_hex2(io, b)
          end
        end
        qp_line_end(io, blank)
      end
    end

    # Trailing whitespace does not survive transport (MTAs strip it), so a line-final space
    # or tab is promoted to its =XX form — before a soft break and at the very end alike.
    private def qp_line_end(io : IO, blank : UInt8?) : Nil
      return unless blank
      io.write_byte(0x3d_u8)
      write_hex2(io, blank)
    end

    # Tolerant: a '=' that starts neither a soft break nor a valid =XX pair is kept verbatim
    # rather than raising, so a partially-mangled MIME body still yields its readable parts.
    def quoted_printable_decode(s : String) : Bytes
      bytes = s.to_slice
      sink = IO::Memory.new(bytes.size)
      i = 0
      while i < bytes.size
        if bytes[i] == 0x3d_u8 # '='
          if bytes[i + 1]? == 0x0d_u8 && bytes[i + 2]? == 0x0a_u8
            i += 3 # soft break "=\r\n"
            next
          elsif bytes[i + 1]? == 0x0a_u8
            i += 2 # soft break "=\n" (bare LF — common in stored bodies)
            next
          elsif v = hex_n(bytes, i + 1, 2)
            sink.write_byte(v.to_u8)
            i += 3
            next
          end
        end
        sink.write_byte(bytes[i])
        i += 1
      end
      sink.to_slice
    end

    # ---- RFC 2047 encoded words (UTF-8 output; Q and B) ----

    # An encoded-word has 75 octets total; `=?UTF-8?X?` plus `?=` takes 12. Q leaves
    # room for 63 encoded-text characters, while Base64 uses at most 60 characters
    # (45 source octets). Chunks stay on UTF-8 character boundaries so each word is
    # independently decodable.
    RFC2047_Q_MAX = 63
    RFC2047_B_MAX = 45

    def rfc2047_q_encode(s : String) : String
      return "" if s.empty?
      chunks = [] of String
      chunk = IO::Memory.new(RFC2047_Q_MAX)
      s.each_char do |char|
        width = 0
        char.each_byte { |b| width += b == 0x20_u8 || rfc2047_q_literal?(b) ? 1 : 3 }
        if chunk.bytesize + width > RFC2047_Q_MAX && chunk.bytesize > 0
          chunks << chunk.to_s
          chunk.clear
        end
        char.each_byte { |b| rfc2047_write_q(chunk, b) }
      end
      chunks << chunk.to_s if chunk.bytesize > 0
      rfc2047_words(chunks, 'Q')
    end

    def rfc2047_b_encode(s : String) : String
      return "" if s.empty?
      chunks = [] of String
      chunk = IO::Memory.new(RFC2047_B_MAX)
      s.each_char do |char|
        if chunk.bytesize + char.bytesize > RFC2047_B_MAX && chunk.bytesize > 0
          chunks << Base64.strict_encode(chunk.to_slice)
          chunk.clear
        end
        chunk << char
      end
      chunks << Base64.strict_encode(chunk.to_slice) if chunk.bytesize > 0
      rfc2047_words(chunks, 'B')
    end

    private def rfc2047_words(chunks : Array(String), encoding : Char) : String
      String.build do |io|
        chunks.each_with_index do |chunk, index|
          io << "\r\n " unless index == 0
          io << "=?UTF-8?" << encoding << '?' << chunk << "?="
        end
      end
    end

    private def rfc2047_q_literal?(b : UInt8) : Bool
      33_u8 <= b <= 126_u8 && b != 0x3d_u8 && b != 0x3f_u8 && b != 0x5f_u8
    end

    private def rfc2047_write_q(io : IO, b : UInt8) : Nil
      if b == 0x20_u8
        io << '_'
      elsif rfc2047_q_literal?(b)
        io.write_byte(b)
      else
        io.write_byte(0x3d_u8)
        write_hex2(io, b)
      end
    end

    # Decode every well-formed encoded-word in a header-like value. Malformed marker
    # text stays literal (a word with a space, bad Q/B data, or bytes its charset
    # cannot decode), but a recognized word with an unsupported charset or the wrong
    # forced encoding fails clearly. Linear whitespace between adjacent words is
    # ignored as RFC 2047 requires, and adjacent same-charset words are joined BEFORE
    # charset decoding (§5: a multibyte character may be split across words);
    # whitespace beside ordinary text is preserved.
    def rfc2047_decode(s : String, required_encoding : UInt8? = nil) : String
      bytes = s.to_slice
      sink = IO::Memory.new(bytes.size)
      i = 0
      while i < bytes.size
        if word = rfc2047_word_at(bytes, i, required_encoding)
          words = [{i, word}]
          data = IO::Memory.new
          data.write(word.data)
          i = word.next_pos
          resume = nil.as(Int32?)
          while (gap_end = rfc2047_fws_end(bytes, i)) > i && (following = rfc2047_word_at(bytes, gap_end, required_encoding))
            if rfc2047_charset_key(following.charset) != rfc2047_charset_key(word.charset)
              resume = gap_end # a charset change ends the run; the gap between words is still dropped
              break
            end
            words << {gap_end, following}
            data.write(following.data)
            i = following.next_pos
          end
          if text = (rfc2047_charset_decode(word.charset, data.to_slice) rescue nil)
            sink << text
            i = resume if resume
          elsif rfc2047_write_words(sink, bytes, words)
            i = resume if resume # the run ended on a decoded word, so its gap to the next is dropped
          end
          next
        end

        width = utf8_char_width(bytes[i])
        width.times { |offset| sink.write_byte(bytes[i + offset]) }
        i += width
      end
      String.new(sink.to_slice)
    end

    # A run whose joined bytes did not decode, word by word: one bad word used to leave every
    # valid neighbour literal too. A word that decodes alone is written decoded; one that does not
    # stays literal, and so does the whitespace beside it (it is ordinary text now).
    #
    # Answers whether the LAST word decoded, so the caller knows whether the gap after the run
    # sits between two encoded-words (dropped) or beside literal text (kept).
    private def rfc2047_write_words(sink : IO, bytes : Bytes, words : Array({Int32, Rfc2047RawWord})) : Bool
      prev_end = nil.as(Int32?)
      prev_literal = false
      words.each do |(start, w)|
        text = (rfc2047_charset_decode(w.charset, w.data) rescue nil)
        if pe = prev_end
          sink.write(bytes[pe, start - pe]) if prev_literal || text.nil?
        end
        text ? (sink << text) : sink.write(bytes[start, w.next_pos - start])
        prev_literal = text.nil?
        prev_end = w.next_pos
      end
      !prev_literal
    end

    # The charset names `rfc2047_charset_decode` treats as one, so `utf-8` beside `UTF8` still
    # joins into one run (a character may be split across them).
    private def rfc2047_charset_key(charset : String) : String
      case cs = charset.downcase
      when "utf8"                           then "utf-8"
      when "ascii"                          then "us-ascii"
      when "iso8859-1", "latin1", "latin-1" then "iso-8859-1"
      when "cp1252"                         then "windows-1252"
      else                                       cs
      end
    end

    # A single encoded-word, payload-decoded but not yet charset-decoded: adjacent words are
    # joined on these raw bytes first, so a multibyte character split across two words decodes.
    private record Rfc2047RawWord, charset : String, data : Bytes, next_pos : Int32

    # nil = not a well-formed encoded-word (the caller keeps the text literal). A recognized
    # word still raises for an unsupported charset or a forced encoding it does not carry.
    private def rfc2047_word_at(bytes : Bytes, start : Int32, required_encoding : UInt8? = nil) : Rfc2047RawWord?
      return nil unless bytes[start]? == 0x3d_u8 && bytes[start + 1]? == 0x3f_u8 # =?
      charset_start = start + 2
      charset_end = rfc2047_charset_end(bytes, charset_start)
      return nil unless charset_end && charset_end > charset_start && charset_end < bytes.size

      encoding = rfc2047_word_encoding(bytes, charset_end + 1)
      return nil unless encoding

      text_start = charset_end + 3
      text_end = rfc2047_encoded_text_end(bytes, text_start)
      return nil unless text_end

      # RFC 2231 §5: `charset*language` — the language tag does not affect decoding.
      charset = String.new(bytes[charset_start, charset_end - charset_start]).partition('*')[0]
      rfc2047_check_word(charset, encoding, required_encoding)
      decoded = rfc2047_decode_payload(String.new(bytes[text_start, text_end - text_start]), encoding) rescue nil
      return nil unless decoded
      Rfc2047RawWord.new(charset, decoded, text_end + 2)
    end

    private def rfc2047_check_word(charset : String, encoding : UInt8, required_encoding : UInt8?) : Nil
      raise DecoderError.new("unsupported RFC 2047 charset: #{charset}") unless rfc2047_supported_charset?(charset)
      if required_encoding && encoding != required_encoding
        raise DecoderError.new("expected RFC 2047 #{required_encoding.chr} encoded-word")
      end
    end

    private def rfc2047_charset_end(bytes : Bytes, start : Int32) : Int32?
      i = start
      while i < bytes.size && bytes[i] != 0x3f_u8
        return nil unless 33_u8 <= bytes[i] <= 126_u8
        i += 1
      end
      i
    end

    private def rfc2047_word_encoding(bytes : Bytes, start : Int32) : UInt8?
      return nil if start + 1 >= bytes.size || bytes[start + 1] != 0x3f_u8
      encoding = bytes[start]
      encoding -= 0x20_u8 if 0x61_u8 <= encoding <= 0x7a_u8
      return nil unless encoding == 'Q'.ord.to_u8 || encoding == 'B'.ord.to_u8
      encoding
    end

    private def rfc2047_encoded_text_end(bytes : Bytes, start : Int32) : Int32?
      i = start
      while i + 1 < bytes.size
        # RFC 2047 §5: encoded-text is printable ASCII with no space.
        return nil if bytes[i] <= 0x20_u8 || bytes[i] > 126_u8
        if bytes[i] == 0x3f_u8
          return nil unless bytes[i + 1] == 0x3d_u8 # a '?' inside encoded-text is invalid
          return i == start ? nil : i               # empty encoded-text is not an encoded-word
        end
        i += 1
      end
      nil
    end

    private def rfc2047_decode_payload(encoded_text : String, encoding : UInt8) : Bytes
      if encoding == 'Q'.ord.to_u8
        rfc2047_q_decode(encoded_text)
      else
        rfc2047_b_decode(encoded_text)
      end
    end

    private def rfc2047_q_decode(s : String) : Bytes
      bytes = s.to_slice
      sink = IO::Memory.new(bytes.size)
      i = 0
      while i < bytes.size
        b = bytes[i]
        if b == 0x5f_u8 # '_' represents SPACE in encoded-word Q, unlike body QP
          sink.write_byte(0x20_u8)
          i += 1
        elsif b == 0x3d_u8
          value = hex_n(bytes, i + 1, 2) || raise DecoderError.new("invalid RFC 2047 Q escape")
          sink.write_byte(value.to_u8)
          i += 3
        elsif 33_u8 <= b <= 126_u8 && b != 0x3f_u8
          sink.write_byte(b)
          i += 1
        else
          raise DecoderError.new("invalid RFC 2047 Q character")
        end
      end
      sink.to_slice
    end

    private def rfc2047_b_decode(s : String) : Bytes
      bytes = s.to_slice
      unless rfc2047_base64_valid?(bytes)
        raise DecoderError.new("invalid RFC 2047 Base64 data")
      end
      Base64.decode(s)
    rescue ex : Base64::Error
      raise DecoderError.new("invalid RFC 2047 Base64 data: #{ex.message}")
    end

    private def rfc2047_base64_valid?(bytes : Bytes) : Bool
      return false if bytes.empty? || bytes.size % 4 != 0
      padding = 0
      i = bytes.size - 1
      while i >= 0 && bytes[i] == 0x3d_u8
        padding += 1
        i -= 1
      end
      return false if padding > 2 || i < 0
      (0..i).each do |index|
        b = bytes[index]
        return false unless (65_u8..90_u8).includes?(b) || (97_u8..122_u8).includes?(b) ||
                            (48_u8..57_u8).includes?(b) || b == 0x2b_u8 || b == 0x2f_u8
      end
      true
    end

    private def rfc2047_supported_charset?(charset : String) : Bool
      case charset.downcase
      when "utf-8", "utf8", "us-ascii", "ascii", "iso-8859-1", "iso8859-1", "latin1", "latin-1", "windows-1252", "cp1252"
        true
      else
        false
      end
    end

    private def rfc2047_charset_decode(charset : String, data : Bytes) : String
      # Through `rfc2047_charset_key`, so the aliases a run joins on and the ones decoded here
      # are one list.
      case rfc2047_charset_key(charset)
      when "utf-8"
        text = String.new(data)
        raise DecoderError.new("invalid UTF-8 in RFC 2047 encoded-word") unless text.valid_encoding?
        text
      when "us-ascii"
        raise DecoderError.new("non-ASCII byte in RFC 2047 US-ASCII word") if data.any? { |b| b >= 0x80 }
        String.new(data)
      when "iso-8859-1"
        String.build { |io| data.each { |b| io << b.to_i.chr } }
      when "windows-1252"
        String.build { |io| data.each { |b| io << windows_1252_scalar(b).chr } }
      else
        raise DecoderError.new("unsupported RFC 2047 charset: #{charset}")
      end
    end

    WINDOWS_1252_SPECIAL_SCALARS = {
      0x80_u8 => 0x20ac, 0x82_u8 => 0x201a, 0x83_u8 => 0x0192, 0x84_u8 => 0x201e,
      0x85_u8 => 0x2026, 0x86_u8 => 0x2020, 0x87_u8 => 0x2021, 0x88_u8 => 0x02c6,
      0x89_u8 => 0x2030, 0x8a_u8 => 0x0160, 0x8b_u8 => 0x2039, 0x8c_u8 => 0x0152,
      0x8e_u8 => 0x017d, 0x91_u8 => 0x2018, 0x92_u8 => 0x2019, 0x93_u8 => 0x201c,
      0x94_u8 => 0x201d, 0x95_u8 => 0x2022, 0x96_u8 => 0x2013, 0x97_u8 => 0x2014,
      0x98_u8 => 0x02dc, 0x99_u8 => 0x2122, 0x9a_u8 => 0x0161, 0x9b_u8 => 0x203a,
      0x9c_u8 => 0x0153, 0x9e_u8 => 0x017e, 0x9f_u8 => 0x0178,
    }

    private def windows_1252_scalar(byte : UInt8) : Int32
      WINDOWS_1252_SPECIAL_SCALARS[byte]? || byte.to_i
    end

    private def rfc2047_fws_end(bytes : Bytes, start : Int32) : Int32
      i = start
      loop do
        if bytes[i]? == 0x20_u8 || bytes[i]? == 0x09_u8
          i += 1
        elsif bytes[i]? == 0x0d_u8 && bytes[i + 1]? == 0x0a_u8 &&
              (bytes[i + 2]? == 0x20_u8 || bytes[i + 2]? == 0x09_u8)
          i += 2
        else
          break
        end
      end
      i
    end

    private def utf8_char_width(lead : UInt8) : Int32
      case lead
      when 0x00_u8..0x7f_u8 then 1
      when 0xc2_u8..0xdf_u8 then 2
      when 0xe0_u8..0xef_u8 then 3
      else                       4
      end
    end

    # ---- codepoint overflow (Unicode scalar -> low byte) ----

    # This models the common mod-256 mistake explicitly: U+0140 becomes 0x40 ('@').
    # It returns bytes, so a following `hex-encode` step makes non-printable results
    # inspectable without pretending they are UTF-8 text.
    def codepoint_overflow(data : Bytes) : Bytes
      s = String.new(data)
      raise DecoderError.new("codepoint-overflow: input is not valid UTF-8 text") unless s.valid_encoding?
      sink = IO::Memory.new(s.size)
      s.each_char { |char| sink.write_byte((char.ord & 0xff).to_u8) }
      sink.to_slice
    end

    # ---- Windows ANSI Best-Fit target-side preview ----

    WINDOWS_BESTFIT_CODE_PAGES = BestFitData::TABLES.keys.sort!

    @@windows_bestfit_cache : Hash(Int32, Hash(Int32, Int32)) = {} of Int32 => Hash(Int32, Int32)

    # Apply Microsoft's Unicode-to-ANSI best-fit mapping and decode its output through
    # the selected code page. Characters with no WCTABLE entry become that page's
    # default '?', matching WideCharToMultiByte's default-character behavior. That API
    # walks UTF-16 code units, so a character above U+FFFF (a surrogate pair) becomes
    # two defaults: "😀" -> "??".
    def windows_bestfit_preview(s : String, code_page : Int32) : String
      table = windows_bestfit_table(code_page)
      String.build(s.bytesize) do |io|
        s.each_char do |char|
          if mapped = table[char.ord]?
            io << mapped.unsafe_chr
          else
            (char.ord > 0xffff ? 2 : 1).times { io << '?' }
          end
        end
      end
    end

    private def windows_bestfit_table(code_page : Int32) : Hash(Int32, Int32)
      @@windows_bestfit_cache[code_page]? || begin
        raw = BestFitData::TABLES[code_page]?
        raise DecoderError.new("unsupported Windows Best-Fit code page: #{code_page}") unless raw

        table = {} of Int32 => Int32
        raw.each_line do |line|
          source, target = line.split('\t')
          table[source.to_i(16)] = target.to_i(16)
        end
        @@windows_bestfit_cache[code_page] = table
      end
    end

    # ---- punycode / IDN (RFC 3492 bootstring, via URI::Punycode) ----
    PUNY_MAX_IN = 4096

    # Domain-aware, because that is the only form an operator ever holds: each dot-separated
    # label carrying non-ASCII becomes "xn--" + its bootstring encoding, and a pure-ASCII
    # label passes through untouched (so a plain hostname is its own encoding).
    #
    # A non-ASCII label is first run through the RFC 3490 ToASCII step-2 map — case-fold +
    # NFC — BEFORE the RFC 3492 bootstring, so the result is the ACE label a resolver actually
    # produces (MÜNCHEN -> xn--mnchen-3ya, not the raw-bootstring xn--MNCHEN-psa; the Cyrillic
    # МОСКВА even differs in the bootstring DIGITS, not just case, because its lowercase code
    # points are distinct characters). Without this map the advertised homoglyph -> punycode
    # homograph workflow would emit hostnames that resolve to nothing. A pure-ASCII label is
    # already its own ACE form and passes through with its case intact, matching Python's idna
    # ToASCII, which nameprep-maps only labels that carry non-ASCII.
    def punycode_encode(s : String) : String
      raise DecoderError.new("input too large for punycode (max #{PUNY_MAX_IN} chars)") if s.size > PUNY_MAX_IN
      s.split('.').map do |label|
        next label if label.ascii_only?
        "xn--" + puny_encode_label(label.downcase.unicode_normalize(:nfc))
      end.join('.')
    end

    def punycode_decode(s : String) : String
      raise DecoderError.new("input too large for punycode (max #{PUNY_MAX_IN} chars)") if s.size > PUNY_MAX_IN
      s.split('.').map { |label| puny_decode_label_maybe(label) }.join('.')
    end

    # Only an "xn--" label carries bootstring data; everything else is already the name it
    # decodes to, so it passes through untouched.
    private def puny_decode_label_maybe(label : String) : String
      label.size > 4 && label[0, 4].downcase == "xn--" ? puny_decode_label(label[4..]) : label
    end

    # `URI::Punycode.encode` raises a bare `Exception` on overflow, the only way it fails.
    private def puny_encode_label(label : String) : String
      # Non-ASCII that downcase+NFC folds to ASCII (U+212A KELVIN SIGN -> "k"): RFC 3492 still
      # writes the basic run plus its delimiter, which `URI::Punycode.encode` skips.
      return "#{label}-" if label.ascii_only? && !label.empty?
      URI::Punycode.encode(label)
    rescue Exception
      raise DecoderError.new("punycode overflow")
    end

    # Two refusals `URI::Punycode.decode` does not make, which it would otherwise answer with
    # garbage. RFC 3492 §6.2: the basic-code-point run ends at the LAST delimiter, and a
    # delimiter at index 0 means there is no basic run at all — that '-' then has to parse as
    # a digit, which it cannot. And the basic run is ASCII by definition.
    private def puny_decode_label(s : String) : String
      delim = s.rindex('-')
      raise DecoderError.new("invalid punycode digit: -") if delim == 0
      if delim && (c = s[0, delim].each_char.find { |ch| !ch.ascii? })
        raise DecoderError.new("invalid punycode: non-ASCII '#{c}' in the basic part")
      end
      URI::Punycode.decode(s)
    rescue OverflowError
      raise DecoderError.new("punycode overflow")
    rescue ex : ArgumentError # a bad digit, a truncated integer, or not a Unicode scalar value
      raise DecoderError.new("invalid punycode: #{ex.message}")
    end

    # A code point a `Char` may hold: in range and not a surrogate. Used by the numeric
    # character-reference decoders.
    private def unicode_scalar?(n : Int32) : Bool
      0 <= n <= 0x10FFFF && !(0xD800 <= n <= 0xDFFF)
    end

    # ---- HTML (named + numeric character references, HTML5 text rules) ----
    # The named references HTML5 decodes WITHOUT a closing ';' (the "legacy" entries of the
    # named character reference table). Every other name needs its ';': `&lang=en` stays
    # `&lang=en`, while `&copy=` and `&not` still decode, as they do in a browser.
    HTML_LEGACY_ENTITIES = Set{
      "AElig", "AMP", "Aacute", "Acirc", "Agrave", "Aring", "Atilde", "Auml", "COPY", "Ccedil",
      "ETH", "Eacute", "Ecirc", "Egrave", "Euml", "GT", "Iacute", "Icirc", "Igrave", "Iuml",
      "LT", "Ntilde", "Oacute", "Ocirc", "Ograve", "Oslash", "Otilde", "Ouml", "QUOT", "REG",
      "THORN", "Uacute", "Ucirc", "Ugrave", "Uuml", "Yacute", "aacute", "acirc", "acute", "aelig",
      "agrave", "amp", "aring", "atilde", "auml", "brvbar", "ccedil", "cedil", "cent", "copy",
      "curren", "deg", "divide", "eacute", "ecirc", "egrave", "eth", "euml", "frac12", "frac14",
      "frac34", "gt", "iacute", "icirc", "iexcl", "igrave", "iquest", "iuml", "laquo", "lt",
      "macr", "micro", "middot", "nbsp", "not", "ntilde", "oacute", "ocirc", "ograve", "ordf",
      "ordm", "oslash", "otilde", "ouml", "para", "plusmn", "pound", "quot", "raquo", "reg",
      "sect", "shy", "sup1", "sup2", "sup3", "szlig", "thorn", "times", "uacute", "ucirc",
      "ugrave", "uml", "uuml", "yacute", "yen", "yuml",
    }

    # Longest legacy name (6) and longest full entity name (31). Deriving them from the tables
    # caps the lookups without a hand-typed number going stale, and keeps a long `&name` run
    # from a quadratic prefix scan — "&" + "a"*200_000 was 8.4 s before the cap (#1721).
    HTML_LEGACY_MAX = HTML_LEGACY_ENTITIES.max_of(&.size)
    HTML_ENTITY_MAX = {HTML::SINGLE_CHAR_ENTITIES.max_of { |k, _| k.size },
                       HTML::DOUBLE_CHAR_ENTITIES.max_of { |k, _| k.size }}.max

    # The same names as the byte keys the entity tables use, so a lookup builds no String.
    private HTML_LEGACY_KEYS = HTML_LEGACY_ENTITIES.map(&.to_slice).to_set

    # `HTML.unescape` longest-prefix-matches ANY name with or without its ';', so
    # `&lang=en` became `⟨=en`. Numeric references keep the stdlib decoding. A named one is
    # decoded whole when ';'-terminated, else through its longest legacy prefix (`&notin` →
    # `¬in`, as `html.unescape` and a browser's text rule give), else left as written.
    #
    # Scanned a byte at a time, since references are ASCII and everything between them is copied
    # whole: a `gsub` built five Strings per reference, and an escaped page is mostly references.
    def html_unescape(s : String) : String
      bytes = s.to_slice
      return s unless amp = bytes.index(0x26_u8) # '&'
      String.build(bytes.size) do |io|
        from = 0
        while amp
          io.write(bytes[from, amp - from])
          from = html_write_reference(io, bytes, amp)
          amp = bytes.index(0x26_u8, from)
        end
        io.write(bytes[from, bytes.size - from])
      end
    end

    # Write what the reference opening at `amp` decodes to, or its own text when it is none, and
    # answer where the text after it starts.
    private def html_write_reference(io : IO, bytes : Bytes, amp : Int32) : Int32
      at = amp + 1
      if bytes[at]? == 0x23_u8 # '#'
        hex = bytes[at + 1]? == 0x78_u8 || bytes[at + 1]? == 0x58_u8
        digits = hex ? at + 2 : at + 1
        stop = html_run_end(bytes, digits) { |c| c.ascii_number?(hex ? 16 : 10) }
        if stop > digits
          stop += 1 if bytes[stop]? == 0x3b_u8 # ';'
          io << HTML.unescape(String.new(bytes[amp, stop - amp]))
          return stop
        end
      elsif bytes[at]?.try(&.unsafe_chr.ascii_letter?)
        stop = html_run_end(bytes, at, &.ascii_alphanumeric?)
        name = bytes[at, stop - at]
        return stop + 1 if bytes[stop]? == 0x3b_u8 && html_write_entity(io, name)
        # The rest of the run is copied with the text after it: no '&' is in it.
        {name.size, HTML_LEGACY_MAX}.min.downto(2) do |n|
          return at + n if HTML_LEGACY_KEYS.includes?(name[0, n]) && html_write_entity(io, name[0, n])
        end
      end
      io.write_byte(0x26_u8)
      at
    end

    private def html_run_end(bytes : Bytes, from : Int32, & : Char -> Bool) : Int32
      i = from
      while i < bytes.size && yield bytes.unsafe_fetch(i).unsafe_chr
        i += 1
      end
      i
    end

    private def html_write_entity(io : IO, name : Bytes) : Bool
      return false if name.size > HTML_ENTITY_MAX
      if text = HTML::SINGLE_CHAR_ENTITIES[name]? || HTML::DOUBLE_CHAR_ENTITIES[name]?
        io << text
        return true
      end
      false
    end

    # ---- XML (the five predefined entities) ----
    XML_ESCAPES = {'&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;", '\'' => "&apos;"}

    def xml_escape(s : String) : String
      s.gsub(XML_ESCAPES)
    end

    # Byte-level scan (entities are pure ASCII, so a multibyte char is copied through
    # verbatim). Anything that is not one of the five predefined entities or a numeric
    # reference — `&nbsp;`, a bare '&' — is left as-is: this reads captured values, it is
    # not a validating parser, and dropping what it cannot name would lose data.
    def xml_unescape(s : String) : String
      bytes = s.to_slice
      return s unless bytes.includes?(0x26_u8) # '&'
      String.build(bytes.size) do |io|
        i = 0
        while i < bytes.size
          if bytes[i] == 0x26_u8 && (semi = xml_entity_end(bytes, i + 1)) &&
             (rep = xml_entity(String.new(bytes[i + 1, semi - i - 1])))
            io << rep
            i = semi + 1
            next
          end
          io.write_byte(bytes[i])
          i += 1
        end
      end
    end

    # Index of the ';' closing an entity that starts at `from`, or nil. Bounded: the longest
    # thing we resolve is "#x10FFFF" (8 chars), so a stray '&' never scans the whole input.
    private def xml_entity_end(bytes : Bytes, from : Int32) : Int32?
      limit = Math.min(bytes.size, from + 9)
      j = from
      while j < limit
        return j if bytes[j] == 0x3b_u8 # ';'
        j += 1
      end
      nil
    end

    private def xml_entity(body : String) : String?
      case body
      when "amp"  then "&"
      when "lt"   then "<"
      when "gt"   then ">"
      when "quot" then "\""
      when "apos" then "'"
      else
        return nil unless body.starts_with?('#')
        # The digit run is checked BEFORE `to_i?`, which also accepts a sign and surrounding
        # whitespace: `&#x+41;`, `&# 65;` and `&#65 ;` resolved to `A` — a character no XML
        # parser would produce from them. Malformed stays literal, like every other non-entity.
        hex = body.starts_with?("#x") || body.starts_with?("#X")
        digits = body[(hex ? 2 : 1)..]
        return nil unless xml_digit_run?(digits, hex)
        cp = digits.to_i?(hex ? 16 : 10)
        return nil unless cp && unicode_scalar?(cp)
        cp.unsafe_chr.to_s
      end
    end

    # A non-empty run of digits of the reference's base, and nothing else.
    private def xml_digit_run?(digits : String, hex : Bool) : Bool
      !digits.empty? && digits.each_char.all?(&.ascii_number?(hex ? 16 : 10))
    end

    # ---- shell / powershell quoting ----
    # POSIX single quotes make EVERYTHING inside literal, so the quote itself is the only
    # thing to handle: close, emit an escaped quote, reopen. Newlines and metacharacters
    # need nothing. The block form of gsub is deliberate — it never reads '\' in the
    # replacement as a backreference.
    def shell_escape(s : String) : String
      "'" + s.gsub("'") { "'\\''" } + "'"
    end

    # PowerShell single-quoted strings do no escape processing at all; a literal quote is
    # written by doubling it. (A double-quoted PS string would also expand $var and `n.)
    #
    # The four Unicode single quotes (U+2018–U+201B) are delimiters to PowerShell's tokenizer
    # exactly as the ASCII one is (`CharTraits.IsSingleQuote`), so a value carrying a curly
    # apostrophe used to close the literal this built and hand the rest to the parser as code.
    def powershell_escape(s : String) : String
      "'" + s.gsub(/['\x{2018}-\x{201b}]/) { |q| q + q } + "'"
    end

    # ---- C string literal ----
    # Bytes in / text out, so arbitrary binary escapes losslessly (a UTF-8 char becomes its
    # individual \xNN bytes, which is exactly what a C compiler puts back). No surrounding
    # quotes — the output is a string-literal BODY, ready to paste between them.
    def c_string_escape(data : Bytes) : String
      String.build(data.size) do |io|
        data.each_with_index do |b, i|
          if esc = C_ESCAPE_OUT[b]?
            io << esc
          elsif 0x20_u8 <= b <= 0x7e_u8
            io << b.unsafe_chr
          elsif (nx = data[i + 1]?) && nx.unsafe_chr.hex?
            # \xNN is GREEDY in C — it swallows every hex digit that follows, so "\x01" then
            # 'A' would compile as the single byte 0x1A. When the next byte would extend it,
            # emit the fixed-width 3-digit octal form instead, which cannot run on.
            io.write_byte(0x5c_u8)
            {6, 3, 0}.each { |k| io.write_byte(0x30_u8 + ((b >> k) & 7)) }
          else
            io << "\\x"
            write_hex2(io, b, HEX_LOWER)
          end
        end
      end
    end

    # Text in / bytes out: `\xff` is a byte, not a code point, so the result is frequently
    # not valid UTF-8 and must stay Bytes. `\uXXXX` / `\UXXXXXXXX` (C11) emit the code
    # point's UTF-8; a lone surrogate has no UTF-8 form, so that escape is left literal
    # rather than raising — use unicode-unescape for JS-style surrogate PAIRS.
    def c_string_unescape(s : String) : Bytes
      bytes = s.to_slice
      sink = IO::Memory.new(bytes.size)
      i = 0
      while i < bytes.size
        b = bytes[i]
        unless b == 0x5c_u8 && (nx = bytes[i + 1]?)
          sink.write_byte(b)
          i += 1
          next
        end
        if simple = C_SIMPLE_ESCAPES[nx]?
          sink.write_byte(simple)
          i += 2
          next
        end
        numeric = case nx
                  when 0x78_u8, 0x58_u8 then c_hex_run(bytes, i + 2)   # \xNN
                  when 0x30_u8..0x37_u8 then c_octal_run(bytes, i + 1) # \NNN
                  when 0x75_u8, 0x55_u8 then c_universal(bytes, i, nx) # \uXXXX / \UXXXXXXXX
                  end
        if numeric
          value, i = numeric
          sink.write(value)
        else # an unknown, truncated, or non-scalar escape keeps both bytes — tolerant, never lossy
          sink.write_byte(b)
          sink.write_byte(nx)
          i += 2
        end
      end
      sink.to_slice
    end

    # `\xNN` is greedy in C — it consumes EVERY hex digit that follows, however many. nil
    # when no digit does, in which case "\x" is not an escape at all.
    private def c_hex_run(bytes : Bytes, at : Int32) : {Bytes, Int32}?
      j = at
      v = 0
      while j < bytes.size && (d = bytes[j].unsafe_chr.to_i?(16))
        v = ((v << 4) | d) & 0xff
        j += 1
      end
      j == at ? nil : {Bytes[v.to_u8], j}
    end

    # `\NNN` octal, capped at 3 digits by the language — which is exactly what keeps it from
    # running on into a following digit, and why c_string_escape prefers it near one.
    private def c_octal_run(bytes : Bytes, at : Int32) : {Bytes, Int32}
      j = at
      v = 0
      n = 0
      while j < bytes.size && n < 3 && 0x30_u8 <= bytes[j] <= 0x37_u8
        v = (v << 3) | (bytes[j] - 0x30_u8).to_i
        n += 1
        j += 1
      end
      {Bytes[(v & 0xff).to_u8], j}
    end

    # C11 universal character names, emitted as the code point's UTF-8. A lone surrogate has
    # no UTF-8 form, so it yields nil and the escape stays literal — unicode-unescape is the
    # converter that understands JS-style surrogate PAIRS.
    private def c_universal(bytes : Bytes, at : Int32, marker : UInt8) : {Bytes, Int32}?
      width = marker == 0x75_u8 ? 4 : 8
      cp = hex_n(bytes, at + 2, width)
      return nil unless cp && unicode_scalar?(cp)
      {cp.unsafe_chr.to_s.to_slice, at + 2 + width}
    end

    # Byte -> its shortest C escape (escape direction). '\'' is absent on purpose: it needs no
    # escape inside the double-quoted literal this codec targets.
    C_ESCAPE_OUT = {
      0x5c_u8 => "\\\\",
      0x22_u8 => "\\\"",
      0x07_u8 => "\\a",
      0x08_u8 => "\\b",
      0x09_u8 => "\\t",
      0x0a_u8 => "\\n",
      0x0b_u8 => "\\v",
      0x0c_u8 => "\\f",
      0x0d_u8 => "\\r",
    }

    # Escape letter -> byte, for the one-char escapes (unescape direction). Wider than
    # C_ESCAPE_OUT: it also accepts forms the encoder never emits but real C source contains.
    C_SIMPLE_ESCAPES = {
      0x5c_u8 => 0x5c_u8, # \\
      0x22_u8 => 0x22_u8, # \"
      0x27_u8 => 0x27_u8, # \'
      0x3f_u8 => 0x3f_u8, # \?
      0x61_u8 => 0x07_u8, # \a
      0x62_u8 => 0x08_u8, # \b
      0x65_u8 => 0x1b_u8, # \e (GNU extension)
      0x66_u8 => 0x0c_u8, # \f
      0x6e_u8 => 0x0a_u8, # \n
      0x72_u8 => 0x0d_u8, # \r
      0x74_u8 => 0x09_u8, # \t
      0x76_u8 => 0x0b_u8, # \v
    }

    # ---- homoglyphs / typos ----
    # ASCII -> a visually confusable code point, drawn from the Unicode confusables that
    # real IDN homograph attacks use (Cyrillic, plus a few Latin/Greek/numeral forms).
    # Partial by design: a letter with no established lookalike is left alone.
    HOMOGLYPHS = {
      'a' => 'а', 'c' => 'с', 'd' => 'ԁ', 'e' => 'е', 'g' => 'ɡ', 'h' => 'һ',
      'i' => 'і', 'j' => 'ј', 'l' => 'ⅼ', 'o' => 'о', 'p' => 'р', 'q' => 'ԛ',
      's' => 'ѕ', 'v' => 'ѵ', 'w' => 'ԝ', 'x' => 'х', 'y' => 'у',
      'A' => 'А', 'B' => 'В', 'C' => 'С', 'E' => 'Е', 'H' => 'Н', 'I' => 'І',
      'J' => 'Ј', 'K' => 'К', 'M' => 'М', 'O' => 'О', 'P' => 'Р', 'S' => 'Ѕ',
      'T' => 'Т', 'X' => 'Х', 'Y' => 'У',
    }

    def homoglyph(s : String) : String
      String.build(s.bytesize * 2) do |io|
        s.each_char { |c| io << (HOMOGLYPHS[c]? || c) }
      end
    end

    TYPO_MAX_IN = 128

    # US-QWERTY physical neighbours, lowercase only — an uppercase input reuses this map and
    # re-uppercases the substitution, so "Google" and "google" produce matching variants.
    TYPO_ADJACENT = {
      'q' => "wa", 'w' => "qes", 'e' => "wrd", 'r' => "etf", 't' => "ryg", 'y' => "tuh",
      'u' => "yij", 'i' => "uok", 'o' => "ipl", 'p' => "ol",
      'a' => "qsz", 's' => "awdx", 'd' => "sefc", 'f' => "drgv", 'g' => "fthb", 'h' => "gyjn",
      'j' => "hukm", 'k' => "jil", 'l' => "kop",
      'z' => "asx", 'x' => "zsdc", 'c' => "xdfv", 'v' => "cfgb", 'b' => "vghn", 'n' => "bhjm",
      'm' => "njk",
      '0' => "9", '1' => "2", '2' => "13", '3' => "24", '4' => "35", '5' => "46",
      '6' => "57", '7' => "68", '8' => "79", '9' => "80",
      '-' => "_", '.' => ",", '_' => "-",
    }

    # One variant per line — omissions, then adjacent-character transpositions, then
    # adjacent-key substitutions. Deterministic and deduped, with the input itself excluded,
    # so the output drops straight into a fuzzer wordlist or a domain-squatting check.
    # This is a GENERATOR, not a transform: nothing decodes it back.
    def typo(s : String) : String
      raise DecoderError.new("input too long for typo (max #{TYPO_MAX_IN} chars)") if s.size > TYPO_MAX_IN
      chars = s.chars
      variants = [] of String
      seen = Set(String).new
      seen << s
      chars.size.times do |i|
        v = chars.dup
        v.delete_at(i)
        typo_add(variants, seen, v)
      end
      (chars.size - 1).times do |i|
        v = chars.dup
        v.swap(i, i + 1)
        typo_add(variants, seen, v)
      end
      chars.each_with_index do |c, i|
        next unless neighbours = TYPO_ADJACENT[c.downcase]?
        neighbours.each_char do |nb|
          v = chars.dup
          v[i] = c.uppercase? ? nb.upcase : nb
          typo_add(variants, seen, v)
        end
      end
      variants.join('\n')
    end

    private def typo_add(variants : Array(String), seen : Set(String), variant : Array(Char)) : Nil
      str = variant.join
      return if str.empty? || seen.includes?(str)
      seen << str
      variants << str
    end
  end
end
