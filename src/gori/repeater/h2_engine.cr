require "../proxy/upstream"
require "../proxy/h2/frame"
require "../proxy/h2/hpack"
require "../proxy/h2/head_codec"
require "../proxy/h2/grpc"
require "../proxy/codec/http1"
require "./engine"
require "../url"
require "../unicode_reveal"
require "../time_slice"

module Gori
  module Repeater
    # Repeaters an h2 flow as real HTTP/2: opens a connection (TLS+ALPN "h2" for
    # https, or h2c prior-knowledge for http), HPACK-encodes the edited request,
    # exchanges frames on one stream, and reassembles the response into the same
    # `Repeater::Result` the h1 engine produces (so the diff/view path is shared).
    #
    # One-shot and intentionally minimal: client SETTINGS that name no push and a receive
    # window (ACK on receipt), PING answered. BOTH directions are flow-controlled. Response
    # side: each DATA frame is credited straight back with a WINDOW_UPDATE on the connection +
    # stream, and the window it refills is a browser's (`OPENING`). Request side: the peer's
    # SETTINGS is read before the first DATA frame and inbound WINDOW_UPDATEs are applied
    # while the body is written, so a body larger than the peer's window blocks for credit
    # instead of overrunning it (see `SendFlow`).
    module H2Engine
      MAX_FRAME = 16384
      # RFC 9113 §6.9.2: the connection and every new stream start with a 65535-byte
      # flow-control window in each direction, until the peer says otherwise.
      DEFAULT_WINDOW = 65_535
      # Caps for the one-shot response read, mirroring the live assembler. Without
      # them a hostile/large origin could OOM the workbench: HEADERS/CONTINUATION
      # are NOT flow-controlled, so a CONTINUATION flood grows the header block
      # unboundedly, and a streaming/over-large body has no aggregate ceiling.
      MAX_HEADER_BLOCK = 1 << 20         # 1 MiB
      MAX_BODY         = 8 * 1024 * 1024 # 8 MiB (repeater response read ceiling; independent of the proxy-capture cap)
      # Frames kept for the response read while the request body waits for window: all that read
      # would keep, a body and a header block. Past it gori stops waiting and stops the body.
      MAX_HELD = MAX_BODY + MAX_HEADER_BLOCK
      # Hard ceiling on frames processed for one response. HEADERS/DATA are byte-capped
      # above, but non-terminal frames (PING/PRIORITY/WINDOW_UPDATE/SETTINGS on any stream)
      # are neither — a hostile origin can stream them forever without END_STREAM, and the
      # per-op io_timeout only fires on IDLE, so bytes-always-arriving pins the fiber. This
      # bounds the loop the way the h1 engine's MAX_INTERIM does (RFC-hostile-origin guard).
      #
      # And it is why there is deliberately NO h2 equivalent of `Repeater::Engine::MAX_INTERIM`,
      # which round 5 asked about: on h1 that cap exists because "there is no whole-request
      # deadline" (`engine.cr:202`), and on h2 there are two — this count and `flow.expires_at`,
      # which does not restart on progress. Measured: 300 interim 103s then silence ends at the
      # caller's `timeout` with `the origin sent an interim 103 and then nothing more before the
      # read timed out`, which is what actually happened. A third bound would only replace that
      # true sentence with a synthetic "too many interim responses" and add a phrase the MCP
      # error-kind table would have to learn.
      MAX_FRAMES = 100_000
      # RFC 9113 §6.9.1: a flow-control window may never exceed 2^31-1, and a WINDOW_UPDATE
      # increment of 0 is a PROTOCOL_ERROR. Both are plausible real-world server bugs and
      # both used to be absorbed in silence — see `credit`.
      MAX_WINDOW = 2_147_483_647_i64
      # Frames read while waiting for the peer's SETTINGS. §3.4 makes SETTINGS the server's
      # FIRST frame, but a peer that opens with a PING or a connection WINDOW_UPDATE still
      # sends it moments later, and reading exactly one frame meant gori wrote the body
      # against the RFC default window and then blamed the ORIGIN for the GOAWAY it drew.
      # Two or three covers every real stack (a SETTINGS ACK plus a WINDOW_UPDATE); eight
      # leaves room for a chatty one without letting a SETTINGS-less peer hold the write.
      AWAIT_SETTINGS_FRAMES = 8
      # How many idle timeouts the WHOLE exchange may cost when the caller named no timeout
      # of its own. `SendFlow#patience` bounds one contiguous stall and restarts on progress
      # (deliberately — an origin that drips window must not be cut short), so on its own it
      # is not a bound at all: an origin granting one byte of window per second held a
      # `timeout_ms: 2000` send at 69 of 20 000 bytes after 70 s, extrapolating to ~5.5 hours,
      # and MAX_FRAMES cannot save it (a drip costs 2 frames per byte). A caller that PASSED a
      # timeout gets that number as the whole-exchange ceiling — an operator who says 2 s means
      # 2 s. Only the 30 s default is stretched, because "no number given" is the case that can
      # afford to let a slow-but-progressing origin finish (a large body arriving in small
      # windowed pieces, one full stall on the write and another on the read).
      DEFAULT_BUDGET_FACTOR = 3

      # RFC 9113 §5.1.1: client stream ids are odd and strictly increasing, and 2^31-1 is the
      # last one there is. A connection that reaches it must be replaced rather than wrapped.
      MAX_STREAM_ID = 0x7fff_ffff_u32

      # SETTINGS_ENABLE_PUSH=0 (id 0x2): gori never wants server push, and pushed DATA on a
      # stream it does not own would consume the connection flow-control window without being
      # credited back (the DATA loop only credits the stream it is reading), stalling a large
      # response. Disabling push at the source avoids the whole class. Sent once per
      # connection, with the preface.
      NO_PUSH_SETTINGS = Bytes[0x00_u8, 0x02_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8]

      # How much the origin may send before it has to wait for a credit, on one stream and on the
      # connection. The RFC default of 65535 bytes is one round trip per 64 KiB: at 50 ms a 4 MiB
      # response took 4.3 s where h1 took 69 ms, and a 2 MiB one missed a 1 s timeout. These are
      # Chrome's numbers, so they are ones every origin has met. One stream's fits `MAX_HELD`.
      STREAM_WINDOW =  6_291_456
      CONN_WINDOW   = 15_728_640

      # What opens a connection: the preface, SETTINGS (no push, `STREAM_WINDOW`) and the
      # WINDOW_UPDATE that raises the connection's own window, which SETTINGS cannot (§6.9.2).
      # One slice, so it is one write.
      OPENING = begin
        io = IO::Memory.new
        io.write(Proxy::H2::Frame::PREFACE)
        settings = Bytes.new(12)
        NO_PUSH_SETTINGS.copy_to(settings)
        settings[7] = 0x04_u8 # SETTINGS_INITIAL_WINDOW_SIZE
        IO::ByteFormat::BigEndian.encode(STREAM_WINDOW.to_u32, settings[8, 4])
        io.write(Proxy::H2::Frame::Header.new(Proxy::H2::Frame::Type::Settings.value, 0_u8, 0_u32, settings).to_bytes)
        raised = Bytes.new(4)
        IO::ByteFormat::BigEndian.encode((CONN_WINDOW - DEFAULT_WINDOW).to_u32, raised)
        io.write(Proxy::H2::Frame::Header.new(Proxy::H2::Frame::Type::WindowUpdate.value, 0_u8, 0_u32, raised).to_bytes)
        io.to_slice
      end

      private alias Frame = Proxy::H2::Frame
      private alias HPACK = Proxy::H2::HPACK
      private alias HeadCodec = Proxy::H2::HeadCodec

      # Request-direction (send-side) flow control, plus the frames the WRITER read while
      # waiting for window — `read_response` drains them first so nothing is lost.
      #
      # h2 flow control is bidirectional and this engine only ever implemented the receive
      # half. The send half was fire-and-forget: `write_data` blasted the whole body in
      # MAX_FRAME chunks with no accounting, so any request body past the peer's window drew
      # GOAWAY(FLOW_CONTROL_ERROR) — and the report named the ORIGIN for a violation that was
      # gori's own. Upload fuzzing, large JSON/GraphQL batches, protobuf payloads and
      # body-size probes are the ordinary work of this tool, so the old note that "repeater
      # bodies are typically small" was never true: no gori surface could send a >64 KiB h2
      # request body against any conformant origin.
      # PUBLIC, like `exchange` below and for the same reason: `H2WsStream` runs the SAME
      # send-side accounting over an RFC 8441 extended CONNECT stream (#733), and a second copy
      # of a flow-control window is how the two halves of one connection start disagreeing.
      # Nothing outside this file's own siblings constructs one.
      class SendFlow
        # The stream this exchange owns. 1 for a one-shot connection, and 3, 5, 7 … for the
        # later requests of a POOLED one (`Conn#take_stream`): RFC 9113 §5.1.1 makes a client
        # stream id odd, strictly increasing, and — this is the part that made every `1_u32`
        # below a bug waiting for reuse — USABLE ONCE. A second request on stream 1 is a
        # PROTOCOL_ERROR, which is why the whole write/read path had to learn the number
        # instead of assuming it.
        property id : UInt32 = 1_u32
        property conn : Int64 = DEFAULT_WINDOW.to_i64
        property stream : Int64 = DEFAULT_WINDOW.to_i64
        # The peer's SETTINGS_INITIAL_WINDOW_SIZE as last applied. §6.9.2 makes a change a
        # DELTA against this value on every open stream, not an assignment — and the result
        # may legitimately go negative when the peer shrinks it after we have already sent.
        property initial : Int64 = DEFAULT_WINDOW.to_i64
        property? settings_seen = false
        # Stream 1 (or the whole connection) was closed by the peer — stop writing DATA and
        # go read what it said, rather than pushing a body at a stream that is already gone.
        property? closed = false
        # A read reached a clean EOF: nothing more will ever arrive on this socket.
        property? eof = false
        # A read ran out of time inside a frame (`Frame::TornError`): the socket is off its
        # frame boundary, so the response read must not go back to it.
        property? torn = false
        property goaway : String? = nil
        property rst : String? = nil
        # A GOAWAY whose last-stream-id still covers this stream (RFC 9113 §6.8): the origin
        # finishes answering it, so the read goes on — but the CONNECTION is ending, and must
        # not carry another request.
        property? draining = false
        # A GOAWAY whose last-stream-id is BELOW this stream: §6.8 says the origin did not
        # process it, so it may go out again on a new connection.
        property? unprocessed = false
        # DATA bytes on this stream `pump_once` stashed (and credited) during the write — the
        # cap that keeps that credit from buying an unbounded `pending`.
        property stashed = 0
        # Wall-clock budget for ONE contiguous wait — for send-window credit, and for any
        # progress at all on this exchange's stream. The per-read io_timeout fires only on IDLE, so ANY
        # frame (a keepalive PING, a SETTINGS, a `WINDOW_UPDATE +0`) resets it and the only
        # remaining ceiling was MAX_FRAMES, a COUNT: ~55 hours at a 2 s ping cadence, ~17
        # days at a 15 s gRPC keepalive. Same value as the idle timeout, so "the origin sent
        # nothing" and "the origin sent everything except window" bound alike — the one
        # number an operator already expects. (`WsEngine::DRAIN_DEADLINE` is the sibling.)
        property patience : Time::Span = Settings.io_timeout
        # The ceiling for the WHOLE exchange, taken once at `exchange` entry and never
        # restarted — `patience` above is per-stall and restarts on every DATA frame written,
        # which is what left a dripping origin unbounded. `budget` is the same span in words,
        # for the sentence `flow_stalled` writes.
        property budget : Time::Span? = nil
        property expires_at : Time::Instant? = nil
        # The whole-exchange budget — not the per-stall one — is what ended the write.
        property? budget_expired = false
        # Flow-control window the origin actually granted while the body was going out. It is
        # the difference between "never granted window for the rest" (a true statement about a
        # silent origin) and "granted it in increments too small to finish", which are two
        # different findings and used to share one sentence.
        property granted = 0_i64
        # Request-body accounting, so a send gori cut short can never be reported as a clean
        # one. `total_body` is 0 when there was no body to send.
        property sent_body = 0
        property total_body = 0
        # Why a write of the body failed, when the socket did (`body_written?`).
        property write_error : String? = nil
        # Why the body stopped short of the peer's window. RECORDED rather than raised: a
        # raise unwinds out of `write_request` before `read_response` runs, destroying a
        # response the peer had already finished sending.
        property stall : String? = nil
        # The FIRST RFC 9113 §6.9.1 WINDOW_UPDATE violation observed. Reported as a clause on
        # a failure, never as a failure itself: an illegal frame from the origin does not
        # invalidate a response that nonetheless arrived intact.
        property violation : String? = nil
        getter pending = [] of Frame::Header
        # What `pending` costs to hold, counted against `MAX_HELD`.
        getter held = 0_i64
        # Shared with `read_response` so the MAX_FRAMES hostile-origin ceiling counts the
        # frames absorbed during the write too.
        property frames = 0
        # The status line an h1-only origin answered the preface with (`h1_answer`).
        property h1_answer : String? = nil
        # Why the connection's HPACK table stopped matching the peer's (`ForeignBlock`): the
        # read ends there, the response is reported incomplete with this reason, and the
        # connection is never reused.
        property hpack_lost : String? = nil
        # Why gori stopped reading a response the origin was still sending (`FieldBudget`).
        property cut : String? = nil

        # Keep `frame` for `read_response`.
        def hold(frame : Frame::Header) : Nil
          @pending << frame
          @held += frame.payload.size + Frame::HELD_OVERHEAD
        end

        # Bytes the peer will accept on this exchange's stream right now. Never negative: §6.9.2 lets a
        # SETTINGS shrink drive a window below zero, and that simply means "send nothing".
        def available : Int64
          m = conn < stream ? conn : stream
          m < 0 ? 0_i64 : m
        end
      end

      # What one response read produced. A record rather than a widening tuple: the read now
      # carries the peer's own stated reason (GOAWAY *or* RST_STREAM), which fields arrived in
      # a TRAILING header block, and how the read ended — and every one of those is a distinct
      # sentence the operator needs.
      # `final_seen` is the one the caller cannot reconstruct: an interim 1xx SETS a status and
      # then clears the fields it carried, so "the status is zero and there are no headers" —
      # the old test for "nothing arrived" — is false for an exchange that has no response at
      # all (RFC 9110 §15.2: a 1xx precedes the final response and is not one).
      # `late_interim` is the status of an interim header block that arrived AFTER the final
      # response — an RFC 9110 §15.2 violation the operator has to be told about, because it is
      # what an h2 response-splitting / header-injection probe produces and what a buggy
      # gateway emits. It rides alongside the final response rather than replacing it.
      # `trailer_pseudo` is its non-interim sibling: the pseudo-header names a TRAILING block
      # carried, which RFC 9113 §8.1 forbids outright. Same reason it is reported rather than
      # obeyed — a `:status` in a trailer section is a second answer to a question the response
      # head has already answered.
      private record Reply,
        status : Int32,
        headers : Array({String, String}),
        body : Bytes?,
        clean_eos : Bool,
        goaway : String?,
        rst : String?,
        trailers : Array(String)?,
        timed_out : Bool,
        final_seen : Bool,
        late_interim : Int32? = nil,
        trailer_pseudo : Array(String)? = nil,
        bounded : String? = nil,
        event_times : Array(Int64)? = nil

      # One h2 CONNECTION and the state that outlives a single request on it.
      #
      # The engine was written one-shot — dial, preface, stream 1, close — and three things it
      # kept in local variables are CONNECTION-scoped in the protocol, not request-scoped. Each
      # one is a silent corruption the moment a second request rides the same socket, which is
      # why they live here rather than in `SendFlow`:
      #
      #   * the peer's HPACK dynamic table (`decoder`). §2.3.2 makes it connection-lifetime
      #     state built up ACROSS header blocks: an origin that indexes `content-type` on
      #     response 1 refers to it by index on response 2, and a fresh decoder resolves that
      #     index to a different header — silently, since an in-range index is not an error — or
      #     out of range, which takes the connection down. (The ENCODER needs no such care:
      #     `HPACK::Encoder` defaults to `indexing: false` and is literal-only, so it holds no
      #     history for a second instance to disagree with.)
      #   * the send-side CONNECTION flow-control window (§6.9.1), which every stream's DATA
      #     draws down and only a stream-0 WINDOW_UPDATE refills. Restarting it at 65535 per
      #     request means writing a body against credit the peer never granted.
      #   * the peer's SETTINGS_INITIAL_WINDOW_SIZE, which is what a NEW stream's window starts
      #     at — not the RFC default, once the peer has spoken.
      #
      # The preface and gori's own SETTINGS go out once, here, for the same reason: they open a
      # connection, and a second preface mid-connection is a PROTOCOL_ERROR.
      #
      # ONE REQUEST AT A TIME. This is a serial reuse holder, not a multiplexer: `read_response`
      # reads until the stream it owns ends, so two concurrent exchanges on one `Conn` would
      # each consume the other's frames. Concurrency comes from holding several `Conn`s (see
      # `H2Pool`), exactly as the h1 `ConnPool` gets it from several sockets.
      class Conn
        getter io : IO
        # The peer's HPACK dynamic table — see the note above. One per connection, forever.
        getter decoder : HPACK::Decoder
        # Send-side CONNECTION window, carried across streams.
        property send_window : Int64 = DEFAULT_WINDOW.to_i64
        # The peer's SETTINGS_INITIAL_WINDOW_SIZE as last seen: what a NEW stream starts at.
        property initial_window : Int64 = DEFAULT_WINDOW.to_i64
        property? settings_seen : Bool = false
        # Whether this connection's stream ids are used up.
        getter? spent : Bool = false
        # Did the last exchange end for a reason somebody OBSERVED — the peer sent RST_STREAM
        # or GOAWAY, or gori's own flow-control accounting cut the request body short — rather
        # than because the socket was silently dead?
        #
        # `H2Pool#stale?` is the only reader, and it needs this because the h1 predicate it was
        # copied from (`error && response.nil? && !delivered?`) does not mean the same thing on
        # h2. On HTTP/1.1 that shape IS a dead socket. On h2 a WAF answering RST_STREAM
        # (ENHANCE_YOUR_CALM, REFUSED_STREAM) before any HEADERS produces exactly the same
        # shape on a perfectly live connection — and reading it as a stale parked connection
        # re-sent the refused payload a second time for a GET, and for a POST replaced the
        # peer's own stated reason with "the connection was closed by the origin", which
        # nothing had done.
        property? explained : Bool = false
        # Something happened on this connection that makes the NEXT request on it unsafe or
        # pointless: a GOAWAY, a reset stream, a clean EOF, a stalled write, a read that timed
        # out, or a response gori could not frame to the end. Set by `exchange`; read by
        # `H2Pool`, which retires rather than parks. Never a verdict on the request itself —
        # the Result carries that — only on the socket.
        property? poisoned : Bool = false
        # The last request was refused while gori ENCODED it (`parse_request` — a bare LF in a
        # header value, a common fuzz payload), before a byte was written or a stream id taken.
        # The socket is exactly as healthy as before, so `H2Pool` parks it instead of reading
        # the refusal as a dead parked connection.
        property? unsent : Bool = false
        # The last exchange's stream was above a GOAWAY's last-stream-id: never processed
        # (RFC 9113 §6.8), so `H2Pool` may redial it as a FIRST send, for any method.
        property? unprocessed : Bool = false

        def initialize(@io : IO)
          @decoder = HPACK::Decoder.new
          @next_stream = 1_u32
          @io.write(OPENING)
        end

        # The next client stream id (§5.1.1: odd, strictly increasing, used once).
        def take_stream : UInt32
          id = @next_stream
          if @next_stream >= MAX_STREAM_ID - 2
            @spent = true
          else
            @next_stream += 2
          end
          id
        end

        def close : Nil
          @io.close rescue nil
        end
      end

      # The header blocks on a connection whose fields nobody will read: a stream already done
      # (cut at the body cap, failed locally for an oversized header list), a stream gori never
      # opened, or a PUSH_PROMISE. The fields are dropped, but the block itself still has to go
      # through the connection's decoder: §2.3.2 makes the dynamic table connection state built
      # up across EVERY block, so a skipped block that inserted an entry leaves gori resolving
      # later indexes against the wrong table, and a sibling's or the next pooled response's
      # headers come back WRONG with no error at all.
      #
      # Assembled to END_HEADERS first, for the reason `H2WsStream#absorb_trailers` gives (a
      # CONTINUATION may split one HPACK instruction anywhere), under the same
      # `MAX_HEADER_BLOCK` cap. A block past it, one that fails to decode, or a fragment with no
      # block to continue means the table can no longer be trusted: `feed` raises a
      # `Gori::Error` naming that, and the reader fails what is left on the connection. A list
      # that decoded but is too large is not that: the decoder applied every table instruction
      # before refusing the projection, and nothing here wanted the projection.
      class ForeignBlock
        @buf = IO::Memory.new
        @stream : UInt32? = nil

        # Is a block open on `stream_id`, waiting for its CONTINUATION?
        def open_on?(stream_id : UInt32) : Bool
          @stream == stream_id
        end

        # Feed one HEADERS, PUSH_PROMISE or CONTINUATION frame of a block nobody reads.
        def feed(frame : Frame::Header, decoder : HPACK::Decoder) : Nil
          chunk = case frame.frame_type
                  when Frame::Type::Continuation
                    unless open_on?(frame.stream_id)
                      raise H2Engine.hpack_lost("a CONTINUATION on stream #{frame.stream_id} continues no header block")
                    end
                    frame.payload
                  when Frame::Type::Headers, Frame::Type::PushPromise
                    if open = @stream
                      reset
                      raise H2Engine.hpack_lost("the header block on stream #{open} was interrupted before END_HEADERS")
                    end
                    @stream = frame.stream_id
                    frame.frame_type == Frame::Type::Headers ? H2Engine.header_block(frame) : H2Engine.push_promise_block(frame)
                  else
                    return
                  end
          if @buf.bytesize + chunk.size > MAX_HEADER_BLOCK
            reset
            raise H2Engine.hpack_lost("h2 header block exceeds #{MAX_HEADER_BLOCK} bytes")
          end
          @buf.write(chunk)
          return unless frame.end_headers?
          block = @buf.to_slice
          sid = @stream
          begin
            decoder.decode(block)
          rescue HPACK::HeaderListTooLarge
            # Every table instruction was applied; only the unread projection was refused.
          rescue ex
            raise H2Engine.hpack_lost("the header block on stream #{sid} could not be decoded (#{ex.message || ex.class.name})")
          ensure
            reset
          end
        end

        private def reset : Nil
          @buf.clear
          @stream = nil
        end
      end

      # RFC 9113 §6.10 for one connection's reader: while a header block is open (a HEADERS or
      # PUSH_PROMISE without END_HEADERS, on any stream, ours or not), the ONLY frame the peer may
      # send is a CONTINUATION on that same stream, and a CONTINUATION with no block open is no
      # frame at all. Anything else is a connection error, and it is the HPACK one: the open
      # block was never decoded, so a block decoded after it would resolve against a table the
      # peer has not built yet (or one that never gets the open block's entries). Every frame
      # the reader takes off the socket is passed through `check` before it is acted on.
      class HeaderBlockGate
        @open : UInt32? = nil

        def check(frame : Frame::Header) : Nil
          type = frame.frame_type
          if open = @open
            unless type == Frame::Type::Continuation && frame.stream_id == open
              raise H2Engine.hpack_lost("a #{type} frame on stream #{frame.stream_id} arrived inside the " \
                                        "header block still open on stream #{open} (RFC 9113 §6.10)")
            end
            @open = nil if frame.end_headers?
          elsif type == Frame::Type::Continuation
            raise H2Engine.hpack_lost("a CONTINUATION on stream #{frame.stream_id} continues no header block")
          elsif (type == Frame::Type::Headers || type == Frame::Type::PushPromise) && !frame.end_headers?
            @open = frame.stream_id
          end
        end
      end

      # What all the header blocks of one response add up to once decoded. HPACK and QPACK bound
      # ONE block; an origin may send any number of them after the final head, each a few octets
      # of table references that decode to megabytes. Interim blocks count too: their fields are
      # dropped, but decoding them is not free. Shared with `H3Engine` and `h2_race.cr`.
      class FieldBudget
        LIMIT  = HPACK::Decoder::MAX_HEADER_LIST
        REASON = "the origin's header blocks passed #{LIMIT // (1024 * 1024)} MiB decoded, so gori stopped reading the response"
        @spent = 0_i64

        def charge(name : String, value : String) : Nil
          @spent += name.bytesize + value.bytesize + HPACK::Decoder::ENTRY_OVERHEAD
        end

        def spent? : Bool
          @spent > LIMIT
        end
      end

      # The error a reader fails a connection with once its HPACK table no longer matches the
      # peer's. One spelling, so every reader and the MCP error kinds name it the same way.
      def self.hpack_lost(what : String) : Gori::Error
        Gori::Error.new("#{what} — HPACK state lost")
      end

      # Open one h2 connection, or say why there isn't one — the seam `H2Pool` dials through.
      # `{Conn, nil}` or `{nil, sentence}`, where the sentence is the same `connect_error`
      # every one-shot `send` returns, so a pooled run and an unpooled one report a dead
      # origin in identical words.
      #
      # `Conn.new` writes `OPENING` but deliberately does NOT flush: `write_request`'s flush is
      # still the first one, so a one-shot send is one TLS record carrying `OPENING` and its
      # HEADERS, and record boundaries are a shape a `tls_preset` run cares about. The cost is
      # that a peer resetting between the handshake and the first request surfaces on the
      # exchange rather than here; `H2Pool` reads that through `stale?` like any other
      # failure, so nothing is lost but the earlier report.
      def self.dial(scheme : String, host : String, port : Int32, verify : Bool,
                    sni : String?, timeout : Time::Span?, overrides : Gori::HostOverrides?,
                    tls_preset : String?, cancel : Proc(Bool)? = nil) : {Conn?, String?}
        upstream, dial_failure = open(scheme, host, port, verify, sni, timeout, overrides,
          tls_preset, cancel)
        unless upstream
          return {nil, connect_error(scheme, host, port, verify, dial_failure)}
        end
        begin
          {Proxy::Upstream.with_cancel(upstream, cancel) { Conn.new(upstream) }, nil}
        rescue ex
          upstream.close rescue nil
          {nil, ex.message || "h2 connect failed"}
        end
      end

      # One request over a connection the CALLER owns, from raw HTTP/1.1 request bytes —
      # `send`'s body without the dial and the close. `H2Pool` is the caller; keeping the
      # `parse_request` + `exchange` pair here rather than in the pool is what keeps the
      # pooled path and the one-shot path the same code.
      def self.exchange_request(conn : Conn, request : Bytes, *, scheme : String, host : String,
                                port : Int32, started : Time::Instant,
                                timeout : Time::Span? = nil,
                                preserve_field_case : Bool = false,
                                reframe_grpc : Bool = false,
                                sse : StreamBound? = nil) : Result
        conn.unsent = false
        conn.unprocessed = false
        headers, body = begin
          parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
        rescue ex
          # Raised before `exchange` wrote anything: a refusal of THIS request, not news about
          # the connection — so it is neither poisoned nor left for `H2Pool#stale?` to misread.
          conn.unsent = true
          return failure(ex.message || "h2 repeater error", started)
        end
        exchange(conn, headers, body, host, port, started, timeout, sse)
      rescue ex
        # The connection is in an unknown state after a raise mid-exchange; make sure the pool
        # retires it rather than parking it on the strength of an error Result alone.
        conn.poisoned = true
        failure(ex.message || "h2 repeater error", started)
      end

      def self.send(request : Bytes, *, scheme : String, host : String, port : Int32,
                    verify_upstream : Bool, sni : String? = nil,
                    timeout : Time::Span? = nil,
                    overrides : Gori::HostOverrides? = nil,
                    preserve_field_case : Bool = false,
                    reframe_grpc : Bool = false,
                    tls_preset : String? = nil,
                    cancel : Proc(Bool)? = nil,
                    sse : StreamBound? = nil) : Result
        started = Time.instant
        upstream, dial_failure = open(scheme, host, port, verify_upstream, sni, timeout,
          overrides, tls_preset, cancel)
        unless upstream
          return failure(connect_error(scheme, host, port, verify_upstream, dial_failure), started)
        end
        begin
          headers, body = parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
          Proxy::Upstream.with_cancel(upstream, cancel) do
            exchange(Conn.new(upstream), headers, body, host, port, started, timeout, sse, cancel)
          end
        rescue ex
          failure(ex.message || "h2 repeater error", started)
        ensure
          upstream.close rescue nil
        end
      end

      # Send a hand-authored request as its EXACT HPACK field list — the field-native path.
      #
      # `send`/`parse_request` derive the fields from HTTP/1.1 head TEXT, and that text
      # structurally cannot hold a duplicate pseudo-header, a pseudo AFTER a regular field, a
      # `:scheme` that disagrees with the connection, `:protocol` (RFC 8441 extended CONNECT),
      # an unknown pseudo, or a leading-space value — `HeadCodec.h1_faithful?` enumerates
      # exactly that loss set. A conformance / desync test is MADE of those shapes, so before
      # this an operator could express none of them on any scripted surface: the blocker was
      # the CARRIER, not the HPACK encoder, which encodes any of them without complaint.
      #
      # Here the fields ARE the message: they reach `write_request` verbatim, in the given
      # order, with no dedup, reorder, case-fold, strip, `reject_uncarriable`, or `:authority`/
      # `:scheme` injection — the operator owns every pseudo-header, so an OMITTED `:authority`
      # is the missing-authority probe, not a bug to repair. The default frame sequence
      # (PREFACE, SETTINGS, HEADERS[+CONTINUATION at MAX_FRAME], DATA) is unchanged: this
      # widens WHAT the HEADERS block carries, not HOW it is framed.
      def self.send_fields(fields : Array({String, String}), body : Bytes?, *, scheme : String,
                           host : String, port : Int32, verify_upstream : Bool, sni : String? = nil,
                           timeout : Time::Span? = nil, overrides : Gori::HostOverrides? = nil,
                           tls_preset : String? = nil,
                           cancel : Proc(Bool)? = nil,
                           sse : StreamBound? = nil) : Result
        started = Time.instant
        upstream, dial_failure = open(scheme, host, port, verify_upstream, sni, timeout,
          overrides, tls_preset, cancel)
        unless upstream
          return failure(connect_error(scheme, host, port, verify_upstream, dial_failure), started)
        end
        begin
          Proxy::Upstream.with_cancel(upstream, cancel) do
            exchange(Conn.new(upstream), fields, body, host, port, started, timeout, sse, cancel)
          end
        rescue ex
          failure(ex.message || "h2 repeater error", started)
        ensure
          upstream.close rescue nil
        end
      end

      # Write the request, read the one-shot response, and shape it into a `Result`. Extracted
      # from `send` so the h1-text path and the field-native `send_fields` path share the exact
      # same exchange — the fields differ, the framing and reassembly do not.
      # PUBLIC because `H2Pool` drives it over a connection it owns — the h1 twin of
      # `Repeater::Engine.exchange`, which went public for `ConnPool` for the same reason. A
      # `Conn` is used SERIALLY: this reads until the stream it just opened ends, so two
      # fibers in here on one connection would eat each other's frames.
      def self.exchange(conn : Conn, headers : Array({String, String}), body : Bytes?,
                        host : String, port : Int32, started : Time::Instant,
                        timeout : Time::Span? = nil, sse : StreamBound? = nil,
                        cancel : Proc(Bool)? = nil) : Result
        upstream = conn.io
        flow = SendFlow.new
        # Everything the CONNECTION knows, handed to this stream: its own id, the send-side
        # connection window every earlier request drew down, and the window a new stream
        # starts at under the peer's current SETTINGS (not the RFC default, once it has
        # spoken). Written back below, so the next request on this connection inherits it.
        flow.id = conn.take_stream
        flow.conn = conn.send_window
        flow.stream = conn.initial_window
        flow.initial = conn.initial_window
        flow.settings_seen = conn.settings_seen?
        # The caller's per-operation timeout IS the socket's idle bound (`open` passes it to
        # the dialer), so the stall/no-progress ceilings must use the same number or a spec
        # (and an operator) that dialled with a short timeout would still wait out the global
        # default.
        flow.patience = timeout || Settings.io_timeout
        # …and the ceiling for the whole exchange, which does NOT restart on progress. Taken
        # here rather than at `send` entry so the dial is not charged against it (the dialer
        # has its own connect timeout), and stored on the flow because both the write stall
        # and the response read have to honour it.
        budget = timeout || Settings.io_timeout * DEFAULT_BUDGET_FACTOR
        flow.budget = budget
        flow.expires_at = Time.instant + budget
        write_request(upstream, headers, body, flow)
        reply = read_response(upstream, flow, conn.decoder, sse, cancel)
        carry_over(conn, flow, reply)
        # Not `no_response`: the origin answered, in HTTP/1, and will every time — so it must
        # not read as the retryable silence a zero-byte close is. "HTTP/2" keeps it `protocol`.
        if h1 = flow.h1_answer
          return Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started),
            "h2c not spoken: #{host}:#{port} answered the HTTP/2 preface with `#{h1}`; " \
            "send this request as HTTP/1.1")
        end
        # "Did a FINAL response arrive", not "is the status zero". An origin that answered
        # `HEADERS(:status 100)` and then went silent used to come back `ok:true, status:100,
        # error:null` after a full idle timeout, with the head rendered as `HTTP/2 100` — an
        # informational response reported as the answer, and the idle timeout gori had computed
        # thrown away. A 1xx also means the origin already has the whole request (gori writes it
        # up front), so this failure is DELIVERED: re-sending would double a side effect.
        unless reply.final_seen
          return Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started),
            no_response(reply, flow, host, port),
            delivered: reply.status != 0, timed_out: reply.timed_out)
        end
        head = synth_head(reply)
        resp = Proxy::Codec::Http1.parse_response_head(head)
        # A stream the peer RESET or a connection it sent GOAWAY on still produced bytes here,
        # and the cause must not be dropped just because a partial response arrived: a
        # RST_STREAM(CANCEL) after a 200 + half a body used to render as
        # "incomplete — origin closed before the framed body finished", which names the wrong
        # event entirely. The head and body stay on the Result; the reason rides alongside —
        # and so does the send-side accounting, because a 413 that the origin returned WHILE
        # the body was still going out is a real response to a request gori did not finish.
        Result.new(head, reply.body, resp, Engine.elapsed(started),
          error: send_side_reason(reply, flow, host, port),
          incomplete: !reply.clean_eos, delivered: true, timed_out: reply.timed_out,
          bounded: reply.bounded, event_times: reply.event_times)
      end

      # Fold one finished exchange back into the CONNECTION: the state the next request on it
      # inherits, and the two verdicts `H2Pool` reads.
      private def self.carry_over(conn : Conn, flow : SendFlow, reply : Reply) : Nil
        conn.send_window = flow.conn
        conn.initial_window = flow.initial
        conn.settings_seen = flow.settings_seen?
        # Whether the SOCKET may carry another request. Deliberately wider than "did this
        # request succeed": a stream the peer RESET leaves the connection usable in theory,
        # but on a sweep it is the shape that precedes a GOAWAY, and a truncated read leaves
        # frames of unknown provenance on the wire for the next request to trip over.
        conn.poisoned = true if spent_socket?(conn, flow, reply)
        conn.unprocessed = flow.unprocessed?
        # …and, separately, whether anything EXPLAINED how it ended. Not the same question:
        # this one decides whether the request may go on the wire a SECOND time. See
        # `Conn#explained?`.
        conn.explained = !(reply.rst || reply.goaway || flow.rst || flow.goaway ||
                           flow.stall).nil?
      end

      # The `poisoned?` verdict `carry_over` records — see there.
      private def self.spent_socket?(conn : Conn, flow : SendFlow, reply : Reply) : Bool
        conn.spent? || flow.eof? || !flow.goaway.nil? || !flow.rst.nil? || !flow.stall.nil? ||
          !flow.write_error.nil? || reply.timed_out || !reply.clean_eos || flow.draining? || !flow.hpack_lost.nil?
      end

      # Everything gori has to say about how an exchange went, or nil when it went cleanly:
      # the peer's own stated reason (RST_STREAM / GOAWAY, re-attributed when the overrun was
      # gori's own), gori's send-side accounting when the request body did NOT go out whole,
      # and any §6.9.1 WINDOW_UPDATE violation observed on the way.
      #
      # A response that arrived keeps its head and body regardless — this rides alongside it,
      # it does not replace it. The §6.9.1 violation is only ever a clause on something that
      # already went wrong: an origin whose illegal WINDOW_UPDATE cost nothing (a body that
      # completed anyway) must not have its 200 turned into a failure.
      private def self.send_side_reason(reply : Reply, flow : SendFlow,
                                        host : String, port : Int32) : String?
        # A lost HPACK table leads: nothing decoded after it can be trusted.
        parts = [flow.hpack_lost, flow.cut].compact
        if reason = reply.rst || reply.goaway
          parts << attribute(reason, host, port, flow)
        end
        if stall = flow.stall
          parts << stall
        elsif cut = truncated(flow)
          parts << cut
        end
        if violation = flow.violation
          parts << violation unless parts.empty?
        end
        # Appended AFTER the violation gate on purpose: that gate deliberately reports a
        # §6.9.1 violation only as a clause on something that already went wrong, and a late
        # 1xx must not quietly promote it into a standalone failure. This one DOES stand
        # alone — the response is intact and correct, and the violation is the finding.
        if late = reply.late_interim
          parts << "the origin sent an interim #{late} header block AFTER its final response " \
                   "(RFC 9110 §15.2: a 1xx precedes the final response, it is not one). The " \
                   "1xx and its fields were discarded; the status, headers and body reported " \
                   "here are the final response's"
        end
        # …and its non-interim sibling, standing alone for the same reason: the response is
        # intact, and a pseudo-header in a trailer section is itself the finding.
        if pseudo = reply.trailer_pseudo
          parts << "the origin's trailing header block carried the pseudo-header" \
                   "#{pseudo.size == 1 ? "" : "s"} #{pseudo.join(", ")}, which RFC 9113 §8.1 " \
                   "forbids in a trailer section. gori did not act on #{pseudo.size == 1 ? "it" : "them"} " \
                   "— the status reported here is the response head's own"
        end
        parts.empty? ? nil : parts.join(" — ")
      end

      # A GOAWAY(FLOW_CONTROL_ERROR) drawn while gori had NOT yet seen the peer's SETTINGS is
      # gori's OWN overrun: it wrote against the §6.9.2 default because the peer's real window
      # had not arrived yet. Handing the operator the origin's address for that is the exact
      # misattribution the send-side flow control was added to remove, and one non-SETTINGS
      # opening frame was enough to reach it again.
      private def self.attribute(reason : String, host : String, port : Int32,
                                 flow : SendFlow) : String
        base = "#{reason} from #{host}:#{port}"
        return base if flow.settings_seen? || !reason.includes?("FLOW_CONTROL_ERROR")
        "#{base} — gori wrote #{flow.sent_body} request body bytes against the RFC 9113 §6.9.2 " \
        "default #{DEFAULT_WINDOW}-byte window because the origin's SETTINGS had not arrived. " \
        "The overrun is gori's own accounting, not a fault of the origin."
      end

      # The request body was cut short because the PEER ended the stream first — the 413/431 an
      # upload or body-size probe exists to find (RFC 9113 §8.1 explicitly permits answering
      # before the request body is complete), or a RST_STREAM/GOAWAY mid-body. nil when the
      # body went out whole, or when there was no body at all.
      #
      # Reporting this is half the fix: the one early-response shape that DID work returned
      # `ok:true, error:null` for a request gori had truncated at 4096 of 20 000 bytes, so no
      # status read off it was a verdict on the payload the operator meant to send.
      private def self.truncated(flow : SendFlow) : String?
        return nil if flow.total_body == 0
        failed = flow.write_error
        if flow.sent_body >= flow.total_body
          # Every byte was written and the flush failed, so how many left is not known.
          return failed && "the origin answered before the request was fully sent (#{failed})"
        end
        why = if failed
                "the connection failed while it was being written: #{failed}"
              else
                "the origin ended the stream before the body finished, which RFC 9113 §8.1 permits"
              end
        "the request body was truncated at #{flow.sent_body} of #{flow.total_body} bytes " \
        "(#{why}). The request was NOT fully sent."
      end

      # The one sentence that names why an h2 exchange produced no response.
      #
      # Seven distinct causes used to collapse into "no h2 response from HOST:PORT": each
      # RST_STREAM error code, a GOAWAY, an idle read timeout, and a socket that closed. A
      # WAF / rate-limiter test is MADE of telling ENHANCE_YOUR_CALM from REFUSED_STREAM from
      # a dead socket, and REFUSED_STREAM in particular is an explicit "retry on a new
      # connection" instruction (RFC 9113 §8.7) that was being reported as a flat refusal.
      # RST_STREAM is preferred over GOAWAY: it is about OUR stream, the GOAWAY that usually
      # follows is about the connection.
      private def self.no_response(reply : Reply, flow : SendFlow, host : String, port : Int32) : String
        # The connection failed under the body and the origin left no word of its own: the
        # transport's sentence, which is what h1 reports for the same event.
        if (failed = flow.write_error) && reply.status == 0 && !reply.rst && !reply.goaway
          return failed
        end
        # A body that never went out whole is the FINDING; a missing response is its
        # consequence. `send_side_reason` states it in gori's own accounting.
        if reason = send_side_reason(reply, flow, host, port)
          return reason
        end
        # "sent nothing before the read timed out" is the genuinely retryable outcome and
        # "closed" is not; they had the same wording, so no consumer could tell them apart.
        # A third case sits between them: the origin DID answer, with an interim 1xx, and then
        # never sent the final response — "sent nothing" would be false, and reporting the 1xx
        # as the answer (what this used to do) is worse. Every branch keeps the "no h2 response"
        # opening the MCP kind table matches on.
        base = if interim?(reply.status) && !reply.final_seen
                 # "ended the exchange" rather than "closed", because a hostile origin can
                 # also put END_STREAM on the 1xx block itself (§15.2 forbids it, and the
                 # stream really is over) — and gori must not describe an event it did not see.
                 tail = reply.timed_out ? "nothing more before the read timed out" : "ended the exchange without one"
                 "no h2 response from #{host}:#{port} — the origin sent an interim #{reply.status} " \
                 "and then #{tail} (RFC 9110 §15.2: a 1xx precedes the final response, it is not one)"
               elsif reply.timed_out
                 "no h2 response from #{host}:#{port} — the origin sent nothing before the read timed out"
               else
                 "no h2 response from #{host}:#{port} — the connection closed before a response frame arrived"
               end
        # With nothing else to attach it to, a §6.9.1 violation is still the most specific
        # thing gori saw: an origin that answered every window request with an illegal
        # `WINDOW_UPDATE +0` and then hung up is not a plain silent origin.
        (v = flow.violation) ? "#{base} — #{v}" : base
      end

      # Why `open` produced no socket — the two facts the old bare `IO?` return could not
      # carry, and whose absence made `connect_error` guess.
      #
      # `dial_error` is the dialer's own account, the same `DialError` the h1 engine hands
      # `Repeater::Engine.connect_error`. `alpn` is set ONLY when the dial SUCCEEDED and the
      # origin then selected something other than h2 — the one failure of the four that gori
      # OBSERVED rather than inferred — and is the empty string when the origin offered no
      # ALPN protocol at all. Exactly one of the two is ever set.
      private record DialFailure,
        dial_error : Proxy::Upstream::DialError? = nil,
        alpn : String? = nil

      # Open the connection an h2 send needs, or say why there isn't one.
      #
      # `dial_tls_result` / `dial_result` rather than the nil-returning `dial_tls` / `dial`:
      # the nil variants discard `DialErrorKind` before any caller can ask, which is why four
      # distinct failures — nothing listening, an untrusted certificate, a plaintext port
      # addressed as https, and an origin whose ALPN offers only http/1.1 — arrived at the
      # operator as one sentence while the same tab one `^V` away named three of them.
      private def self.open(scheme : String, host : String, port : Int32, verify : Bool,
                            sni : String? = nil, timeout : Time::Span? = nil,
                            overrides : Gori::HostOverrides? = nil,
                            tls_preset : String? = nil,
                            cancel : Proc(Bool)? = nil) : {IO?, DialFailure?}
        ct = timeout || Settings.connect_timeout
        it = timeout || Settings.io_timeout
        if scheme == "https"
          ssl, err = Proxy::Upstream.dial_tls_result(host, port, verify: verify, alpn: "h2",
            sni: sni, connect_timeout: ct, io_timeout: it, overrides: overrides,
            tls_preset: tls_preset, cancel: cancel)
          unless ssl
            return {nil, DialFailure.new(dial_error: err || Proxy::Upstream::DialError::ORIGIN_UNREACHABLE)}
          end
          # Origin completed the handshake but won't speak h2 — close the live
          # socket before bailing, else it leaks (it's never returned to `ensure`).
          negotiated = ssl.alpn_protocol
          unless negotiated == "h2"
            ssl.close rescue nil
            return {nil, DialFailure.new(alpn: negotiated || "")}
          end
          {ssl, nil}
        else
          # h2c prior-knowledge. Nothing here can observe whether the origin speaks h2c — a
          # plaintext port that does not will CONNECT fine and fail later, on the frames — so
          # a nil socket is a TCP failure and nothing else, and the old "or the origin doesn't
          # offer HTTP/2 (h2c) here" clause was a guess at a condition this call cannot see.
          sock, err = Proxy::Upstream.dial_result(host, port, connect_timeout: ct, io_timeout: it,
            overrides: overrides)
          sock ? {sock.as(IO), nil} : {nil, DialFailure.new(dial_error: err || Proxy::Upstream::DialError::ORIGIN_UNREACHABLE)}
        end
      end

      # The preface and gori's own SETTINGS (`OPENING`) are NOT here: they open a CONNECTION, not a
      # request, and a second preface mid-connection is a PROTOCOL_ERROR. `Conn#initialize`
      # writes them once, unflushed, so the flush below is still a one-shot send's first.
      #
      # A fresh `HPACK::Encoder` per request is deliberate and stays correct on a pooled
      # connection: it defaults to `indexing: false`, i.e. literal-only, so it keeps no
      # dynamic-table history for the next instance to disagree with. See `Conn`.
      private def self.write_request(io : IO, headers : Array({String, String}), body : Bytes?,
                                     flow : SendFlow) : Nil
        block = HPACK::Encoder.new.encode(headers)
        write_header_block(io, block, body.nil? || body.empty?, flow.id)
        io.flush
        return if body.nil? || body.empty?
        await_settings(io, flow)
        write_data(io, body, flow)
        body_written?(flow) { io.flush } unless flow.write_error
      end

      # Read the peer's SETTINGS before the FIRST DATA frame.
      #
      # RFC 9113 §3.4 makes SETTINGS the first frame a server sends, and §6.9.2 lets its
      # SETTINGS_INITIAL_WINDOW_SIZE put the stream window BELOW the 65535 default. Writing
      # DATA before reading it is how a 20 KB body went out against an advertised 16384-byte
      # window — the request was already over the limit before the first WINDOW_UPDATE could
      # have mattered, so no amount of blocking later would have helped.
      #
      # Reads up to AWAIT_SETTINGS_FRAMES frames, and every failure is tolerated: a peer that
      # sends nothing at all costs one idle timeout that the response read was going to spend
      # anyway, and that is not a reason to fail a send — the RFC defaults still apply.
      #
      # It used to read exactly ONE frame, on the reasoning that "a peer that opens with
      # something else has told us it will not send SETTINGS first". It has told us no such
      # thing: `pump_once` ACKs a PING, credits a WINDOW_UPDATE and falls straight through a
      # SETTINGS **ACK** without setting `settings_seen`, so an origin whose opening frame is
      # any of those — then its real SETTINGS a moment later — got the whole body written
      # against the 65535-byte default and answered GOAWAY(FLOW_CONTROL_ERROR), which gori
      # then reported as the ORIGIN misbehaving. `flow.settings_seen?` stays false when the
      # budget runs out, and `attribute` names gori's own accounting if a GOAWAY follows.
      private def self.await_settings(io : IO, flow : SendFlow) : Nil
        budget = AWAIT_SETTINGS_FRAMES
        while !flow.settings_seen? && !flow.closed? && budget > 0
          budget -= 1
          break unless pump_once(io, flow, flow.expires_at)
        end
      end

      # An HTTP/1.1-only origin answers the prior-knowledge preface with its own status line
      # (`HTTP/1.1 505`, usually), which `Frame.read` takes for a 4.7 MB frame header and then
      # loses at EOF — so the send read as "no response", retryable, when retrying cannot help.
      # PEEKED, never read, so a real h2 peer's opening frame is untouched; only on a connection
      # that has sent no frame yet. Just version + code, never the reason phrase: that is
      # remote-chosen text, and a `408 Request Timeout` would flip `SendError.kind` to timeout.
      private def self.h1_answer(io : IO, flow : SendFlow) : String?
        return nil if flow.settings_seen? || flow.frames > 0
        head = io.as?(IO::Buffered).try(&.peek) || return nil
        return nil unless head.size >= 12 && head[0, 7] == H1_PREFIX && head[8] == 0x20_u8 &&
                          {7, 9, 10, 11}.all? { |i| 0x30_u8 <= head[i] <= 0x39_u8 }
        String.new(head[0, 12])
      end

      private H1_PREFIX = "HTTP/1.".to_slice

      # Read and dispatch ONE frame from the peer while the request is still being written.
      # SETTINGS/PING/WINDOW_UPDATE are handled here (they are the write loop's business);
      # everything else is stashed for `read_response`, which drains `pending` before it
      # touches the socket. Returns false once the socket goes quiet, at `deadline`, or when
      # `pending` is full.
      private def self.pump_once(io : IO, flow : SendFlow, deadline : Time::Instant?) : Bool
        return false if flow.held > MAX_HELD
        TimeSlice.tick(flow.frames)
        frame = begin
          if flow.h1_answer = h1_answer(io, flow)
            flow.eof = true
            flow.closed = true
            return false
          end
          deadline ? Frame.read(io, deadline: deadline) : Frame.read(io)
        rescue Frame::TornError
          flow.torn = true
          return false
        rescue IO::TimeoutError
          return false # idle, not dead — the caller decides whether that is fatal
        rescue IO::Error | Gori::Error | OpenSSL::Error
          # `Gori::Error` here is `read_exact`'s "unexpected EOF mid-frame" — a FIN that
          # landed inside a frame rather than on its boundary. That is end-of-data, not a
          # reason to raise: `Gori::Error < Exception`, not `IO::Error`, so it used to
          # escape `pump_once`, escape `write_data`'s stall loop and `await_settings`, and
          # unwind out of `write_request` before `read_response` could drain the complete
          # response already sitting in `flow.pending` — the exact lie `write_data`'s
          # comment below swore off. Treated like the reset socket it is.
          # `OpenSSL::Error` is the same end-of-data one transport down: on `https` this `io`
          # is an `OpenSSL::SSL::Socket`, and a peer that resets or garbles a record answers
          # `SSL_read` with `OpenSSL::SSL::Error` — also not an `IO::Error`. `WsEngine` and
          # `H2WsStream` already name it here; this pair did not.
          flow.eof = true
          return false
        end
        if frame.nil?
          flow.eof = true
          return false
        end
        flow.frames += 1
        return false if flow.frames > MAX_FRAMES
        case frame.frame_type
        when Frame::Type::Settings
          unless frame.ack?
            apply_settings(frame, flow)
            flow.settings_seen = true
            ack_soft(io, Frame::Type::Settings, Bytes.empty)
          end
        when Frame::Type::Ping
          ack_soft(io, Frame::Type::Ping, frame.payload) unless frame.ack?
        when Frame::Type::WindowUpdate
          credit(frame, flow)
        when Frame::Type::Goaway
          # A GOAWAY that still covers this stream (§6.8) leaves it open: the origin will read
          # the rest of the body and answer, so keep writing. `read_response` reads the stashed
          # frame either way.
          unless goaway_covers?(frame, flow.id)
            flow.goaway = goaway_reason(frame)
            flow.closed = true
          end
          flow.hold(frame)
        when Frame::Type::RstStream
          if frame.stream_id == flow.id
            flow.rst = rst_reason(frame)
            flow.closed = true
          end
          flow.hold(frame)
        when Frame::Type::Data, Frame::Type::Headers
          # The peer answered before we finished the body (a 413/431 rejection, say). The
          # stream is over: stop writing at it and go read what it said.
          #
          # The test used to be `end_stream? && end_headers?`. END_HEADERS (0x4) is a
          # HEADERS/CONTINUATION flag — on a DATA frame that bit means PADDED — so the
          # conjunction could only ever hold for a response with NO BODY, and the ordinary
          # shape (HEADERS then DATA/END_STREAM) fell through to a 30 s stall that then threw
          # the finished response away. END_STREAM alone is both necessary and sufficient
          # here, and it excludes an interim 1xx for free: a 1xx cannot end the stream, so an
          # `Expect: 100-continue` origin still gets the body it asked to see.
          flow.closed = true if frame.stream_id == flow.id && frame.end_stream?
          flow.hold(frame)
          # Stashed DATA is CREDITED now, not when `read_response` drains it. An origin that
          # streams its answer while still reading the request (an echo, a streaming proxy)
          # grants request window only as its own response moves; withholding receive credit
          # until the write ended deadlocked both sides, and gori then truncated the body and
          # blamed the origin's window. Capped at MAX_BODY, as the read is.
          if frame.frame_type == Frame::Type::Data && frame.stream_id == flow.id
            flow.stashed += frame.payload.size
            if flow.stashed <= MAX_BODY
              credit(io, frame.end_stream? ? nil : flow.id, frame.payload.size)
            end
          end
        when Frame::Type::Continuation, Frame::Type::PushPromise
          flow.hold(frame)
        else
          # PRIORITY and unknown types: the response read has no use for them.
        end
        true
      end

      # Apply a peer SETTINGS frame's SETTINGS_INITIAL_WINDOW_SIZE (id 0x4) to the send-side
      # stream window. §6.9.2: the new value is a DELTA against the previous initial size
      # applied to every open stream, not an assignment — space already consumed stays
      # consumed, and the window may end up negative.
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` applies the peer's SETTINGS on the same stream).
      def self.apply_settings(frame : Frame::Header, flow : SendFlow) : Nil
        payload = frame.payload
        i = 0
        while i + 6 <= payload.size
          id = IO::ByteFormat::BigEndian.decode(UInt16, payload[i, 2])
          value = IO::ByteFormat::BigEndian.decode(UInt32, payload[i + 2, 4]).to_i64
          if id == 0x4_u16
            flow.stream += value - flow.initial
            flow.initial = value
          end
          i += 6
        end
      end

      # Credit an inbound WINDOW_UPDATE to the connection (stream 0) or our stream (1). The
      # read loop dispatched this frame type only to DISCARD it, which is why the send window
      # could never reopen.
      #
      # Both halves of §6.9.1 are NAMED rather than absorbed. A 0-increment WINDOW_UPDATE is a
      # PROTOCOL_ERROR and a plausible real-world server bug; crediting it silently left the
      # stall loop reporting a flat timeout for a violation gori had watched the origin commit
      # 1200 times. Neither half REJECTS the frame — gori is the tester here, and a window that
      # overflows into an Int64 is harmless — but the operator gets told what was on the wire.
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` credits the same windows).
      def self.credit(frame : Frame::Header, flow : SendFlow) : Nil
        return if frame.payload.size < 4
        inc = (IO::ByteFormat::BigEndian.decode(UInt32, frame.payload[0, 4]) & 0x7fffffff_u32).to_i64
        if inc == 0
          flow.violation ||= "the origin sent WINDOW_UPDATE with a 0 increment on stream " \
                             "#{frame.stream_id}, which RFC 9113 §6.9.1 makes a PROTOCOL_ERROR"
          return
        end
        if frame.stream_id == 0_u32
          flow.conn += inc
        elsif frame.stream_id == flow.id
          flow.stream += inc
        else
          # A window update for a stream this exchange does not own — on a pooled connection
          # that is an earlier request's stream, still being credited by an origin that has
          # not caught up. It belongs to nobody now, so it is dropped rather than folded into
          # this stream's accounting.
          return
        end
        # Counted for the REPORT, not for the accounting: it is what tells "the origin never
        # granted window for the rest" apart from "it granted it a byte at a time".
        flow.granted += inc
        if flow.conn > MAX_WINDOW || flow.stream > MAX_WINDOW
          flow.violation ||= "the origin's WINDOW_UPDATE frames drove a flow-control window past " \
                             "2^31-1, which RFC 9113 §6.9.1 makes a FLOW_CONTROL_ERROR " \
                             "(connection #{flow.conn}, stream #{flow.stream})"
        end
      end

      # HEADERS, then CONTINUATION for every 16 KiB after the first.
      #
      # The old code wrote the whole block as one frame, on the belief that `MAX_FRAME` was a
      # DATA-only concern (`write_data` was its only reader). RFC 9113 §4.2 caps EVERY frame at
      # the peer's SETTINGS_MAX_FRAME_SIZE, so a 30 KB header value went out as a 22530-byte
      # HEADERS and any origin that enforces the default answered GOAWAY(FRAME_SIZE_ERROR) —
      # making a header-size probe, an HPACK test, and any request with a large cookie jar or
      # JWT unsendable over h2.
      #
      # Splitting at `MAX_FRAME` needs no round trip to learn the peer's setting: §6.5.2 fixes
      # the initial value at 2^14 and forbids a smaller one, so 16384 is legal against every
      # peer, and gori writes the block before the peer's SETTINGS has even arrived. END_STREAM
      # belongs on the HEADERS frame, END_HEADERS on the last CONTINUATION (§6.10).
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` writes the extended CONNECT block with it).
      def self.write_header_block(io : IO, block : Bytes, end_stream : Bool,
                                  stream_id : UInt32) : Nil
        head = Math.min(MAX_FRAME, block.size)
        flags = (head >= block.size ? Frame::END_HEADERS : 0_u8) | (end_stream ? Frame::END_STREAM : 0_u8)
        io.write(Frame::Header.new(Frame::Type::Headers.value, flags, stream_id, block[0, head]).to_bytes)
        offset = head
        while offset < block.size
          n = Math.min(MAX_FRAME, block.size - offset)
          cont = offset + n >= block.size ? Frame::END_HEADERS : 0_u8
          io.write(Frame::Header.new(Frame::Type::Continuation.value, cont, stream_id, block[offset, n]).to_bytes)
          offset += n
        end
      end

      # The request body as DATA frames, never exceeding the peer's send window (§6.9.1).
      # When the window is exhausted the writer blocks reading frames until a WINDOW_UPDATE
      # reopens it, bounded by `flow.patience` in WALL CLOCK, after which the stall is
      # recorded for what it is rather than left to the origin's GOAWAY.
      #
      # Two things this loop must never do again, both of them ways of lying about the send:
      # RAISE (it unwound out of `write_request` before `read_response` could drain the
      # complete response already sitting in `flow.pending`), and `break` in silence (a body
      # cut at 4096 of 20 000 bytes came back `ok:true, error:null`). Every exit records the
      # byte counts; `truncated`/`flow_stalled` turn them into the sentence.
      private def self.write_data(io : IO, body : Bytes, flow : SendFlow) : Nil
        offset = 0
        flow.total_body = body.size
        # Window granted BEFORE the body started is already folded into the windows above; what
        # `flow_stalled` needs to know is whether the origin kept granting while the body was
        # going out. Counting the opening frame of a `WINDOW_UPDATE`-first origin would relabel
        # its stall "the origin stopped granting" when it never granted for the body at all.
        flow.granted = 0
        while offset < body.size && !flow.write_error
          if flow.available <= 0 && !flow.closed?
            # The wall clock, not the frame count. The per-read io_timeout fires only on
            # IDLE, so a keepalive PING every 2 s kept this loop alive under MAX_FRAMES for
            # ~55 hours at 0.1 % CPU — no busy-spin, but no bound an operator can reason
            # about either. The deadline restarts on every DATA frame written below, so an
            # origin that drips window is never cut short by THIS clock: it bounds only a stall
            # that makes no progress. A frame still arriving when a clock runs out is cut off
            # there (`Frame::TornError`), so a frame sent a byte at a time cannot outlast it.
            deadline = Time.instant + flow.patience
            # …and `flow.expires_at`, which does not restart, is what bounds the drip.
            hard = flow.expires_at
            ends = hard && hard < deadline ? hard : deadline
            while flow.available <= 0 && !flow.closed?
              # The peer cannot grant window for frames still sitting in our buffer.
              break unless body_written?(flow) { io.flush }
              break unless Time.instant < ends && pump_once(io, flow, ends)
            end
            # Named as the cause only when it cut the stall clock short. With an explicit
            # `timeout` the two spans are the same number, so for an origin that went quiet
            # early they run out together, and "stopped granting" is the finding.
            flow.budget_expired = true if Time.instant >= ends && deadline - ends > flow.patience / 10
          end
          break if flow.closed?
          break if flow.available <= 0
          n = Math.min(Math.min(MAX_FRAME.to_i64, (body.size - offset).to_i64), flow.available).to_i
          last = offset + n >= body.size
          flags = last ? Frame::END_STREAM : 0_u8
          frame = Frame::Header.new(Frame::Type::Data.value, flags, flow.id, body[offset, n]).to_bytes
          break unless body_written?(flow) { io.write(frame) }
          flow.conn -= n
          flow.stream -= n
          offset += n
        end
        flow.sent_body = offset
        # `closed?` means the PEER ended the stream first — that is `truncated`'s sentence,
        # not a stall. Only a window that never reopened lands here.
        flow.stall = flow_stalled(flow) if offset < body.size && !flow.closed?
      end

      # Run one write of the body. A dead socket is recorded rather than raised: an origin that
      # answers a large upload with a 413 and closes leaves that answer in gori's receive buffer,
      # and the raise threw it away — a pooled connection then sent the request a second time.
      # False ends the body.
      private def self.body_written?(flow : SendFlow, & : ->) : Bool
        yield
        true
      rescue ex : IO::Error | OpenSSL::Error
        flow.write_error = ex.message || "the connection failed"
        flow.closed = true
        # The read that follows is for what has already arrived, under h1's bound for the same.
        flow.patience = {flow.patience, Engine::EARLY_ANSWER_WAIT}.min
        flow.expires_at = Time.instant
        false
      end

      # Why the body could not be finished. Names the flow-control window — gori's own
      # accounting — rather than blaming the origin for a refusal it never made, and says
      # plainly that the request did NOT go out whole, so no status is read as a verdict on
      # the payload the operator meant to send.
      #
      # An origin that granted window and one that granted none are different findings, and a
      # dripping origin (window in one-byte increments — a throttling gateway, or a DoS-shaped
      # answer to an upload probe) is neither silent nor closed: "never granted flow-control
      # window" would simply be false of it, so it gets its own sentence naming the clock that
      # actually ran out.
      private def self.flow_stalled(flow : SendFlow) : String
        base = "h2 flow control: only #{flow.sent_body} of #{flow.total_body} request body bytes could be sent"
        if flow.eof?
          "#{base} — the origin closed the connection before granting window for the rest " \
          "(RFC 9113 §6.9). The request was NOT fully sent."
        elsif flow.held > MAX_HELD
          "#{base} — the origin sent over #{MAX_HELD // (1024 * 1024)} MiB of other frames while " \
          "withholding flow-control window for the rest (RFC 9113 §6.9), so gori stopped waiting. " \
          "The request was NOT fully sent."
        elsif flow.granted == 0
          "#{base} — the origin never granted flow-control window for the rest (RFC 9113 §6.9): " \
          "its connection window is #{flow.conn} and its stream window #{flow.stream}. " \
          "The request was NOT fully sent."
        elsif flow.budget_expired?
          "#{base} — the origin granted flow-control window in increments too small to finish " \
          "it, and the #{budget_text(flow)} budget for the whole exchange expired first " \
          "(RFC 9113 §6.9): its connection window is #{flow.conn} and its stream window " \
          "#{flow.stream}. The request was NOT fully sent."
        else
          "#{base} — the origin stopped granting flow-control window before the rest could go " \
          "out (RFC 9113 §6.9): its connection window is #{flow.conn} and its stream window " \
          "#{flow.stream}. The request was NOT fully sent."
        end
      end

      # The whole-exchange budget as the operator would have typed it. `timeout_ms: 2000` is
      # the number they are reasoning about, so the sentence quotes it back.
      private def self.budget_text(flow : SendFlow) : String
        secs = (flow.budget || Settings.io_timeout).total_seconds
        secs == secs.round ? "#{secs.to_i}s" : "#{secs.round(1)}s"
      end

      # Reads frames until this exchange's stream closes. `clean_eos` is true only when it ended on
      # a real END_STREAM — false when it was cut by GOAWAY/RST_STREAM, a mid-stream
      # connection drop, or a MAX_BODY truncation, so the caller can flag the response as
      # incomplete (mirrors the h1 engine's premature-EOF signal). `goaway`/`rst` are the
      # origin's own stated reasons, when it gave one.
      #
      # Starts by draining `flow.pending` — the frames the WRITE side had to read off the
      # socket while waiting for flow-control window. They arrived before anything read here
      # and must be processed in that order.
      private def self.read_response(io : IO, flow : SendFlow, decoder : HPACK::Decoder,
                                     sse : StreamBound? = nil, cancel : Proc(Bool)? = nil) : Reply
        # A stall that produced NO frames at all has already spent the whole patience budget
        # on this socket; going back to it would only spend a second idle timeout to learn
        # the same thing, doubling the operator's wall clock for the commonest failure
        # (an origin that simply never grants window). When frames DID arrive the read runs
        # and drains them below — a response that arrived must never be destroyed by the
        # writer's disposition, which is exactly what the old `raise` did.
        if flow.stall && flow.pending.empty?
          return Reply.new(0, [] of {String, String}, nil, false, flow.goaway, flow.rst, nil,
            !flow.eof?, false)
        end
        header_buf = IO::Memory.new
        foreign = ForeignBlock.new # blocks of other streams, decoded and dropped
        blocks = HeaderBlockGate.new
        budget = FieldBudget.new
        body = IO::Memory.new
        headers = [] of {String, String}
        status = 0
        done = false
        clean_eos = false    # a genuine END_STREAM closed the stream
        goaway = flow.goaway # the origin's stated reason for hanging up
        rst = flow.rst       # the origin's stated reason for killing the stream
        trailers = nil.as(Array(String)?)
        late_interim = nil.as(Int32?)           # a 1xx block that arrived AFTER the final response
        trailer_pseudo = nil.as(Array(String)?) # pseudo-headers a TRAILING block carried (§8.1)
        final_seen = false                      # the final (non-interim) response header block is absorbed
        end_stream_pending = false              # END_STREAM seen on a HEADERS frame whose block isn't closed yet
        timed_out = false                       # the read ended on an idle timeout, not on a closed socket
        pending = flow.pending
        at = 0
        progress = Time.instant # last time this exchange's stream actually moved
        # The whole-exchange ceiling — FLOORED at one patience budget from here. The write may
        # legitimately have spent the entire budget already (an `await_settings` that waited out
        # a silent origin, or a stall), and the answer that explains the whole exchange is
        # usually sitting on the socket at exactly that moment: a read handed zero time would
        # throw away the GOAWAY it was about to read. The floor costs nothing in the case this
        # bounds — a response that drips forever — because that read never ends on its own.
        read_hard = flow.expires_at.try do |h|
          floor = Time.instant + flow.patience
          floor > h ? floor : h
        end
        # The event-stream bound, once the final head says `text/event-stream` (see
        # `StreamBound`). Its time axis is one more deadline on the frame read.
        run = nil.as(StreamRun?)

        until done
          # A DATA frame `pump_once` stashed has already been credited — see there.
          stashed = at < pending.size
          if stashed
            frame = pending[at]
            at += 1
          else
            # The same wall-clock ceiling `write_data` uses, for the same reason: MAX_FRAMES
            # below is a COUNT, and the per-read io_timeout fires only on IDLE, so an origin
            # trickling PING/SETTINGS/WINDOW_UPDATE under the idle gap without ever advancing
            # this stream pinned this read for hours. Reset by every frame that DOES advance
            # it, so a legitimately slow but progressing response is never cut short —
            # by THIS clock. `flow.expires_at` is the one that does not restart, and it is
            # what makes the caller's `timeout` a ceiling for the exchange rather than a gap
            # between frames. Both land on `timed_out`: from the socket's point of view the
            # origin was still holding it open with nothing more to say.
            ends = read_hard
            if run && (left = run.remaining)
              break if left <= Time::Span.zero
              bound = Time.instant + left
              ends = bound if ends.nil? || bound < ends
            end
            TimeSlice.tick(flow.frames)
            now = Time.instant
            if flow.torn? || now - progress >= flow.patience || (read_hard && now >= read_hard)
              timed_out = true
              break
            end
            # An IO error mid-response (connection reset — e.g. an origin that closed
            # right after a non-END_STREAM DATA) is end-of-data, not a hard failure:
            # treat it like a clean EOF and return what arrived, flagged incomplete
            # (mirrors the h1 engine). An idle TIMEOUT is separated from a closed socket:
            # "the origin sent nothing" and "the origin hung up" are different findings and
            # only one of them is worth retrying.
            #
            # `Gori::Error` is swallowed the same way. This arm once deliberately let it
            # propagate, on the stated ground that it meant an oversized/corrupt frame —
            # a real protocol violation worth surfacing. That ground was void: `len` is
            # three bytes (max 16777215) and the default MAX_PAYLOAD is exactly 16777215,
            # and no caller here passes a tighter cap, so `Frame.read`'s `len > max_payload`
            # guard cannot fire. The only Gori::Error reaching this line is `read_exact`'s
            # "unexpected EOF mid-frame", and letting THAT propagate destroyed a fully
            # decoded status + headers + body over a FIN that happened to land inside a
            # frame instead of on its boundary — splitting one wire event three ways
            # (boundary EOF → kept; RST → kept; mid-frame FIN → destroyed). Only the third
            # was destructive, against this file's own rule that "a response that arrived
            # keeps its head and body regardless". If a discriminable protocol violation is
            # ever wanted here, give `Frame.read` a distinct subtype for it rather than
            # resting on a guard that cannot trip.
            #
            # `OpenSSL::Error` is a FOURTH way for the same wire event to arrive, and it used
            # to be the destructive one. On `https` this `io` is an `OpenSSL::SSL::Socket`, so
            # a peer that resets the TCP connection or garbles a record mid-response answers
            # `SSL_read` with `OpenSSL::SSL::Error` — which is not an `IO::Error` either, and
            # so unwound past both arms, past `exchange`, into `send`'s blanket rescue. The
            # identical h2c event (`start_h2_origin_truncated`) has always kept its status and
            # body, so the transport alone decided whether a decoded response survived.
            frame = begin
              if flow.h1_answer = h1_answer(io, flow)
                flow.eof = true
                nil
              else
                ends ? Frame.read(io, deadline: ends) : Frame.read(io)
              end
            rescue IO::TimeoutError
              # The bound's own deadline is a stop, not the origin going silent.
              timed_out = true unless run.try(&.stop_on_error)
              nil
            rescue IO::Error | Gori::Error | OpenSSL::Error
              run.try(&.stop_on_error)
              nil
            end
            break if frame.nil?
            # Count EVERY frame, not just data/headers: an origin flooding PING/PRIORITY/
            # WINDOW_UPDATE without ever sending END_STREAM trips no byte cap and no idle
            # timeout, so this ceiling is what guarantees the loop terminates. On trip the
            # stream is left un-closed → the response is flagged incomplete.
            flow.frames += 1
            break if flow.frames > MAX_FRAMES
          end
          break unless in_block_order(blocks, frame, flow)
          case frame.frame_type
          when Frame::Type::Settings
            unless frame.ack?
              # APPLIED, not just acknowledged. `pump_once` has always done both, but that runs
              # only on the WRITE path — i.e. only for a request with a body — so on a pooled
              # connection whose first request had none, the origin's opening SETTINGS was
              # consumed here and dropped. Two things then went wrong on the NEXT request:
              # `conn.settings_seen?` was still false, so `await_settings` spent a whole idle
              # timeout waiting for a frame that had already arrived; and a
              # SETTINGS_INITIAL_WINDOW_SIZE below the default was never applied, so the new
              # stream started above the credit the peer had granted and gori overran a window
              # it had been told about — with `settings_seen?` false, `attribute` would then
              # have blamed the ORIGIN for the GOAWAY that followed.
              apply_settings(frame, flow)
              flow.settings_seen = true
              ack_soft(io, Frame::Type::Settings, Bytes.empty)
            end
          when Frame::Type::Ping
            ack_soft(io, Frame::Type::Ping, frame.payload) unless frame.ack?
          when Frame::Type::Goaway
            goaway = goaway_reason(frame)
            # RFC 9113 §6.8: a stream at or below last-stream-id is still answered — nginx sends
            # GOAWAY(NO_ERROR, last = this stream) at keepalive_requests BEFORE the response, so
            # ending here threw a 200 away. Only a stream above it is over, and was never
            # processed at all.
            if goaway_covers?(frame, flow.id)
              flow.draining = true
            else
              # Graceful, and above last-stream-id: an unprocessed stream is one the pool
              # re-sends, POST included. An ERROR GOAWAY's last-stream-id is not trusted for that
              # — an origin failing mid-HPACK answers before it bumps its last accepted id, so the
              # payload that broke it had gone out and would be sent twice.
              flow.unprocessed = true if (last = goaway_last(frame)) && flow.id > last &&
                                         goaway_code(frame) == 0
              done = true
            end
          when Frame::Type::RstStream
            if frame.stream_id == flow.id
              # The 4-byte error code used to be read only as "stop looping", so
              # REFUSED_STREAM, CANCEL and ENHANCE_YOUR_CALM were indistinguishable from a
              # dead socket — see `no_response`.
              rst = rst_reason(frame)
              done = true
            end
          when Frame::Type::Headers
            unless frame.stream_id == flow.id
              break unless keep_table(foreign, frame, decoder, flow)
              next
            end
            progress = Time.instant
            chunk = header_block(frame)
            break if header_buf.bytesize + chunk.size > MAX_HEADER_BLOCK # flood — abort
            header_buf.write(chunk)
            # END_STREAM only completes the stream once the header block is fully
            # absorbed — a HEADERS with END_STREAM but not END_HEADERS is continued
            # by CONTINUATION frames; finishing early would drop them (and decode no
            # status). Defer completion until END_HEADERS.
            end_stream_pending = frame.end_stream?
            if frame.end_headers?
              status, final_seen, trailers, late_interim, trailer_pseudo =
                merge_block(header_buf, decoder, headers, status, final_seen, trailers,
                  late_interim, trailer_pseudo, end_stream_pending, budget)
              break flow.cut = FieldBudget::REASON if budget.spent?
              run ||= start_bound(sse, status, headers, cancel) if final_seen
              done = clean_eos = true if end_stream_pending
            end
          when Frame::Type::Continuation
            # A PUSH_PROMISE's block continues on the stream it was sent on, which may be ours.
            if frame.stream_id != flow.id || foreign.open_on?(frame.stream_id)
              break unless keep_table(foreign, frame, decoder, flow)
              next
            end
            progress = Time.instant
            break if header_buf.bytesize + frame.payload.size > MAX_HEADER_BLOCK # flood — abort
            header_buf.write(frame.payload)
            if frame.end_headers?
              status, final_seen, trailers, late_interim, trailer_pseudo =
                merge_block(header_buf, decoder, headers, status, final_seen, trailers,
                  late_interim, trailer_pseudo, end_stream_pending, budget)
              break flow.cut = FieldBudget::REASON if budget.spent?
              run ||= start_bound(sse, status, headers, cancel) if final_seen
              done = clean_eos = true if end_stream_pending
            end
          when Frame::Type::Data
            next unless frame.stream_id == flow.id
            progress = Time.instant
            consumed = frame.payload.size # flow control counts the WHOLE DATA payload (incl. padding)
            data = data_block(frame)
            data = data[0, run.take(data)] if run
            body.write(data) if body.bytesize < MAX_BODY
            break if run.try(&.stopped?) # the events read so far are the body
            done = clean_eos = true if frame.end_stream?
            break if body.bytesize >= MAX_BODY # over-large/streaming body — truncate
            # Replenish the connection (stream 0) AND stream flow-control windows by
            # what we just consumed, so the origin keeps sending past the window `OPENING` gave
            # it. Without this, a response body larger than that stalls until the IO timeout.
            if consumed > 0 && !stashed
              # The CONNECTION window is credited for EVERY DATA frame, the one that ended the
              # stream included. The `!done &&` that used to guard both lines cost a one-shot
              # connection nothing — the socket closed a moment later — but on a POOLED one it
              # is a slow leak: gori's connection-level receive window shrinks by every DATA
              # byte that arrives and was replenished for all but the last frame of each
              # response. A sweep of small responses is one DATA frame per response with
              # END_STREAM set, i.e. NOTHING credited, so the connection's window runs out partway
              # through and the origin simply stops sending — no error, no GOAWAY, just a run that
              # hangs.
              # The STREAM window is not, once the stream is done: it is closed, it will never
              # carry another byte, and §6.9's own advice is that a WINDOW_UPDATE arriving for
              # a closed stream is at best ignored.
              credit(io, done ? nil : flow.id, consumed)
            end
          when Frame::Type::WindowUpdate
            # CREDITED, not discarded. The old `else` arm below said "ignored for a one-shot"
            # and that was true of a one-shot: the send window died with the connection a
            # moment later. On a POOLED connection `flow.conn` is carried into the next
            # request (`conn.send_window`), so a stream-0 WINDOW_UPDATE that arrives while gori
            # is in here — which is exactly when an origin replenishes, i.e. as it answers —
            # was thrown away and the send window could only ever shrink. A sweep with a
            # request BODY then exhausted it after a few hundred payloads on one connection,
            # stalled out `write_data`, truncated the body, and reported "the origin never
            # granted flow-control window" — blaming the origin for gori's own accounting,
            # the one misattribution `attribute` exists to prevent. (GET sweeps never write
            # DATA, which is why nothing caught it.)
            credit(frame, flow)
          when Frame::Type::PushPromise
            # Refused by SETTINGS_ENABLE_PUSH=0, but its header block still moved the table.
            break unless keep_table(foreign, frame, decoder, flow)
          else
            # PRIORITY — nothing this exchange needs.
          end
        end

        # A covering GOAWAY that the stream then outlived says nothing about this response.
        goaway = nil if clean_eos && flow.draining? && !flow.goaway
        Reply.new(status, headers, body.size == 0 ? nil : body.to_slice, clean_eos,
          goaway, rst, trailers, timed_out, final_seen, late_interim, trailer_pseudo,
          run.try(&.reason), run.try(&.times))
      end

      # `HeaderBlockGate#check`, with a violation recorded on `flow` as the lost table it is:
      # false ends the read.
      private def self.in_block_order(blocks : HeaderBlockGate, frame : Frame::Header, flow : SendFlow) : Bool
        blocks.check(frame)
        true
      rescue ex : Gori::Error
        flow.hpack_lost = ex.message
        false
      end

      # Run a block this exchange does not read through the connection's decoder (`ForeignBlock`).
      # False once the table is lost, with the reason on `flow`: the read ends there.
      private def self.keep_table(foreign : ForeignBlock, frame : Frame::Header,
                                  decoder : HPACK::Decoder, flow : SendFlow) : Bool
        foreign.feed(frame, decoder)
        true
      rescue ex : Gori::Error
        flow.hpack_lost = ex.message
        false
      end

      # The bound for this stream, read off the final head's fields (h2 names are lowercase).
      # The head it reads (and a live sink opens on) is the one `synth_head` will give the Result.
      private def self.start_bound(sse : StreamBound?, status : Int32, headers : Array({String, String}),
                                   cancel : Proc(Bool)?) : StreamRun?
        return nil unless sse && Sse.sse?(headers.find { |(n, _)| n == "content-type" }.try(&.[1]))
        sse.start(HeadCodec.synth_response([{":status", status.to_s}] + headers, nil), false, cancel)
      end

      # Fold one COMPLETED header block into the response being assembled, and decide what the
      # block IS. Returns the updated `(status, final_seen, trailers, late_interim,
      # trailer_pseudo)`; `headers` is written through, as `absorb` already did.
      #
      # Five shapes reach here and only two of them used to be told apart:
      #
      #   1. the final response head            → keep everything
      #   2. an interim 1xx BEFORE it           → drop its fields (§15.2: they precede the final
      #                                           response and are not part of it) and keep
      #                                           waiting; the status is overwritten by the
      #                                           final block when it comes
      #   3. a real trailers block after it     → keep the fields, record their NAMES as trailers
      #   4. an interim 1xx AFTER it            → the origin violated §15.2; drop the block and
      #                                           report it, do not let it become the response
      #   5. a trailers block carrying a        → RFC 9113 §8.1 forbids a pseudo-header in a
      #      pseudo-header                        trailer section; keep the real response's
      #                                           status, keep the regular fields as trailers,
      #                                           and report the violation
      #
      # 4 was being handled as 2-and-3 at once: `absorb` overwrote the status with the 1xx's,
      # `note_trailers` filed its field under trailers, and `headers.clear` — guarded on
      # `interim?(status)` with no `!final_seen` term — then wiped everything the FINAL block
      # had contributed. A `HEADERS(:status 200, content-type, content-length)` followed by
      # `HEADERS(:status 103, link)` and the body was reported, and STORED, as a clean
      # `status: 103` with no headers and the real 200 gone. That is precisely what an h2
      # response-splitting probe produces, so gori was reporting a successful injection as a
      # benign informational response.
      #
      # 5 is the same hole one status range over, and it survived that fix because the guard
      # asked `interim?` rather than "did a trailer carry a status at all". A
      # `HEADERS(:status 200, set-cookie)` + DATA + `HEADERS(:status 500)` came back as
      # **HTTP/2 500** wearing the 200's own headers — the capture path reads the FIRST
      # `:status` off the merged list (`Assembler#emit_response`) and reported 200 for the very
      # same wire, so the two surfaces answered differently about one response. `absorb` now
      # hands back THIS BLOCK's status instead of folding it into the running one, which is
      # what makes "a trailing block may not restate the status" expressible at all.
      # PUBLIC for the single-packet reader's `PacketStream` (`h2_race.cr`), which reassembles
      # one stream out of N interleaved on a single connection and needs the same block-folding.
      def self.merge_block(header_buf : IO::Memory, decoder : HPACK::Decoder,
                           headers : Array({String, String}), status : Int32,
                           final_seen : Bool, trailers : Array(String)?,
                           late_interim : Int32?, trailer_pseudo : Array(String)?,
                           end_stream_pending : Bool,
                           budget : FieldBudget) : {Int32, Bool, Array(String)?, Int32?, Array(String)?}
        count_before = headers.size
        block_status, names, pseudo = absorb(header_buf, decoder, headers, budget)
        if final_seen
          if block_status && interim?(block_status)
            # Shape 4. Drop exactly what THIS block added — not the whole array. `status` is
            # left alone by construction now, so the final response keeps its own. The event
            # is not swallowed: `exchange` turns `late_interim` into a named clause.
            late_interim = block_status
            headers.pop(headers.size - count_before)
          else
            trailers = note_trailers(trailers, names, true)      # shape 3
            trailer_pseudo = note_pseudo(trailer_pseudo, pseudo) # …and shape 5 on top of it
          end
        else
          # Only a block that CARRIES a status sets one; a head with no `:status` leaves the
          # running value where it was, exactly as the old `value.to_i? || status` did.
          status = block_status || status
          final_seen = !interim?(status)
          # Shape 2. Not when END_STREAM rode on the interim block itself: the stream is over,
          # no final response is coming, and `no_response` reports that instead.
          headers.clear if !end_stream_pending && !final_seen
        end
        {status, final_seen, trailers, late_interim, trailer_pseudo}
      end

      # The pseudo-header names a TRAILING block carried, accumulated in arrival order and
      # deduplicated — one hostile stream can send the same name in block after block, and the
      # clause names what was wrong, not how many times. One block can also carry a hundred
      # thousand distinct ones, so past MAX_NAMED_PSEUDO an ellipsis stands for the rest: the
      # dedup is a linear scan, and the names end up in one sentence. Shared with `H3Engine`.
      def self.note_pseudo(seen : Array(String)?, names : Array(String)) : Array(String)?
        return seen if names.empty?
        seen ||= [] of String
        names.each do |n|
          break if seen.size > MAX_NAMED_PSEUDO
          next if seen.includes?(n)
          seen << (seen.size == MAX_NAMED_PSEUDO ? "…" : n)
        end
        seen
      end

      MAX_NAMED_PSEUDO = 8

      # Names decoded from a header block that arrived AFTER the final response block are
      # TRAILERS. `Assembler` records exactly this for a captured h2 flow; the repeater built
      # its own head and lost it, so a gRPC "Trailers-Only" response (grpc-status in the
      # initial HEADERS) and a real trailers response rendered byte-identically — and whether
      # a gateway/CDN/WAF/service-mesh promotes a trailer into a header, or collapses a real
      # trailers response into Trailers-Only, is a first-class gRPC test.
      private def self.note_trailers(trailers : Array(String)?, names : Array(String),
                                     final_seen : Bool) : Array(String)?
        return trailers if !final_seen || names.empty?
        (trailers ||= [] of String).concat(names)
        trailers
      end

      # RFC 9113 §7 error codes, by their spec names — the operator is going to search for
      # the name, not the integer. Shared by GOAWAY (§6.8) and RST_STREAM (§7): the code
      # space is one registry.
      #
      # Keyed by UInt32, the code's wire width. §7 lets a peer send ANY 32-bit value, and the
      # old Int32 keys forced a checked `to_i` that raised OverflowError for a code ≥ 2^31 —
      # which no read-path rescue catches, so the response, race siblings or WebSocket
      # transcript already received were thrown away for "Arithmetic overflow".
      ERROR_CODES = {
        0_u32 => "NO_ERROR", 1_u32 => "PROTOCOL_ERROR", 2_u32 => "INTERNAL_ERROR",
        3_u32 => "FLOW_CONTROL_ERROR", 4_u32 => "SETTINGS_TIMEOUT", 5_u32 => "STREAM_CLOSED",
        6_u32 => "FRAME_SIZE_ERROR", 7_u32 => "REFUSED_STREAM", 8_u32 => "CANCEL",
        9_u32 => "COMPRESSION_ERROR", 10_u32 => "CONNECT_ERROR", 11_u32 => "ENHANCE_YOUR_CALM",
        12_u32 => "INADEQUATE_SECURITY", 13_u32 => "HTTP_1_1_REQUIRED",
      }

      # A §7 error code by its spec name, or its unsigned decimal value when unregistered (never
      # a wrapped negative: that would name a code the peer did not send).
      def self.error_name(code : UInt32) : String
        ERROR_CODES[code]? || "error code #{code}"
      end

      # A GOAWAY payload as a sentence (§6.8: last-stream-id, error code, optional debug data).
      # The code was previously read only as "stop looping", so an origin that told gori
      # exactly what it disliked about gori's own frames — FRAME_SIZE_ERROR, COMPRESSION_ERROR,
      # ENHANCE_YOUR_CALM — was reported as "no h2 response", pointing at the network.
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` reports the peer's own reason with it).
      def self.goaway_reason(frame : Frame::Header) : String
        payload = frame.payload
        return "h2 GOAWAY (no error code)" unless code = goaway_code(frame)
        name = error_name(code)
        # The debug data is the PEER's bytes, and this sentence becomes `Result#error`, which a
        # dozen `gori run` sites and MCP's log print as-is. `scrub` alone left an ESC sequence
        # intact for the operator's terminal, so the controls are badged here, once, at the
        # source (`UnicodeReveal`, the TUI's own rule) — the diagnostic stays readable.
        debug = payload.size > 8 ? String.new(payload[8..]).scrub.strip : ""
        debug = UnicodeReveal.visible(debug) || debug
        debug.empty? ? "h2 GOAWAY #{name}" : "h2 GOAWAY #{name} (#{debug})"
      end

      # A GOAWAY's last-stream-id (§6.8: the highest stream the sender may still act on), or
      # nil when the payload is too short to be a GOAWAY at all.
      # PUBLIC for `H2Race` and `H2WsStream`, which honour it on their own streams.
      def self.goaway_last(frame : Frame::Header) : UInt32?
        return nil if frame.payload.size < 8
        IO::ByteFormat::BigEndian.decode(UInt32, frame.payload[0, 4]) & 0x7fffffff_u32
      end

      # Does this GOAWAY still cover `stream_id`, i.e. will the origin finish answering it? Only
      # a graceful (NO_ERROR) one: an error GOAWAY's sender closes the connection (§5.4.1), so
      # writing on or waiting for an answer that will not come only trades its reason for a
      # stall or a write error that drops the frames already read.
      def self.goaway_covers?(frame : Frame::Header, stream_id : UInt32) : Bool
        return false unless (last = goaway_last(frame)) && goaway_code(frame) == 0
        stream_id <= last
      end

      # A GOAWAY's error code, or nil when the payload is too short to carry one.
      def self.goaway_code(frame : Frame::Header) : UInt32?
        return nil if frame.payload.size < 8
        IO::ByteFormat::BigEndian.decode(UInt32, frame.payload[4, 4])
      end

      # A RST_STREAM payload as a sentence (§6.4: a single 4-octet error code). The sibling
      # of `goaway_reason`, one `case` arm away and written for the same reason: the code
      # names WHY the stream died, and REFUSED_STREAM (§8.7) is not a failure at all but an
      # instruction to retry on a new connection.
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` reports the peer's own reason with it).
      def self.rst_reason(frame : Frame::Header) : String
        return "h2 RST_STREAM on stream #{frame.stream_id} (no error code)" unless code = rst_code(frame)
        "h2 RST_STREAM #{error_name(code)} on stream #{frame.stream_id}"
      end

      # A RST_STREAM's error code, or nil when the payload is too short to carry one.
      def self.rst_code(frame : Frame::Header) : UInt32?
        return nil if frame.payload.size < 4
        IO::ByteFormat::BigEndian.decode(UInt32, frame.payload[0, 4])
      end

      # Decode a completed header block, splitting the pseudo-headers off the regular fields.
      # Returns THIS BLOCK's own `:status` (nil when it carried none), the REGULAR field names
      # it contributed — so the caller can tell a trailing block's fields from the response
      # head's (see `note_trailers`) — and the names of every pseudo-header in it, which
      # RFC 9113 §8.1 forbids in a trailer section.
      #
      # Both halves of "the block's own, first one only" are load-bearing, and each used to be
      # a way for a header block to report a status the response never had:
      #
      #   * folding the value into the RUNNING status let a trailing block replace the final
      #     response's — see `merge_block` shape 5;
      #   * taking the LAST `:status` within one block disagreed with the capture projection,
      #     which reads the first (`HeadCodec.pseudo` is a `find`). §8.3 makes a duplicated
      #     pseudo-header malformed either way, so neither reading is "right" — but gori
      #     answering 200 in History and 500 in the Repeater for one wire is a bug on its own.
      private def self.absorb(buf : IO::Memory, decoder : HPACK::Decoder,
                              headers : Array({String, String}),
                              budget : FieldBudget) : {Int32?, Array(String), Array(String)}
        names = [] of String
        pseudo = [] of String
        status = nil.as(Int32?)
        seen_status = false
        decoder.decode(buf.to_slice).each do |(name, value)|
          budget.charge(name, value)
          if name.starts_with?(':')
            pseudo << name
            if name == ":status" && !seen_status
              seen_status = true
              status = value.to_i?
            end
          else
            headers << {name, value}
            names << name
          end
        end
        buf.clear
        {status, names, pseudo}
      end

      # An interim (informational) response: its header fields precede — and are not part
      # of — the final response (RFC 9110 §15.2), so they're dropped, not merged.
      private def self.interim?(status : Int32) : Bool
        100 <= status < 200
      end

      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` answers SETTINGS/PING with it).
      def self.ack(io : IO, type : Frame::Type, payload : Bytes) : Nil
        io.write(Frame::Header.new(type.value, Frame::ACK, 0_u32, payload).to_bytes)
        io.flush
      end

      # The same ACK, for the two loops that may already be holding a decoded response.
      #
      # `pump_once` and `read_response` both WRITE while they read — a SETTINGS or PING from
      # the peer is answered on the spot — and that write meets exactly the wire events the
      # frame reads above rescue: a reset socket answers it with `IO::Error`, and on `https`
      # (where `io` is an `OpenSSL::SSL::Socket`) with `OpenSSL::SSL::Error`, which is not an
      # `IO::Error`. Raising there unwinds `read_response` — or `pump_once` → `write_data` →
      # `write_request`, before `read_response` can drain `flow.pending` — into `send`'s
      # blanket rescue, which throws away a status + headers + body that plainly arrived. So a
      # failed ACK is swallowed for the same reason `window_update` swallows one: the peer is
      # gone, acknowledging a frame changes nothing, and the next `Frame.read` sees the dead
      # socket and ends the loop with the response intact (and `carry_over` retires the
      # connection on `!clean_eos`). `H2WsStream` keeps the raising `ack`: it has no decoded
      # response to lose, and its handshake wants the failure.
      private def self.ack_soft(io : IO, type : Frame::Type, payload : Bytes) : Nil
        ack(io, type, payload)
      rescue
      end

      # WINDOW_UPDATE crediting `increment` bytes back to `stream_id` (0 = connection-
      # level). The reserved high bit stays clear (increment is a small frame size).
      # PUBLIC for `H2WsStream` — see `SendFlow` (`H2WsStream` replenishes the receive window with it).
      def self.window_update(io : IO, stream_id : UInt32, increment : Int32) : Nil
        return if increment <= 0
        io.write(window_update_frame(stream_id, increment))
        io.flush
      rescue
        # The origin may have already closed (e.g. a truncated response) — crediting a
        # window we no longer need is moot; the next Frame.read sees the EOF and ends
        # the loop. Don't let a dead-socket write fail an otherwise-usable response.
      end

      # One DATA frame's credit: the connection's, then the stream's unless `stream_id` is nil,
      # in ONE write. As two writes they were two syscalls (two TLS records) per DATA frame,
      # 20.7% of the main thread on a 256 KB h2c sweep. Same frames, same order.
      private def self.credit(io : IO, stream_id : UInt32?, increment : Int32) : Nil
        return if increment <= 0
        frames = window_update_frame(0_u32, increment)
        if stream_id
          one = frames.size
          frames = Bytes.new(one * 2).tap do |both|
            frames.copy_to(both)
            window_update_frame(stream_id, increment).copy_to(both + one)
          end
        end
        io.write(frames)
        io.flush
      rescue
        # As in `window_update`: a dead socket is the next read's news, not this response's.
      end

      private def self.window_update_frame(stream_id : UInt32, increment : Int32) : Bytes
        payload = Bytes.new(4)
        IO::ByteFormat::BigEndian.encode(increment.to_u32, payload)
        Frame::Header.new(Frame::Type::WindowUpdate.value, 0_u8, stream_id, payload).to_bytes
      end

      # The h1-form head text an operator typed, as the h2 fields that go on the wire.
      #
      # gori has TWO h2 request encoders and they used to disagree. The proxy's intercept-edit
      # path (`HeadCodec.parse_request` → `append_regular`) forwards `transfer-engineering`-class
      # connection headers, trailing-space values and duplicates; this one — which EVERY scripted
      # surface uses (repeater, fuzz, miner, active probe, discover, MCP) — dropped them. So the
      # h2.TE / h2.CL downgrade desync, the single most important h2 test there is, was
      # expressible only by hand-editing a live intercepted request in the TUI, and gori reported
      # the resulting `200` as though the header had been sent.
      #
      # This side now converges on the capable one: `HeadCodec.request_line` and
      # `HeadCodec.header_lines` ARE the rules, and the field list is passed through. What is
      # left is only what h2 has no representation for at all (`reject_uncarriable`), and that
      # refuses loudly.
      #
      # `preserve_field_case` is the one remaining normalization, and it is opt-out rather than
      # gone because the h1 text is BOTH a wire format and the paste buffer: a request copied
      # from Burp or curl is conventionally title-cased, and h2 requires lowercase (§8.2.1), so
      # sending `Content-Type` verbatim would RST the stream of every ordinary send. A surface
      # turns it on where the operator has said the bytes ARE the message (`--verbatim`, MCP
      # `verbatim:true`), because then an uppercase name is the conformance probe.
      #
      # `reframe_grpc` recomputes the body's 5-byte gRPC length prefix (`Grpc.reframe_body`).
      # OFF by default and on no other terms: P7 says a prefix a hand edit left stale is the
      # operator's bytes, so gori reports it and does not repair it. The opt-in lands HERE, in
      # the fields/body split, rather than one layer up, because `encoded_request` — the
      # projection MCP's `effective_request` and `run show --format raw` report the wire
      # through — parses the identical request, so the bytes shown stay the bytes sent.
      # Where the text head ends. `Env.split_head_body`'s rule for a bare-LF request — a
      # CRLFCRLF-only scan read its body as header lines and sent no DATA — but only when the
      # head is not CRLF-framed: in a CRLF head an earlier `\n\n` / `\n\r\n` is a payload's
      # bare LF at the end of a header VALUE (a fuzz `x\n`). That is refused: HTTP/2 has no
      # encoding for it, ending the head there would send the headers below as DATA, and reading
      # on to the CRLFCRLF dropped the LF silently — while the slot overlay, which splits at the
      # shared boundary, put its header above the request's own and both went out.
      private def self.h2_split(request : Bytes) : {Bytes, Bytes?}
        sep = Gori::Env.head_body_separator(request)
        return Gori::Env.split_head_body(request) unless sep && sep[1] != 4
        crlf = AsciiBytes.index(request, "\r\n".to_slice)
        return Gori::Env.split_head_body(request) unless crlf && crlf < sep[0]
        raise Gori::Error.new("cannot send over h2: a header value ends in a bare LF, which request " \
                              "text cannot carry over HTTP/2 (RFC 9113 §8.2.1). #{FIELD_LIST_HINT}")
      end

      def self.parse_request(request : Bytes, scheme : String, host : String,
                             port : Int32, preserve_field_case : Bool = false,
                             reframe_grpc : Bool = false) : {Array({String, String}), Bytes?}
        head_bytes, body = h2_split(request)
        # At most ONE trailing CR — the line terminator's. `rstrip` ate every one, so
        # `X: v\r\r\n` went out as `x: v` while a mid-value CR is refused below; a CR that is
        # part of the value is refused the same way wherever it sits.
        lines = String.new(head_bytes).split('\n').map(&.chomp('\r'))
        line = lines[0]? || "GET / HTTP/2"
        method, path = HeadCodec.request_pseudo(line)

        # An explicit `Host:` header maps to `:authority` (RFC 9113 §8.3.1 — h2 has no
        # Host field). Honor its value so editing the request's host (a vhost /
        # host-header-confusion probe, in the TUI editor, MCP `headers`, or `gori run
        # repeater -H "Host: …"`) actually reaches the wire — matching the h1 engine, which
        # sends the edited Host verbatim. Without this the edited Host was silently
        # dropped and `:authority` always came from the dialed target. The connection
        # target is unchanged: you still connect to `host`, but can CLAIM a different
        # authority. Falls back to the dialed host when no Host line is present.
        #
        # The FIRST `Host:` becomes `:authority`; every SUBSEQUENT one is carried as a
        # regular `host` field. `authority_override` used to be a single slot each line
        # overwrote, so `Host: first` + `Host: second` went out as one `:authority: second`
        # and the first vanished with no notice — a duplicate `Host:` is a standard
        # host-header-confusion / cache-poisoning / h2-downgrade-desync probe, and h1 puts
        # both lines on the wire for the identical bytes. Carrying rather than refusing is
        # deliberate: the text path is what an ordinary tab, the Fuzzer and Probe send, so a
        # refusal would take the probe away from them, and `:authority` alongside an explicit `host` is legal to emit
        # (it is the very shape `HeadCodec.resolve_authority` preserves in the other
        # direction) — and it is what a host-confusion probe wants on the wire.
        authority_override = nil
        protocol = nil
        regular = [] of {String, String}
        lines[1..]?.try &.each do |field_line|
          next if field_line.empty?
          # Under `preserve_field_case` the name keeps its whitespace too (`X-A : v`, a
          # `Transfer-Encoding : chunked` obfuscation probe): the operator said the bytes ARE the
          # message, exactly as an uppercase name is kept. The default path trims it with the
          # case fold — it is the paste-buffer normalization, not a probe.
          pair = HeadCodec.header_field(field_line, trim_name: !preserve_field_case)
          raise Gori::Error.new(unencodable_line(field_line)) unless pair
          raw_name, value = pair
          # `X-Gori-Protocol` back to `:protocol` — the inverse of `HeadCodec.synth_request`,
          # which writes that marker because the pseudo-header has nowhere else to go in an h1
          # head. Without the fold a captured RFC 8441 extended CONNECT replayed as an ordinary
          # h2 request carrying gori's own diagnostic line as a REGULAR field, while the one
          # pseudo-header that makes the stream a WebSocket never reached the wire — so the
          # socket could not be re-opened and the marker leaked into the target's logs.
          #
          # ONE occurrence, like `Host:`/`:authority` beside it: the synthesizer writes at most
          # one, so a second is an operator's own field and stays a regular one, where they can
          # see it. `reserved_marker?` renames a PEER field of this name on the way in, so the
          # line being folded here is gori's own by construction.
          if raw_name.compare(HeadCodec::PROTOCOL_MARKER, case_insensitive: true) == 0 && protocol.nil?
            protocol = value
            next
          end
          if raw_name.compare("host", case_insensitive: true) == 0 && authority_override.nil?
            # An EMPTY `Host:` maps to an empty `:authority`, not to the dial target: the
            # operator asked for a request with no authority (the missing-authority probe),
            # and quietly substituting gori's own connection target answered a question they
            # did not ask.
            authority_override = value
            next
          end
          regular << {preserve_field_case ? raw_name : ascii_downcase(raw_name), value}
        end

        headers = [{":method", method}, {":path", path}, {":scheme", scheme},
                   {":authority", authority_override || Gori::Url.authority(scheme, host, port)}]
        # RFC 8441 §4: `:protocol` is a pseudo-header, so it belongs in this block and never
        # among the regular fields (§8.3 requires every pseudo to precede them).
        protocol.try { |p| headers << {":protocol", p} }
        headers.concat(regular)
        headers.each { |(n, v)| reject_uncarriable(n, v) }
        body = reframed_grpc(regular, body) if reframe_grpc && body
        {headers, body}
      end

      # The body with its gRPC length prefix recomputed, or the body untouched. Reads the
      # declared content-type off the fields this parse just produced rather than re-scanning
      # the head: `Grpc.reframe_body` answers "not gRPC" and "grpc-web-TEXT" itself, and
      # `Grpc.reframe` answers "nothing is stale" and "this is streaming, so there is no
      # unambiguous repair" — every one of which leaves the operator's bytes alone.
      private def self.reframed_grpc(regular : Array({String, String}), body : Bytes) : Bytes
        ct = regular.find { |(n, _)| n.compare("content-type", case_insensitive: true) == 0 }
        return body unless ct
        Proxy::H2::Grpc.reframe_body(ct[1], body) || body
      end

      # Where bytes the head text cannot carry over HTTP/2 can go. No `h2` or `HTTP/2` in it:
      # `H3Engine.h3_words` rewrites both, and no HTTP/3 surface has a name of its own.
      private FIELD_LIST_HINT = "Send it from the Repeater as an exact field list, or over HTTP/1.1."

      # Why a head line has no h2 form.
      #
      # A non-empty line that is not a header field means this text has no faithful h2 form,
      # and skipping it SILENTLY sent a different request than the operator wrote. It is what
      # a payload carrying a bare LF produces: `x-fuzz: be\naf` splits here, the `af` tail lands
      # on a line with no colon, and the field went out as `x-fuzz: be` while the Fuzzer
      # labelled the result row with the whole `be\naf` payload — a status measured against a
      # request gori never sent. h1 carries those bytes verbatim (P7, malformed input IS the
      # payload); h2 has no encoding for them, so the honest answer is to refuse and say so,
      # exactly as `HeadCodec.h1_faithful?` refuses the same shape on the rewrite path. A CRLF
      # that yields two WELL-FORMED fields is left alone deliberately: that is indistinguishable
      # from the operator typing two headers, and h1 puts two headers on the wire for it too.
      #
      # Two shapes get here and they need different sentences. The old message blamed a CR, LF
      # or NUL for both — so an operator who typed `:scheme: http` (`colon == 0`, a pseudo-header
      # this encoder derives rather than reads) was sent hunting for an invisible control byte
      # in a line that had none.
      private def self.unencodable_line(line : String) : String
        if line.starts_with?(':')
          "cannot send over h2: #{line.inspect} looks like a pseudo-header. gori derives " \
          ":method, :path, :scheme and :authority from the request line and the dialed target " \
          "— they cannot be set from the head text. An exact field list, from the Repeater, sets them."
        else
          "cannot send over h2: #{line.inspect} is not a header field. A bare CR or LF inside " \
          "a header value splits it into a line with no name, which request text cannot carry " \
          "over HTTP/2 (RFC 9113 §8.2.1). #{FIELD_LIST_HINT}"
        end
      end

      # The h1-text projection of the fields this engine WILL encode — the same projection
      # `Proxy::H2::Assembler` stores for a captured h2 flow, so a repeater send and a proxied
      # request render identically in History.
      #
      # It exists because every report of "the request actually put on the wire" was derived
      # from the operator's TEXT, which on the h2 path is only an input: the encoder resolves
      # `:path` from the request line, folds `Host:` into `:authority` and lowercases names.
      # MCP's `effective_request` therefore described a request to `/mcp-noversion` carrying
      # `Transfer-Encoding` when `GET /` had gone out, and `run show --format raw` printed the
      # same bytes back. Lossy in the way the capture projection is documented to be lossy
      # (`:scheme` and a duplicate pseudo-header have nowhere to go, `head_codec.cr:24-32`),
      # but it is the fields, not the source text.
      def self.encoded_request(request : Bytes, *, scheme : String, host : String, port : Int32,
                               preserve_field_case : Bool = false,
                               reframe_grpc : Bool = false) : Bytes
        fields, body = parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
        # `protocol:` so the RFC 8441 marker line the parse just consumed comes back — this is
        # the projection of the fields that WILL be encoded, and a `:protocol` dropped here
        # would report an ordinary CONNECT tunnel for a request opening a WebSocket.
        # `authority_line:` so `:authority` is always the FIRST `Host:` line, the one
        # `parse_request` reads back into it: the capture projection drops it beside an
        # explicit `host` field and when empty, so a recorded duplicate-Host or empty-Host
        # send replayed as `:authority <second host>` or the dial target.
        head = HeadCodec.synth_request(fields, HeadCodec.pseudo(fields, ":authority") || "",
          protocol: HeadCodec.pseudo(fields, ":protocol"), authority_line: true)
        return head unless body && !body.empty?
        joined = Bytes.new(head.size + body.size)
        head.copy_to(joined)
        body.copy_to(joined + head.size)
        joined
      end

      # The FAITHFUL text view of a field-native request — every field in the order it will be
      # encoded, PSEUDO-HEADERS INCLUDED, so a duplicate `:method`, a `:scheme` that disagrees
      # with the connection, `:protocol`, an unknown pseudo and a leading-space value all SHOW.
      #
      # This is where "report before capability" is paid: `synth_request`/`encoded_request`
      # project the fields onto an h1 head, and that projection is the very thing a field-native
      # request defeats — `:scheme` and every duplicate pseudo vanish (F11), so a new shape
      # would land INVISIBLE in `run show` and MCP `effective_request` (the F5 failure again).
      # The pseudo-explicit dump is the same "raw frames are the truth, the projection is a
      # view" split `Assembler` draws (P7): a RICHER view for the surfaces that report the wire,
      # never a wire format itself — the wire is the HPACK block `write_request` encodes from
      # the identical array. It is deliberately NOT a valid HTTP/1.1 head (a duplicate `:method`
      # has no request line that could hold it); a consumer that needs method/target reads them
      # off the fields with `HeadCodec.pseudo`, not by parsing this text.
      def self.field_dump(fields : Array({String, String}), body : Bytes?) : Bytes
        head = String.build do |io|
          fields.each { |(n, v)| io << n << ": " << v << "\r\n" }
          io << "\r\n"
        end.to_slice
        return head unless body && !body.empty?
        joined = Bytes.new(head.size + body.size)
        head.copy_to(joined)
        body.copy_to(joined + head.size)
        joined
      end

      # A synthetic `METHOD PATH HTTP/2` head for the SCOPE / extract path only. The Sandbox
      # gate and the binding-extract subject key off a request line (`Outbound.request_target`
      # reads the path token), and a field-native send has no head text — so one is derived
      # from the first `:method`/`:path`, the fields a conformant receiver routes on. Never put
      # on the wire; the HPACK block is.
      def self.field_scope_line(fields : Array({String, String})) : Bytes
        method, path = scope_tokens(fields)
        "#{method} #{path} HTTP/2\r\n\r\n".to_slice
      end

      # `:method` and `:path` as ONE token each. The gate reads the second whitespace-separated
      # token as the path, so a `:method` of `GET /allowed` had it judge `/allowed` while the
      # stream carried another `:path`, and an empty one had it judge `HTTP/2`.
      def self.scope_tokens(fields : Array({String, String})) : {String, String}
        method = (HeadCodec.pseudo(fields, ":method") || "GET").split.join('_')
        path = (HeadCodec.pseudo(fields, ":path") || "/").split.first? || "/"
        {method.presence || "GET", path}
      end

      # RFC 9113 §8.2.1: a field name or value may carry no CR, LF or NUL. The split
      # above only removes the line terminator's CR, so a lone CR mid-value survived the split and went
      # out raw, and a NUL was never looked at — both producing a field a conformant peer must
      # treat as malformed, with no notice to the operator and the Fuzzer still labelling the
      # row with the payload it believed it sent. Refusing here keeps the h1/h2 divergence
      # visible instead of silent; the h1 engine is unchanged and still sends them byte-exact.
      # Lower-case ONLY ASCII A–Z, leaving every other byte (a non-UTF-8 byte included)
      # byte-exact. `String#downcase` on a field name carrying an invalid UTF-8 byte emits
      # U+FFFD for it, silently altering the operator's bytes on the h2 path (P7) — while an
      # h2 field name is an RFC 9113 §8.2.1 token h2 requires lower-cased, and only ASCII
      # letters have a case, so a byte scan folds exactly what must fold and nothing else.
      # `preserve_field_case` skips even this; the non-UTF-8 hazard was in the DEFAULT fold.
      private def self.ascii_downcase(s : String) : String
        bytes = s.to_slice
        return s unless bytes.any? { |b| 0x41_u8 <= b <= 0x5A_u8 }
        folded = Bytes.new(bytes.size) { |i| (0x41_u8 <= (b = bytes[i]) <= 0x5A_u8) ? b + 0x20_u8 : b }
        String.new(folded)
      end

      private def self.reject_uncarriable(name : String, value : String) : Nil
        {name, value}.each do |s|
          next unless s.each_char.any? { |c| c == '\r' || c == '\n' || c == '\0' }
          raise Gori::Error.new(
            "cannot send over h2: #{name.inspect} carries a CR, LF or NUL, which request text " \
            "cannot carry over HTTP/2 (RFC 9113 §8.2.1). #{FIELD_LIST_HINT}")
        end
      end

      # PUBLIC for `H2WsStream` — see `SendFlow` (the same frame carries the same
      # padding/priority prefix whichever loop reads it, and two strippers is one
      # off-by-one away from a desynced HPACK table).
      def self.header_block(frame : Frame::Header) : Bytes
        payload = frame.payload
        offset = 0
        pad = 0
        if frame.padded?
          return Bytes.empty if payload.empty?
          pad = payload[0].to_i
          offset = 1
        end
        offset += 5 if frame.priority?
        finish = payload.size - pad
        finish <= offset ? Bytes.empty : payload[offset...finish]
      end

      # A PUSH_PROMISE's header block fragment (RFC 9113 §6.6): the payload past its optional
      # pad length and the 4-byte promised stream id, padding dropped. No priority field.
      def self.push_promise_block(frame : Frame::Header) : Bytes
        payload = frame.payload
        offset = 0
        pad = 0
        if frame.padded?
          return Bytes.empty if payload.empty?
          pad = payload[0].to_i
          offset = 1
        end
        offset += 4
        finish = payload.size - pad
        finish <= offset ? Bytes.empty : payload[offset...finish]
      end

      # PUBLIC for `H2WsStream` — see `SendFlow` (the same frame carries the same
      # padding/priority prefix whichever loop reads it, and two strippers is one
      # off-by-one away from a desynced HPACK table).
      def self.data_block(frame : Frame::Header) : Bytes
        return frame.payload unless frame.padded?
        return Bytes.empty if frame.payload.empty?
        pad = frame.payload[0].to_i
        finish = frame.payload.size - pad
        finish <= 1 ? Bytes.empty : frame.payload[1...finish]
      end

      # The response head, through the SAME projection the capture path uses.
      #
      # This used to be a local `String.build` that concatenated the final and the trailing
      # header blocks with no record of which arrived where — so `HeadCodec`'s
      # `X-Gori-Trailers` marker, which `Assembler` has emitted on every captured h2 flow,
      # never reached the Repeater. Reusing `synth_response` is the point of `HeadCodec`
      # existing: the repeater projection and the capture projection now cannot drift, and
      # the CR/LF escaping that used to live here as `visualize_field` is `line_safe`'s job,
      # which additionally disambiguates a literal backslash from an injected one.
      private def self.synth_head(reply : Reply) : Bytes
        fields = [{":status", reply.status.to_s}]
        fields.concat(reply.headers)
        HeadCodec.synth_response(fields, reply.trailers)
      end

      private def self.failure(message : String, started : Time::Instant) : Result
        Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started), message)
      end

      # Why an h2 send has no connection.
      #
      # This used to build ONE sentence out of `scheme`/`verify` alone — "host unreachable, the
      # origin doesn't offer HTTP/2 via ALPN, or its TLS certificate failed verification" — for
      # four failures with four different fixes (firewall/DNS, add the private CA, "this port is
      # not TLS", "this origin has no h2"), while the same operator one `^V` away got the h1
      # engine's named refusals for three of them. `open` discarded the dialer's `DialError`
      # before this could ask, so the collapse was structural, not a wording slip.
      #
      # The three transport failures are `Repeater::Engine.connect_error`'s to word, verbatim:
      # they are not h2 problems at all — a refused TCP connect and an untrusted certificate
      # fail identically whatever runs on top — and ONE function is what stops an h1 tab and an
      # h2 tab ever again disagreeing about the same origin. It is also where the dialer's
      # `detail` (an upstream proxy's own refusal) is already honoured, so that reaches h2 too.
      #
      # The fourth is h2's own, and it is the only one of the four gori can state without
      # hedging: the handshake COMPLETED and the origin named the protocol it picked. It is
      # also the case an operator hits constantly against a lab or legacy origin, and it was
      # buried third in a list of three guesses.
      private def self.connect_error(scheme : String, host : String, port : Int32, verify : Bool,
                                     failure : DialFailure? = nil) : String
        if alpn = failure.try(&.alpn)
          # gori offers `h2` and nothing else, so an origin that speaks only HTTP/1.1 has no
          # overlap to select and the negotiated protocol comes back EMPTY — that, not a
          # counter-offer, is what the common case actually looks like on the wire. The
          # non-empty branch is for an origin that selects a protocol gori never offered,
          # which is itself worth naming rather than folding into "no h2".
          picked = alpn.empty? ? "did not accept `h2` over ALPN (the only protocol gori offered)" : "selected ALPN `#{alpn}`, which gori did not offer"
          return "h2 not negotiated: #{host}:#{port} — the origin completed the TLS handshake " \
                 "but #{picked}, so it does not speak HTTP/2 here; send this request as " \
                 "HTTP/1.1 instead, or use h2c (http://) if the origin takes prior-knowledge h2"
        end
        Engine.connect_error(scheme, host, port, verify, failure.try(&.dial_error))
      end
    end
  end
end
