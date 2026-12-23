require "./frame"
require "./hpack"
require "./head_codec"
require "./ws_capture"
require "../codec/body"
require "../upstream"
require "../sink"
require "../live_capture"
require "../page_hook"
require "../../flow_mapper"
require "../../sse"
require "../../store/models"

module Gori::Proxy::H2
  # Turns the raw frame stream of one h2 connection into the decoded projection:
  # it assembles HEADERS(+CONTINUATION) and DATA per stream, decodes headers via
  # HPACK, and emits a `flows` row per request/response exchange (so h2 traffic
  # lands in History/QL/Repeater next to h1). The raw frame log remains the truth
  # (P7); this is the derived, human-readable view.
  #
  # One Assembler per connection. Its two HPACK decoders are direction-scoped
  # (each endpoint keeps its own table). Both relay pump fibers call `feed`, so a
  # Mutex serializes the shared stream map — the latency-critical raw forwarding
  # already happened before we are called, so this never delays a peer.
  #
  # v1 scope: a flow is emitted when the REQUEST half-closes (END_STREAM). Long
  # client-streaming / bidi requests therefore surface only once the client ends
  # its half — acceptable for now (the raw frames are always captured live).
  class Assembler
    # A header block the CALLER already decoded. The rewrite path (`HeadRewrite`, #492
    # step 2) has to decode before it can forward, and the decoder that tracks the
    # SENDER's encoder is the one in here — a second decoder on the same direction is a
    # second dynamic table and is wrong the first time the peer uses an index. So it
    # decodes through `decode_head_block` and hands the RESULT back here.
    #
    # Passing this is MANDATORY for such a caller: a stateful HPACK decoder run twice over
    # one block is desynced from the sender for the rest of the connection. `fields` nil
    # means that decode FAILED, so the projection is dropped exactly as `feed`'s own rescue
    # does — and, again, without decoding the block a second time.
    record HeadBlock, fields : Array({String, String})?

    # Cap on one stream's accumulated HEADERS(+CONTINUATION) block, so a peer that
    # never sends END_HEADERS can't grow header_buf without bound.
    MAX_HEADER_BLOCK = 1 << 20 # 1 MiB

    # Ceiling on concurrently-tracked streams per connection. Streams are dropped on
    # RST or completion, but a never-END_STREAM (SSE/long-poll/bidi or a hostile
    # flood of fresh stream ids) would otherwise grow @streams unboundedly, each
    # holding up to two capped bodies. At the cap we refuse to track NEW streams
    # (the raw frame log stays the truth, P7) rather than evict in-flight ones.
    MAX_LIVE_STREAMS = 1024

    private class Side
      getter header_buf = IO::Memory.new
      # DATA frames accumulate here, capped (like h1) so a huge streamed body
      # can't grow per-connection memory without bound. Raw frames stay the truth.
      # A `LiveCapture` once the response head says event-stream (see `arm_live_capture`).
      property body : Codec::CaptureBuffer = Codec::CaptureBuffer.new(Settings.capture_max)
      property headers : Array({String, String})? = nil
      # Cumulative decoded-header bytesize across all merged blocks on this side, so a
      # flood of repeated non-status HEADERS blocks (fake trailers, never END_STREAM)
      # can't grow `headers` without bound. Per-block caps (MAX_HEADER_BLOCK, HPACK
      # MAX_HEADER_LIST) only bound ONE block; this bounds the accumulation.
      property header_bytes = 0
      # A block on this side carried more header list than `Codec::Http1::MAX_HEAD_BYTES`, so
      # `fit_head` kept only the fields that fit; the flow says so (`note_head_truncated`).
      property? head_truncated = false
      property? ended = false
      # True between a HEADERS without END_HEADERS and the CONTINUATION that ends the block.
      # A CONTINUATION is only legal while this holds (RFC 9113 §6.10); one arriving otherwise
      # is a protocol violation a hostile peer uses to fabricate or erase a flow, so it is
      # dropped (#409).
      property? awaiting_continuation = false

      # END_STREAM is set on HEADERS even when CONTINUATION frames still carry
      # part of the block (RFC 9113 §6.2). Trailers such as grpc-status only
      # reach the stored head once END_HEADERS arrives.
      def complete? : Bool
        ended? && !awaiting_continuation?
      end

      # Names of the fields that arrived in a TRAILING HEADERS block. `finish_header_block`
      # merges trailers into `headers` (that merge is what makes grpc-status reachable), and
      # after it nothing distinguished a trailer from a real response header. Recorded here
      # so the stored head can say which is which — see HeadCodec::TRAILER_MARKER.
      #
      # All four trailer collections below stay nil until a trailing block names something:
      # almost no exchange has one, and building them eagerly cost two Arrays and two Sets per
      # side of every stream.
      getter trailer_names : Array(String)? = nil
      # Membership index for `trailer_names`, which stays an ordered Array because
      # `HeadCodec::TRAILER_MARKER` joins the names in arrival order. Deduping with
      # `Array#includes?` is a linear scan, so one legal 1 MiB trailer block (~174k
      # distinct names under the cumulative cap `finish_header_block` then applied, the
      # 16 MiB MAX_HEADER_LIST) cost O(N^2) String compares — ~40s of uninterruptible
      # CPU inside `@mutex`, which on Crystal's single-threaded scheduler freezes the
      # TUI, every other connection and the Store writer fiber (P6).
      @trailer_seen : Set(String)? = nil
      # Pseudo-header names a TRAILING block carried, which RFC 9113 §8.1 forbids in a trailer
      # section. Kept apart from `trailer_names` rather than filed with it: the marker's
      # contract is "look these names up in the head above", and `synth_response` /
      # `synth_request` never emit a pseudo-header as a field — so a `:status` listed there was
      # a dangling reference, pointing at a name no surface can show. It is a finding, not a
      # trailer, so it goes to the flow's `advisory` (see `note_trailer_pseudo`). Same
      # Array + Set pair as above, for the same O(N^2) reason.
      getter trailer_pseudo : Array(String)? = nil
      @trailer_pseudo_seen : Set(String)? = nil
      # The status of an INTERIM header block that arrived after the final response — the one
      # §8.1 violation that has a name of its own (RFC 9110 §15.2: a 1xx precedes the final
      # response, it is not one). Kept apart from `trailer_pseudo` so the advisory can name the
      # event the way `Repeater::H2Engine`'s `late_interim` clause does: one wire fact, one
      # sentence, whichever surface the operator is reading.
      property trailer_interim : Int32? = nil
      # The interim (1xx) heads a later final status block REPLACED, in arrival order — the
      # h1 path's `skip_interim_responses` record, for the extra HEADERS an h2 origin sends a
      # 103 in. Response side only; nil on almost every stream. See `Store::Interims`.
      property interims : Store::Interims? = nil
      # More interims arrived than `record_interim` counts (`Interims::MAX_RUN`); the flow says so.
      property? interim_overflow = false

      # File a regular field name from a trailing block, once per name.
      def add_trailer_name(name : String) : Nil
        seen = @trailer_seen ||= Set(String).new
        (@trailer_names ||= [] of String) << name if seen.add?(name)
      end

      # File a pseudo-header name from a trailing block, once per name.
      def add_trailer_pseudo(name : String) : Nil
        seen = @trailer_pseudo_seen ||= Set(String).new
        (@trailer_pseudo ||= [] of String) << name if seen.add?(name)
      end

      # Forget every trailer record: the head they were filed against was replaced.
      def clear_trailers : Nil
        @trailer_names = nil
        @trailer_seen = nil
        @trailer_pseudo = nil
        @trailer_pseudo_seen = nil
        @trailer_interim = nil
      end
    end

    private class Stream
      getter req = Side.new
      getter resp = Side.new
      # The request row's id, read off `@flow_id_future` the first time something needs it.
      # `emit_request` queues the insert and the pump goes on reading frames, other streams'
      # included: waiting for each commit serialized a whole connection's capture behind the
      # writer. What needs the id (the response update, a hold, an extract) comes a round trip
      # later, when the row has long been committed.
      @flow_id : Int64? = nil
      @flow_id_future : Channel(Int64)? = nil

      def flow_id : Int64?
        if future = @flow_id_future
          @flow_id_future = nil
          @flow_id = future.receive
        end
        @flow_id
      end

      def flow_id_future=(@flow_id_future : Channel(Int64)) : Nil
      end

      # Whether `emit_request` projected this stream's request, without waiting for its id.
      def request_emitted? : Bool
        !(@flow_id.nil? && @flow_id_future.nil?)
      end

      property? response_finalized = false

      # Authority recorded before the request head is forwarded, so a response rewrite cannot
      # race the assembler's later projection.
      property request_authority : String? = nil
      # Monotonic timing for the response's ttfb/duration. h1 records these in
      # client_conn; without them every h2 flow shows a null latency in History /
      # QL / `gori run` JSON (and most HTTPS traffic negotiates h2). `started_at`
      # is stamped when the stream is first seen; `resp_first_at` on the first
      # response HEADERS/DATA frame (time-to-first-byte).
      getter started_at : Time::Instant = Time.instant
      # Wall-clock capture time for THIS stream. A persistent h2 connection carries many
      # requests over its lifetime (the common case: gori advertises h2 to the client
      # whenever the origin offers it), so this must be stamped per-stream, not inherited
      # from the connection's own open time — the same mistake `started_at` above avoids.
      getter created_at : Int64 = (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
      property resp_first_at : Time::Instant? = nil
      # Some gates project a held, refused or stubbed request without sending its head.
      property? request_relayed = false
      # The stream whose PUSH_PROMISE invented this request, when the client never sent it.
      # A pushed flow was indistinguishable in History / QL / the Sitemap from one the client
      # made — the origin authoring rows in an operator's evidence — so the projection says so
      # (`HeadCodec::PUSHED_MARKER`, plus the `advisory` below, which is the half a reader who
      # is NOT looking at the head text can see).
      property pushed_by : UInt32? = nil
      # What gori has to say about this exchange that its bytes cannot — see
      # `Store::FlowRow#advisory`. Accumulated here rather than passed straight through
      # because the producers run at different moments (a request-direction advisory before
      # `emit_request`, a response-direction one before `emit_response`) and the stream is
      # the only thing that spans both.
      #
      # nil until the first one: almost every exchange has none.
      @advisories : Array(String)? = nil
      # The request as held at Intercept, when the operator edited it before release (#1378).
      # nil on every stream nobody edited. See `Store::CapturedRequest#intercept_original`.
      property intercept_original : Bytes? = nil
      # The response's twin (V54). See `Store::CapturedResponse#intercept_original`.
      property resp_intercept_original : Bytes? = nil
      # The edited hold covered the head only (`StreamGate::Slot#holds_body?` false): its DATA went
      # past the gate untouched, so the original's body is the captured one, joined at emit time.
      # Not set for a head that ended the stream, whose edit may ADD a body the original lacks.
      property? intercept_head_only = false
      property? resp_intercept_head_only = false
      # What Match&Replace changed on each side's head (#1589), nil on every stream no rule
      # changed. See `Store::Rewrite`.
      property req_rewrite : Store::Rewrite? = nil
      property resp_rewrite : Store::Rewrite? = nil
      # The WebSocket transcript of an RFC 8441 extended CONNECT stream (#733), or nil for
      # every other stream — which is all of them on an ordinary connection.
      property ws : WsCapture? = nil
      # Any recognized WebSocket extended CONNECT, including one past the transcript cap.
      # Separate from ws_armed because an unarmed accepted tunnel still needs completion notice.
      property? websocket_candidate = false
      # Whether this stream's frames WILL be read, decided the moment the request head is
      # recognised and before `emit_request` stores the advisory that says so. `ws` itself
      # cannot answer it there: it needs the flow id that `emit_request` is what produces.
      property? ws_armed = false
      # An accepted extended CONNECT stays live after the HTTP response is projected. Its
      # capture printer event must wait until END_STREAM/RST/connection close flushes frames.
      property? websocket_accepted = false
      property? tunnel_completion_notified = false
      # The rule that answered this request in gori's place (#1635), nil on every stream the
      # origin answered. h1's `short_circuited` + `source_ref` pair.
      property stub_ref : String? = nil
      # Why that stub could not answer as authored (gori's 502), h1's flow error for it.
      property stub_error : String? = nil
      # The DOM hooks' hold on this page (`StreamGate#page`); its note joins the advisories.
      property page : PageHook::Page? = nil

      # Record an advisory once; the same sentence from two producers is one line.
      def advise(text : String) : Nil
        list = @advisories ||= [] of String
        list << text unless list.includes?(text)
      end

      # The advisories as one newline-joined column value, or nil when there are none.
      def advisory : String?
        @advisories.try { |list| list.empty? ? nil : list.join('\n') }
      end
    end

    # Per direction, a header block no Stream tracks that is still waiting for CONTINUATION
    # frames, with the id of the stream it rides on. See `skip_block`.
    @req_untracked : {UInt32, IO::Memory}? = nil
    @resp_untracked : {UInt32, IO::Memory}? = nil

    # A flow's `created_at` is not the connection's open time: see `Stream#created_at`, which
    # each request stamps for itself.
    def initialize(@sink : FlowSink, @host : String, @port : Int32, @conn_id : Int64 = 0_i64,
                   *, @scheme : String = "https")
      @mutex = Mutex.new
      @streams = {} of UInt32 => Stream
      # Ids this connection already finished (RST, completion, an Intercept drop), most recent
      # MAX_LIVE_STREAMS of them. A stream id is never reused (RFC 9113 §5.1.1), so a frame on
      # one is late — routinely the origin's answer to a request the client cancelled — and must
      # not leave a tracked entry behind: nothing would ever emit or delete it, and enough of
      # them fill MAX_LIVE_STREAMS and blind capture for the rest of the connection.
      @closed = Set(UInt32).new
      @closed_order = Deque(UInt32).new
      @req_decoder = HPACK::Decoder.new
      @resp_decoder = HPACK::Decoder.new
      # Extended CONNECT streams currently being read, against `WsCapture::MAX_STREAMS`.
      @ws_captures = 0
    end

    @origin_last_stream : UInt32? = nil
    @client_last_stream : UInt32? = nil

    # Decode one COMPLETE header block with this connection's per-direction decoder,
    # advancing it exactly once. Only the rewrite path calls this — see `HeadBlock` for
    # why it must, and for the obligation it takes on by doing so. nil on malformed or
    # hostile HPACK, matching `feed`'s rescue.
    def decode_head_block(direction : String, block : Bytes) : Array(HPACK::Field)?
      @mutex.synchronize do
        (direction == "out" ? @req_decoder : @resp_decoder).decode_fields(block)
      end
    rescue Gori::Error | IndexError | OverflowError
      nil
    end

    # What the intercept gate needs to hold a RESPONSE: h1 scopes a response hold on the
    # REQUEST's method/target (`client_conn.cr:501`), and an h2 response head carries neither.
    # nil when this connection is not tracking the stream (past MAX_LIVE_STREAMS) — the gate
    # then declines to hold rather than inventing a URL to scope-test.
    record RequestRef, method : String, target : String, scheme : String, authority : String

    # Recorded before the request block is forwarded: the response pump may run before
    # Relay#emit feeds that block into the assembler.
    def remember_request_authority(stream_id : UInt32, authority : String?) : Nil
      return if stream_id == 0 || authority.nil? || authority.empty?
      @mutex.synchronize do
        stream = @streams[stream_id]?
        if stream.nil?
          next if @streams.size >= MAX_LIVE_STREAMS || @closed.includes?(stream_id)
          stream = @streams[stream_id] = Stream.new
        end
        stream.request_authority = authority
      end
    end

    def request_authority(stream_id : UInt32) : String?
      @mutex.synchronize do
        stream = @streams[stream_id]?
        headers = stream.try(&.req.headers)
        headers.try { |fields| HeadCodec.pseudo(fields, ":authority") } || stream.try(&.request_authority)
      end
    end

    def request_ref(stream_id : UInt32) : RequestRef?
      @mutex.synchronize do
        headers = @streams[stream_id]?.try(&.req.headers)
        next nil unless headers
        RequestRef.new(HeadCodec.pseudo(headers, ":method") || "GET", HeadCodec.pseudo(headers, ":path") || "/",
          HeadCodec.pseudo(headers, ":scheme") || @scheme, HeadCodec.pseudo(headers, ":authority") || @host)
      end
    end

    # The flow row already projected for `stream_id`, if any. Nil is normal, not exceptional: a
    # request flow is emitted when the request half-closes, so an origin answering a still
    # streaming upload has no row yet — which is why `Interceptor#hold_response` takes an
    # `Int64?`.
    def flow_id_of(stream_id : UInt32) : Int64?
      @mutex.synchronize { @streams[stream_id]?.try(&.flow_id) }
    end

    # Record one advisory against `stream_id`'s flow — something gori DID to this message (or
    # structurally could not do to it) that neither the stored bytes nor `flows.error` can
    # show. See `Store::FlowRow#advisory`.
    #
    # Called from `HeadRewrite`, which runs BEFORE the frame reaches `feed`, so the stream may
    # not be tracked yet: this opens the entry the way `feed_locked` does, under the same
    # MAX_LIVE_STREAMS ceiling (past it nothing is tracked and the advisory is dropped along
    # with the projection it would have annotated — the raw frame log stays the truth, P7).
    # De-duplicated because a per-message fact must not repeat when a message's head block is
    # revisited, while it MUST still be recorded for every message — unlike the once-per-
    # connection `::Log.warn` beside it, which is why they are separate statements.
    def note_advisory(stream_id : UInt32, text : String) : Nil
      return if stream_id == 0 || text.empty?
      @mutex.synchronize do
        stream = @streams[stream_id]?
        if stream.nil?
          next if @streams.size >= MAX_LIVE_STREAMS || @closed.includes?(stream_id)
          stream = @streams[stream_id] = Stream.new
        end
        stream.advise(text)
      end
    end

    # The DOM hooks' hold on `stream_id`'s page, kept here because the response gate reads what
    # the request gate wrote. False when the stream is not one this assembler tracks.
    def note_page(stream_id : UInt32, page : PageHook::Page) : Bool
      @mutex.synchronize do
        next false unless stream = open_entry(stream_id)
        stream.page = page
        true
      end
    end

    def page(stream_id : UInt32) : PageHook::Page?
      @mutex.synchronize { @streams[stream_id]?.try(&.page) }
    end

    # A stream that is not to be recorded at all: a page report, or one a new connection will
    # carry instead.
    def forget_stream(stream_id : UInt32) : Nil
      @mutex.synchronize do
        @streams.delete(stream_id)
        note_closed(stream_id)
      end
    end

    # A stream the operator DROPPED at the intercept gate, or one abandoned while held. Its
    # head never went on the wire, so the gate fed it here for projection only; flush it with
    # the operator's reason and forget the stream. No-op when nothing was tracked.
    def drop_stream(stream_id : UInt32, reason : String) : Nil
      @mutex.synchronize do
        if stream = @streams.delete(stream_id)
          note_closed(stream_id)
          finalize_stream(stream_id, stream, reason)
        end
      end
    end

    # The operator edited `stream_id`'s request (or, `request: false`, its response) at
    # Intercept; `original` is the message as it was held. Recorded on the flow `emit_request`
    # (V44) or `emit_response` (V54) projects. Opens the entry the way `note_advisory` does,
    # since the edited head is released — and fed — right after this.
    #
    # A rule that rewrote the head or body ran BEFORE the hold (#1589), so the held message is the
    # rule's output: the peer's own head and body are the ones the rule replaced, and a body no
    # rule touched is the held one. Store keeps only the rule's hits beside an Intercept original.
    def note_intercept_original(stream_id : UInt32, original : Bytes, *, request : Bool = true,
                                head_only : Bool = false) : Nil
      @mutex.synchronize do
        next unless stream = open_entry(stream_id)
        if (rewrite = request ? stream.req_rewrite : stream.resp_rewrite) && (pre = rewrite.head)
          held_head, _ = Gori::Interceptor.split_edit(original)
          original = pre + (rewrite.body || original[held_head.size..])
        end
        if request
          stream.intercept_original = original
          stream.intercept_head_only = head_only
        else
          stream.resp_intercept_original = original
          stream.resp_intercept_head_only = head_only
        end
      end
    end

    # A Match&Replace rule changed `stream_id`'s head on one side (#1589). Opens the entry the way
    # `note_intercept_original` does: the rewritten head is fed right after this.
    def note_rewrite(stream_id : UInt32, request : Bool, rewrite : Store::Rewrite) : Nil
      @mutex.synchronize do
        next unless stream = open_entry(stream_id)
        if request
          stream.req_rewrite = rewrite
        else
          stream.resp_rewrite = rewrite
        end
      end
    end

    # A Match&Replace BODY rule changed `stream_id`'s body on one side (#1628): its hits join any
    # head rule's, and the original keeps the head the rules read (the peer's own when a head
    # rule fired first) with the body as it arrived, capped as h1 caps it.
    def note_body_rewrite(stream_id : UInt32, request : Bool, hits : Array(Store::RuleRef),
                          head : Bytes?, body : Bytes) : Nil
      body = body[0, Settings.capture_max].dup if body.size > Settings.capture_max
      @mutex.synchronize do
        next unless stream = open_entry(stream_id)
        prior = request ? stream.req_rewrite : stream.resp_rewrite
        merged = Store::Rewrite.new(prior ? prior.hits + hits : hits, prior.try(&.head) || head, body)
        if request
          stream.req_rewrite = merged
        else
          stream.resp_rewrite = merged
        end
      end
    end

    # A short-circuit rule answered `stream_id` (#1635): the request is projected as one the
    # origin never saw, and `ref` names the rule as h1's `source_ref` does.
    def note_short_circuit(stream_id : UInt32, ref : String, error : String? = nil) : Nil
      @mutex.synchronize do
        next unless stream = open_entry(stream_id)
        stream.stub_ref = ref
        stream.stub_error = error
      end
    end

    # `stream_id`'s entry, opened when it has none yet — nil for stream 0, a closed stream, or at
    # the live-stream cap. Under `@mutex`.
    private def open_entry(stream_id : UInt32) : Stream?
      return if stream_id == 0
      @streams[stream_id]? || begin
        return if @streams.size >= MAX_LIVE_STREAMS || @closed.includes?(stream_id)
        @streams[stream_id] = Stream.new
      end
    end

    # Feed one frame. `direction` is "out" (client→server) or "in". `pre` is set only by a
    # caller that already decoded this frame's header block (see `HeadBlock`).
    def feed(direction : String, frame : Frame::Header, pre : HeadBlock? = nil, *, relayed : Bool = true) : Nil
      if frame.stream_id == 0
        if frame.frame_type == Frame::Type::Goaway && frame.payload.size >= 8
          last_id = IO::ByteFormat::BigEndian.decode(UInt32, frame.payload) & 0x7fffffff_u32
          @mutex.synchronize { record_goaway(direction == "in", last_id) }
        end
        return
      end
      @mutex.synchronize do
        fresh = !@streams.has_key?(frame.stream_id)
        feed_locked(direction, frame, pre, relayed)
      rescue Gori::Error | IndexError | OverflowError
        # malformed/hostile HPACK or framing (bad pad length, overflowing integer,
        # oversized/truncated block): skip the decoded projection. The raw frame log
        # is the truth (P7) and the live relay already forwarded the bytes.
        abandon_head(direction == "out", frame.stream_id) if fresh
      end
    end

    # GOAWAY names the last stream the sender may have processed (RFC 9113 §6.8).
    # The origin limits client-initiated odd ids; the client limits server-pushed even ids.
    # Both pumps keep relaying frames so eligible streams can finish and raw capture stays exact.
    private def record_goaway(origin : Bool, last_id : UInt32) : Nil
      if origin
        return if (prior = @origin_last_stream) && prior <= last_id
        @origin_last_stream = last_id
      else
        return if (prior = @client_last_stream) && prior <= last_id
        @client_last_stream = last_id
      end
      @streams.keys.each do |id|
        retire_excluded_stream(id, @streams[id]) if id.odd? == origin
      end
    end

    private def last_stream_for(id : UInt32) : UInt32?
      id.odd? ? @origin_last_stream : @client_last_stream
    end

    private def retire_excluded_stream(id : UInt32, stream : Stream) : Bool
      last_id = last_stream_for(id)
      # The opposite pump can see GOAWAY before this pump projects the request's head.
      # Leave that entry in place so the completed head can still be captured and retired.
      return false unless last_id && id > last_id && stream.request_relayed?
      @streams.delete(id)
      note_closed(id)
      peer = id.odd? ? "origin" : "client"
      finalize_stream(id, stream, "the #{peer}'s GOAWAY excluded this stream (last stream ID #{last_id})")
      true
    end

    # A HEADERS that opened `stream_id` failed to frame or decode, so the entry it allocated
    # would never project and would hold a MAX_LIVE_STREAMS slot for good (#412): forget it. A
    # failed REQUEST head also writes the id off, so the origin's answer arrives late instead
    # of opening a second such entry. A failed RESPONSE head does not: the response pump can
    # feed before the request block does (`remember_request_authority`), which must still open.
    private def abandon_head(request : Bool, stream_id : UInt32) : Nil
      stream = @streams[stream_id]? || return
      return if stream.request_emitted? || (request ? stream.req : stream.resp).headers # decoded: finalize projects it
      @streams.delete(stream_id)
      note_closed(stream_id) if request
    end

    private def feed_locked(direction : String, frame : Frame::Header, pre : HeadBlock?, relayed : Bool) : Nil
      request = direction == "out"
      # An untracked block (`skip_block`) ends at its END_HEADERS CONTINUATION; any other frame
      # on its stream abandons it. A frame on another stream leaves it: a stub's synthetic answer
      # can be fed in between, as a tracked Side's block survives that too.
      if (pending = request ? @req_untracked : @resp_untracked) && pending[0] == frame.stream_id
        request ? (@req_untracked = nil) : (@resp_untracked = nil)
        return skip_block(request, frame, frame.payload, pre, pending[1]) if frame.frame_type == Frame::Type::Continuation
      end
      # PUSH_PROMISE opens the PROMISED stream itself (with its own cap check) and never touches
      # frame.stream_id's slot, so handle it before the lookup below — otherwise it would
      # allocate an unused Stream for the associated id.
      if frame.frame_type == Frame::Type::PushPromise
        handle_push_promise(direction, frame, request ? @req_decoder : @resp_decoder, pre, relayed)
        return
      end

      stream = @streams[frame.stream_id]?
      if stream.nil?
        # Only HEADERS opens a stream. Every other frame for an UNKNOWN stream id — DATA,
        # PRIORITY, WINDOW_UPDATE, RST_STREAM, a bare CONTINUATION — must not allocate a
        # tracking slot, or a cheap flood of them exhausts MAX_LIVE_STREAMS and blinds capture
        # for the rest of the connection (#412). The raw frame log stays the truth (P7).
        return unless frame.frame_type == Frame::Type::Headers
        last_id = request ? nil : last_stream_for(frame.stream_id)
        if @closed.includes?(frame.stream_id) || @streams.size >= MAX_LIVE_STREAMS || (last_id && frame.stream_id > last_id)
          # A late head (a stream id is never reused, RFC 9113 §5.1.1) or one past the cap
          # projects nothing. A REQUEST past the cap is written off, so the origin's answer
          # cannot open an entry nothing would ever emit; only the client picks those ids.
          note_closed(frame.stream_id) if request
          return skip_block(request, frame, header_block(frame), pre)
        end
        stream = @streams[frame.stream_id] = Stream.new
      end
      side = request ? stream.req : stream.resp
      decoder = request ? @req_decoder : @resp_decoder

      # First response byte (ttfb anchor): the first HEADERS/DATA in the response
      # direction. Guard to those frame types so a leading WINDOW_UPDATE/PRIORITY
      # doesn't pre-date ttfb (frame_type is nil for unknown frames).
      if !request && stream.resp_first_at.nil? && (ft = frame.frame_type) && (ft.headers? || ft.data?)
        stream.resp_first_at = Time.instant
      end

      case frame.frame_type
      when Frame::Type::RstStream
        # Stream cancelled (RFC 7540 §6.4): the exchange will never cleanly complete.
        # Flush whatever we captured so a cancelled-mid-stream call (client
        # context-cancel, timeout, LB idle-kill — the common way streaming RPCs end)
        # still lands in History instead of vanishing / sitting Pending forever, then
        # drop its buffers (a connection that cancels many streams must not leak).
        finalize_stream(frame.stream_id, stream, "stream reset (RST_STREAM)")
        @streams.delete(frame.stream_id)
        note_closed(frame.stream_id)
        return
      when Frame::Type::Headers
        append_header_fragment(side, header_block(frame))
        # Before `head_complete`, as it already is when a CONTINUATION completes the block: a
        # head that ends the stream is not one to arm a live capture on (`arm_live_capture`).
        side.ended = true if frame.end_stream?
        if frame.end_headers?
          side.awaiting_continuation = false
          finish_header_block(side, decoder, pre)
          return unless head_complete(frame.stream_id, stream, request, relayed)
        else
          side.awaiting_continuation = true # a CONTINUATION may now legally follow
        end
      when Frame::Type::Continuation
        # A CONTINUATION with no open (un-terminated) header block is a protocol violation
        # (RFC 9113 §6.10) — a hostile peer uses one to complete a fabricated flow on a
        # never-opened stream, or to append to an already-finished one, spoofing gori's view
        # even though the raw frame log stays byte-exact. Drop it (#409).
        return unless side.awaiting_continuation?
        append_header_fragment(side, frame.payload)
        if frame.end_headers?
          side.awaiting_continuation = false
          finish_header_block(side, decoder, pre)
          return unless head_complete(frame.stream_id, stream, request, relayed)
        end
        # END_STREAM is illegal on CONTINUATION (RFC 7540 §6.10) but a hostile peer
        # can set it; mirror HEADERS/DATA so the request still emits and the stream
        # closes — otherwise it's silently dropped and the stream leaks (P7).
        side.ended = true if frame.end_stream?
      when Frame::Type::Data
        block = data_block(frame)
        # On a live RFC 8441 socket the DATA payload is WebSocket framing, not a body: it goes
        # to the reassembler, which turns it into `ws_messages` rows. Everything else — every
        # ordinary stream, and an extended CONNECT before the origin has accepted it or after
        # it has refused it — keeps the capped body buffer it has always had.
        if (ws = stream.ws) && ws.active?
          ws.push(direction, block)
        else
          side.body.write(block)
        end
        side.ended = true if frame.end_stream?
      else
        return
      end

      emit_ready(frame.stream_id, stream)
    end

    private def note_closed(stream_id : UInt32) : Nil
      return unless @closed.add?(stream_id)
      @closed_order << stream_id
      @closed.delete(@closed_order.shift) if @closed_order.size > MAX_LIVE_STREAMS
    end

    # After a frame updates a side, emit whichever halves are now ready: the request
    # once it half-closes (headers + END_STREAM), then the response once IT half-closes
    # AND the request has a flow_id to link to. The response can complete BEFORE the
    # request finishes its body (an early 4xx to a still-streaming upload); we must NOT
    # delete the stream in that case, or the later request END_STREAM would allocate a
    # fresh empty stream and lose both halves entirely.
    private def emit_ready(stream_id : UInt32, stream : Stream) : Nil
      emit_request(stream_id, stream) if stream.req.complete? && stream.req.headers && !stream.request_emitted?
      if stream.resp.complete? && stream.resp.headers && stream.request_emitted?
        # `flow_id` used to imply the request half was closed, because that is the only thing
        # that produced one. An extended CONNECT's flow is projected at the request HEAD
        # (`open_ws_capture` says why it must be), so on a live WebSocket it no longer does —
        # and a WebSocket is precisely the exchange whose two halves close independently. An
        # origin that END_STREAMs first while the client's CLOSE frame is still in flight would
        # have had the stream deleted out from under it, dropping the client's last frames and
        # the §7.1.1 closing handshake with them. Wait for the client's half; if it never comes,
        # `finalize_all` flushes at connection close as it always has.
        return if stream.ws && !stream.req.complete?
        close_ws(stream) # flush a message whose FIN never came, ahead of the flow's own row
        emit_response(stream)
        notify_tunnel_complete(stream)
        # The exchange is complete; a stream id is never reused on a connection
        # (RFC 7540 §5.1.1), so drop its buffers to bound per-connection memory.
        #
        # NOT while the request half is still open, and that is the OTHER half of the same
        # broken invariant. The guard above asks `ws` — the live codec — which is the right
        # question for "is there still a socket to read"; it is the wrong one for "may this
        # stream be forgotten". `answer_ws_capture` takes the codec back off (`close_ws`) on
        # every NON-2xx answer, which is how a WAF, a gateway, or an origin with no RFC 8441
        # support turns a WebSocket down (426/400/403) — so `ws` was nil here while `flow_id`
        # still came from the request HEAD and the client's half was still open. The stream was
        # deleted, the client's next frame on that id allocated a fresh `Stream`, and History
        # gained one invented `GET /` row per refused upgrade against the real target host.
        #
        # Any WebSocket candidate stays tracked until its request half closes, even when the
        # transcript cap left ws nil and no flow row was emitted early. An accepted unarmed
        # tunnel still needs its final completion event, and a refusal must not turn a later
        # request frame into a new flow on the same stream id.
        if stream.req.complete? || !stream.websocket_candidate?
          @streams.delete(stream_id)
          note_closed(stream_id)
        end
      end
    end

    # Append a HEADERS/CONTINUATION fragment, enforcing the per-stream block cap.
    private def append_header_fragment(side : Side, chunk : Bytes) : Nil
      raise Gori::Error.new("h2 header block exceeds #{MAX_HEADER_BLOCK} bytes") if side.header_buf.size + chunk.size > MAX_HEADER_BLOCK
      side.header_buf.write(chunk)
    end

    # A header block nothing projects — a late head, one past MAX_LIVE_STREAMS, a refused
    # PUSH_PROMISE — still goes through the sender's decoder: it can insert into the dynamic
    # table every later head on the connection reads. No Stream holds it, so it holds no
    # live-stream slot either. Blocks never interleave within a direction (RFC 9113 §4.3), so
    # one pending buffer per direction (`buf`, the block so far) carries it across its
    # CONTINUATION frames. `pre` means the caller already decoded it (`HeadBlock`).
    private def skip_block(request : Bool, frame : Frame::Header, fragment : Bytes, pre : HeadBlock?,
                           buf : IO::Memory? = nil) : Nil
      if buf || !frame.end_headers?
        buf ||= IO::Memory.new
        raise Gori::Error.new("h2 header block exceeds #{MAX_HEADER_BLOCK} bytes") if buf.size + fragment.size > MAX_HEADER_BLOCK
        buf.write(fragment)
        unless frame.end_headers?
          request ? (@req_untracked = {frame.stream_id, buf}) : (@resp_untracked = {frame.stream_id, buf})
          return
        end
        fragment = buf.to_slice
      end
      (request ? @req_decoder : @resp_decoder).decode(fragment) unless pre
    end

    # Decode one completed header block and merge it into the side's header list,
    # then reset the buffer. Merging (not replacing) is what makes h2 TRAILERS
    # work — the trailing HEADERS frame (e.g. gRPC's grpc-status) appends to the
    # initial headers rather than clobbering them.
    private def finish_header_block(side : Side, decoder : HPACK::Decoder, pre : HeadBlock?) : Nil
      # `pre` means the caller already ran (and owns) this block's decode — never decode it
      # a second time, that desyncs the decoder from the sender for the rest of the
      # connection. A nil `fields` inside it is a failed decode: raise into feed's rescue,
      # which drops the projection and (via the ensure below) clears the buffer.
      decoded = if pre
                  pre.fields || raise Gori::Error.new("h2 header block failed to decode")
                else
                  decoder.decode(side.header_buf.to_slice)
                end
      # A block is TRAILERS when a head already exists and either it carries no `:status`,
      # or the head it would replace is already FINAL. The `else` branch below exists for the
      # interim-1xx handover (100/103 then the real response), and that is the ONLY case a
      # status-bearing second block legitimately replaces a head — RFC 9113 8.1 forbids
      # pseudo-headers in trailers, so a `:status` arriving after a final head is a broken or
      # hostile origin. It used to take the replace branch, which overwrote the real response
      # head: `emit_response` then reported the TRAILER's status and the head's
      # content-type / content-encoding / Set-Cookie were gone from the flow row, with
      # `trailer_names.clear` erasing the marker that would have shown why.
      existing = side.headers
      trailing = existing && (!decoded.any? { |(n, _)| n == ":status" } || !interim_status?(existing))
      side.head_truncated = false unless trailing # a replaced head takes its flag with it
      decoded, added = fit_head(side, decoded, trailing ? side.header_bytes : 0)
      if existing && trailing
        # Trailers (no :status) append to the existing header list — grpc-status et al.
        # `fit_head` bounds the CUMULATIVE list: a flood of repeated non-status HEADERS blocks
        # (fake trailers on a stream held open past END_STREAM) adds nothing once the budget
        # is spent, so `headers` cannot grow without limit (memory DoS).
        side.header_bytes += added
        record_trailer_names(side, decoded)
        existing.concat(decoded)
      else
        # First block, OR a status-bearing response block. An interim 1xx (100/103)
        # response precedes the final one on the same stream; the final status block
        # REPLACES the interim rather than concatenating (which would leave the 1xx
        # :status first and mis-report the flow's status). This also bounds a stream's
        # header list against a flood of repeated interim HEADERS blocks.
        # The interim being replaced is kept for the record first — see `record_interim`.
        record_interim(side, existing) if existing
        side.headers = decoded
        side.header_bytes = added
        # A final status block REPLACES an interim one, so anything recorded as a trailer
        # against the interim head belongs to a head that no longer exists.
        # Both halves, or the index would keep suppressing a name for a head that is gone.
        side.clear_trailers
      end
    ensure
      # Always reset, even if decode raised (feed rescues HPACK/framing errors and
      # keeps processing the connection) — otherwise the next HEADERS/CONTINUATION
      # fragment would append to a stale block and decode garbage.
      side.header_buf.clear
    end

    # Keep the prefix of `decoded` whose header list fits h1's head limit, given `used` bytes
    # already merged on this side. The HPACK decoder caps ONE block at 16 MiB, and indexing
    # amplifies: one ~4 KB dynamic-table entry referenced by 4096 one-byte `0xBE`s is a ~4 KiB
    # block that decodes to a ~16 MiB list, which `synth_*_head` turned into one stored String
    # under `@mutex`. h1 refuses a head past `MAX_HEAD_BYTES`; the h2 relay has already
    # forwarded the frames, so the projection keeps what fits and the flow says so. Measured as
    # RFC 7541 §4.1 list size (32 octets per field), which covers each synthesized line's
    # `: ` + CRLF; `line_safe` escaping can at most double a value, so the stored head stays
    # within twice the limit. Counted off the decoded sizes before any String is built (P6);
    # the raw frame log keeps every field (P7).
    #
    # The leading pseudo-headers are kept whatever their size: cutting a 300 KB `:path` stored
    # the request as `GET /` on the connection's host, a different request. Only the first
    # MAX_KEPT_PSEUDO fields of the block (where RFC 9113 §8.3 puts them, and there are at
    # most six kinds), so one table entry referenced 4096 times cannot ride along. Not a
    # trailing block's: a flood of those would add six fields each past a spent budget.
    private def fit_head(side : Side, decoded : Array({String, String}),
                         used : Int32) : {Array({String, String}), Int32}
      added = 0
      decoded.each_with_index do |(n, v), i|
        size = n.bytesize + v.bytesize + HPACK::Decoder::ENTRY_OVERHEAD
        pseudo = used == 0 && i < MAX_KEPT_PSEUDO && n.starts_with?(':')
        if !pseudo && used + added + size > Codec::Http1::MAX_HEAD_BYTES
          side.head_truncated = true
          return {decoded[0, i], added}
        end
        added += size
      end
      {decoded, added}
    end

    MAX_KEPT_PSEUDO = 6

    private def note_head_truncated(stream : Stream, side : Side, label : String) : Nil
      return unless side.head_truncated?
      stream.advise("the #{label} header list exceeded #{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB, " \
                    "the h1 head limit; the stored head keeps only the fields that fit " \
                    "(the raw frames carry all of them)")
    end

    # Keep an interim head that a later status block is replacing, as the synthesized head every
    # h2 response is stored as. The build is paid only while `Interims` is still keeping heads;
    # past that the block is just counted. The count stops at `Interims::MAX_RUN` — h1's
    # `MAX_INTERIM`, the run h1 refuses outright — and a flood beyond it is named once
    # (`Side#interim_overflow`) instead of counted for as long as the origin cares to send them. Relayed: the gate forwards an
    # interim as it arrives (it never holds one, see `StreamGate`).
    private def record_interim(side : Side, head : Array({String, String})) : Nil
      interims = side.interims ||= Store::Interims.new
      if interims.saturated?
        side.interim_overflow = true
      elsif interims.accepting?
        interims.add(HeadCodec.pseudo(head, ":status").try(&.to_i?) || 0, HeadCodec.synth_response(head))
      else
        interims.omit
      end
    end

    # File a trailing block's field names, BEFORE the merge dissolves them into the head —
    # after the concat a `grpc-status` that arrived in a trailer reads exactly like one sent in
    # the response head, and for gRPC the trailer is the call's real status.
    #
    # A pseudo-header among them is filed separately: RFC 9113 §8.1 forbids one in a trailer
    # section outright, and it is not a field any surface will show — see `Side#trailer_pseudo`.
    # The reported status is unaffected either way, because `emit_response` reads the FIRST
    # `:status` off the merged list and the head's own comes first; NAMING the violation is what
    # was missing, and it is the half that matters, since a trailing `:status` is what an h2
    # response-splitting probe produces. An interim one gets its own record so the advisory can
    # call it what `Repeater::H2Engine` calls it (see `note_trailer_pseudo`).
    private def record_trailer_names(side : Side, decoded : Array({String, String})) : Nil
      decoded.each do |(name, value)|
        unless name.starts_with?(':')
          side.add_trailer_name(name)
          next
        end
        side.add_trailer_pseudo(name)
        next unless name == ":status" && side.trailer_interim.nil?
        code = value.to_i?
        side.trailer_interim = code if code && 100 <= code < 200
      end
    end

    # Server push (RFC 7540 §6.6): PUSH_PROMISE (server→client) carries a
    # promised stream id + the request headers the server will fulfil. We project
    # that promised request as its own flow; the pushed response then arrives as
    # HEADERS+DATA on the (even) promised stream. The header block shares the
    # server's HPACK context (the response decoder). v1 handles the END_HEADERS
    # case (no CONTINUATION across a PUSH_PROMISE).
    private def handle_push_promise(direction : String, frame : Frame::Header, decoder : HPACK::Decoder,
                                    pre : HeadBlock?, relayed : Bool) : Nil
      return unless direction == "in" # push is server-initiated only
      promised_id, block = parse_push_promise(frame)
      # Decoded before any refusal below, which still has to advance the server's dynamic table.
      # Same rule as finish_header_block: `pre` means the block is already decoded. v1 projects
      # no promise split across CONTINUATION frames.
      if frame.end_headers?
        fields = pre ? pre.fields : decoder.decode(block)
      else
        skip_block(false, frame, block, pre)
      end
      # Server-pushed streams are server-initiated → MUST be even (RFC 7540
      # §5.1.1); reject 0 / odd ids so a forged PUSH_PROMISE can't fabricate or
      # collide with a real (odd, client) request stream.
      return if promised_id == 0 || promised_id.odd?
      # A closed id (never reused, RFC 9113 §5.1.1), the live-stream cap or an unreadable block:
      # track nothing, and write the id off so the pushed response cannot open an entry nothing
      # would ever emit.
      unless promised = fields && open_entry(promised_id)
        note_closed(promised_id) unless @streams.has_key?(promised_id)
        return
      end
      return if promised.req.headers # already promised
      promised.req.headers = fields
      promised.req.ended = true
      promised.request_relayed = relayed
      promised.pushed_by = frame.stream_id
      # As DATA on the flow row, not only as the `X-Gori-Pushed` line inside the projected
      # head: History, QL, the Sitemap and every JSON feed read the row, and a row the ORIGIN
      # authored must not be indistinguishable there from one the client sent.
      promised.advise("server push: this request was invented by the origin in a " \
                      "PUSH_PROMISE on stream #{frame.stream_id} — the client never sent it")
      emit_request(promised_id, promised) unless retire_excluded_stream(promised_id, promised)
    end

    # PUSH_PROMISE payload: optional pad length, 4-byte promised stream id
    # (R+31), the header block fragment, then padding.
    private def parse_push_promise(frame : Frame::Header) : {UInt32, Bytes}
      payload = frame.payload
      offset = 0
      pad = 0
      if frame.padded?
        return {0_u32, Bytes.empty} if payload.empty?
        pad = payload[0].to_i
        offset = 1
      end
      return {0_u32, Bytes.empty} if payload.size < offset + 4
      promised = IO::ByteFormat::BigEndian.decode(UInt32, payload[offset, 4]) & 0x7fffffff_u32
      offset += 4
      validate_pad(pad, payload.size - offset)
      finish = payload.size - pad
      block = finish > offset ? payload[offset...finish] : Bytes.empty
      {promised, block}
    end

    # Strip optional PADDED / PRIORITY prefixes from a HEADERS payload to expose
    # the header block fragment (RFC 7540 §6.2).
    private def header_block(frame : Frame::Header) : Bytes
      payload = frame.payload
      offset = 0
      pad = 0
      if frame.padded?
        return Bytes.empty if payload.empty?
        pad = payload[0].to_i
        offset = 1
      end
      offset += 5 if frame.priority? # exclusive+dep(4) + weight(1)
      validate_pad(pad, payload.size - offset)
      finish = payload.size - pad
      return Bytes.empty if finish <= offset
      payload[offset...finish]
    end

    # Strip optional PADDED prefix/suffix from a DATA payload (RFC 7540 §6.1).
    private def data_block(frame : Frame::Header) : Bytes
      return frame.payload unless frame.padded?
      return Bytes.empty if frame.payload.empty?
      pad = frame.payload[0].to_i
      validate_pad(pad, frame.payload.size - 1)
      finish = frame.payload.size - pad
      return Bytes.empty if finish <= 1
      frame.payload[1...finish]
    end

    # RFC 7540: a PADDED frame's pad length must be LESS than the bytes remaining
    # for [block + padding]; pad >= that is a framing error. Raise so feed()'s rescue
    # skips the decoded projection (rather than feeding a wrongly-truncated/empty
    # block into the stateful HPACK decoder, which would desync later headers).
    private def validate_pad(pad : Int32, available : Int32) : Nil
      raise Gori::Error.new("h2 pad length exceeds frame payload") if pad > available
    end

    private def emit_request(stream_id : UInt32, stream : Stream) : Nil
      return if stream.request_emitted?
      headers = stream.req.headers.not_nil!
      note_extended_connect(stream, headers)
      note_trailer_pseudo(stream, stream.req, "request")
      note_head_truncated(stream, stream.req, "request")
      method = HeadCodec.pseudo(headers, ":method") || "GET"
      path = HeadCodec.pseudo(headers, ":path") || "/"
      scheme = HeadCodec.pseudo(headers, ":scheme") || @scheme
      authority = HeadCodec.pseudo(headers, ":authority") || @host
      host, port = Upstream.split_host_port(authority, @port)
      cap = stream.req.body
      body = cap.total == 0 ? nil : cap.to_slice

      # The RFC 8441 `:protocol` token goes to the store as a COLUMN of its own (V16) as well as
      # into the synthetic head, because it is what makes a WebSocket over HTTP/2 a WebSocket
      # and `QL.proto_cond` compiles `proto:` to SQL — a label the query cannot see is the drift
      # `Proto` exists to prevent. Verbatim, not folded to a boolean: `connect-udp` (RFC 9298)
      # and `connect-ip` (RFC 9484) are extended CONNECTs that are not RFC 6455 framing, and the
      # distinction this file already makes has to survive onto disk.
      protocol = extended_connect_protocol(headers)
      head = HeadCodec.synth_request(headers, authority, stream.req.trailer_names, stream.pushed_by,
        protocol)
      captured = Store::CapturedRequest.new(
        created_at: stream.created_at, scheme: scheme, host: host, port: port,
        method: method, target: path, http_version: "HTTP/2", head: head, body: body,
        body_truncated: cap.truncated?, body_size: cap.total,
        h2_conn_id: @conn_id, h2_stream_id: stream_id.to_i64,
        advisory: advisory_of(stream), connect_protocol: protocol,
        source: FlowSource::Kind::Proxy,
        intercept_original: with_passed_body(stream.intercept_original, stream.intercept_head_only?, body),
        short_circuited: !stream.stub_ref.nil?, source_ref: stream.stub_ref.try(&.presence))
      captured.rewrite = stream.req_rewrite
      stream.flow_id_future = @sink.on_request_deferred(captured)
    end

    private def emit_response(stream : Stream, *, state : Store::FlowState = Store::FlowState::Complete,
                              error : String? = nil, final : Bool = true) : Nil
      # A refused extended CONNECT can have a response before the client half-closes.
      # Later client frames and connection teardown should keep that final projection.
      return if stream.response_finalized?
      flow_id = stream.flow_id
      return unless flow_id # request not yet projected (rare interleaving) — drop
      headers = stream.resp.headers.not_nil!
      note_trailer_pseudo(stream, stream.resp, "response")
      note_head_truncated(stream, stream.resp, "response")
      status = (HeadCodec.pseudo(headers, ":status") || "0").to_i? || 0
      cap = stream.resp.body
      body = cap.total == 0 ? nil : cap.to_slice
      content_type = HeadCodec.pseudo(headers, "content-type")
      content_encoding = HeadCodec.pseudo(headers, "content-encoding")
      head = HeadCodec.synth_response(headers, stream.resp.trailer_names)
      if stream.resp.interim_overflow?
        stream.advise("the origin sent more than #{Store::Interims::MAX_RUN} interim 1xx header blocks " \
                      "before this response; gori stopped counting them there")
      end
      now = Time.instant
      # A stub had no round trip to measure; h1 leaves both nil for the same reason.
      stubbed = !stream.stub_ref.nil?
      duration_us = (now - stream.started_at).total_microseconds.to_i64 unless stubbed
      ttfb_us = stream.resp_first_at.try { |t| (t - stream.started_at).total_microseconds.to_i64 } unless stubbed
      captured = Store::CapturedResponse.new(
        flow_id: flow_id, status: status, head: head, body: body,
        body_truncated: cap.truncated?, body_size: cap.total,
        content_type: content_type, content_encoding: content_encoding, state: state, error: error || stream.stub_error,
        ttfb_us: ttfb_us, duration_us: duration_us, advisory: advisory_of(stream),
        interims: stream.resp.interims)
      captured.rewrite = stream.resp_rewrite
      captured.intercept_original = with_passed_body(stream.resp_intercept_original, stream.resp_intercept_head_only?, body)
      if cap.is_a?(LiveCapture)
        captured.live = true
        captured.event_times = cap.event_times
      end
      project_response(stream, captured)
      stream.response_finalized = final
    end

    # An Intercept original whose hold covered the head only, completed with the body that passed
    # the gate untouched — the peer's own, as captured (cut to `capture_max`). Anything else as is.
    private def with_passed_body(original : Bytes?, head_only : Bool, body : Bytes?) : Bytes?
      return original unless original && head_only && body && !body.empty?
      original + body
    end

    # The response update, queued without waiting for its commit (see `Stream#flow_id`), except
    # on a WebSocket candidate: `notify_tunnel_complete` publishes straight to the event feed,
    # not through the writer, and `capture --max` must find the row it names committed.
    private def project_response(stream : Stream, captured : Store::CapturedResponse) : Nil
      if stream.websocket_candidate?
        @sink.on_response(captured)
      else
        @sink.on_response_deferred(captured)
      end
    end

    # A trailing header block carried a pseudo-header, which RFC 9113 §8.1 forbids in a
    # trailer section. Recorded as an advisory on the flow because nothing else on disk can
    # show it: the field never reaches the stored head (`synth_response` emits only the status
    # line and the regular fields), and it is deliberately kept out of `X-Gori-Trailers` too —
    # so a `:status` in a trailer block was invisible on every surface while the raw frame log
    # had it all along.
    #
    # It is worth a sentence rather than a silent drop for the reason the sibling `late_interim`
    # clause in `Repeater::H2Engine` is: a trailing `:status` is exactly what an h2
    # response-splitting probe produces, and "the origin answered twice" is the finding. The
    # capture projection already reports the head's own status (`emit_response` reads the FIRST
    # `:status` off the merged list), so this names what gori refused to act on.
    #
    # Called from both emit paths: an h2 request may carry a trailer section too, and the
    # direction is what tells an operator which peer did it.
    private def note_trailer_pseudo(stream : Stream, side : Side, direction : String) : Nil
      names = side.trailer_pseudo
      return if names.nil? || names.empty?
      late = direction == "response" ? side.trailer_interim : nil
      text = if late
               # The named special case, worded as `Repeater::H2Engine`'s `late_interim` clause
               # words it: an interim status is what an h2 response-splitting probe produces,
               # and "the origin answered twice" reads nothing like "a pseudo-header was in the
               # wrong section". Unlike the repeater, the capture path KEEPS the block's regular
               # fields (marked as trailers): they are the payload such a probe is looking for,
               # and a proxy that drops them has thrown away the finding.
               #
               # Response direction only. A `:status` a CLIENT put in a request trailer section
               # is not a late interim of anything — there is no final response of its own for
               # it to follow — so it takes the general §8.1 sentence below, which is true of it.
               "the origin sent an interim #{late} header block AFTER its final response " \
               "(RFC 9110 §15.2: a 1xx precedes the final response, it is not one). Its fields " \
               "are recorded as trailers; the status reported here is the final response's"
             else
               plural = names.size == 1 ? "" : "s"
               "the #{direction}'s trailing header block carried the pseudo-header#{plural} " \
               "#{names.join(", ")}, which RFC 9113 §8.1 forbids in a trailer section — " \
               "gori did not act on #{names.size == 1 ? "it" : "them"}"
             end
      stream.advise(text)
    end

    # The stream's advisories as one newline-joined column value, or nil when there are none.
    #
    # The FULL accumulated set every time, request-side entries included: `update_one` writes
    # the column outright (nil leaves it alone), so a response-direction advisory that carried
    # only its own line would erase what `emit_request` already stored.
    private def advisory_of(stream : Stream) : String?
      note = stream.page.try(&.note) || return stream.advisory
      [stream.advisory, note].compact.join('\n')
    end

    # Flush a stream that ended abnormally (RST_STREAM or the connection closed at a
    # frame boundary) rather than with a clean END_STREAM on both halves. Emits the
    # request if we have its headers, then the response (Complete if it actually
    # half-closed, else Aborted) or a bare Aborted marker — so a cancelled-mid-stream
    # exchange (very common for server-streaming/bidi gRPC) never vanishes or sits
    # Pending forever. The raw frame log remains the byte-exact truth (P7).
    private def finalize_stream(stream_id : UInt32, stream : Stream, reason : String) : Nil
      close_ws(stream) # whatever the socket was mid-message on, before the flow is written off
      emit_request(stream_id, stream) if stream.req.headers && !stream.request_emitted?
      flow_id = stream.flow_id
      return unless flow_id # never saw request headers — nothing to project
      reason = extended_connect_note(stream, reason)
      # A final head normally moves the preceding interim out of `headers`. When
      # the stream ends first, file it here so it cannot become the final status.
      if (head = stream.resp.headers) && interim_status?(head)
        record_interim(stream.resp, head)
        stream.resp.headers = nil
      end
      if stream.resp.headers
        if stream.resp.complete?
          emit_response(stream)
        else
          emit_response(stream, state: Store::FlowState::Aborted, error: reason)
        end
      else
        duration_us = (Time.instant - stream.started_at).total_microseconds.to_i64
        project_response(stream, FlowMapper.aborted_response(flow_id, reason,
          duration_us: duration_us, interims: stream.resp.interims))
      end
      notify_tunnel_complete(stream)
    end

    # --- RFC 8441 extended CONNECT (a WebSocket over HTTP/2) -----------------------------

    # A header block just finished. Two things hang off that moment for an extended CONNECT,
    # and only for one: the request head is where the socket is RECOGNISED, and the response
    # head is where the origin's answer decides whether there is a socket at all.
    private def head_complete(stream_id : UInt32, stream : Stream, request : Bool, relayed : Bool) : Bool
      if request
        stream.request_relayed = true if relayed
        return false if retire_excluded_stream(stream_id, stream)
        open_ws_capture(stream_id, stream)
      else
        answer_ws_capture(stream)
        arm_live_capture(stream)
      end
      true
    end

    # An event-stream response's DATA goes to a `LiveCapture` (#1631), which appends it to the
    # flow while the stream is open, as the h1 path does. Swapped in at the final head, before
    # any DATA: not for an interim or a trailing block, an extended CONNECT, a head that ended
    # the stream, or a request not projected yet (no row to append to).
    private def arm_live_capture(stream : Stream) : Nil
      side = stream.resp
      return if side.ended? || side.body.total > 0 || side.body.is_a?(LiveCapture)
      return if stream.websocket_candidate? || !stream.request_emitted?
      headers = side.headers || return
      status = final_response_status(stream) || return
      content_type = HeadCodec.pseudo(headers, "content-type")
      return unless Sse.sse?(content_type)
      flow_id = stream.flow_id || return
      head = Store::CapturedResponse.new(
        flow_id: flow_id, status: status, head: HeadCodec.synth_response(headers, side.trailer_names),
        content_type: content_type,
        content_encoding: HeadCodec.pseudo(headers, "content-encoding"),
        ttfb_us: stream.resp_first_at.try { |t| (t - stream.started_at).total_microseconds.to_i64 },
        state: Store::FlowState::Pending)
      arrivals = Sse::Arrivals.for(head.head, false)
      side.body = LiveCapture.new(Settings.capture_max, 0_i64, @sink, head, arrivals)
    end

    # Recognize an extended CONNECT whose `:protocol` is `websocket`, then arm its transcript
    # when a capture slot is available.
    #
    # The flow row has to be projected HERE, at the request head, and not where every other
    # stream's is. `emit_ready` emits a request when it HALF-CLOSES, and a CONNECT stream's
    # request half stays open for the whole life of the socket by definition — so waiting for
    # END_STREAM means no flow exists while the socket is live, and `ws_messages` rows have no
    # flow to hang on. It is the same moment the HTTP/1.1 path projects its 101 at.
    private def open_ws_capture(stream_id : UInt32, stream : Stream) : Nil
      return if stream.ws || stream.request_emitted? # already open, or this block is trailers
      headers = stream.req.headers
      return unless headers
      protocol = extended_connect_protocol(headers)
      return unless protocol && WsCapture.websocket?(protocol)
      stream.websocket_candidate = true
      # Decided BEFORE `emit_request`, because the advisory it stores has to say which of the
      # two dispositions this stream got.
      stream.ws_armed = @ws_captures < WsCapture::MAX_STREAMS
      return unless stream.ws_armed?
      emit_request(stream_id, stream)
      flow_id = stream.flow_id
      return unless flow_id # the request insert failed — nothing to attach a transcript to
      @ws_captures += 1
      stream.ws = WsCapture.new(flow_id, @sink)
    end

    # The origin's answer to a recognized extended CONNECT. A 2xx opens the socket (RFC 8441
    # §5.1); anything else refuses it, and what follows is an ordinary error body — so an armed
    # codec is taken back off rather than left to invent messages out of HTML.
    private def answer_ws_capture(stream : Stream) : Nil
      ws = stream.ws
      return unless stream.websocket_candidate?
      return if ws.try(&.active?)
      status = final_response_status(stream)
      return unless status
      unless successful_websocket_response?(status)
        close_ws(stream) if ws
        return
      end
      stream.websocket_accepted = true
      return unless ws
      # DATA the client sent before the answer arrived. A conforming client sends none, but one
      # that does would otherwise hand the reassembler a stream that starts mid-frame — desynced
      # for the socket's whole life. Skipped when the capped buffer already dropped bytes, since
      # a hole is exactly the desync this avoids.
      cap = stream.req.body
      ws.activate(cap.total > 0 && !cap.truncated? ? cap.to_slice.dup : nil)
      # ... and project the exchange's HTTP half now, the way the h1 path records its 101 before
      # the tunnel starts. Otherwise the flow sits Pending for the socket's whole life while its
      # transcript fills in underneath it. `finalize_stream`/`emit_ready` write the row again
      # with the final state and the full duration; `update_response` is last-write-wins.
      emit_response(stream, final: false)
    end

    # An interim answer does not decide whether extended CONNECT opened the tunnel.
    private def final_response_status(stream : Stream) : Int32?
      headers = stream.resp.headers || return
      status = HeadCodec.pseudo(headers, ":status").try(&.to_i?) || return
      return if status >= 100 && status < 200
      status
    end

    private def successful_websocket_response?(status : Int32) : Bool
      status >= 200 && status < 300
    end

    # Called after the last transcript message and response projection are committed. The
    # stream may reach this from clean END_STREAM or from abnormal finalization; either means
    # the captured socket has ended and is ready for `capture --max`.
    private def notify_tunnel_complete(stream : Stream) : Nil
      return unless stream.websocket_accepted?
      return if stream.tunnel_completion_notified?
      flow_id = stream.flow_id || return
      stream.tunnel_completion_notified = true
      @sink.on_tunnel_complete(flow_id)
    end

    # Stop reading this stream's frames and surface whatever was mid-message. Idempotent, and
    # safe on every stream — nearly all of them have no transcript to close.
    private def close_ws(stream : Stream) : Nil
      ws = stream.ws
      return unless ws
      stream.ws = nil
      @ws_captures -= 1 if @ws_captures > 0
      ws.finish
    end

    # `:method CONNECT` plus a `:protocol` pseudo-header, which is how a WebSocket is opened
    # over HTTP/2.
    #
    # Deliberately an advisory and NOT a refusal. With settings `network.strip_extended_connect`
    # off (the default) gori relays the ORIGIN's SETTINGS frame verbatim, so a client facing an
    # origin that advertises SETTINGS_ENABLE_CONNECT_PROTOCOL sees that advertisement and is
    # entitled to use it — and the CONNECT stream's DATA frames then relay byte-for-byte like
    # any others. RST-ing it (RFC 9113 §8.5 would allow that for a setting gori itself never
    # sent) would break a path that works end to end. That holds with the switch on as well
    # (`Relay#next_frame` withholds the offer): the client that still sends one was offered it
    # before the switch was thrown, refusing would fail its every reconnect until that
    # connection dies, and the bytes a client chooses to send are the payload (P7). The
    # sentence names the switch instead (DESIGN.md §7, 2026-11-16).
    #
    # What gori adds is now SPLIT, and the sentence has to say which half this stream got:
    # `WsCapture` reads the frames, so the transcript is there (#733) — but the message gate,
    # per-message intercept and Match & Replace are not, because all three would have to
    # REWRITE a DATA frame to a different length, and a length-changing DATA rewrite is what
    # #492 step 5 was closed as decided-not-doing over (it deadlocks against the peer's
    # flow-control window). An extended CONNECT carrying some other `:protocol`, and one past
    # `WsCapture::MAX_STREAMS`, keep the opaque-DATA disposition and say so.
    #
    # ## Written when the stream is RECOGNISED, not when it aborts
    #
    # This sentence used to reach the flow only through `extended_connect_note` below, which
    # `finalize_stream` calls — so it existed only for a stream that ended as an ABORT. The
    # normal teardown of a conforming client (a WebSocket Close handshake, then END_STREAM)
    # completes through `emit_ready` → `emit_response` and never goes near `finalize_stream`,
    # so it landed in History as an ordinary `CONNECT → 200 complete` with `error` NULL and
    # `advisory` NULL. With `:protocol` also filtered out of the stored head by
    # `HeadCodec.synth_request`, NOTHING on disk — not History, not the QL, not `run show`,
    # not HAR, not MCP `get_flow` — could identify the flow as a WebSocket that ran with no
    # transcript, no message intercept and no Match&Replace. The recognition happens the
    # moment the request head is decoded, so that is where the advisory is recorded;
    # `advisory_of` joins the accumulated set onto BOTH halves, so it reaches every one of
    # those surfaces with no further change.
    private def note_extended_connect(stream : Stream, headers : Array({String, String})) : Nil
      protocol = extended_connect_protocol(headers)
      return unless protocol
      text = extended_connect_sentence(stream, protocol)
      stream.advise(text)
    end

    # The same sentence as an ABORT reason's tail. An aborted 8441 stream's own reason
    # ("h2 connection closed", "stream reset") describes the SYMPTOM, and `flows.error` is
    # where an operator reads it — so it keeps carrying the explanation too, rather than
    # sending them to a second column for it.
    private def extended_connect_note(stream : Stream, reason : String) : String
      headers = stream.req.headers
      return reason unless headers
      protocol = extended_connect_protocol(headers)
      return reason unless protocol
      "#{reason} — #{extended_connect_sentence(stream, protocol)}"
    end

    # The `:protocol` pseudo-header's value, or nil when this is not an extended CONNECT.
    private def extended_connect_protocol(headers : Array({String, String})) : String?
      protocol = HeadCodec.pseudo(headers, ":protocol")
      protocol.nil? || protocol.empty? ? nil : protocol
    end

    # The sentence for THIS stream's disposition. Three of them, because there are three:
    # a WebSocket gori is reading, a WebSocket past the concurrent-capture ceiling, and an
    # extended CONNECT carrying a protocol that is not WebSocket framing at all.
    private def extended_connect_sentence(stream : Stream, protocol : String) : String
      head = "this is an RFC 8441 extended CONNECT stream (:protocol #{protocol.inspect})"
      unless WsCapture.websocket?(protocol)
        return "#{head}. gori relayed it byte-for-byte but did not decode it — that protocol " \
               "is not WebSocket framing, so this stream has no message transcript"
      end
      unless stream.ws_armed?
        return "#{head} — a WebSocket over HTTP/2. gori relayed it byte-for-byte but did not " \
               "decode it: more than #{WsCapture::MAX_STREAMS} such streams were already being " \
               "read on this connection, so this socket has no message transcript"
      end
      "#{head} — a WebSocket over HTTP/2. gori read its frames, so the message transcript " \
      "below is this socket's own. Per-message intercept and Match&Replace are NOT available " \
      "here: both would have to re-frame a DATA payload to a different length, which " \
      "deadlocks against the peer's flow-control window — they run on the HTTP/1.1 Upgrade " \
      "path only. #{extended_connect_lever}"
    end

    # The switch that moves a client's sockets to that path, read live: with it on, this stream
    # exists anyway, and the sentence says why rather than pointing at a switch already thrown.
    private def extended_connect_lever : String
      if Settings.strip_extended_connect?
        "Settings network.strip_extended_connect is on but did not prevent this stream: the " \
        "origin's offer reached the client before it was switched on, or the client did not " \
        "wait for one. It applies from the next connection"
      else
        "Settings network.strip_extended_connect withholds the origin's offer, so a client " \
        "opens its sockets on that path"
      end
    end

    # Called by the relay when the connection closes, to flush any streams still in
    # flight (never got END_STREAM on both halves) so they don't sit Pending forever.
    def finalize_all(reason : String) : Nil
      @mutex.synchronize do
        @streams.each { |id, stream| finalize_stream(id, stream, reason) }
        @streams.clear
      end
    end

    # Whether a decoded head is an INTERIM (1xx) response — the one head a later
    # status-bearing block is allowed to replace. A request head has no `:status` at all and
    # is not interim, so a stray `:status` block on the request side is treated as trailers
    # too rather than replacing the request.
    private def interim_status?(headers : Array({String, String})) : Bool
      code = HeadCodec.pseudo(headers, ":status").try(&.to_i?)
      !code.nil? && code >= 100 && code < 200
    end
  end
end
