require "../../time_slice"
require "./message"
require "./http1"

# Byte-exact HTTP/1.1 message-body framing + streaming (P6/P7).
#
# `stream` copies the body from `src` to `dst` while teeing every wire octet to
# `tee` (the capture buffer). The captured truth is the *transfer/wire* form:
# for chunked bodies the chunk framing is preserved (decoding is a derived view,
# done later if ever). We never buffer the whole body — large/SSE bodies stream.
module Gori::Proxy::Codec
  enum BodyFraming
    None           # no message body
    Length         # Content-Length: N
    Chunked        # Transfer-Encoding: chunked
    CloseDelimited # body runs until the connection closes (responses only)
  end

  # A write-only capture sink for body bytes that stores at most `limit` octets
  # so one huge transfer can't OOM the proxy, while still counting the TRUE wire
  # size. The forwarded copy (the `dst` of `Body.stream`) is always complete and
  # byte-exact (P6/P7); only this captured copy — what lands in the DB as a BLOB
  # — is bounded. `truncated?` flips once more than `limit` bytes arrive.
  class CaptureBuffer < IO
    getter total : Int64 = 0_i64
    getter? truncated : Bool = false

    # The backing store is created LAZILY on the first byte, so a bodyless message
    # (the common GET / 204 / 304 — which streams with `None` framing and never tees)
    # allocates nothing at all. `hint` is the body's KNOWN length (a Content-Length):
    # the store is then sized once to fit, instead of climbing IO::Memory's doubling-
    # realloc chain — each step copies everything captured so far and, past the large-
    # object threshold, can trip a GC cycle on the single proxy thread.
    def initialize(@limit : Int32, @hint : Int64 = 0_i64)
      @mem = nil.as(IO::Memory?)
      @sealed = false
      # The capacity @mem was created with, until the one `grow_to_hint` decision has been
      # made; Int32::MAX after it (IO::Memory's own growth from then on).
      @reserved = 0
    end

    def write(slice : Bytes) : Nil
      return if slice.empty?
      room = @limit - @total
      @total += slice.size
      # A full buffer cannot change again, even after publishing a view.
      # Count further input without allocating or copying the sealed body.
      if room <= 0
        @truncated = true
        return
      end
      # A prior `to_slice` handed out a view over @mem; a further write (only reachable via a
      # protocol-violating h2 DATA-after-END_STREAM frame, since the codec reads capture once
      # after streaming) must not mutate those already-published bytes. Snapshot into a fresh
      # store first so the handed-out slice stays a stable copy — copy-on-write, paid only in
      # that adversarial case, never on the normal read-once path.
      reseat_after_seal if @sealed
      take = Math.min(slice.size, room).to_i
      mem = @mem || begin
        # The first write has already arrived. Reserve at least that much
        # even if the length is unknown or understated.
        @reserved = Math.max(initial_capacity, take)
        @mem = IO::Memory.new(@reserved)
      end
      need = mem.bytesize + take
      mem = grow_to_hint(mem, need) if need > @reserved
      mem.write(slice[0, take])
      @truncated = true if take < slice.size
    end

    # Write-only: the body codec only ever tees into this.
    def read(slice : Bytes) : Int32
      raise NotImplementedError.new("CaptureBuffer is write-only")
    end

    # The captured (possibly truncated) bytes, safe to persist. Returns a view (length =
    # bytesize) over @mem's backing buffer — no defensive copy: this CaptureBuffer is read
    # once after streaming and then discarded, so the slice is the store's sole owner. A later
    # write (see `write`) does copy-on-write, so the returned slice never changes underfoot.
    def to_slice : Bytes
      mem = @mem
      return Bytes.empty unless mem
      @sealed = true
      mem.to_slice
    end

    private def reseat_after_seal : Nil
      old = @mem
      @sealed = false
      return unless old
      fresh = IO::Memory.new(old.bytesize > 0 ? old.bytesize : 64)
      fresh.write(old.to_slice)
      @mem = fresh
      @reserved = Int32::MAX
    end

    # The body has outgrown the presize, so more than PRESIZE_CAP bytes REALLY arrived: now the
    # declared length is worth one allocation that fits it (bounded by the capture limit),
    # instead of IO::Memory doubling from 256 KiB — which allocated 256+512+1024+2048 KiB for a
    # 1.5 MB body and kept it as a view into the 2 MiB block. A header that lies HIGH can force
    # at most the capture limit, and only after PRESIZE_CAP bytes were sent; one that lies LOW
    # (or no length at all) leaves IO::Memory's own growth in charge. Decided once per capture.
    private def grow_to_hint(mem : IO::Memory, need : Int32) : IO::Memory
      @reserved = Int32::MAX
      target = @hint > @limit ? @limit : @hint.to_i
      return mem if target < need
      # The hint is the peer's unverified claim, and the limit can be raised to GiBs: a
      # response that declares 1 TB, sends just past the presize and stalls must not reserve the
      # whole limit. Jump only when the claim is within a few doublings of what really arrived;
      # past that, IO::Memory's doubling keeps the allocation within 2x of the bytes received.
      return mem if target // 8 > need
      fresh = IO::Memory.new(target)
      fresh.write(mem.to_slice)
      @mem = fresh
    end

    # Bound on the up-front presize. A known Content-Length sizes the store to fit in one
    # allocation — but the length is an unverified client/origin claim, so a request that
    # declares a huge body and sends almost none would otherwise let a tiny message force a
    # multi-MB allocation (a cheap amplification). Cap the eager reservation here; a genuinely
    # larger body still grows on demand from this size (a couple of reallocs, not a chain from
    # 64 bytes), while a lying header wastes at most this much.
    PRESIZE_CAP = 256 * 1024

    # A known length sizes the store to fit (bounded by PRESIZE_CAP and the capture limit);
    # an unknown length starts at the default capacity or the first write, whichever is larger.
    private def initial_capacity : Int32
      return Math.min(64, @limit) if @hint <= 0
      cap = @hint > @limit ? @limit : @hint.to_i
      cap > PRESIZE_CAP ? PRESIZE_CAP : cap
    end
  end

  # A write-only sink that discards everything (no buffering). Used as `Body.stream`'s
  # `tee` when the caller only needs the `dst` copy (e.g. `read_complete`), so the body
  # isn't accumulated a second time.
  class DiscardIO < IO
    def write(slice : Bytes) : Nil
    end

    def read(slice : Bytes) : Int32
      raise NotImplementedError.new("DiscardIO is write-only")
    end
  end

  module Body
    BUFSIZE = 64 * 1024

    private enum TransferCoding
      Absent
      Chunked
      Other
    end

    # Bounds on chunked framing lines so a hostile peer can't make us buffer/forward
    # unboundedly after the terminating 0-chunk: a single size/trailer line is capped
    # at MAX_LINE_BYTES, and the whole trailer section at MAX_TRAILER_BYTES. Both are
    # vastly larger than any legitimate chunk-size or trailer header; overflow is a
    # framing error (→ close), consistent with the malformed-chunk-size handling.
    MAX_LINE_BYTES    = 64 * 1024
    MAX_TRAILER_BYTES = 256 * 1024

    # Ceiling on a single captured request/response body. Forwarding is never
    # capped (it streams byte-exact); this only bounds what we buffer for the DB,
    # so a multi-GB download can't OOM the proxy or bloat one row. The TRUE wire
    # size is preserved in request_size/response_size regardless of this cap, so
    # lowering it only trims the stored BLOB, never the reported size. 2 MiB keeps
    # whole HTML/JS/JSON/API bodies while cutting the multi-MB media/protobuf tail
    # that dominated DB growth (a single 8 MiB Safe-Browsing blob was ~25% of one
    # capture). Tune as needed.
    CAPTURE_MAX = 2 * 1024 * 1024 # 2 MiB

    # Ceiling on the body bytes a CAPTURE-ONLY read (Repeater/Fuzz/Miner send) will
    # pull off the wire. Mirrors the h2 engine's MAX_BODY (8 MiB): the h1 capture
    # buffers into a plain IO::Memory and the copy loops read until framing-end, so
    # WITHOUT this bound an oversized origin OOMs, and a chunked / close-delimited
    # stream that keeps trickling data inside the idle timeout (SSE, a heartbeat feed)
    # never returns — hanging the single-threaded caller. A body that hits the cap is
    # reported incomplete (same signal as a premature EOF), so the connection is not
    # reused. The live proxy forward path does NOT use this — it passes no cap to
    # read_complete (Int64::MAX) and streams byte-exact (P6/P7).
    CAPTURE_READ_MAX = 8 * 1024 * 1024 # 8 MiB (h1 capture read ceiling; parity with H2Engine::MAX_BODY)

    # RFC 7230 §3.3.3 framing for a request body.
    def self.request_framing(req : RawRequest) : {BodyFraming, Int64}
      # A header written as `Transfer-Encoding : chunked` (whitespace before colon) or
      # obs-folded is invisible to the exact-match framing lookups below, yet a lenient
      # backend still honours it — a CL/TE request-smuggling primitive. Reject up front,
      # like CL+TE, rather than framing on a header we can't see (RFC 7230 §3.2.4).
      raise Gori::Error.new("obfuscated request header (whitespace before colon, obs-fold, or a bare CR/LF)") if Http1.obfuscated_header?(req.raw_head)
      te, lines, value = framing_fields(req.headers)
      if te.chunked?
        reject_te_with_cl(lines)
        {BodyFraming::Chunked, 0_i64}
      elsif te.other?
        # A REQUEST whose Transfer-Encoding's final coding isn't `chunked` (e.g.
        # `Transfer-Encoding: gzip`) has no reliable body length — RFC 7230 §3.3.3 rule 3.
        # A proxy MUST NOT guess: falling through to Content-Length (or a body-less frame)
        # would leave the real body on the wire to be misframed as the next pipelined
        # request — a TE desync / request-smuggling vector. Reject + close, like the
        # non-final-chunked case. (Responses differ: a non-chunked TE there legitimately
        # means close-delimited, so response_framing keeps that path.)
        raise Gori::Error.new("non-chunked Transfer-Encoding on request")
      elsif cl = content_length(req.headers, lines, value)
        {BodyFraming::Length, cl}
      else
        {BodyFraming::None, 0_i64}
      end
    end

    # RFC 7230 §3.3.3 framing for a response body, given the request method.
    def self.response_framing(resp : RawResponse, request_method : String) : {BodyFraming, Int64}
      # A response head whose FRAMING headers a lenient recipient would read differently
      # than this parse did is a response-desync primitive, the mirror of the request-side
      # smuggling request_framing rejects above. gori frames (and so stops reading) by what
      # IT sees, then forwards the head byte-exact (P7) — so the browser behind gori, which
      # RFC 7230 §3.5 lets accept a bare LF and which unfolds obs-fold, can frame by a
      # Content-Length/Transfer-Encoding gori never saw. The bytes gori then reads as the
      # NEXT response on a reused upstream are the bytes that client is still consuming as
      # this body: a malicious origin picks what the user's browser renders as the following
      # response. Checked BEFORE the bodyless short-circuits below so no status/method
      # combination can route around it. Narrower than the request side's blanket
      # obfuscated_header? on purpose — see Http1.framing_ambiguous?. RFC 7230 §3.2.4
      # explicitly sanctions refusing a message here rather than guessing.
      raise Gori::Error.new("ambiguous framing headers (a lenient recipient would frame this response differently)") if Http1.framing_ambiguous?(resp.raw_head, resp.headers)
      # Methods are case-sensitive tokens: `head` is an extension method, not HEAD.
      if request_method == "HEAD"
        return {BodyFraming::None, 0_i64}
      end
      s = resp.status
      # RFC 7230 §3.3.3 / RFC 9112 §6.3: a response to CONNECT is bodyless only for 2xx
      # (the tunnel is open). Non-2xx (407 Proxy Auth Required, 502, …) may carry an
      # entity the client must read; treating EVERY CONNECT reply as bodyless left that
      # entity on the wire to misframe the next message on a reused upstream.
      if request_method == "CONNECT" && (200..299).includes?(s)
        return {BodyFraming::None, 0_i64}
      end
      if resp.malformed?
        # A status line the strict parse cannot read is framed as bodied below, to the close
        # when nothing declares a length. A browser reads `HTTP/1.1  204` or `http/1.1 204` as
        # a bodyless 204 (`Http1.lenient_status`), takes the response as over at its head and
        # sends its next request on this connection. Framed to the close, gori would still be
        # forwarding the origin's bytes as this body: the origin then answers a request it
        # never saw, for any host on a forward-proxy connection. So it is framed the way that
        # client frames it, over at its head, and `lenient_framing?` has both connections
        # closed behind it: a reader that takes it to the close sees the same end.
        if lenient = Http1.lenient_status(resp.raw_head)
          return {BodyFraming::None, 0_i64} if lenient == 204 || lenient == 304
          # A lenient 1xx is not over at its head: that client waits for ANOTHER head on this
          # exchange, and gori cannot follow one it reads off a line it cannot parse. Refused.
          if lenient >= 100 && lenient < 200
            raise Gori::Error.new("ambiguous status line (a lenient recipient reads interim status #{lenient} and waits for another response)")
          end
        end
      elsif bodyless_status?(s)
        return {BodyFraming::None, 0_i64}
      end

      te, lines, value = framing_fields(resp.headers)
      if te.chunked?
        reject_te_with_cl(lines)
        {BodyFraming::Chunked, 0_i64}
      elsif te.other?
        # RFC 7230 §3.3.3 rule 3: a response with a non-chunked Transfer-Encoding (e.g.
        # `identity`/`gzip`) is close-delimited, and TE takes precedence over a Content-Length.
        # Alone that is unambiguous. WITH a Content-Length it is not: browsers and curl frame
        # `Transfer-Encoding: gzip` + `Content-Length` by the length and reuse the connection,
        # so bytes forwarded after it as this body would reach that client as the response to
        # its NEXT request. gori frames it by the length as they do, and `lenient_framing?`
        # has both connections closed behind it, so a reader that takes it to the close sees
        # the body end at the same byte. An unreadable Content-Length is refused as anywhere.
        if cl = content_length(resp.headers, lines, value)
          {BodyFraming::Length, cl}
        else
          {BodyFraming::CloseDelimited, 0_i64}
        end
      elsif cl = content_length(resp.headers, lines, value)
        {BodyFraming::Length, cl}
      else
        {BodyFraming::CloseDelimited, 0_i64}
      end
    end

    # Whether `response_framing` frames this head by a LENIENT client's reading where RFC
    # 9112 §6.3 reads it to the close: a non-chunked Transfer-Encoding beside a Content-Length,
    # or a malformed status line a browser takes for a bodyless 204/304. The two readings end
    # at the same byte only if the connection ends there, so whoever keeps connections closes
    # them behind such a response: the client's (`ClientConn#keep_alive?`), the origin's
    # (`origin_keep_alive?`) and a scripted send's (`ConnPool.reusable_response?`). It does not
    # ask the method or the strict status, so it also answers true for a head those already
    # made bodyless; closing after a complete response is always valid.
    def self.lenient_framing?(resp : RawResponse) : Bool
      if resp.malformed?
        lenient = Http1.lenient_status(resp.raw_head)
        return true if lenient == 204 || lenient == 304
      end
      # Asked of a malformed head too: the length is applied to it just the same.
      return false unless resp.headers.has?("Transfer-Encoding") && resp.headers.has?("Content-Length")
      framing_fields(resp.headers)[0].other?
    rescue Gori::Error
      false # a non-final `chunked`, which `response_framing` refuses
    end

    # Stream the body src->dst, teeing wire bytes to `tee`. Tolerant of premature
    # EOF (captures what arrived rather than raising, per P7) but RETURNS whether
    # the body completed: false means a Content-Length/chunked body was cut short,
    # so the caller must close the connection (a half-delivered body can't be
    # followed by a keep-alive request without desyncing the peer).
    #
    # `buf` is the scratch copy buffer. When nil (Repeater/Fuzz/Miner callers) a body
    # allocates a fresh 64 KiB slice, as before. ClientConn, which forwards many bodies,
    # passes one borrowed from `Proxy::CopyBufPool` for the length of this call, so a
    # keep-alive stream stops churning a large-object 64 KiB allocation per body — safe
    # because a body is pumped one direction on one fiber and the buffer never leaves this
    # call (the same argument copy_chunked already uses across its chunks).
    # A body-less frame (None) never touches the buffer, so a bodyless request never allocates.
    # Set join_chunks only if the destination and the capture accept combined
    # writes of a chunk line, available data and its complete terminator.
    def self.stream(src : IO, dst : IO, framing : BodyFraming, length : Int64, tee : IO,
                    buf : Bytes? = nil, *, join_chunks : Bool = false) : Bool
      reads = 0_i64 # of the whole body, so a chunked one counts across its chunks
      complete =
        case framing
        in BodyFraming::None   then true
        in BodyFraming::Length then copy_n(src, dst, tee, length, buf) { reads &+= 1; TimeSlice.tick(reads) }
        in BodyFraming::CloseDelimited
          copy_until_eof(src, dst, tee, buf) { reads &+= 1; TimeSlice.tick(reads) }
          true # EOF is the framing
        in BodyFraming::Chunked then copy_chunked(src, dst, tee, buf, join_chunks) { reads &+= 1; TimeSlice.tick(reads) }
        end
      dst.flush
      complete
    end

    # The caller has a fixed-length body and a socket with bytes already
    # buffered. Prepend the head to the first copy, never waiting for data
    # to fill the buffer. Only the body belongs in the capture and byte count.
    def self.stream_prefixed(src : IO, dst : IO, head : Bytes, length : Int64,
                             tee : IO, buf : Bytes) : Bool
      buf[0, head.size].copy_from(head)
      data = buf[head.size, Math.min(length, buf.size - head.size).to_i]
      read = src.read(data)
      @@streamed &+= read
      dst.write(buf[0, head.size + read])
      dst.flush
      return false if read == 0
      tee.write(data[0, read])
      return true if read == length
      stream(src, dst, BodyFraming::Length, length - read, tee, buf)
    end

    # Reads a message body (by framing) into a single buffer — used by the Repeater
    # engine to capture a response without forwarding it anywhere.
    def self.read(src : IO, framing : BodyFraming, length : Int64, max_bytes : Int64 = Int64::MAX) : Bytes?
      read_complete(src, framing, length, max_bytes)[0]
    end

    # As `read`, but also returns whether the body completed (false = a
    # Content-Length/chunked body the origin cut short). Lets the Repeater engine
    # flag a half-delivered response instead of presenting it as whole.
    #
    # `capture` is the caller's when it wants the bytes that arrived before a read RAISES (a
    # reset, an idle timeout): the Repeater engine keeps them rather than reporting no body.
    def self.read_complete(src : IO, framing : BodyFraming, length : Int64, max_bytes : Int64 = Int64::MAX,
                           capture : IO::Memory = presized_capture(framing, length)) : {Bytes?, Bool}
      return {nil, true} if framing.none?
      # Bound the body READ, not just the capture buffer: the copy loops read until the
      # framing ends, so a plain IO::Memory would grow with every byte an oversized or
      # endlessly-streaming origin sends. IO::Sized returns EOF once max_bytes are read,
      # which makes copy_n/copy_until_eof/copy_chunked stop and report the body incomplete
      # (false). Only capture-only callers pass a finite cap; the proxy forward path leaves
      # max_bytes at Int64::MAX so forwarding stays byte-exact and uncapped (P6/P7).
      src = IO::Sized.new(src, read_size: max_bytes) unless max_bytes == Int64::MAX
      # copy_n sizes its own scratch to the remaining length. Discard the
      # tee so the body is held only once, in the caller's capture.
      complete = stream(src, capture, framing, length, DiscardIO.new)
      # CloseDelimited framing treats EOF as the natural end and returns complete=true, but
      # our IO::Sized cap surfaces AS an EOF — so a close-delimited body (SSE / no
      # Content-Length) that hit the ceiling would be mislabeled complete. When the wrapper
      # is exhausted on such a body, force incomplete (Length/Chunked already report the
      # short read through copy_n/copy_chunked). Guarded on close_delimited? so an exactly-
      # max_bytes Length body isn't falsely flagged.
      if framing.close_delimited? && (limited = src).is_a?(IO::Sized) && limited.read_remaining == 0
        complete = false
      end
      # `capture` is a fresh local, never stored in a field/closure and unreachable after
      # return, so the returned view is its SOLE owner (the slice's pointer keeps the backing
      # buffer alive) — no defensive `.dup` of the whole body (mirrors CaptureBuffer#to_slice).
      {capture.to_slice, complete}
    end

    # A capture buffer presized to a known Length body (bounded by PRESIZE_CAP); default
    # growth for unknown-length (chunked / close-delimited) framings. Public for the h1 paths
    # in `ClientConn` that buffer a whole response body (a body rule, a held response).
    # Presizing keeps a KNOWN Content-Length off IO::Memory's 64→128→…→N doubling-realloc
    # chain (each step copies everything captured so far); the cap stops a lying
    # Content-Length forcing a huge up-front alloc.
    def self.presized_capture(framing : BodyFraming, length : Int64) : IO::Memory
      return IO::Memory.new unless framing.length? && length > 0
      cap = length > CaptureBuffer::PRESIZE_CAP ? CaptureBuffer::PRESIZE_CAP : length.to_i
      IO::Memory.new(cap)
    end

    # RFC 9110 §15.2/§15.3.5/§15.4.5: a 1xx, 204 or 304 response never has content.
    private def self.bodyless_status?(s : Int32) : Bool
      (s >= 100 && s < 200) || s == 204 || s == 304
    end

    # RFC 7230 §3.3.1: `chunked` must be the FINAL transfer-coding. Accept it only
    # when it's the last token of the (comma-joined) Transfer-Encoding; a non-final
    # or obfuscated placement (`chunked, gzip`, a repeated `chunked`) is a framing
    # error a proxy MUST reject — a TE-desync / request-smuggling vector — so raise
    # to close the connection rather than guess. (A token like `xchunked` simply
    # isn't `chunked` and yields no body framing here.)
    # Read every line in order. Empty members do not change the last
    # coding, even when they appear on a separate field line.
    # Collect Content-Length in the same pass, but defer parsing until transfer
    # coding has been resolved. This preserves error order and repeated fields.
    private def self.framing_fields(headers : HeaderList) : {TransferCoding, Int32, String}
      last = TransferCoding::Absent
      lines = 0
      value = ""
      headers.each do |header|
        if header.named?("Content-Length")
          lines += 1
          value = header.value
          next
        end
        next unless header.named?("Transfer-Encoding")
        HeaderList.each_coding(header.value) do |token|
          raise Gori::Error.new("chunked transfer-coding is not final") if last.chunked?
          last = token == "chunked" ? TransferCoding::Chunked : TransferCoding::Other
        end
      end
      {last, lines, value}
    end

    # RFC 7230 §3.3.3: a message with BOTH Transfer-Encoding and Content-Length is
    # a framing ambiguity (the classic CL.TE / TE.CL smuggling primitive). gori
    # never strips a header (P7), so reject and close instead of choosing one.
    private def self.reject_te_with_cl(lines : Int32) : Nil
      return if lines == 0
      raise Gori::Error.new("Transfer-Encoding and Content-Length both present")
    end

    # The body length a Content-Length declares, or nil when there is no usable one.
    #
    # Split in two because the general answer is expensive and almost never needed. The
    # conformant message — ONE Content-Length field line whose value is a plain run of ASCII
    # digits — is answered by `plain_content_length` off the value's bytes, allocating nothing;
    # `content_length_strict` below is the original implementation, reached verbatim for
    # everything else, so every rejection and every raise it makes still happens exactly where
    # it did. That matters more here than the speed: this is the CL half of CL/TE smuggling,
    # and a fast path that answered differently from the strict one WOULD BE the desync.
    private def self.content_length(headers : HeaderList, lines : Int32, only : String) : Int64?
      return nil if lines == 0
      if lines == 1
        plain = plain_content_length(only)
        return plain if plain
      end
      content_length_strict(headers)
    end

    # `value` as an Int64 when it is nothing but ASCII whitespace around 1..18 ASCII digits —
    # the shape `content_length_strict` would parse to the same number with no raise and no
    # rejection. nil means "not that shape", NOT "no length": every other spelling (a comma
    # list, a sign, a non-digit, Unicode whitespace, a value too long to be certain of Int64
    # range) goes to the strict path to be parsed or refused there.
    private def self.plain_content_length(value : String) : Int64?
      # SP / HTAB / LF / VT / FF / CR — what `String#strip` takes off an ASCII string, which is
      # what the strict path applies to each token. Anything else at an edge is left in place
      # so the value fails the digit test below and the strict path decides.
      bytes = AsciiBytes.trim(value.to_slice)
      from = 0
      to = bytes.size
      # 18 digits is the widest run that cannot overflow Int64, so the accumulate below needs
      # no overflow guard of its own — and is written with the CHECKED operators anyway, so a
      # wrong bound here would raise rather than hand the framing loop a wrapped length.
      return nil if to - from == 0 || to - from > 18
      n = 0_i64
      while from < to
        b = bytes.unsafe_fetch(from)
        return nil unless b >= 0x30_u8 && b <= 0x39_u8 # '0'..'9'
        n = n * 10 + (b - 0x30_u8)
        from += 1
      end
      n
    end

    private def self.content_length_strict(headers : HeaderList) : Int64?
      values = headers.get_all("Content-Length")
      return nil if values.empty?
      # A header line may itself be a comma list ("5, 5"); split + parse each token.
      # RFC 7230 §3.3.3: any non-numeric token, a negative value, or two DIFFERENT
      # values is a framing error a proxy MUST reject (a request-smuggling vector) —
      # raise so the connection is closed rather than guessing a length. Repeated
      # identical values collapse to one. No header at all → nil (no body / close-
      # delimited, as before).
      tokens = values.flat_map(&.split(',')).map(&.strip).reject(&.empty?)
      return nil if tokens.empty?
      # RFC 7230 §3.3.3: Content-Length is 1*DIGIT. `to_i64?` alone would accept a leading
      # '+' (the `n < 0` guard below only rejects '-'), so `Content-Length: +5` would frame
      # a 5-byte body that a stricter peer rejects/reinterprets — a CL desync primitive.
      # Mirror parse_chunk_size's pure-digit guard and reject any non-digit token.
      nums = tokens.map do |t|
        unless t.each_char.all?(&.ascii_number?)
          raise Gori::Error.new("invalid Content-Length #{t.inspect}")
        end
        t.to_i64? || raise Gori::Error.new("invalid Content-Length #{t.inspect}")
      end
      raise Gori::Error.new("conflicting Content-Length values") if nums.uniq.size > 1
      n = nums.first
      raise Gori::Error.new("negative Content-Length #{n}") if n < 0
      n
    end

    @@streamed = 0_i64

    # Body bytes the copy loops below have moved, cumulative for the process. `IdleGc` reads its
    # change between two ticks: a body streaming past the capture limit writes nothing to the
    # Store and allocates nothing per chunk, but bytes still move. One add per read, on the
    # fiber that already owns the loop (single-threaded scheduler).
    def self.streamed : Int64
      @@streamed
    end

    # Copies exactly `n` bytes; returns false if the source EOF'd early (a
    # truncated Content-Length body), true once all `n` were transferred.
    # `buf` is the scratch copy buffer. When nil a fresh 64 KiB slice is allocated (one
    # alloc per body); a caller that reuses one buffer across a whole connection or across
    # copy_chunked's chunks passes it in (a chunked body used to allocate a fresh 64 KiB
    # per chunk — a 100 MB response in 16 KB chunks churned ~400 MB of throwaway buffers).
    # Safe to share: a body is pumped one direction on one fiber, so chunks copy sequentially.
    #
    # The block runs before each read, here and in the two loops below: `stream`'s time slice.
    private def self.copy_n(src : IO, dst : IO, tee : IO, n : Int64, buf : Bytes?, & : -> Nil) : Bool
      return n == 0 if n <= 0
      # A caller-supplied buffer stays borrowed. Otherwise small fixed
      # bodies need at most their own length, even outside read_complete.
      cbuf = buf || Bytes.new(Math.min(n, BUFSIZE).to_i)
      cap = cbuf.size # a caller may pass a right-sized (sub-BUFSIZE) buffer — bound the read to IT, not the constant
      remaining = n
      while remaining > 0
        want = remaining < cap ? remaining.to_i : cap
        yield
        read = src.read(cbuf[0, want])
        break if read == 0 # premature EOF
        @@streamed &+= read
        slice = cbuf[0, read]
        dst.write(slice)
        tee.write(slice)
        remaining -= read
      end
      remaining == 0
    end

    private def self.copy_until_eof(src : IO, dst : IO, tee : IO, buf : Bytes?, & : -> Nil) : Nil
      cbuf = buf || Bytes.new(BUFSIZE)
      loop do
        yield
        read = src.read(cbuf)
        break if read == 0
        @@streamed &+= read
        slice = cbuf[0, read]
        dst.write(slice)
        tee.write(slice)
      end
    end

    # Returns true once the terminating 0-length chunk is seen; false if the
    # source EOF'd mid-stream (a truncated chunked body).
    private def self.copy_chunked(src : IO, dst : IO, tee : IO, buf : Bytes?, join_chunks : Bool, & : -> Nil) : Bool
      cbuf = buf
      # Reuse one scratch for lines that cross windows and for trailers.
      # Each borrowed line is consumed before the next read clears the scratch.
      line_buf = nil
      loop do
        if join_chunks && (chunk = copy_buffered_chunk(src, dst, tee) { yield })
          size, ready, terminated = chunk
          if terminated
            return true if size == 0
            next
          end
        else
          line_buf ||= IO::Memory.new
          size = copy_size_line(src, dst, tee, line_buf)
          ready = 0
        end
        # An invalid size cannot terminate a body or leave this connection reusable.
        return false unless size
        line_buf ||= IO::Memory.new
        return copy_trailers(src, dst, tee, line_buf) if size == 0
        cbuf ||= Bytes.new(BUFSIZE)
        return false unless copy_n(src, dst, tee, size - ready, cbuf) { yield }
        return false unless copy_chunk_terminator(src, dst, tee, line_buf)
      end
    end

    # A size line is due either way. Send any adjacent data in this window
    # without waiting for more. Return the declared size, bytes of payload
    # sent, and whether we also sent its CRLF. Never retain a view past skip.
    private def self.copy_buffered_chunk(src : IO, dst : IO, tee : IO, & : -> Nil) : {Int64?, Int32, Bool}?
      return nil unless window = src.peek
      return nil unless (lf = window.index(0x0a_u8)) && lf < MAX_LINE_BYTES
      line_end = lf + 1
      size = parse_chunk_size(window[0, line_end])
      ready = size ? Math.min(size, window.size - line_end).to_i : 0
      if ready > 0
        yield
        @@streamed &+= ready
      end
      stop = line_end + ready
      # At size zero, an immediate CRLF is the empty trailer section.
      # Split terminators, bare LF and real trailers use the normal reader.
      terminated = ready == size && window.size - stop >= 2 &&
                   window[stop] == 0x0d_u8 && window[stop + 1] == 0x0a_u8
      stop += 2 if terminated
      dst.write(window[0, stop])
      # Keep the size line separate in the capture. Otherwise the first
      # write reserves exactly one chunk, and even the final zero chunk
      # forces another allocation and copy of the entire payload.
      tee.write(window[0, line_end])
      tee.write(window[line_end...stop]) if stop > line_end
      src.skip(stop)
      {size, ready, terminated}
    end

    private def self.copy_size_line(src : IO, dst : IO, tee : IO, line_buf : IO::Memory) : Int64?
      size_line = read_crlf_line(src, line_buf)
      # A partial line at EOF or MAX_LINE_BYTES is not a size line.
      return nil unless size_line && size_line[size_line.size - 1] == 0x0a_u8
      emit(dst, tee, size_line)
      parse_chunk_size(size_line)
    end

    private def self.copy_trailers(src : IO, dst : IO, tee : IO, line_buf : IO::Memory) : Bool
      trailer_total = 0_i64
      while trailer = read_crlf_line(src, line_buf)
        # Tolerate clean EOF after the zero chunk, never an unterminated
        # trailer line. Bound the total even for many short lines.
        return false unless trailer[trailer.size - 1] == 0x0a_u8
        emit(dst, tee, trailer)
        trailer_total += trailer.size
        return false if trailer_total > MAX_TRAILER_BYTES
        break if blank_line?(trailer)
      end
      true
    end

    private def self.emit(dst : IO, tee : IO, bytes : Bytes) : Nil
      dst.write(bytes)
      tee.write(bytes)
    end

    # Consume + forward the terminator after a chunk's DATA: an OPTIONAL CR then the
    # REQUIRED LF. The old blind read_exact(src, 2) assumed a 2-byte CRLF, so on a bare-LF
    # terminator (1 byte — non-conformant but seen on the wire) it swallowed the LF PLUS the
    # first byte of the NEXT chunk-size line: every later chunk misframes, the forward
    # truncates, and read_complete reports a false "upstream closed". read_crlf_line reads
    # up-to-and-including the LF, so it takes exactly "\r\n" (conformant — byte-identical to
    # the old read) or "\n" (bare-LF), mirroring scan_chunks' "optional CR then LF"
    # (content_decode.cr:218-224) in streaming form. But read_crlf_line reads to the NEXT LF,
    # so reject anything that is not JUST the terminator (>2 bytes, LF-less, or a 2-byte form
    # that is not CR+LF): an EOF/cap-truncated read or junk before the LF is a framing error
    # → false (abort/close), exactly like a bad size line (:412) or an unterminated trailer
    # (:432). Emit only after the check, so a truncated terminator never reaches the wire.
    private def self.copy_chunk_terminator(src : IO, dst : IO, tee : IO, line_buf : IO::Memory) : Bool
      term = read_crlf_line(src, line_buf)
      return false if term.nil?
      return false unless term.size <= 2 && term[term.size - 1] == 0x0a_u8 &&
                          (term.size == 1 || term[0] == 0x0d_u8)
      emit(dst, tee, term)
      true
    end

    # Reads up to and including the next LF. Returns nil on EOF before any byte.
    # Stops buffering at `max_size` even without an LF, so a pathological line with
    # no terminator can't grow memory unbounded; the partial (LF-less) line then
    # fails the caller's framing check (bad chunk-size / never-blank trailer → close).
    #
    # Lines are consumed before the next call clears the scratch. As for
    # Http1.read_head, copy only the prefix through LF from a buffered IO.
    # Copy before skip, since the peeked memory belongs to the reader.
    private def self.read_crlf_line(io : IO, buf : IO::Memory) : Bytes?
      buf.clear
      while buf.bytesize < MAX_LINE_BYTES
        if window = io.peek
          break if window.empty?
          window = window[0, Math.min(window.size, MAX_LINE_BYTES - buf.bytesize)]
          lf = window.index(0x0a_u8)
          take = lf ? lf + 1 : window.size
          buf.write(window[0, take])
          io.skip(take)
          break if lf
        else
          byte = io.read_byte
          break unless byte
          buf.write_byte(byte)
          break if byte == 0x0a_u8
        end
      end
      buf.to_slice unless buf.bytesize == 0
    end

    # Parse a chunk-size line: hex digits before any ';' chunk-extension. Returns
    # nil for a malformed, signed, or out-of-range size so the caller can abort
    # (a fabricated 0 would be read as the terminating chunk and desync the body).
    #
    # The line nearly every peer sends is bare hex digits then CRLF (or LF), and that one is
    # answered straight from the bytes. Anything else — an extension, whitespace, a sign, an
    # empty size, 16+ digits — goes to `parse_chunk_size_strict` unchanged, so a malformed
    # line is judged exactly as before (P7). The fast answer is the strict one by
    # construction: the strict reader strips the same terminator, finds no ';', and parses
    # the same all-hex token, and 15 hex digits cannot overflow Int64. Public (with the
    # strict reader) only so the codec spec can hold the two to the same answers.
    def self.parse_chunk_size(line : Bytes) : Int64?
      stop = line.size
      stop -= 1 if stop > 0 && line.unsafe_fetch(stop - 1) == 0x0a_u8 # LF
      stop -= 1 if stop > 0 && line.unsafe_fetch(stop - 1) == 0x0d_u8 # CR
      return parse_chunk_size_strict(line) unless 0 < stop <= 15
      n = 0_i64
      stop.times do |i|
        digit = line.unsafe_fetch(i).unsafe_chr.to_i?(16).try(&.to_i64)
        return parse_chunk_size_strict(line) unless digit
        n = (n << 4) | digit
      end
      n
    end

    # The general reader `parse_chunk_size` falls back to.
    def self.parse_chunk_size_strict(line : Bytes) : Int64?
      s = String.new(line).strip
      semi = s.index(';')
      hex = (semi ? s[0...semi] : s).strip
      # Pure hex only: to_i64?(base:16) would otherwise accept a leading '+' (and the
      # >= 0 guard only catches '-'), a weak smuggling primitive vs a stricter peer.
      return nil if hex.empty? || !hex.each_char.all?(&.to_i?(16))
      n = hex.to_i64?(base: 16)
      n && n >= 0 ? n : nil
    end

    # A trailer-section blank line is JUST the terminator ("\r\n" / "\n"). Size
    # alone is wrong: a 1-char trailer with a bare-LF terminator ("X\n") is also
    # 2 bytes but NOT blank — treating it as the terminator would break the loop
    # early, leaving the real blank line on the wire to desync the next keep-alive
    # request. Check content (terminator octets only), not length.
    private def self.blank_line?(line : Bytes) : Bool
      line.all? { |b| b == 0x0d_u8 || b == 0x0a_u8 }
    end

    # Does this IN-MEMORY chunked body contain one COMPLETE chunked message and nothing
    # after it? For a buffer gori is about to write onto a socket it intends to REUSE — the
    # Repeater/Fuzz connection pool's `reusable_request?`.
    #
    # It exists because the cheap test that shape invites — "the bytes end with 0\r\n\r\n" —
    # is FORGEABLE by the chunk data itself. A single chunk `5\r\nAB0\r\n\r\n` (size 5, data
    # `AB0\r\n`) ends with those five octets while carrying no terminating zero-chunk at all,
    # so the origin is left mid-body waiting for the next chunk-size line: the NEXT request
    # gori pipelines onto that socket is read as this one's continuation. That is a request
    # smuggle gori would be committing against its own target, from its own pool.
    #
    # Framing rules mirror `copy_chunked` exactly — `parse_chunk_size` (pure hex, chunk-ext
    # after ';', no sign), and a chunk-data terminator of "\r\n" or a bare "\n" — with one
    # DELIBERATE tightening: `copy_chunked` tolerates a clean EOF standing in for the trailer
    # section, because there it means the peer hung up and the connection dies anyway. Here
    # the whole question is whether the connection SURVIVES, and a missing final CRLF is
    # precisely the state that leaves the origin's parser open. So the trailer section must be
    # present and the buffer must end exactly on it; anything else is unprovable, hence false.
    #
    # It lives HERE, beside `copy_chunked`, despite having one caller (P0 would otherwise put it
    # in `ConnPool`): it must answer "is this chunked message complete" the same way the streaming
    # reader frames one, and a copy in the pool is a copy that drifts. `ConnPool`'s job is the
    # reuse POLICY; the framing rule is the codec's.
    def self.chunked_complete?(body : Bytes) : Bool
      pos = 0
      while pos < body.size
        eol = line_end(body, pos)
        return false unless eol # no LF: an unterminated size line, not a framing gori can trust
        size = parse_chunk_size(body[pos, eol - pos])
        return false if size.nil?
        pos = eol
        return trailer_ends_body?(body, pos) if size == 0
        # Bounds-check BEFORE advancing, so `pos` (Int32) can never be walked past the buffer by
        # an Int64 chunk-size a hostile/garbled line declared — `parse_chunk_size` accepts any
        # non-negative hex that fits Int64, so `7FFFFFFFFF` is a "valid" size. A size larger than
        # what is actually here is unprovable anyway, so it returns false rather than overflowing.
        remaining = (body.size - pos).to_i64
        return false if size > remaining # chunk declares more data than is here
        pos += size.to_i32
        # …then the chunk-data terminator, and JUST it (see copy_chunk_terminator).
        tend = line_end(body, pos)
        return false unless tend
        term = body[pos, tend - pos]
        return false unless term.size <= 2 && (term.size == 1 || term[0] == 0x0d_u8)
        pos = tend
      end
      false # a chunked body that never reached its zero-chunk
    end

    # After a zero-chunk: does the trailer section close, with the body ending exactly on its
    # blank line? Trailing octets past that line are the mirror smuggle of a missing terminator
    # — the origin stops reading at the zero-chunk, so the remainder becomes the head of the
    # next request on the socket.
    private def self.trailer_ends_body?(body : Bytes, pos : Int32) : Bool
      while pos < body.size
        tend = line_end(body, pos)
        return false unless tend
        line = body[pos, tend - pos]
        pos = tend
        return pos == body.size if blank_line?(line)
      end
      false # ran out of bytes before the blank line closed the trailer section
    end

    # Index just PAST the next LF at or after `from`, or nil when there is none. The scanning
    # counterpart of `read_crlf_line`: an "up to and including the LF" line, so a bare-LF
    # terminator reads the same here as it does on the streaming path.
    private def self.line_end(body : Bytes, from : Int32) : Int32?
      i = from
      while i < body.size
        return i + 1 if body.unsafe_fetch(i) == 0x0a_u8
        i += 1
      end
      nil
    end
  end
end
