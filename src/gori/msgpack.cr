require "json"
require "base64"
require "./binary_document"

module Gori
  # Schema-less MessagePack reader (https://github.com/msgpack/msgpack/blob/master/spec.md),
  # rendering a captured body as JSON text. A pure byte parser over a `Bytes` slice (no I/O),
  # sibling to `Gori::Protobuf`: both exist because a proxy is handed binary bodies with no
  # schema in front of them, and "binary — press ^X for hex" is the answer that makes an
  # operator stop reading.
  #
  # ## The projection is explicit, because MessagePack carries what JSON does not
  #
  # A reader that quietly folded a `bin` into a string, or a 64-bit unsigned into a float, or
  # an `ext` into nothing, would be inventing evidence. Every type JSON has no room for gets a
  # named wrapper instead — `{"$bin": …}`, `{"$ext": …}` — so what is on the wire is legible
  # from the output alone. That is the same rule `Protobuf` follows when it reports a
  # length-delimited field as bytes AND string AND message rather than picking a winner.
  #
  # One ambiguity is accepted rather than papered over: a document whose own map key is
  # literally `$bin` or `$ext` renders the shape a wrapper does. Escaping every key in every
  # body to defend against the one body that does this would make the common body harder to
  # read, and the bytes stay reachable throughout (the hex view, and the store). The CBOR
  # sibling makes the same trade, and both are documented in the proxy guide.
  #
  # Never raises on hostile or truncated input (P7): the parse stops and the caller is told it
  # is partial, with everything decoded up to that point kept. Depth and item counts are
  # bounded, and a declared length is checked against the bytes that actually remain before
  # anything is allocated — a 5-byte header can claim 4 GiB.
  module Msgpack
    extend self

    # Nesting ceiling. Hostile input is the normal case for a proxy; a crafted chain of
    # one-byte fixarrays must not blow the fiber stack.
    MAX_DEPTH = 32

    # Total item ceiling across the whole document, not per container: a pathological stream of
    # `0x90` (empty fixarray) is cheap per item and unbounded in aggregate.
    MAX_ITEMS = 100_000

    # Output ceiling for ONE document. The two above bound the INPUT walk, and neither bounds
    # the OUTPUT — which is not a function of the input's size here.
    #
    # A non-string map KEY is rendered as its own JSON text and that text becomes the member
    # name (see `map`), so a map keyed on a MAP nests the inner rendering inside a JSON string
    # once per level — and each level's escaping roughly doubles it. `81 81 81 …`, one byte per
    # level, therefore grows the output as 2^depth: 57 bytes produced 1.6 GB, and 59 bytes
    # reached the point where `String::Builder` refuses to grow and raised `IO::EOFError`
    # straight out of `render` — the one thing this module promises never to do. `MAX_DEPTH`
    # cannot fix it (the blow-up is well inside 32 levels) and a per-key length cap cannot
    # either (`MAX_ITEMS` keys at any cap is still that cap × 100 000).
    #
    # Charged across the whole document, scratch key renders included, so it bounds the WORK
    # and not merely what survives into the text. 8 MiB is `Pretty::MAX_OUT_PRETTY` — the cap
    # the display path, which runs on every drawn flow, already discards above. The CBOR
    # sibling carries the same ceiling for the same shape.
    MAX_JSON_BYTES = 8 * 1024 * 1024

    # Render `data`, with everything a caller needs to decide whether the rendering is about
    # THIS body: see `BinaryDocument::Rendering`. `indent` pretty-prints; nil is compact.
    # `max_json_bytes` lets a caller use a smaller work ceiling for batched documents.
    # `root_tags`, when supplied, collects the immediate elements' wire type tags of a
    # root array. Schema readers can then distinguish a real map from a bin/ext wrapper.
    #
    # The text is never round-tripped through `JSON.parse` on its way anywhere — a document may
    # legitimately carry a DUPLICATE member (two identical map keys), which is a fact about the
    # body and often the point of it, and re-parsing would keep one and drop the other.
    def render(data : Bytes, *, max_depth : Int32 = MAX_DEPTH,
               indent : String? = nil, max_json_bytes : Int32 = MAX_JSON_BYTES,
               root_tags : Array(UInt8)? = nil) : BinaryDocument::Rendering
      # An `IO::Memory` we own rather than `JSON.build`'s hidden `String::Builder`, so the
      # parser can see how much it has produced and stop at `MAX_JSON_BYTES`. `JSON.build(io,
      # indent)` is the same stdlib entry point the one-argument form wraps, so the text is
      # byte-identical.
      sink = IO::Memory.new
      p = Parser.new(data, max_depth, sink, Math.min(max_json_bytes, MAX_JSON_BYTES), root_tags)
      JSON.build(sink, indent) { |j| p.value(j, 0) }
      json = sink.to_s
      # Trailing bytes are not an error the parse can report from inside — MessagePack has no
      # document terminator, and a body may legitimately be a stream of concatenated objects —
      # but they DO mean this rendering is not the whole body, which is what `complete` means.
      # Named `trailing` rather than folded into the truncation reason: it points the other way
      # (a body that ends and leaves a tail is usually not this document at all).
      trailing = p.ok? && p.pos < data.size
      BinaryDocument::Rendering.new(json, p.ok? && p.pos == data.size, p.pos,
        trailing ? "trailing" : p.stop, p.decoded?)
    rescue
      # EVERY exception, not the `JSON::Error | IO::Error` pair this used to name. `JSON.build`
      # can only fail on a builder misuse, which would be a bug here rather than bad input, and
      # `IO::Error` is caught for that reason and not for a reachable case: `String::Builder`
      # answers a document past 2 GiB with `IO::EOFError`, which is how the unbounded-output
      # defect surfaced, and `MAX_JSON_BYTES` is what actually stops it. The belief that the
      # ceiling holds is not the contract — and neither is the belief that those two are the
      # only ways a walk over hostile bytes can end. `BinaryDocument.render` is reached from
      # `DecodedView#emit_binary_documents`, which has NO rescue of its own, so an unguarded
      # checked conversion here would leave as a backtrace out of `gori run show --format
      # json` and MCP `get_flow` — exactly how `OverflowError` escaped the Java reader
      # (`Serialized::Java#desc_reference`), whose net named the same two classes.
      BinaryDocument::Rendering.new("{\"$partial\":\"internal\"}", false, 0, "internal", false)
    end

    # :ditto: — the two-element form, for a caller that only wants the text and whether it is
    # whole (every spec, and the Decoder converter).
    def to_json(data : Bytes, *, max_depth : Int32 = MAX_DEPTH) : {String, Bool}
      r = render(data, max_depth: max_depth)
      {r.json, r.complete}
    end

    # One pass over the slice. Not a value tree: the JSON is emitted as the bytes are read, so a
    # 2 MiB body costs one output string rather than a graph of boxed values that is thrown away
    # immediately after rendering.
    private class Parser
      getter pos = 0
      getter? ok = true
      # WHY the parse stopped, or nil when it did not. The FIRST reason wins: an inner value
      # running out of input is what happened, and every level above it only reports that.
      getter stop : String?
      # Did the parse make ANYTHING of this body, or is the whole rendering one `$partial`
      # marker? False only in the second case, which is where a lying length header lands —
      # see `BinaryDocument::Rendering#describes?`, the third part of its test. `0xdb`, `0xc6`
      # and `0xc9` all reach it: a str32/bin32/ext32 whose length nothing behind it can satisfy
      # consumes every remaining byte and stops for want of input, exactly as a capture cap
      # does, and answered `describes?` with a document that had decoded nothing.
      getter? decoded : Bool = true

      def initialize(@data : Bytes, @max_depth : Int32, @sink : IO::Memory, @max_json_bytes : Int32,
                     @root_tags : Array(UInt8)? = nil)
        # The REAL output buffer, kept so `bail` can tell a marker written as the document's
        # own value from one written into a scratch key render (`key_text` swaps `@sink`).
        @root = @sink
        @items = 0
        @spent = 0_i64
        @stop = nil.as(String?)
      end

      # Output bytes this document has cost so far: what is in the buffer being written now,
      # plus every scratch key render that has already finished. The finished ones are counted
      # even where their text was thrown away, because the ceiling bounds the WORK — a key
      # rendered and discarded was still built. See `MAX_JSON_BYTES` and `key_text`.
      #
      # `Int64`, and not because a legal document reaches it: the very shape the ceiling exists
      # for overflows an `Int32` sum, which would turn one unhandled exception into another.
      private def produced : Int64
        @spent + @sink.bytesize
      end

      # Read one value at `depth` and write it to `j`. Every exit that cannot continue clears
      # `ok` and writes SOMETHING — a JSON document with a hole in it is not a document, and the
      # caller's contract is that the text renders whatever was legible.
      def value(j : JSON::Builder, depth : Int32) : Nil
        return bail(j, "stopped") unless @ok
        return bail(j, "max_depth") if depth > @max_depth
        @items += 1
        return bail(j, "max_items") if @items > MAX_ITEMS
        # Entering: what has already been produced, including finished key renders. `key_text`
        # tests again on the way OUT, and that one is the load-bearing half — see there.
        return bail(j, "max_bytes") if produced >= @max_json_bytes
        b = byte || return bail(j, "truncated")
        # The one-byte forms, where the header IS the value or carries the length in its low
        # bits. Everything else has a separate length or width and goes to `headed`.
        case b
        when .<= 0x7f   then j.number(b)                      # positive fixint
        when .>= 0xe0   then j.number(b.to_i8!)               # negative fixint
        when 0x80..0x8f then map(j, (b & 0x0f).to_i, depth)   # fixmap
        when 0x90..0x9f then array(j, (b & 0x0f).to_i, depth) # fixarray
        when 0xa0..0xbf then str(j, (b & 0x1f).to_i)          # fixstr
        else                 headed(j, b, depth)
        end
      end

      # 0xc0..0xdf: the constants, and the forms whose header is followed by a fixed-width
      # value. Split out of `value` so neither table has to be read past what it decides.
      private def headed(j : JSON::Builder, b : UInt8, depth : Int32) : Nil
        case b
        when 0xc0       then j.null
        when 0xc2       then j.bool(false)
        when 0xc3       then j.bool(true)
        when 0xca, 0xcb then float(j, b == 0xca ? 4 : 8)
        when 0xcc..0xcf then uint(j, 1 << (b - 0xcc))
        when 0xd0..0xd3 then int(j, 1 << (b - 0xd0))
        else                 sized(j, b, depth)
        end
      end

      # The forms carrying an explicit length or element count.
      private def sized(j : JSON::Builder, b : UInt8, depth : Int32) : Nil
        case b
        when 0xc4..0xc6 then bin(j, len(1 << (b - 0xc4)))
        when 0xc7..0xc9 then ext(j, len(1 << (b - 0xc7)))
        when 0xd4..0xd8 then ext(j, 1 << (b - 0xd4))
        when 0xd9..0xdb then str(j, len(1 << (b - 0xd9)))
        when 0xdc, 0xdd then array(j, len(b == 0xdc ? 2 : 4), depth)
        when 0xde, 0xdf then map(j, len(b == 0xde ? 2 : 4), depth)
        else
          # 0xc1 is the one byte the spec leaves undefined. Meeting it means this is not
          # MessagePack (or not any more), so stop rather than resynchronise on a guess.
          bail(j, "malformed")
        end
      end

      # The JSON text of one value, for use as an object KEY. MessagePack allows any type
      # there and JSON allows only strings, so a non-string key is rendered as its own JSON and
      # used verbatim: `{"1": …}` for the integer 1, `{"[1,2]": …}` for an array. The map
      # carries `"$keys": "non-string"` beside it so the reader is not left guessing whether
      # `"1"` was a string on the wire.
      #
      # `@sink` follows the scratch buffer for the duration: this render is where the output
      # blow-up happens (a key that is itself a map renders a whole subtree, and the level
      # above nests THAT inside a JSON string), so it has to be inside `MAX_JSON_BYTES` while
      # it runs and not only after it returns. Whatever it produced is charged either way — a
      # key rendered is a key built, kept or not.
      def key_text(depth : Int32) : String
        scratch = IO::Memory.new
        outer, @sink = @sink, scratch
        JSON.build(scratch) { |j| value(j, depth) }
        @sink = outer
        @spent += scratch.bytesize
        # ON THE WAY OUT, and that is the whole guard. A map keyed on a map grows as the stack
        # UNWINDS — every level nests the level below's finished text inside a JSON string —
        # so the check `value` makes on the way IN sees an empty budget at every level and
        # passes all of them. Testing here caps one level at roughly twice the one under it,
        # so the first level to cross the ceiling is the last one built; clearing `@ok` stops
        # `map`, and every level above it renders the marker instead.
        #
        # `@ok` alone would in fact stop the unwind today, because `value` refuses to run once
        # it is clear. That is a property of this parser and not of the shape, and the CBOR
        # sibling — which has no such latch — needed the explicit test; both carry it, so
        # neither depends on the other's control flow staying as it is.
        if produced >= @max_json_bytes
          @ok = false
          @stop ||= "max_bytes"
          return %({"$partial":"max_bytes"})
        end
        scratch.to_s
      end

      # A declared count is NOT checked against the bytes that remain, and that is deliberate:
      # every msgpack value is at least one byte, so a count larger than the input is a
      # TRUNCATED document, and refusing it up front would render `null` for a body that is
      # mostly readable. The loop is bounded instead — the first element that runs out of input
      # bails, `break unless @ok` ends the loop there, and `MAX_ITEMS` bounds the aggregate.
      # A count too wide to be an Int32 never gets here (`len` returns `LEN_TOO_WIDE`), and a
      # count whose own bytes ran out is told apart from it — see `len`.
      private def map(j : JSON::Builder, n : Int32, depth : Int32) : Nil
        return bail(j, len_stop(n)) if n < 0
        j.object do
          plain = true
          n.times do
            break unless @ok
            # STRUCTURALLY, off the key's own header byte — not off whether its rendering came
            # back quoted. Exactly one non-string type renders as a JSON string (a `uint64`
            # past Int64::MAX, which goes out as digits so it stays exact), so the textual test
            # read `{2**63: 1}` as string-keyed and suppressed the `$keys` marker: a map keyed
            # only on wide integers claimed to be keyed on strings, and was byte-identical to
            # one that really was. The CBOR sibling tests `head.major == 3` for this reason.
            str_key = string_header?(peek)
            k = key_text(depth + 1)
            unless @ok
              # The KEY ran out (or hit a ceiling), so its marker went into the scratch builder
              # and nothing has been written here — leaving the map to close as a bare `{}`,
              # which says "an empty map" rather than "this stopped". `81 81 81 …` rendered
              # exactly that: `{}`, with `complete` false and no reason anywhere in the text,
              # and `Decoder::Codecs#document`'s `$partial` test then read it as a decode that
              # worked. The CBOR sibling carries the same sentence in the same place — it did
              # NOT when this was written, and its indefinite-length map closed `bf` as a bare
              # `{}` for exactly this reason; the two were fixed together.
              j.field("$partial", @stop || "stopped")
              break
            end
            if str_key && k.starts_with?('"')
              j.field(JSON.parse(k).as_s) { value(j, depth + 1) }
            else
              plain = false
              j.field(k) { value(j, depth + 1) }
            end
          end
          j.field("$keys", "non-string") unless plain
        end
      end

      # :ditto:
      private def array(j : JSON::Builder, n : Int32, depth : Int32) : Nil
        return bail(j, len_stop(n)) if n < 0
        j.array do
          n.times do
            break unless @ok
            if depth == 0 && (tag = peek)
              @root_tags.try(&.push(tag))
            end
            value(j, depth + 1)
          end
        end
      end

      private def str(j : JSON::Builder, n : Int32) : Nil
        return bail(j, len_stop(n)) if n < 0
        raw = take(n) || return bail(j, "truncated")
        s = String.new(raw)
        # A `str` that is not valid UTF-8 is a fact about the body, not a rendering problem.
        # Scrubbing it to U+FFFD would hand the operator bytes the origin never sent, which is
        # the one thing a capture tool must not do — so it goes out as base64, named.
        if s.valid_encoding?
          j.string(s)
        else
          j.object { j.field "$str_invalid_utf8", Base64.strict_encode(raw) }
        end
      end

      private def bin(j : JSON::Builder, n : Int32) : Nil
        return bail(j, len_stop(n)) if n < 0
        raw = take(n) || return bail(j, "truncated")
        j.object { j.field "$bin", Base64.strict_encode(raw) }
      end

      # `ext` is the application's own type tag plus opaque bytes — the extension point every
      # msgpack-based protocol uses, so it is exactly what an operator is looking at. Type -1 is
      # the one the spec itself defines (a timestamp), and it is decoded because a timestamp
      # rendered as base64 is a fact withheld.
      private def ext(j : JSON::Builder, n : Int32) : Nil
        return bail(j, len_stop(n)) if n < 0
        t = byte || return bail(j, "truncated")
        raw = take(n) || return bail(j, "truncated")
        type = t.to_i8!
        if type == -1
          text, why = timestamp_text(raw)
          j.object do
            if text
              j.field "$timestamp", text
            else
              # NAMED, not quietly filled with something else. `$timestamp` promises a time an
              # operator can read, and putting base64 there when one could not be made handed
              # the consumer a different type under the same field name — `c7 0c ff` with a
              # seconds field of 2^63-1 rendered `{"$timestamp":"AAAAAH//////////"}`, which
              # reads as a timestamp and is not one. The bytes are in `$ext` either way.
              j.field "$timestamp_unrepresentable", why
            end
            # The BYTES too, and that is the module's own "both readings" rule rather than
            # belt-and-braces: `$timestamp` is second-resolution, and the 8- and 12-byte forms
            # carry nanoseconds. Dropping them made the reading unreconstructible — a fact
            # withheld, which is exactly what the comment above claims not to do.
            j.field "$ext", Base64.strict_encode(raw)
            j.field "$ext_type", type
          end
        else
          j.object do
            j.field "$ext", Base64.strict_encode(raw)
            j.field "$ext_type", type
          end
        end
      end

      # The spec's three timestamp encodings (4, 8 and 12 bytes) as RFC 3339 text — or nil and
      # the reason there is none: an undefined width, an out-of-range nanosecond field, or a
      # seconds field outside `Time`'s year 1..9999 range.
      private def timestamp_text(raw : Bytes) : {String?, String}
        case raw.size
        when 4
          {Time.unix(be(raw, 0, 4).to_i64).to_rfc3339, ""}
        when 8
          packed = be(raw, 0, 8)
          return {nil, "nanoseconds_out_of_range"} if (packed >> 34) >= 1_000_000_000
          {Time.unix((packed & 0x3_ffff_ffff_u64).to_i64).to_rfc3339, ""}
        when 12
          return {nil, "nanoseconds_out_of_range"} if be(raw, 0, 4) >= 1_000_000_000
          {Time.unix(be(raw, 4, 8).to_i64!).to_rfc3339, ""}
        else
          {nil, "width"}
        end
      rescue ArgumentError | OverflowError
        {nil, "out_of_range"}
      end

      private def uint(j : JSON::Builder, width : Int32) : Nil
        raw = take(width) || return bail(j, "truncated")
        v = be(raw, 0, width)
        # Past Int64::MAX a JSON number is no longer exact in most readers, and Crystal's own
        # builder takes an Int64. The digits go out as a string rather than as a wrong number.
        v <= Int64::MAX.to_u64 ? j.number(v.to_i64) : j.string(v.to_s)
      end

      private def int(j : JSON::Builder, width : Int32) : Nil
        raw = take(width) || return bail(j, "truncated")
        v = be(raw, 0, width)
        j.number(sign_extend(v, width))
      end

      private def float(j : JSON::Builder, width : Int32) : Nil
        raw = take(width) || return bail(j, "truncated")
        bits = be(raw, 0, width)
        f = width == 4 ? bits.to_u32!.unsafe_as(Float32).to_f64 : bits.unsafe_as(Float64)
        # NaN and the infinities are not JSON numbers. Named rather than dropped, because a
        # float that is not a number is usually the interesting one.
        if f.nan? || f.infinite?
          j.object { j.field "$float", f.nan? ? "NaN" : (f > 0 ? "Infinity" : "-Infinity") }
        else
          j.number(f)
        end
      end

      # --- byte plumbing -----------------------------------------------------------------

      # The next header byte without consuming it, or nil at the end.
      private def peek : UInt8?
        @pos < @data.size ? @data.unsafe_fetch(@pos) : nil
      end

      # Is this header one of the three `str` forms? `bin` is deliberately NOT one: it is a
      # byte string, it renders as a `$bin` wrapper, and a map keyed on one is not string-keyed.
      private def string_header?(h : UInt8?) : Bool
        return false unless h
        (0xa0_u8 <= h <= 0xbf_u8) || (0xd9_u8 <= h <= 0xdb_u8)
      end

      private def byte : UInt8?
        return nil if @pos >= @data.size
        b = @data.unsafe_fetch(@pos)
        @pos += 1
        b
      end

      # A length or count field, read big-endian. Every caller treats a negative return as
      # "stop", so an over-wide length never reaches an allocation — but WHICH negative matters,
      # because the two reasons are the two halves of `describes?` and they point opposite ways:
      #
      #   * `LEN_TRUNCATED` — the bytes ran out inside the field itself. That is a body cut
      #     short, the same thing `take`'s short read reports, and the rendering is still about
      #     this body.
      #   * `LEN_TOO_WIDE` — a value no Int32 can hold, so no input this process can be handed
      #     could ever satisfy it. That is a header claiming something impossible, which is what
      #     a body of some other format looks like.
      #
      # One `-1` for both merged them: `dc 00` — an array16 with one of its two count bytes —
      # was reported `malformed` and refused, while `d9 00`, the same cut one field over in the
      # SAME reader, was reported `truncated` and shown. Two halves of one reader disagreeing
      # about what a cut means.
      LEN_TRUNCATED = -1
      LEN_TOO_WIDE  = -2

      private def len(width : Int32) : Int32
        raw = take(width) || return LEN_TRUNCATED
        v = be(raw, 0, width)
        v > Int32::MAX.to_u64 ? LEN_TOO_WIDE : v.to_i32
      end

      # :ditto: — the stop reason a negative `len` stands for.
      private def len_stop(n : Int32) : String
        n == LEN_TRUNCATED ? "truncated" : "malformed"
      end

      private def take(n : Int32) : Bytes?
        return nil if n < 0
        if @data.size - @pos < n
          # A SHORT read consumed everything that WAS there: the reader looked at every
          # remaining byte and found them insufficient. Recording that is what lets a caller
          # tell a body the capture cap cut short (ran out at the very end) from one whose
          # header lied (stopped with bytes still to go) — see
          # `BinaryDocument::Rendering#describes?`. Leaving `@pos` behind made a cut landing
          # INSIDE a string, which is where a cap lands for essentially any real body, look
          # like the second.
          @pos = @data.size
          return nil
        end
        out = @data[@pos, n]
        @pos += n
        out
      end

      private def be(raw : Bytes, off : Int32, width : Int32) : UInt64
        v = 0_u64
        width.times { |i| v = (v << 8) | raw[off + i].to_u64 }
        v
      end

      # `to_i64!`, the WRAPPING conversion, and only for the 64-bit case: an `int64` on the wire
      # is a bit pattern to reinterpret, not a magnitude to convert, and every negative one has
      # the high bit set — so the checked `to_i64` raises `OverflowError` on exactly the values
      # this branch exists for. That raise is the one thing this module promises not to do, and
      # a hand-written spec did not catch it because the widths below 8 cannot reach it (a
      # reference encoder's `-2147483649` did).
      private def sign_extend(v : UInt64, width : Int32) : Int64
        bits = width * 8
        return v.to_i64! if bits == 64
        top = 1_u64 << (bits - 1)
        (v & top) == 0 ? v.to_i64 : (v.to_i64 - (1_i64 << bits))
      end

      # Stop, and leave the document renderable — a marker naming WHY, in the value position
      # where the parse gave up. A bare `null` there was indistinguishable from a document that
      # really holds a nil, so `[1, null]` meant either "two elements, the second nil" or "the
      # body was cut off after the first" and the reader could not tell. The CBOR sibling has
      # always named it; the docs promised both did.
      private def bail(j : JSON::Builder, reason : String) : Nil
        @ok = false
        @stop ||= reason
        # Nothing has been written to the real output yet, so this marker IS the document: the
        # parser was handed a body and made nothing of it. A container would have written its
        # opening brace before reaching here, and a scalar its value. Tested against `@root`
        # because `key_text` points `@sink` at a scratch buffer that legitimately starts empty.
        @decoded = false if @sink.same?(@root) && @sink.bytesize == 0
        j.object { j.field "$partial", @stop }
      end
    end
  end
end
