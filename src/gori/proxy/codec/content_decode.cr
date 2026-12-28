require "compress/gzip"
require "compress/deflate"
require "compress/zlib"
require "./brotli"
require "./gunzip"
require "./zstd"
require "./http1" # Http1.obfuscated_header? — see content_encoded?
require "../../ascii_bytes"
require "../../dictionary_transport"

module Gori::Proxy::Codec
  # Decodes a captured body for DISPLAY: de-chunks the h1 wire form (the stored
  # bytes preserve chunk framing) and inflates every compression layer the head declares
  # — Content-Encoding AND any non-chunked Transfer-Encoding (gzip/deflate/br/zstd) — so
  # compressed responses stop rendering as garbage. This is a DERIVED
  # view only — the stored/forwarded/resent bytes stay byte-faithful (P7). All
  # decoding is tolerant (truncated capture-capped bodies yield partial output, never
  # raise) and output is capped to guard against decompression bombs.
  module ContentDecode
    MAX_OUT = 32 * 1024 * 1024 # decompression-bomb ceiling for the decoded view

    # Codings undone per body. MAX_OUT bounds each layer, not their number, and a 256 KiB
    # response head lists ~50 000 `gzip,` tokens: a body gzipped that many times over grows
    # only ~20 bytes a layer, so every layer decodes and each one re-inflates nearly the whole
    # remainder — quadratic CPU (thousands of layers is seconds to hours) on every History
    # view, `show` and `get_flow`. Real traffic stacks at most two (a Content-Encoding under a
    # compressing Transfer-Encoding); four leaves room for an odd test origin while capping
    # the work at 4 x MAX_OUT. The rest is reported, not silently dropped.
    MAX_LAYERS = 4

    # The two header NAMES whose presence is the necessary condition for `decode` to do any
    # work. The byte-level gate scans the head for either (case-insensitively) to skip the
    # head String on the dominant no-encoding response. Full names (not just "-encoding") so
    # the ubiquitous `Vary: Accept-Encoding` doesn't false-positive the gate open. Lowercase;
    # the scan folds the head.
    CE_NEEDLE = "content-encoding".to_slice
    TE_NEEDLE = "transfer-encoding".to_slice

    # Returns {decoded | nil, note | nil}. nil decoded => the caller should show the
    # raw body unchanged (no transfer/content coding, or nothing to do). A note
    # describes what was applied ("decoded: gzip") or why it couldn't be ("compressed:
    # br — decode unsupported").
    #
    # `max_out` caps the decoded output (bomb ceiling by default). A caller that only
    # scans a prefix (Probe scans the first 64 KiB) can pass a small cap so a large
    # compressed body stops inflating early instead of expanding megabytes only to be
    # truncated — the single-Content-Encoding case (virtually all traffic) yields exactly
    # that prefix; a rare multi-coding body yields a valid, decode-tolerant prefix.
    def self.decode(head : Bytes?, body : Bytes?, max_out : Int32 = MAX_OUT) : {Bytes?, String?}
      decoded, note, _ = decode_full(head, body, max_out)
      {decoded, note}
    end

    # `decode`, plus whether every coding it applied reached a clean end-of-stream.
    #
    # `false` means a decompressor stopped early — a body cut mid-stream (a truncated
    # capture, an origin that hung up, a decompression bomb hitting `max_out`) or a corrupt
    # one. That is the whole POINT of probing an encoded body, and it used to be invisible:
    # `read_all` swallowed the exception and returned the partial, so `inflate` still handed
    # back the SUCCESS note `decoded: gzip` and every surface reported a complete decode of a
    # stream that never finished. The decoded BYTES are unchanged either way — this only adds
    # the report — so nothing on the live proxy path forwards differently.
    #
    # Kept as a second entry point rather than a wider `decode` return so the many callers
    # that only want {bytes, note} stay untouched.
    def self.decode_full(head : Bytes?, body : Bytes?, max_out : Int32 = MAX_OUT) : {Bytes?, String?, Bool}
      max_out = 0 if max_out < 0
      return {nil, nil, true} if body.nil? || body.empty? || head.nil?
      # Zero-alloc gate before the head String: `encoding_headers` only ever populates its
      # lists from a `content-encoding` / `transfer-encoding` header, and BOTH names contain
      # the ASCII substring "-encoding". If the head bytes don't contain it (the dominant
      # uncompressed, unchunked response), the full parse below would return {nil, nil}
      # anyway — so skip building `String.new(head)` + its per-line substrings entirely.
      # A rare false positive (a header VALUE literally containing "content-encoding", e.g.
      # `Vary: Content-Encoding`) simply falls through to the correct parse; only a true
      # absence is short-circuited. Byte-identical result either way.
      return {nil, nil, true} unless head_has_encoding?(head)
      te_values, ce_values = encoding_headers(head)
      te_chunked = transfer_encoding_chunked?(te_values)
      # ONE decode chain for both header families, ordered outermost-LAST so the shared
      # `reverse_each` below undoes it outermost-in. Transfer-Encoding sits OUTSIDE
      # Content-Encoding: RFC 9110 §8.4.1 makes a content coding a property of the
      # REPRESENTATION (part of what the sender has to encode before it can send anything),
      # while RFC 9112 §6.1 defines the transfer codings as "applied to the content in order
      # to form the message body" — the last transformation before the wire, so the first to
      # undo. `Transfer-Encoding: gzip` used to be consulted for `chunked` alone: the gzip
      # layer was never inflated and no note said why, which is worse than an unknown
      # Content-Encoding (labelled honestly by `inflate`).
      encodings = content_layers(ce_values) + transfer_layers(te_values, te_chunked)
      return {nil, nil, true} if !te_chunked && encodings.empty?

      # A chunked wire form that never reached its terminating 0-chunk is cut, exactly like a
      # compressed stream that never ended — same fact, same report. `chunked` is the FINAL
      # transfer coding (the outermost layer), so undoing it first keeps the chain in order.
      entity, complete, notes = te_chunked ? dechunk_step(body, max_out) : {body, true, [] of String}
      # Both header families list their codings in the order they were APPLIED; decode from
      # the outermost (last-listed) inward.
      encodings.reverse.first(MAX_LAYERS).each do |enc|
        decoded, note, clean = inflate(entity, enc, max_out)
        complete = false unless clean
        notes << note if note
        return {entity, notes.join(" · "), complete} if decoded.nil? # unsupported/failed — stop
        entity = decoded
      end
      if encodings.size > MAX_LAYERS
        notes << "stopped after #{MAX_LAYERS} of #{encodings.size} codings"
        complete = false
      end
      {entity, notes.empty? ? nil : notes.join(" · "), complete}
    end

    # The de-chunk step as {bounded entity, reached the 0-chunk without hitting the output
    # cap, the note for it}. Chunk framing can amplify too: a saved preview must not copy a
    # multi-megabyte entity merely because it was not compressed.
    private def self.dechunk_step(body : Bytes, max_out : Int32) : {Bytes, Bool, Array(String)}
      entity, tail_at, capped = dechunk_bounded(body, max_out)
      note = if capped
               "de-chunked #{capped_clause(max_out)}"
             elsif tail_at.nil?
               "de-chunked (stream truncated)"
             elsif tail = tail_from(body, tail_at)
               "de-chunked (#{tail.size == 1 ? "1 byte follows" : "#{tail.size} bytes follow"} the last chunk)"
             else
               "de-chunked"
             end
      {entity, !tail_at.nil? && !capped, [note]}
    end

    # What a chunked body carries after its terminating 0-chunk: trailer fields, or bytes past
    # the end of the message, which on a smuggling probe are the second request. No decoded view
    # shows them, so whatever reads the entity has to say that they are there. `bytes` is the
    # whole rest; `size` leaves out the blank line that ends a chunked body, which is framing.
    record Tail, bytes : Bytes, size : Int32

    # nil when nothing follows but that blank line, and for a body that never reached its 0-chunk.
    def self.chunked_tail(body : Bytes) : Tail?
      scan_chunks(body) { true }.try { |at| tail_from(body, at) }
    end

    # The same for a whole message, under the `chunked` gate of `trailers`.
    def self.chunked_tail(head : Bytes?, body : Bytes?) : Tail?
      trailer_offset(head, body).try { |at| body.try { |bytes| tail_from(bytes, at) } }
    end

    private def self.tail_from(body : Bytes, at : Int32) : Tail?
      rest = body[at..]
      blank = if rest[0, 2]? == "\r\n".to_slice
                2
              elsif rest[0, 1]? == "\n".to_slice
                1
              elsif AsciiBytes.index(rest, "\r\n\r\n".to_slice)
                2
              else
                0
              end
      rest.size > blank ? Tail.new(rest, rest.size - blank) : nil
    end

    # A decode that stopped because the CALLER's `max_out` was reached, not because the stream
    # did: a whole body larger than an inline preview cap is not a truncated one, and calling it
    # "stream truncated" sent readers hunting for a capture cut that never happened. "partial"
    # keeps it off the clean (green) note in History.
    private def self.capped_clause(max_out : Int32) : String
      "(partial — stopped at the #{max_out}-byte decode cap)"
    end

    # Did some layer in a `decode_full` note stop at the output cap? What it left out depends on
    # the cap, and an outer layer that stopped leaves an inner one a short, valid-looking result.
    def self.stopped_at_cap?(note : String?) : Bool
      note.try(&.includes?("-byte decode cap)")) || false
    end

    # Did a chunked wire body reach its terminating 0-chunk? False for a stream cut
    # mid-chunk, ended at EOF, or carrying a malformed size line — the same tolerant walk
    # `dechunk` does, asked for its verdict rather than its bytes.
    def self.chunked_complete?(body : Bytes) : Bool
      !scan_chunks(body) { true }.nil?
    end

    # Zero-alloc necessary-condition gate: does the head carry a content/transfer-encoding
    # header at all? (Byte scan for either full name, case-insensitively.)
    def self.head_has_encoding?(head : Bytes) : Bool
      AsciiBytes.contains_ci?(head, CE_NEEDLE) || AsciiBytes.contains_ci?(head, TE_NEEDLE)
    end

    # Whether `head` declares a real (non-identity) COMPRESSION layer over the body, in EITHER
    # header family: a Content-Encoding (gzip/br/deflate/zstd) or a compressing
    # Transfer-Encoding. Compression is never inflated on the live wire path (only for DISPLAY,
    # above) — a Match&Replace body rule matching against still-compressed bytes can
    # incidentally hit inside the compressed stream and corrupt it (a short/common literal
    # pattern needs no more than a byte-value coincidence), so callers on that path use this to
    # refuse rather than risk it. See `ClientConn#apply_body_rewrite`.
    #
    # The name is historical: this started as a Content-Encoding-only test, which was the bug.
    # `Transfer-Encoding: gzip` carries NO Content-Encoding at all, so the CE-only version
    # returned false on its first line and the gate opened on a compressed body — either the
    # rule silently never fired (a body rule that "doesn't work" on that host, with nothing
    # saying why), or it matched by byte-coincidence and `reframe_to_length` then dropped the
    # Transfer-Encoding, so the client received raw DEFLATE advertised as an identity
    # Content-Length body. Both halves of `decode_full`'s chain are compression; both belong here.
    #
    # A final `chunked` does NOT count. It is framing, not compression (RFC 9112 §6.1), and
    # `apply_body_rewrite` de-chunks to the entity itself before the rule runs — counting it
    # would refuse the rewrite on most of the web. `transfer_layers` is the same split
    # `decode_full` uses, so the gate and the decoder can never disagree about which layer is
    # framing. A NON-final `chunked` (`chunked, gzip`) is malformed: framing did not read it as
    # chunked framing either, so it stays in the layer list and refuses here — correctly, since
    # the bytes reaching the rule would still carry both the chunk framing and the gzip.
    #
    # This is a WIRE gate, not a display read, so it must be cheap and it must fail CLOSED where
    # the tolerant parser below cannot see a value. Cheap: `head_has_encoding?` is the same
    # zero-alloc byte scan `decode_full` opens with, so a head naming neither family never
    # builds the head String; a head that does name one pays a single parse on a path that has
    # already buffered the whole body for the rule engine. Fail closed: `encoding_headers` walks
    # whole lines and skips any without a colon, so an obs-folded header (RFC 7230 §3.2.4,
    # `Content-Encoding:\r\n gzip`, and equally `Transfer-Encoding: chunked,\r\n gzip`) parses as
    # an empty or truncated value and the real `gzip` on the continuation line is never seen —
    # which would hand a compressed body straight to the rule engine, the one outcome this
    # predicate exists to prevent. `Http1.obfuscated_header?` is the codebase's single home for
    # "this head is folded or otherwise not cleanly parseable" (see AGENTS.md §1), so ask it
    # rather than re-deriving the scan here. Response framing deliberately lets obs-folds
    # through byte-exact (see `Http1.framing_ambiguous?`), so such a head really does reach this
    # gate.
    def self.content_encoded?(head : Bytes) : Bool
      return false unless head_has_encoding?(head)
      te_values, ce_values = encoding_headers(head)
      return true unless content_layers(ce_values).empty?
      return true unless transfer_layers(te_values, transfer_encoding_chunked?(te_values)).empty?
      # A field-name from one of the two families IS present (a bare `Vary: Content-Encoding`
      # yields no entry here at all, so it still returns false) but no readable compression token
      # came back: refuse only when the head is folded/obfuscated, which is the shape that hides
      # one. This covers the plain `Transfer-Encoding: chunked` head too, and deliberately: an
      # obs-fold there can hide a coding INSIDE the value list, which leaves the visible token
      # list looking like ordinary chunked framing.
      !(ce_values.empty? && te_values.empty?) && Http1.obfuscated_header?(head)
    end

    # The compression codings this head DECLARES, in wire order: the Content-Encoding layers
    # first, then the Transfer-Encoding layers that are not the final `chunked` framing. The
    # same two splits `content_encoded?` refuses on and `decode_full` undoes, so a caller that
    # names the refusal to a human cannot name a different set than the gate acted on.
    #
    # EMPTY is not the same as "not encoded": `content_encoded?` also fails closed on a head
    # whose encoding header is obs-folded (RFC 7230 §3.2.4), and there the coding is exactly
    # what could not be read. Ask `content_encoded?` for the decision; ask this only to say
    # WHICH, and be prepared to have nothing to name. Kept separate rather than folded into the
    # predicate because that one is asked on every buffered body and must stay a Bool on its
    # fast path — this runs only where a refusal is about to be explained.
    def self.declared_codings(head : Bytes) : Array(String)
      return [] of String unless head_has_encoding?(head)
      te_values, ce_values = encoding_headers(head)
      content_layers(ce_values) + transfer_layers(te_values, transfer_encoding_chunked?(te_values))
    end

    # `chunked` frames the body only when it's the FINAL transfer-coding (RFC 7230
    # §3.3.1) — mirror the strict wire codec (Body.chunked?) rather than a loose
    # substring scan, which would wrongly de-chunk a body whose TE merely contains
    # the word (e.g. a non-final coding, or a token like "xchunked").
    private def self.transfer_encoding_chunked?(values : Array(String)) : Bool
      codings(values).last? == "chunked"
    end

    # The Content-Encoding layers to undo, in the order they were applied. `identity` means
    # "no transformation" (RFC 9110 §8.4.1), so it is dropped rather than reported.
    private def self.content_layers(values : Array(String)) : Array(String)
      codings(values).reject { |e| e == "identity" }
    end

    # The Transfer-Encoding layers this projection still has to undo. Everything the header
    # lists EXCEPT the final `chunked`, which is framing, not compression: the wire codec
    # framed on it (Body.chunked?, same last-token rule) and `dechunk_step` has already removed
    # it, so leaving it here would decode it twice and then report it as an unknown coding.
    # `identity` is dropped exactly as it is for Content-Encoding.
    #
    # A NON-final `chunked` is deliberately kept: framing did not read it as chunked framing
    # either (it is malformed per RFC 9112 §6.1), so it stays in the chain and is named as an
    # undecodable layer instead of pretending the bytes beneath it are plain.
    private def self.transfer_layers(values : Array(String), chunked : Bool) : Array(String)
      layers = content_layers(values)
      layers.pop if chunked # the last token IS that `chunked` — rejecting `identity` cannot displace it
      layers
    end

    # Split a header family's values into lowercase codings, in wire order.
    private def self.codings(values : Array(String)) : Array(String)
      values.flat_map(&.split(',')).map(&.strip.downcase).reject(&.empty?)
    end

    # {decoded | nil, note | nil, clean end-of-stream}. nil decoded => stop (unsupported or
    # hard error). `clean` is false when the decoder produced a PARTIAL result — the stream
    # was cut or corrupt mid-way, or `max_out` stopped it — which is folded into the note so
    # no surface can report a truncated decode as a finished one.
    private def self.inflate(data : Bytes, enc : String, max_out : Int32) : {Bytes?, String?, Bool}
      case enc
      when "gzip", "x-gzip" then partial_note(bound_output(gunzip(data, max_out), max_out), "gzip", max_out)
      when "deflate"        then partial_note(bound_output(inflate_deflate(data, max_out), max_out), "deflate", max_out)
      when "br"
        return {nil, "compressed: br — decoder not built in", true} unless Brotli::AVAILABLE
        # `decode_full`, never the one-value `decode`: both FFI decoders DO report their own
        # end-of-stream (that is what the second element is), and calling the convenience
        # wrapper threw the answer away and hard-coded `true` in its place. A brotli body cut
        # anywhere — the ordinary shape of a capture-capped response — decoded to a prefix and
        # was reported "decoded: br", the clean note, on every surface: the History note, the
        # `decode_truncated` field in `--format json`, and Probe, for which an encoded body
        # that never finished is the whole point of the scan.
        partial_note(bound_output(Brotli.decode_full(data, max_out), max_out), "br", max_out)
      when "zstd"
        return {nil, "compressed: zstd — decoder not built in", true} unless Zstd::AVAILABLE
        partial_note(bound_output(Zstd.decode_full(data, max_out), max_out), "zstd", max_out)
      else
        return {nil, DictionaryTransport.decode_note(enc), true} if DictionaryTransport.coding?(enc)
        {nil, "compressed: #{enc} — decode unsupported", true}
      end
    rescue ex
      {nil, "decode error (#{enc}): #{ex.message}", false}
    end

    # Fold a {bytes, clean} pair into the note. A stream that stopped early is the FINDING
    # when the probe was a truncated or bomb-shaped encoded body, so it is named in the same
    # place a successful decode is named rather than in a field only JSON readers see.
    #
    # NOTHING decoded and no end-of-stream is not a partial result, it is a FAILED one: the
    # buffer was never a stream of this coding (a forged or simply wrong `Content-Encoding`,
    # or a body cut before the decoder produced its first byte). Reported as a failure —
    # `nil` decoded, so `decode_full` hands back the captured entity instead — because the
    # alternative is a non-nil EMPTY slice, and every display that prefers the decoded view
    # over the raw one (`src = display || body`) then shows a blank pane under a note that
    # says the decode succeeded, with the captured bytes reachable only through the hex view.
    # Same rule as `Decoder::Codecs#native`: produced nothing AND did not end cleanly is the
    # one shape neither a truncated body nor a legal empty payload can take.
    #
    # Output that reached `max_out` stopped at the cap (`read_all` and `bound_output` both stop
    # exactly there), which is worded as the cap: the stream may well be whole.
    private def self.partial_note(result : {Bytes, Bool}, enc : String, max_out : Int32) : {Bytes?, String?, Bool}
      bytes, clean = result
      return {nil, "decode error (#{enc}): no output — not a #{enc} stream, or cut before its first byte", false} if bytes.empty? && !clean
      return {bytes, "decoded: #{enc}", true} if clean
      {bytes, "decoded: #{enc} #{bytes.size >= max_out ? capped_clause(max_out) : "(stream truncated)"}", false}
    end

    # Native decoders drain in fixed-size buffers and may return one buffer past max_out. Keep
    # that slack inside the decoder, not in every saved preview that consumes it.
    private def self.bound_output(result : {Bytes, Bool}, max_out : Int32) : {Bytes, Bool}
      bytes, clean = result
      return result if bytes.size <= max_out
      {bytes[0, max_out], false}
    end

    # Does a note from `decode`/`decode_full` report a coding that did NOT come off?
    #
    # The chain stops at the first layer it cannot undo and returns the bytes AS THEY STOOD —
    # still compressed — so for an unsupported coding, a decoder that isn't built in, or a
    # stream that was never this format, `decoded` is non-nil and the note is the only thing
    # separating "here is the document" from "here are the wire bytes". A surface that
    # DISPLAYS both and prints the note beside them can ignore this; one that writes the bytes
    # to a file the desktop dispatches on cannot (`ExternalOpen` wrote a `Content-Encoding:
    # compress` body out as `.html` and reported it opened).
    #
    # A note only ever grows by appending, and the chain stops at the first failure, so the
    # verdict is the LAST segment — a successful `de-chunked` ahead of it must not mask it.
    def self.decode_failed?(note : String?) : Bool
      return false if note.nil?
      last = note.split(" · ").last
      last.starts_with?("compressed: ") || last.starts_with?("decode error")
    end

    # Whether `decode_full` handed back bytes still under a coding: a layer it could not undo
    # (`decode_failed?`), or the ones past MAX_LAYERS.
    def self.coding_left?(note : String?) : Bool
      decode_failed?(note) || !!note.try(&.split(" · ").last.starts_with?("stopped after"))
    end

    # Whether `decode` / `decode_full` actually undid at least one coding. A single failed
    # layer still returns the entity as it stood (`Content-Encoding: compress` or a gzip header
    # that produced nothing), which is the captured body, not a document. When an outer layer
    # DID come off (e.g. `Transfer-Encoding: chunked` or an outer `gzip`) before an inner layer
    # failed, the returned bytes are transformed rather than raw wire bytes.
    def self.applied?(decoded : Bytes?, note : String?) : Bool
      return false if decoded.nil? || note.nil?
      note.split(" · ").any? { |seg| seg.starts_with?("de-chunked") || seg.starts_with?("decoded: ") }
    end

    private def self.gunzip(data : Bytes, max_out : Int32) : {Bytes, Bool}
      size = gzip_size_hint(data, max_out)
      Gunzip.read(data, max_out, size) ||
        read_all(Compress::Gzip::Reader.new(IO::Memory.new(data)), max_out, size)
    end

    # The decoded size a gzip stream declares in its trailer (ISIZE, RFC 1952 §2.3.1), as a
    # first capacity for `read_all`. Only a hint: the trailer is the peer's word, and a cut
    # stream's last four bytes are arbitrary. So it is held to `max_out`, to deflate's 1032:1
    # ceiling on the bytes actually present, and to SIZE_HINT_MAX, past which the buffer grows
    # as it always did. A lying trailer then costs at most what a real bomb of the same size
    # would, never an up-front 32 MiB.
    private def self.gzip_size_hint(data : Bytes, max_out : Int32) : Int32
      return 0 if data.size < 18 # header + trailer
      isize = IO::ByteFormat::LittleEndian.decode(UInt32, data[data.size - 4, 4]).to_i64
      {isize, max_out.to_i64, data.size.to_i64 * 1032, SIZE_HINT_MAX.to_i64}.min.to_i32
    end

    private SIZE_HINT_MAX = 4 * 1024 * 1024

    # HTTP "deflate" is ambiguous: usually zlib-wrapped (RFC 1950), sometimes raw
    # (RFC 1951). Try zlib first; if it produced nothing, retry as raw deflate.
    private def self.inflate_deflate(data : Bytes, max_out : Int32) : {Bytes, Bool}
      zlib = begin
        read_all(Compress::Zlib::Reader.new(IO::Memory.new(data)), max_out)
      rescue
        {Bytes.empty, false}
      end
      return zlib if zlib[1] || !zlib[0].empty?
      read_all(Compress::Deflate::Reader.new(IO::Memory.new(data)), max_out)
    end

    # The first capacity of a Brotli or Zstandard decode, neither of which says how long it will be: text
    # comes out about four times as long as it went in. A wrong guess costs one copy, or some slack.
    def self.text_size_hint(size : Int32, max_out : Int32) : Int32
      {size.to_i64 * 4, max_out.to_i64, SIZE_HINT_MAX.to_i64}.min.clamp(64_i64, SIZE_HINT_MAX.to_i64).to_i32
    end

    # Drain a decompressing reader into a buffer, tolerant of a truncated/corrupt
    # stream (returns what decoded so far) and capped at `max_out` (a prefix-only caller
    # passes a small cap so inflation stops early instead of expanding the whole body).
    # The second element says whether the stream ENDED cleanly: false for a raise mid-way
    # (truncated/corrupt) and false when `max_out` cut it short, since in both cases the
    # bytes returned are a prefix and calling that a finished decode is a lie.
    #
    # `size_hint` is the first capacity of the output buffer, and the read buffer lives on the
    # stack as `IO.copy`'s does: a doubling `IO::Memory` plus a 64 KiB heap buffer allocated
    # several times the decoded size, per decode, and Probe decodes every encoded texty flow
    # (bench/probe_passive_bench, `HTML document, gzip` and `JS bundle 1 MiB, gzip`).
    private def self.read_all(reader : IO, max_out : Int32 = MAX_OUT, size_hint : Int32 = 0) : {Bytes, Bool}
      out = size_hint > 0 ? IO::Memory.new(size_hint) : IO::Memory.new
      stack = uninitialized UInt8[32768]
      buf = stack.to_slice
      clean = true
      begin
        while (n = reader.read(buf)) > 0
          remaining = max_out - out.bytesize
          if n > remaining
            out.write(buf[0, remaining]) if remaining > 0
            clean = false
            break
          end
          out.write(buf[0, n])
          # When output lands exactly on max_out, loop once more: EOF means it was an exact-size
          # complete stream; another byte means this is a bounded prefix.
        end
      rescue
        # truncated/corrupt stream — return the partial we managed to decode
        clean = false
      end
      {out.to_slice, clean}
    end

    # Recover the entity body from a stored h1 chunked wire form
    # ("<hex>[;ext]\r\n<data>\r\n...0\r\n"). Tolerant: stops at the terminating
    # 0-chunk, EOF, or a malformed size line, returning bytes recovered so far.
    # Public so the Match&Replace body path can rewrite the entity, not the wire form.
    def self.dechunk(body : Bytes) : Bytes
      out = IO::Memory.new(body.size) # the entity is never longer than its wire form
      scan_chunks(body) do |chunk|
        out.write(chunk)
        true
      end
      out.to_slice
    end

    # `body` as a text search should read it: the chunk-size lines a chunked `head` puts through
    # it are taken out, so a word a chunk boundary cut is whole again. Nothing else goes. What
    # follows the 0-chunk (a trailer, a smuggled request) stays, and so does everything from the
    # first line that is no chunk size, which is all of a body stored without the framing its
    # head declares (a HAR import).
    def self.unframed(head : Bytes, body : Bytes) : Bytes
      return body unless head_has_encoding?(head) && transfer_encoding_chunked?(encoding_headers(head)[0])
      out = IO::Memory.new(body.size)
      stop = 0
      tail = scan_chunks(body) do |chunk|
        out.write(chunk)
        stop = (chunk.to_unsafe - body.to_unsafe).to_i + chunk.size
        true
      end
      out.write(body[(tail || stop)..])
      out.to_slice
    end

    # Bounded de-chunk for decoded previews: {entity, where the bytes after the 0-chunk start or
    # nil when it was never reached, cap reached}. The scanner stops as soon as one byte beyond
    # the caller's visible preview is known to exist, so it never walks the remainder or its
    # trailers.
    private def self.dechunk_bounded(body : Bytes, max_out : Int32) : {Bytes, Int32?, Bool}
      out = IO::Memory.new({body.size, max_out}.min)
      capped = false
      trailer_pos = scan_chunks(body) do |chunk|
        remaining = max_out - out.bytesize
        if chunk.size > remaining
          out.write(chunk[0, remaining]) if remaining > 0
          capped = true
          false
        else
          out.write(chunk)
          true
        end
      end
      {out.to_slice, trailer_pos, capped}
    end

    # Walk a chunked wire body, yielding each chunk's data span, and return the offset just
    # PAST the terminating 0-chunk's size line — where RFC 7230 §4.1.2's trailer section
    # begins — or nil when the body never got there (truncated, EOF, malformed size line).
    #
    # One scanner for `dechunk` and `trailers` so the two can never disagree about where the
    # chunk data ends and the trailer section starts.
    private def self.scan_chunks(body : Bytes, & : Bytes -> Bool) : Int32?
      pos = 0
      while pos < body.size
        eol = body.index(0x0a_u8, pos)
        return nil unless eol
        line = String.new(body[pos, eol - pos]).strip
        pos = eol + 1
        semi = line.index(';')
        hex = (semi ? line[0...semi] : line).strip
        size = hex.each_char.all?(&.to_i?(16)) ? hex.to_i?(base: 16) : nil # pure hex only (reject +/garbage)
        return nil if size.nil? || size < 0                                # malformed size line
        return pos if size == 0                                            # terminating chunk — the trailer section starts here
        avail = {size, body.size - pos}.min
        return nil unless yield body[pos, avail]
        return nil if avail < size # truncated mid-chunk
        pos += size
        # Skip the chunk-data terminator byte-accurately: an OPTIONAL CR then the LF.
        # A blind 2-byte skip eats the first byte of the next chunk-size line when the
        # wire form uses a bare LF (non-conformant but seen), misaligning every later
        # chunk in this display/scan projection.
        pos += 1 if pos < body.size && body[pos] == 0x0d_u8 # CR (optional)
        pos += 1 if pos < body.size && body[pos] == 0x0a_u8 # LF
      end
      nil
    end

    # Is `body` chunked in the plain form a re-chunk can stand in for: bare hex sizes (either
    # case), no extensions, CRLF, no trailer and nothing after the 0-chunk? Anything else is the
    # operator's own framing (a smuggling probe's tail, a trailer), which a re-chunk would drop.
    def self.plain_chunked?(body : Bytes) : Bool
      canon = IO::Memory.new(body.size)
      done = scan_chunks(body) do |chunk|
        canon << chunk.size.to_s(16) << "\r\n"
        canon.write(chunk)
        canon << "\r\n"
        true
      end
      return false unless done
      canon << "0\r\n\r\n"
      canon.bytesize == body.size && String.new(canon.to_slice).compare(String.new(body), case_insensitive: true) == 0
    end

    # Ceiling on trailer fields lifted into the projection. The wire reader already bounds
    # the trailer section (Body::MAX_TRAILER_BYTES), but a stored/imported body reaches this
    # without passing through it, so the display projection carries its own bound.
    MAX_TRAILERS = 64

    NO_TRAILERS = [] of {String, String}

    # The trailer fields of a chunked wire body: the header lines that follow the
    # terminating 0-chunk (RFC 7230 §4.1.2).
    #
    # The old code encoded the belief that a chunked body's only content is its chunk DATA:
    # `dechunk` stops at the 0-chunk and the rendered head stops at the blank line BEFORE the
    # body, so a trailer was captured by neither half and vanished from every decoded
    # projection while `Trailer:` was still echoed in the head — which reads as "the origin
    # sent none". For trailer-based header injection, trailer smuggling, and gRPC-over-h1
    # (where `grpc-status` arrives here and IS the call's real status) the trailer is the
    # whole result.
    #
    # They are surfaced AS trailers, never folded into the header list: whether a target
    # treats a trailer as a header is itself the test, so the projection must not decide it.
    # Tolerant like `dechunk` — an unterminated trailer section yields what was recovered.
    def self.trailers(body : Bytes) : Array({String, String})
      pos = scan_chunks(body) { true } || return NO_TRAILERS
      out = [] of {String, String}
      while pos < body.size && out.size < MAX_TRAILERS
        stop = body.index(0x0a_u8, pos) || body.size
        len = stop - pos
        len -= 1 if len > 0 && body[pos + len - 1] == 0x0d_u8 # the optional CR before the LF
        line = body[pos, len]
        pos = stop + 1
        break if line.empty? # the blank line ends the trailer section
        # Split on the colon in BYTE space: a trailer VALUE is remote bytes and may not be
        # valid UTF-8, and a char-indexed split of such a String does not land where the
        # colon actually is.
        colon = line.index(0x3a_u8)
        next unless colon # not a field line — skip it rather than guessing at its shape
        out << {String.new(line[0, colon]).strip, String.new(line[(colon + 1)..]).strip}
      end
      out
    end

    # Trailers for a whole message, gated on the head actually declaring `chunked` framing —
    # the same test `decode` uses before it de-chunks, so a body that merely happens to look
    # chunk-shaped is never mined for fields. Empty for every other message.
    def self.trailers(head : Bytes?, body : Bytes?) : Array({String, String})
      return NO_TRAILERS if head.nil? || body.nil? || body.empty?
      return NO_TRAILERS unless head_has_encoding?(head)
      te_values, _ = encoding_headers(head)
      return NO_TRAILERS unless transfer_encoding_chunked?(te_values)
      trailers(body)
    end

    # Where the trailer section of a chunked message starts in `body` — the byte after the
    # terminating 0-chunk line — under the same `chunked` gate as `trailers`. nil for every
    # other message, and for a body that never reached its 0-chunk. For a pager that pages the
    # exact bytes and has to be able to stop short of the trailer fields.
    def self.trailer_offset(head : Bytes?, body : Bytes?) : Int32?
      return nil if head.nil? || body.nil? || body.empty?
      return nil unless head_has_encoding?(head)
      te_values, _ = encoding_headers(head)
      return nil unless transfer_encoding_chunked?(te_values)
      scan_chunks(body) { true }
    end

    # Collect the transfer-encoding AND content-encoding header values in ONE pass over the
    # head — previously two separate `String.new(head).each_line` walks (two full head-String
    # copies + iterations), even in the dominant no-encoding case that returns {nil, nil}.
    # Same case-insensitive name match, same value extraction (strip after the colon), same
    # blank-line head terminator, same wire-order append: the returned lists are byte-identical
    # to two `header_values` calls. The first line (request/status line) has no colon-name that
    # matches, so it's skipped; we stop at the blank line that ends the head.
    private def self.encoding_headers(head : Bytes) : {Array(String), Array(String)}
      te = [] of String
      ce = [] of String
      String.new(head).each_line do |raw|
        line = raw.chomp
        break if line.empty?
        idx = line.index(':')
        next unless idx
        name = line[0...idx].strip.downcase
        if name == "transfer-encoding"
          te << line[(idx + 1)..].strip
        elsif name == "content-encoding"
          ce << line[(idx + 1)..].strip
        end
      end
      {te, ce}
    end
  end
end
