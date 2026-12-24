require "./conn"
require "./head_codec"
require "../codec/body"
require "../codec/content_decode"
require "../conn/client_conn"
require "../extractor"
require "../field_sandbox"
require "../../flow_mapper"
require "../head_rewriter"
require "../live_capture"
require "../page_hook"
require "../sink"
require "../upstream"
require "../h2/ws_capture"
require "../../dictionary_transport"
require "../../interceptor"
require "../../media_type"
require "../../outbound"
require "../../sse"
require "../../url"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::H3
    # One request and its response crossing an intercepted HTTP/3 connection (`Relay`).
    #
    # This is the HTTP/3 twin of what `H2::HeadRewrite`, `H2::StreamGate`, `H2::Assembler`
    # and `H2::Extract` do between them, and it runs the same stages in the same order:
    #
    #   request head  → dictionary strip → Match&Replace → Sandbox → short-circuit stub →
    #                   Intercept hold → Sandbox again → body rule → origin
    #   response head → Match&Replace → Intercept hold → body rule → client → extract rules
    #
    # It is one class because it can be: a QUIC stream is its own ordered byte stream with
    # its own flow control, so an exchange is a fiber that reads one stream and writes
    # another, and a second fiber for the answer. HTTP/2's shape — one pump per direction for
    # every stream, HPACK state shared by all of them, a connection window to keep honest
    # while a stream is held — is what those four classes exist to manage, and none of it is
    # here. A held request blocks this exchange's fiber and nothing else (P6).
    #
    # What it shares with HTTP/2 it calls rather than copies: the h1-shaped head the rules
    # and the operator read (`H3::HeadCodec`, over `H2::HeadCodec`), the Sandbox's judgement
    # of a field section (`FieldSandbox`), and the collaborators themselves.
    #
    # ## What gori does not touch on this path
    #
    # * `Alt-Svc`. `network.strip_alt_svc` exists to keep a client off a transport gori
    #   cannot read; a client on this path is already on HTTP/3 and gori is reading it.
    # * Server push. gori sends no `MAX_PUSH_ID`, so an origin may not push (RFC 9114 §4.6).
    # * WebSocket DATA is forwarded unchanged and projected into messages after a 2xx
    #   extended CONNECT answer. Per-message edits belong to the HTTP/1.1 Upgrade path.
    class Exchange
      SCHEME = "https"

      # A message body held in memory for an Intercept hold, and how long its end is waited
      # for before the hold covers the head alone. `H2::StreamGate`'s numbers.
      MAX_HOLD_BODY      = 1 << 20
      HOLD_WAIT_DEADLINE = 5.seconds
      # A body buffered for a body rule or an extract rule: HTTP/1.1's ceiling.
      MAX_RULE_BODY = ClientConn::MAX_REWRITE_BODY
      # Frames a client may put ahead of its request head (reserved types, RFC 9114 §7.2.8).
      MAX_PREAMBLE       = 16
      MAX_PREAMBLE_BYTES = MAX_PREAMBLE * RequestStream::OTHER_KEEP

      # DATA can arrive a packet at a time. Allow a 16 MiB body in 512-byte
      # pieces, but bound the queue even when the events carry no body bytes.
      MAX_BUFFERED_EVENTS   = 32 * 1024
      MAX_BUFFERED_METADATA = 1 << 20
      BUFFER_LIMIT_REASON   = "HTTP/3 read-ahead exceeded its body, metadata or event limit"

      # Fields a stub's HTTP/1.1-shaped head may carry that have no HTTP/3 form (RFC 9114 §4.2).
      H1_ONLY_FIELDS = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te"}

      SANDBOX_MALFORMED_REASON = "h3 sandbox: malformed request headers (missing :method, duplicate pseudo-header or conflicting authority)"
      SANDBOX_OVERSIZED_REASON = "h3 sandbox: the request's header list is past the " \
                                 "#{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB h1 head limit, so its URL cannot be judged"
      CLOSED_WHILE_HELD_REASON = "held at intercept when the h3 connection closed"

      # One side's failure, carried to where the flow is written off.
      private class Cut < Exception
        getter code : UInt64?
        getter? client : Bool

        def initialize(message : String, @client : Bool, @code : UInt64? = nil)
          super(message)
        end
      end

      # The body and the frames retained beside it have independent limits.
      # A hold and a subsequent body rule each count the backlog from the start.
      struct ReadAhead
        getter body = IO::Memory.new
        @metadata = 0_i64
        @events = 0

        def initialize(@limit : Int32)
        end

        def append?(event : Event) : Bool
          @events += 1
          return false if @events > MAX_BUFFERED_EVENTS
          case event
          in Data
            return false if @body.pos + event.bytes.size > @limit
            @body.write(event.bytes)
          in Other
            @metadata += event.payload.size
          in Headers
            @metadata += event.block.size.to_i64 + event.field_size
          end
          @metadata <= MAX_BUFFERED_METADATA
        end
      end

      # One direction of the exchange: where its frames are read from, the ones read ahead of
      # being forwarded, and what is known about the message for the flow.
      private class Leg
        property source : RequestStream?
        property fields : Array(Qpack::Field)?
        property body : Codec::CaptureBuffer
        property trailers : Array(String)?
        property rewrite : Store::Rewrite?
        property intercept_original : Bytes?
        property? intercept_head_only : Bool = false
        @backlog = Deque(Event).new
        @ended = false

        def initialize(@source : RequestStream? = nil)
          @body = Codec::CaptureBuffer.new(Gori::Settings.capture_max)
        end

        # The next frame to forward: one read ahead first, then the stream's.
        def next_event : Event?
          if event = @backlog.shift?
            return event
          end
          return nil if @ended
          event = @source.not_nil!.read_event
          @ended = true if event.nil?
          event
        end

        # Whether the message is over and nothing of it is left to forward.
        def at_end? : Bool
          @backlog.empty? && (@ended || !!@source.try(&.ended?))
        end

        # The rest of the message's body, when it ends within `limit` bytes — and, given
        # `wait`, within that long. nil when it does not. Nothing is lost either way: every
        # frame read here is forwarded later, in the order it arrived. Count
        # metadata separately so trailers don't reduce the body's allowance.
        def buffer(limit : Int32, wait : Time::Span? = nil) : Bytes?
          seen = [] of Event
          ahead = ReadAhead.new(limit)
          deadline = wait.try { |span| Time.instant + span }
          complete = false
          loop do
            if deadline && @backlog.empty? && !@ended
              left = deadline - Time.instant
              break if left <= Time::Span.zero || !@source.not_nil!.wait_readable(left)
            end
            event = next_event
            if event.nil?
              complete = true
              break
            end
            # Keep the event that crosses the limit for the streaming path.
            seen << event
            break unless ahead.append?(event)
          end
          seen.reverse_each { |event| @backlog.unshift(event) }
          complete ? ahead.body.to_slice : nil
        end

        # Swap the buffered body for `body`: one DATA frame where the first one was, ahead of
        # any trailers.
        def replace_body(body : Bytes) : Nil
          out = Deque(Event).new
          placed = body.empty?
          @backlog.each do |event|
            case event
            when Data
              out << Data.new(body) unless placed
              placed = true
            when Headers
              out << Data.new(body) unless placed
              placed = true
              out << event
            else
              out << event
            end
          end
          out << Data.new(body) unless placed
          @backlog = out
        end
      end

      @created_at : Int64
      @request_stopped = false
      @started : Time::Instant
      @up : RequestStream?
      @flow : Channel(Int64)?
      @flow_id : Int64?
      @flow_lock = Mutex.new
      @failure : String?
      @stub : HeadRewriter::Stub?
      @interims : Store::Interims?
      @resp_first_at : Time::Instant?
      @held : Gori::Interceptor::Item?
      @extract_head : Bytes?
      @extract_body : IO::Memory?
      @final_seen = false
      @settled = false
      @pumping = false
      @preamble = [] of Other
      @advisories = [] of String
      @ws : H2::WsCapture?
      @ws_candidate = false
      @ws_accepted = false
      @ws_slot = false
      # The DOM hooks' hold on this request (`PageHook`), and whether the client is being sent
      # the hooked page in place of the one recorded.
      @page : PageHook::Page?
      @hooked = false

      def initialize(@relay : Relay, @client : RequestStream)
        @created_at = (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
        @started = Time.instant
        @req = Leg.new(@client)
        @resp = Leg.new
        @resp_done = Channel(Nil).new(1)
        # What gori writes to the client — the origin's frames relayed, or its own answer (a
        # stub, a sandbox refusal) — is the `in` half of the connection's frame log.
        @client.tap = ->(type : UInt64, payload : Bytes) { @relay.log_frame("in", type, @client.id, payload) }
      end

      # Never raises: this is a spawned fiber's whole body.
      def run : Nil
        serve
      rescue ex : Cut
        fail(ex)
      rescue ex
        fail(Cut.new(ex.message || ex.class.name, client: true))
      ensure
        @resp_done.receive if @pumping
        @ws.try(&.finish)
        settle
        if @ws_accepted
          flow_id.try { |id| @relay.sink.on_tunnel_complete(id) }
        end
        @relay.release_ws_capture if @ws_slot
      end

      private def serve : Nil
        opening = from_client { read_request_head } || return
        fields = admit(opening) || return
        open_ws_capture(fields)
        up = open_upstream || return
        @up = up
        up.tap = ->(type : UInt64, payload : Bytes) { @relay.log_frame("out", type, @client.id, payload) }
        @resp.source = up
        @pumping = true
        spawn(name: "gori-h3-response") { pump_response }
        send_request(up, opening, fields)
      end

      # ---- the two legs' failures ---------------------------------------------------------------

      private def from_client(&)
        yield
      rescue ex : Quic::Error
        raise Cut.new(quic_reason(ex, "client"), client: true, code: ex.application? ? ex.code : nil)
      rescue ex : H3::Error
        raise Cut.new("malformed HTTP/3 from the client: #{ex.message}", client: true)
      rescue ex : Qpack::Error | Varint::Error
        raise Cut.new("malformed HTTP/3 from the client: #{ex.message}", client: true)
      rescue ex : IO::Error
        raise Cut.new("client: #{ex.message}", client: true)
      end

      private def from_origin(&)
        yield
      rescue ex : Quic::Error
        raise Cut.new(quic_reason(ex, "origin"), client: false, code: ex.application? ? ex.code : nil)
      rescue ex : H3::Error
        raise Cut.new("malformed HTTP/3 from the origin: #{ex.message}", client: false)
      rescue ex : Qpack::Error | Varint::Error
        raise Cut.new("malformed HTTP/3 from the origin: #{ex.message}", client: false)
      rescue ex : IO::Error
        raise Cut.new("origin: #{ex.message}", client: false)
      end

      private def quic_reason(ex : Quic::Error, who : String) : String
        if ex.kind.stream?
          "#{who}: #{ex.message}"
        else
          "h3 connection to the #{who} closed: #{ex.message}"
        end
      end

      # The first failure is the flow's; whatever it knocks over afterwards is not news. Both
      # streams are given up so neither fiber is left reading a stream nobody will finish.
      private def fail(cut : Cut) : Nil
        return if @failure
        @failure = cut.message
        code = cut.code
        @client.abort(cut.client? ? Code::REQUEST_CANCELLED : (code || Code::INTERNAL_ERROR)) rescue nil
        @up.try { |up| up.abort(cut.client? ? (code || Code::REQUEST_CANCELLED) : Code::REQUEST_CANCELLED) rescue nil }
        # A fiber of this exchange waiting on the operator has nothing left to forward.
        if (item = @held) && (ic = @relay.interceptor)
          ic.drop(item.id)
        end
      end

      # ---- the request ---------------------------------------------------------------------------

      private def read_request_head : Headers?
        remaining = MAX_PREAMBLE_BYTES.to_u64
        loop do
          event = @client.read_event do |type, length|
            next if type == Frame::HEADERS
            # No request to judge yet. Refuse DATA even when its length is zero.
            if type == Frame::DATA
              @client.abort(Code::FRAME_UNEXPECTED)
              return nil
            end
            if @preamble.size >= MAX_PREAMBLE || length > remaining
              @client.abort(Code::EXCESSIVE_LOAD)
              return nil
            end
            remaining -= length
          end
          case event
          when Headers
            return event
          when Other
            @preamble << event
          else
            return nil
          end
        end
      end

      # Everything that decides whether, and as what, the request goes to the origin. The
      # fields to send, or nil when gori answered or refused it here.
      private def admit(opening : Headers) : Array(Qpack::Field)?
        peer = opening.fields
        return nil if page_report?(peer)
        fields = peer
        @req.fields = fields
        removed = nil.as(Array(String)?)
        if stripped = strip_dictionary(fields)
          fields, removed = stripped
        end
        head = request_head(fields)
        if head && (changed = rewrite_head(@req, fields, head, true, peer))
          fields = changed
          head = request_head(fields)
        end
        note_dictionary_strip(removed, fields) if removed
        if asked = page_fields(peer, fields)
          fields = asked
          head = request_head(fields)
        end
        @req.fields = fields
        return nil if sandbox_refuses?(fields, head)
        return nil if head && stubbed?(fields, head)
        return fields unless head
        held = hold_request(fields, head) || return nil
        unless held.same?(fields)
          fields = held
          @req.fields = fields
          head = request_head(fields)
        end
        rewrite_request_body(fields, head)
      end

      # The h1-shaped text of a request head — what the rules, the Sandbox and the operator
      # read. nil for a field section that is not a request (no `:method`) or has no such
      # form (past the h1 head limit): no rule runs on it and no hold shows it.
      private def request_head(fields : Array(Qpack::Field)) : Bytes?
        return nil unless pseudo(fields, ":method")
        return nil if H2::HeadCodec.h1_head_too_large?(fields)
        HeadCodec.synth_request(fields.map(&.to_tuple), pseudo(fields, ":authority") || @relay.host)
      end

      private def response_head(fields : Array(Qpack::Field)) : Bytes?
        return nil unless pseudo(fields, ":status")
        return nil if H2::HeadCodec.h1_head_too_large?(fields)
        HeadCodec.synth_response(fields.map(&.to_tuple))
      end

      private def pseudo(fields : Array(Qpack::Field), name : String) : String?
        H2::HeadCodec.pseudo_of(fields, name)
      end

      # The stream's own authority, as host and port. A client may reuse one connection for
      # any origin the certificate covers (RFC 9114 §3.3), so it is read per request.
      private def authority_of(fields : Array(Qpack::Field)) : {String, Int32}
        Upstream.split_host_port(pseudo(fields, ":authority") || @relay.host, @relay.port)
      end

      private def strip_dictionary(fields : Array(Qpack::Field)) : {Array(Qpack::Field), Array(String)}?
        return nil unless Gori::Settings.strip_available_dictionary?
        removed = nil.as(Array(String)?)
        kept = fields.reject do |field|
          next false unless Gori::DictionaryTransport.field?(field.name)
          (removed ||= [] of String) << Gori::DictionaryTransport.evidence(field.name, field.value)
          true
        end
        removed ? {kept, removed} : nil
      end

      # Decided from the fields going out, as HTTP/1.1 and HTTP/2 do: a field a rule put back
      # is on the wire again, and the flow must not say it is gone.
      private def note_dictionary_strip(removed : Array(String), sent : Array(Qpack::Field)) : Nil
        present = sent.compact_map { |field| field.name.downcase if Gori::DictionaryTransport.field?(field.name) }
        removed = Gori::DictionaryTransport.unrestored(removed, present)
        return if removed.empty?
        @relay.warn_once(:dictionary) do
          "removed a dictionary field (#{removed.first}) from a request (settings network.strip_available_dictionary)"
        end
        advise(Gori::DictionaryTransport.removal_note(removed))
      end

      # Run the Match&Replace head rules over one head. nil = the fields go out as they are.
      # `H2::HeadRewrite#rewrite`'s steps, in its order, for the reasons written there.
      private def rewrite_head(leg : Leg, fields : Array(Qpack::Field), head : Bytes, request : Bool,
                               peer : Array(Qpack::Field)) : Array(Qpack::Field)?
        rw = @relay.rewriter
        return nil unless rw && rw.active?
        if reason = H2::HeadCodec.h1_unfaithful_reason(fields, request)
          @relay.warn_once(request ? :unfaithful_request : :unfaithful_response) do
            "Match&Replace did not run on a #{request ? "request" : "response"}: #{reason}"
          end
          advise("Match&Replace did not run on this #{request ? "request" : "response"}: #{reason}.")
          return nil
        end
        host = request ? authority_of(fields)[0] : request_host
        hits = [] of Store::RuleRef
        rewritten = request ? rw.rewrite_request(head, host, hits) : rw.rewrite_response(head, host, hits)
        return nil if rewritten == head
        parsed = request ? H2::HeadCodec.parse_request(rewritten, fields) : H2::HeadCodec.parse_response(rewritten, fields)
        unless parsed
          @relay.warn_once(:unparseable) do
            "a Match&Replace rule produced a head that is no longer parseable (stream #{@client.id}) — " \
            "forwarded the original head unchanged"
          end
          return nil
        end
        restored = H2::HeadCodec.restore_content_length(parsed, fields)
        # The head TEXT changed and no field did (the version token, a reason phrase): nothing
        # of it can reach an HTTP/3 wire.
        return nil if restored == fields
        rw.settle_hits(hits, 0, head, without_content_length(restored)) do |text|
          (request ? H2::HeadCodec.parse_request(text, fields) : H2::HeadCodec.parse_response(text, fields))
            .try { |candidate| without_content_length(candidate) }
        end
        original = peer.same?(fields) ? head : (request ? request_head(peer) : response_head(peer))
        leg.rewrite = Store::Rewrite.new(hits.dup, original)
        restored
      end

      private def without_content_length(fields : Array(Qpack::Field)) : Array(Qpack::Field)
        fields.reject { |field| field.name == "content-length" }
      end

      # ---- sandbox -------------------------------------------------------------------------------

      # The hard containment gate. Fails closed: a head whose URL cannot be judged is refused
      # the way an out-of-scope one is.
      private def sandbox_refuses?(fields : Array(Qpack::Field), head : Bytes?) : Bool
        ic = @relay.interceptor
        return false unless ic && ic.sandbox_enabled?
        if head.nil?
          reason = H2::HeadCodec.h1_head_too_large?(fields) ? SANDBOX_OVERSIZED_REASON : SANDBOX_MALFORMED_REASON
          return refuse_malformed(reason)
        end
        return refuse_malformed(SANDBOX_MALFORMED_REASON) if FieldSandbox.malformed?(fields, @relay.port)
        blocked = FieldSandbox.blocked_url(ic, fields, SCHEME, @relay.host, @relay.port) || return false
        refuse_out_of_scope(blocked)
      end

      private def refuse_malformed(reason : String) : Bool
        write_off(reason)
        @client.abort(Code::MESSAGE_ERROR)
        true
      rescue IO::Error
        true
      end

      # HTTP/2 answers a refused stream with RST_STREAM, because a response gori wrote would
      # make it a second HPACK producer on a connection whose table belongs to the origin.
      # There is no shared table here, so the client gets what HTTP/1.1 gives it: a 403 that
      # says why, instead of a cancelled stream a browser reports as a network error.
      private def refuse_out_of_scope(blocked : {String, String, String}) : Bool
        scheme, host, target = blocked
        write_off(Outbound::SANDBOX_ERROR)
        body = ClientConn.sandbox_block_body(Gori::Url.request_url(scheme, host, target)).to_slice
        @client.write_headers([
          Qpack::Field.new(":status", "403"),
          Qpack::Field.new("content-type", "text/plain; charset=utf-8"),
          Qpack::Field.new("content-length", body.size.to_s),
          Qpack::Field.new("x-gori-sandbox", "blocked"),
        ])
        @client.write_data(body)
        @client.finish
        # Whatever of the request is still arriving is not wanted (RFC 9114 §4.1.1).
        @client.stream.stop(Code::NO_ERROR)
        true
      rescue IO::Error
        true
      end

      # Record the request with no answer from an origin: `reason` is its Aborted response.
      private def write_off(reason : String) : Nil
        return if @settled
        @settled = true
        emit_request
        flow_id = self.flow_id || return
        @relay.sink.on_response_deferred(FlowMapper.aborted_response(flow_id, reason,
          duration_us: elapsed_us, interims: @interims))
      end

      # ---- short-circuit stub --------------------------------------------------------------------

      # A `respond` rule answers the request here. Its body is read and recorded, never
      # forwarded, and nothing is dialled — after the Sandbox, before the hold, as on HTTP/1.1.
      private def stubbed?(fields : Array(Qpack::Field), head : Bytes) : Bool
        rw = @relay.rewriter || return false
        method = pseudo(fields, ":method")
        return false if method == "CONNECT"
        stub = rw.short_circuit(head, authority_of(fields)[0]) || return false
        @stub = stub
        # A client that asked for 100-continue is waiting for an answer before it sends a body.
        drain_request unless pseudo(fields, "expect").try(&.downcase) == "100-continue"
        emit_request
        answer_stub(stub, method == "HEAD")
        true
      end

      private def drain_request : Nil
        while event = from_client { @req.next_event }
          case event
          when Data    then @req.body.write(event.bytes)
          when Headers then @req.trailers = trailer_names(event.fields)
          end
        end
      end

      private def answer_stub(stub : HeadRewriter::Stub, head_only : Bool) : Nil
        stub.delay.try { |span| sleep span }
        if fault = stub.fault
          hung = stub.hang || Store::RespondArgs::DEFAULT_HANG_MS.milliseconds
          sleep hung if fault.hang?
          code, done = case fault
                       in .reset? then {Code::INTERNAL_ERROR, "injected reset (H3_INTERNAL_ERROR)"}
                       in .hang?  then {Code::REQUEST_CANCELLED, "injected hang (released after #{hung.total_seconds.round(1)}s)"}
                       in .close? then {Code::REQUEST_CANCELLED, "injected close (H3_REQUEST_CANCELLED)"}
                       end
          write_off(done)
          @client.abort(code)
          return
        end
        status = stub.status
        omit_length = status == 204 || status < 200
        send_body = !head_only && !omit_length && status != 304 && !stub.body.empty?
        fields = stub_fields(stub, omit_length)
        @client.write_headers(fields)
        if status < 200
          # A 1xx promises a final response that never follows, as HTTP/1.1 says.
          write_off("short-circuit stub answered with a non-final #{status}; no final response follows")
          @client.abort(Code::REQUEST_CANCELLED)
          return
        end
        @client.write_data(stub.body) if send_body
        @client.finish
        @client.stream.stop(Code::NO_ERROR) unless @req.at_end?
        @resp.fields = fields
        @resp.body.write(stub.body) if send_body
        @final_seen = true
      rescue IO::Error
        @failure ||= "the client left before the short-circuit answer"
      end

      # The stub's head as fields, its length the body gori sends.
      private def stub_fields(stub : HeadRewriter::Stub, omit_length : Bool) : Array(Qpack::Field)
        status_only = [Qpack::Field.new(":status", stub.status.to_s)]
        fields = H2::HeadCodec.parse_response(stub.head + "\r\n".to_slice, status_only) || status_only
        fields.reject! { |field| H1_ONLY_FIELDS.includes?(field.name) || field.name == "content-length" }
        fields << Qpack::Field.new("content-length", stub.body.size.to_s) unless omit_length
        fields
      end

      # ---- intercept -----------------------------------------------------------------------------

      # Hold the request for the operator when Intercept wants it. The fields to send — the
      # same array when nothing changed — or nil when it was dropped or refused.
      private def hold_request(fields : Array(Qpack::Field), head : Bytes) : Array(Qpack::Field)?
        ic = @relay.interceptor || return fields
        host, port = authority_of(fields)
        method = pseudo(fields, ":method") || "GET"
        target = pseudo(fields, ":path") || "/"
        # The head, even when the hold will carry a body: a `header:` term is a question
        # about the head on every protocol.
        return fields unless ic.intercepts_request?(method: method, host: host, target: target,
                               scheme: SCHEME, port: port, head: head)
        waits = pseudo(fields, "expect").try(&.downcase) == "100-continue"
        body = holdable_body(@req, fields, streaming: waits) { from_client { yield_buffer(@req) } }
        item = ic.enqueue_request(join(head, body), method: method, target: target, host: host, port: port,
          scheme: SCHEME, edit_refusal: edit_refusal(fields, true), head_only: body.nil?, http3: true)
        return fields unless item
        decision = await(item)
        if @relay.closing?
          raise Cut.new(CLOSED_WHILE_HELD_REASON, client: true)
        end
        if decision.action.drop?
          write_off(Gori::Interceptor::DROP_REQUEST_REASON)
          @client.abort(Code::REQUEST_CANCELLED)
          return nil
        end
        sent = apply_edit(@req, fields, item, decision, body, true)
        # The judgement made before the hold was about the head as it arrived, under the
        # scope as it was then. Both may have changed while it waited.
        return nil if sandbox_refuses?(sent, request_head(sent))
        sent
      end

      # Hold the final response head. The fields to deliver, or nil when it was dropped.
      private def hold_response(fields : Array(Qpack::Field), head : Bytes, status : Int32) : Array(Qpack::Field)?
        ic = @relay.interceptor || return fields
        request = @req.fields || return fields
        host, port = authority_of(request)
        method = pseudo(request, ":method") || "GET"
        target = pseudo(request, ":path") || "/"
        return fields unless ic.intercepts_response?(method: method, host: host, target: target,
                               scheme: SCHEME, port: port, status: status, head: head)
        body = holdable_body(@resp, fields, streaming: streaming_type?(fields)) { from_origin { yield_buffer(@resp) } }
        # HTTP/3 has no reason phrase (RFC 9114 §4.3.2): the item's own target is the status.
        item = ic.enqueue_response(join(head, body), flow_id: emitted? ? flow_id : nil, method: method,
          target: status.to_s, host: host, port: port, scheme: SCHEME,
          edit_refusal: edit_refusal(fields, false), head_only: body.nil?, request_target: target, http3: true)
        return fields unless item
        decision = await(item)
        return nil if @failure
        raise Cut.new(CLOSED_WHILE_HELD_REASON, client: true) if @relay.closing?
        if decision.action.drop?
          fail(Cut.new(Gori::Interceptor::DROP_RESPONSE_REASON, client: true))
          return nil
        end
        apply_edit(@resp, fields, item, decision, body, false)
      end

      private def await(item : Gori::Interceptor::Item) : Gori::Interceptor::Decision
        @held = item
        # A client can cancel this one request and keep its connection, which nothing here is
        # reading to find out. Marked like an HTTP/1.1 hold, not dropped: the operator may be
        # editing it. `client_gone` only sets a flag, so it may run inside ngtcp2's callback.
        ic = @relay.interceptor
        @client.stream.on_peer_stop = ->(_code : UInt64) { ic.try(&.client_gone(item.id)); nil }
        ic.try(&.client_gone(item.id)) if @client.stream.peer_stopped?
        @relay.await(item)
      ensure
        @client.stream.on_peer_stop = nil
        @held = nil
      end

      private def yield_buffer(leg : Leg) : Bytes?
        leg.buffer(MAX_HOLD_BODY, HOLD_WAIT_DEADLINE)
      end

      # The body a hold shows and lets the operator edit, or nil for a hold on the head
      # alone: a message that streams, declares no length or one over the ceiling, or does
      # not end within the wait. The block reads it (its leg's errors are its own).
      private def holdable_body(leg : Leg, fields : Array(Qpack::Field), *, streaming : Bool, & : -> Bytes?) : Bytes?
        return Bytes.empty if leg.at_end?
        return nil if streaming
        length = declared_length(fields)
        return nil unless length && length <= MAX_HOLD_BODY
        yield
      end

      private def join(head : Bytes, body : Bytes?) : Bytes
        return head if body.nil? || body.empty?
        joined = Bytes.new(head.size + body.size)
        head.copy_to(joined)
        body.copy_to(joined + head.size)
        joined
      end

      # Why an edit to this held head cannot be applied, or nil — known at hold time, so the
      # surface can refuse before the operator writes one (`H2::StreamGate#edit_refusal`).
      private def edit_refusal(fields : Array(Qpack::Field), request : Bool) : String?
        reason = H2::HeadCodec.h1_unfaithful_reason(fields, request) || return nil
        "gori will not apply an edit to this HTTP/3 message: #{reason}. The h1 text form shown " \
        "here is lossy for it, so an edit would be applied to a different message than the one " \
        "the peer sent — the fields go out exactly as they arrived"
      end

      # The operator's bytes, back as fields. An edit gori cannot apply is refused whole:
      # the peer's head goes with the peer's body.
      private def apply_edit(leg : Leg, fields : Array(Qpack::Field), item : Gori::Interceptor::Item,
                             decision : Gori::Interceptor::Decision, body : Bytes?, request : Bool) : Array(Qpack::Field)
        bytes = decision.bytes
        return fields if bytes == item.raw
        head, has_body = Gori::Interceptor.split_edit(bytes)
        typed = has_body ? bytes[head.size..] : Bytes.empty
        parsed = request ? H2::HeadCodec.parse_request(head, fields) : H2::HeadCodec.parse_response(head, fields)
        unless parsed
          @relay.warn_once(:edit_refused) do
            "an intercept edit is not a head gori can send as HTTP/3 (stream #{@client.id}) — the message went out as it arrived"
          end
          return fields
        end
        if body
          # The hold covered the body, so the operator's bytes ARE the message: both halves
          # go out as written, a `content-length` that disagrees with the body included (P7).
          leg.replace_body(typed) unless typed == body
        else
          unless typed.empty?
            @relay.warn_once(:edit_body) do
              "an intercept edit added a body (stream #{@client.id}) — this hold covers the head only, " \
              "so the body was ignored"
            end
            # A length that agrees with a body gori is not sending describes nothing; the
            # peer's own goes back.
            parsed = H2::HeadCodec.restore_content_length(parsed, fields) if declared_length(parsed) == typed.size
          end
        end
        leg.intercept_original = item.raw
        leg.intercept_head_only = body.nil?
        parsed
      end

      # ---- body rules ----------------------------------------------------------------------------

      private def rewrite_request_body(fields : Array(Qpack::Field), head : Bytes?) : Array(Qpack::Field)
        rw = @relay.rewriter
        return fields unless rw && head
        host = authority_of(fields)[0]
        return fields if pseudo(fields, ":method") == "CONNECT" || !rw.rewrites_request_body_for_host?(host)
        return fields if @req.at_end?
        reason = if declared_length(fields).nil?
                   "it declares no content-length, so it may be a stream whose client waits for the reply before ending it"
                 elsif pseudo(fields, "expect").try(&.downcase) == "100-continue"
                   "it asks for 100-continue, which the origin can only answer once it has the head"
                 else
                   unbufferable_reason(fields, head)
                 end
        return skip_body_rule(fields, "request", reason) if reason
        body = from_client { @req.buffer(MAX_RULE_BODY) }
        return skip_body_rule(fields, "request", BUFFER_LIMIT_REASON) unless body
        apply_body_rule(rw, @req, fields, head, body, host, true)
      end

      private def rewrite_response_body(fields : Array(Qpack::Field), head : Bytes) : Array(Qpack::Field)
        rw = @relay.rewriter || return fields
        host = request_host
        return fields unless rw.rewrites_response_body_for_host?(host)
        return fields if @resp.at_end? || request_method == "CONNECT" || streaming_type?(fields)
        if reason = unbufferable_reason(fields, head)
          return skip_body_rule(fields, "response", reason)
        end
        body = from_origin { @resp.buffer(MAX_RULE_BODY) }
        return skip_body_rule(fields, "response", BUFFER_LIMIT_REASON) unless body
        apply_body_rule(rw, @resp, fields, head, body, host, false)
      end

      # A body HTTP/1.1 would not buffer for a rule either.
      private def unbufferable_reason(fields : Array(Qpack::Field), head : Bytes) : String?
        return "it arrived compressed and gori never decompresses on the wire path" if Codec::ContentDecode.content_encoded?(head)
        length = declared_length(fields)
        return nil unless length && length > MAX_RULE_BODY
        "it declares #{length} bytes, over the #{MAX_RULE_BODY}-byte ceiling gori buffers a body to rewrite"
      end

      private def skip_body_rule(fields : Array(Qpack::Field), what : String, reason : String) : Array(Qpack::Field)
        advise("A body rule did not run on this #{what}: #{reason}.")
        fields
      end

      private def apply_body_rule(rw : HeadRewriter, leg : Leg, fields : Array(Qpack::Field), head : Bytes,
                                  body : Bytes, host : String, request : Bool) : Array(Qpack::Field)
        return fields if body.empty?
        hits = [] of Store::RuleRef
        rewritten = request ? rw.rewrite_request_body(body, host, hits) : rw.rewrite_response_body(body, host, hits)
        rw.settle_hits(hits, 0, body, rewritten) { |bytes| bytes }
        return fields if rewritten == body
        leg.replace_body(rewritten)
        prior = leg.rewrite
        kept = body.size > Gori::Settings.capture_max ? body[0, Gori::Settings.capture_max].dup : body
        leg.rewrite = Store::Rewrite.new(prior ? prior.hits + hits : hits, prior.try(&.head) || head, kept)
        # The length describes the body gori sends now; a message that declared none still
        # declares none.
        with_length(fields, rewritten.size)
      end

      # One `content-length`, and a number: anything else is not a length gori acts on.
      private def declared_length(fields : Array(Qpack::Field)) : Int32?
        values = fields.select { |field| field.name == "content-length" }
        return nil unless values.size == 1
        length = values[0].value.to_i?(whitespace: false)
        length if length && length >= 0
      end

      # A response that is read as it arrives: buffering it for a hold or a rule would stall
      # the thing it is for.
      private def streaming_type?(fields : Array(Qpack::Field)) : Bool
        type = pseudo(fields, "content-type")
        Sse.sse?(type) || MediaType.ndjson?(type) || MediaType.mixed_replace?(type) ||
          !!type.try(&.downcase.starts_with?("application/grpc"))
      end

      # ---- to the origin -------------------------------------------------------------------------

      private def open_upstream : RequestStream?
        @relay.open_upstream
      rescue ex : IO::Error
        # Nothing of this request reached the origin, which is exactly what REQUEST_REJECTED
        # tells a client: safe to send again, on another connection (RFC 9114 §8.1).
        @failure = "the origin connection took no new request: #{ex.message}"
        @relay.origin_refuses(@client.id)
        @client.abort(Code::REQUEST_REJECTED) rescue nil
        nil
      end

      private def send_request(up : RequestStream, opening : Headers, fields : Array(Qpack::Field)) : Nil
        from_origin do
          @preamble.each { |frame| forward_other(up, frame) }
          write_head(up, opening, fields)
        end
        # An origin that has what it wants of the request says so with STOP_SENDING, often
        # beside an early answer (RFC 9114 §4.1). A write in flight learns of it by failing;
        # a request that is waiting on its client would not, so it is told here.
        up.stream.on_peer_stop = ->(_code : UInt64) do
          spawn(name: "gori-h3-stop") { stop_request(up) }
          nil
        end
        loop do
          begin
            event = from_client { @req.next_event }
            case event
            in Data
              @req.body.write(event.bytes)
              from_origin { up.write_data(event.bytes) }
              @ws.try { |ws| ws.push("out", event.bytes) if ws.active? }
            in Headers
              @req.trailers = trailer_names(event.fields)
              from_origin { write_head(up, event, event.fields) }
            in Other
              from_origin { forward_other(up, event) }
            in Nil
              # The row before the FIN: the origin can answer the moment it sees the end, and
              # a response appended to its flow while open (an event stream) needs the row.
              emit_request
              from_origin { up.finish }
              break
            end
          rescue ex : Cut
            raise ex unless up.stream.peer_stopped?
            # That is the request's end, not the exchange's: the client is told the same
            # thing, and the response carries on.
            stop_request(up)
            break
          end
        end
        emit_request
      end

      # Pass the origin's STOP_SENDING on to the client, once. Stopping the client's stream
      # is also what wakes a request loop waiting on it.
      private def stop_request(up : RequestStream) : Nil
        return if @request_stopped || emitted? || @failure
        @request_stopped = true
        advise("The origin stopped reading the request before its end.")
        @client.stream.stop(up.stream.stop_code || Code::NO_ERROR)
      rescue IO::Error
      end

      # A field section, to the other leg. The peer's own HEADERS frame when gori changed no
      # field and the block leans on no dynamic table (Required Insert Count 0, RFC 9204
      # §4.5.1) — the bytes that arrived are then the bytes that leave. Otherwise gori's
      # encoding of the fields.
      private def write_head(to : RequestStream, arrived : Headers, fields : Array(Qpack::Field)) : Nil
        block = arrived.block
        if !block.empty? && block[0] == 0 && (fields.same?(arrived.fields) || fields == arrived.fields)
          to.write_raw(Frame.encode(Frame::HEADERS, block))
          to.tap.try(&.call(Frame::HEADERS, block))
        else
          to.write_headers(fields)
        end
      end

      # A frame gori gives no meaning (a reserved or unknown type) crosses as it arrived.
      # One too large to have been kept whole cannot.
      private def forward_other(to : RequestStream, frame : Other) : Nil
        if frame.payload.size.to_u64 == frame.length
          to.write_frame(frame.type, frame.payload)
        else
          advise("A #{frame.length}-byte #{Frame.name(frame.type)} frame was not relayed: gori keeps at most " \
                 "#{RequestStream::OTHER_KEEP} bytes of a frame it does not read.")
        end
      end

      private def trailer_names(fields : Array(Qpack::Field)) : Array(String)
        fields.map(&.name)
      end

      # ---- the response --------------------------------------------------------------------------

      private def pump_response : Nil
        relay_response
      rescue ex : Cut
        fail(ex)
      rescue ex
        fail(Cut.new(ex.message || ex.class.name, client: false))
      ensure
        @resp_done.send(nil)
      end

      private def relay_response : Nil
        loop do
          event = from_origin { @resp.next_event }
          @resp_first_at ||= Time.instant
          case event
          in Headers
            if @final_seen
              @resp.trailers = trailer_names(event.fields)
              from_client { write_head(@client, event, event.fields) }
            elsif interim?(event.fields)
              relay_interim(event)
            else
              return unless final_head(event)
            end
          in Data
            record_body(event.bytes) unless @hooked
            from_client { @client.write_data(event.bytes) }
            @ws.try { |ws| ws.push("in", event.bytes) if ws.active? }
          in Other
            from_client { forward_other(@client, event) }
          in Nil
            from_client { @client.finish }
            offer_extract_body
            break
          end
        end
      end

      # A parseable status below 200. An unparseable one is a final head, as HTTP/1.1 reads
      # it (status 0) and HTTP/2 does.
      private def interim?(fields : Array(Qpack::Field)) : Bool
        status = pseudo(fields, ":status").try(&.to_i?)
        !status.nil? && status < 200
      end

      # A 1xx goes on as it arrived: no rule, no hold, as on the other transports.
      private def relay_interim(event : Headers) : Nil
        status = pseudo(event.fields, ":status").try(&.to_i?) || 0
        tuples = event.fields.map(&.to_tuple)
        interims = (@interims ||= Store::Interims.new)
        if H2::HeadCodec.h1_head_too_large?(tuples)
          interims.omit
        else
          interims.add(status, HeadCodec.synth_response(tuples))
        end
        from_client { write_head(@client, event, event.fields) }
      end

      # The final response head through its stages, then to the client. False when the
      # response was dropped at Intercept.
      private def final_head(event : Headers) : Bool
        @final_seen = true
        peer = event.fields
        fields = peer
        @resp.fields = fields
        head = response_head(fields)
        if head && (changed = rewrite_head(@resp, fields, head, false, peer))
          fields = changed
          head = response_head(fields)
          @resp.fields = fields
        end
        status = pseudo(fields, ":status").try(&.to_i?) || 0
        if head
          held = hold_response(fields, head, status) || return false
          unless held.same?(fields)
            fields = held
            head = response_head(fields) || head
            status = pseudo(fields, ":status").try(&.to_i?) || 0
          end
          fields = rewrite_response_body(fields, head)
          @resp.fields = fields
          hooked = hook_page(fields)
        end
        arm_live_capture(fields, status)
        from_client { write_head(@client, event, hooked.try(&.[0]) || fields) }
        if @ws_candidate && status >= 200 && status < 300
          @ws_accepted = true
          if ws = @ws
            cap = @req.body
            ws.activate(cap.total > 0 && !cap.truncated? ? cap.to_slice.dup : nil)
          end
          # A live tunnel may not FIN for hours. Put its accepted response in History now.
          emit_response(Store::FlowState::Pending, nil)
        elsif @ws_candidate
          # A refusal's DATA is an HTTP error body. Free its capture slot without waiting
          # for a client that may leave the CONNECT request half open.
          @ws = nil
          if @ws_slot
            @relay.release_ws_capture
            @ws_slot = false
          end
        end
        start_extract(fields, status)
        hooked.try { |(_, page)| record_body(page) }
        true
      end

      # ---- DOM hooks (`PageHook`) ----------------------------------------------------------------

      # A report from a hooked page is gori's own traffic: answered here, whether or not the
      # hooks are still on, and left out of History and the frame log. True when it was one.
      private def page_report?(fields : Array(Qpack::Field)) : Bool
        hook = @relay.rewriter.try(&.page_hook) || return false
        target = pseudo(fields, ":path")
        return false unless target && hook.report?(target)
        @client.tap = nil
        body = IO::Memory.new
        while event = from_client { @req.next_event }
          body.write(event.bytes) if event.is_a?(Data) && body.size + event.bytes.size <= PageHook::MAX_REPORT
        end
        from_client do
          @client.write_headers([Qpack::Field.new(":status", "204"), Qpack::Field.new("cache-control", "no-store")])
          @client.finish
        end
        host, port = authority_of(fields)
        hook.report(target, SCHEME, host, port, body.to_slice)
        true
      end

      # The request fields for a page the DOM hooks took, or nil to leave `fields` alone. Whether
      # it is a page is read off `peer`, the client's own fields.
      private def page_fields(peer : Array(Qpack::Field), fields : Array(Qpack::Field)) : Array(Qpack::Field)?
        hook = @relay.rewriter.try(&.page_hook)
        return nil unless hook && hook.active? && H2::HeadCodec.h1_unfaithful_reason(fields, true).nil?
        own = request_head(peer) || return nil
        head = request_head(fields) || return nil
        host, port = authority_of(fields)
        @page = page = hook.page(own, SCHEME, host, port) || return nil
        H2::HeadCodec.parse_request(page.request_head(head), fields)
      end

      # The hooked page's head, with its body queued in place of the origin's, and the origin's
      # body for the record. nil when the page goes out as it is.
      private def hook_page(fields : Array(Qpack::Field)) : {Array(Qpack::Field), Bytes}?
        page = @page || return nil
        head = response_head(fields)
        return nil unless head && page.takes?(head)
        why = if @resp.intercept_original
                "it was edited at Intercept, and an edit is sent exactly as written"
              elsif @resp.at_end?
                "it has no body"
              elsif reason = H2::HeadCodec.h1_unfaithful_reason(fields, false)
                "its header fields have no HTTP/1.1 text form (#{reason})"
              end
        return page.give_up(why) if why
        wait = ClientConn.stream_body_wait if declared_length(fields).nil?
        body = from_origin { @resp.buffer(MAX_RULE_BODY, wait) }
        unless body
          late = "it had not ended after #{wait.total_seconds.round(1)} s, or " if wait
          return page.give_up("#{late}it is larger than #{MAX_RULE_BODY} bytes")
        end
        page_body = page.response_body(head, body)
        return nil unless page.taken?
        served = H2::HeadCodec.parse_response(page.response_head(head), fields)
        return page.give_up("gori could not edit its header fields") unless served
        @resp.replace_body(page_body)
        @hooked = true
        {with_length(served, page_body.size), body}
      end

      private def with_length(fields : Array(Qpack::Field), size : Int32) : Array(Qpack::Field)
        fields.map do |field|
          field.name == "content-length" ? Qpack::Field.new(field.name, size.to_s, field.never_indexed?) : field
        end
      end

      private def record_body(bytes : Bytes) : Nil
        @resp.body.write(bytes)
        copy_for_extract(bytes)
      end

      private def open_ws_capture(fields : Array(Qpack::Field)) : Nil
        return unless pseudo(fields, ":method") == "CONNECT"
        protocol = pseudo(fields, ":protocol") || return
        return unless H2::WsCapture.websocket?(protocol)
        @ws_candidate = true
        @ws_slot = @relay.claim_ws_capture
        advise("RFC 9220 extended CONNECT (:protocol #{protocol.inspect}): WebSocket over HTTP/3; " \
               "#{@ws_slot ? "message frames are captured" : "message capture is full on this connection"}. " \
               "Per-message intercept and Match&Replace are available on HTTP/1.1 Upgrade only.")
        # The request half stays open for the life of a WebSocket. Its History row must exist
        # before any frame can be attached, including a frame sent before the 2xx answer.
        emit_request
        if @ws_slot
          if id = flow_id
            @ws = H2::WsCapture.new(id, @relay.sink)
          end
        end
      end

      # An event-stream response is appended to the flow while it is open (#1631), as on the
      # other transports. Only once the request has its row: there is nothing to append to
      # before that.
      private def arm_live_capture(fields : Array(Qpack::Field), status : Int32) : Nil
        return if @resp.at_end? || !emitted? || request_method == "CONNECT"
        content_type = pseudo(fields, "content-type")
        return unless Sse.sse?(content_type)
        head_bytes = response_head(fields) || return
        flow_id = self.flow_id || return
        head = Store::CapturedResponse.new(
          flow_id: flow_id, status: status, head: head_bytes, content_type: content_type,
          content_encoding: pseudo(fields, "content-encoding"), ttfb_us: ttfb_us,
          state: Store::FlowState::Pending)
        @resp.body = LiveCapture.new(Gori::Settings.capture_max, 0_i64, @relay.sink, head, Sse::Arrivals.for(head.head, false))
      end

      # ---- extract rules -------------------------------------------------------------------------

      # Extract rules read the DELIVERED response: after the rules and any edit. The head at
      # once when no rule wants the body; with the body, at its end.
      private def start_extract(fields : Array(Qpack::Field), status : Int32) : Nil
        extractor = @relay.extractor
        return unless extractor && extractor.extracts? && status >= 200
        head = response_head(fields) || return
        @extract_head = head
        host = request_host
        type = pseudo(fields, "content-type")
        copies = !@resp.at_end? && request_method != "CONNECT" && extractor.extracts_body_for_host?(host) &&
                 !Sse.sse?(type) && !MediaType.mixed_replace?(type)
        if copies
          @extract_body = IO::Memory.new
        else
          offer_extract(nil)
        end
      end

      private def copy_for_extract(bytes : Bytes) : Nil
        copy = @extract_body || return
        if copy.pos + bytes.size > MAX_RULE_BODY
          @extract_body = nil
          offer_extract(nil)
        else
          copy.write(bytes)
        end
      end

      private def offer_extract_body : Nil
        copy = @extract_body || return
        @extract_body = nil
        offer_extract(copy.to_slice)
      end

      private def offer_extract(body : Bytes?) : Nil
        extractor = @relay.extractor || return
        head = @extract_head || return
        request = @req.fields || return
        delivered = @resp.fields || return
        host, port = authority_of(request)
        extractor.observe_response(head, body,
          method: pseudo(request, ":method") || "GET", host: host, target: pseudo(request, ":path") || "/",
          scheme: SCHEME, status: pseudo(delivered, ":status").try(&.to_i?) || 0,
          flow_id: emitted? ? flow_id : nil, port: port)
      end

      private def request_host : String
        authority_of(@req.fields || [] of Qpack::Field)[0]
      end

      private def request_method : String?
        @req.fields.try { |fields| pseudo(fields, ":method") }
      end

      # ---- the flow ------------------------------------------------------------------------------

      private def advise(text : String) : Nil
        @advisories << text unless @advisories.includes?(text)
      end

      private def advisory : String?
        note = @page.try(&.note)
        return @advisories.empty? ? nil : @advisories.join("\n") unless note
        (@advisories + [note]).join("\n")
      end

      private def emitted? : Bool
        !(@flow.nil? && @flow_id.nil?)
      end

      # The flow's id, once its row is committed. Either fiber may ask, and the answer comes
      # down a channel that delivers it once.
      private def flow_id : Int64?
        @flow_lock.synchronize do
          if future = @flow
            @flow = nil
            @flow_id = future.receive
          end
          @flow_id
        end
      end

      private def elapsed_us : Int64
        (Time.instant - @started).total_microseconds.to_i64
      end

      private def ttfb_us : Int64?
        @resp_first_at.try { |at| (at - @started).total_microseconds.to_i64 }
      end

      # A header list with no h1 text form is stored as the part of it that has one.
      private def storable(tuples : Array({String, String}), what : String) : Array({String, String})
        return tuples unless H2::HeadCodec.h1_head_too_large?(tuples)
        budget = Codec::Http1::MAX_HEAD_BYTES // 2
        used = 0
        kept = tuples.select do |name, value|
          size = name.bytesize + value.bytesize + 4
          next false if used + size > budget
          used += size
          true
        end
        advise("The #{what}'s header list is past the #{Codec::Http1::MAX_HEAD_BYTES // 1024} KiB h1 head limit: " \
               "the stored head keeps the #{kept.size} of its #{tuples.size} fields that fit.")
        kept
      end

      private def emit_request : Nil
        return if emitted?
        fields = @req.fields || return
        tuples = storable(fields.map(&.to_tuple), "request")
        method = H2::HeadCodec.pseudo(tuples, ":method") || "GET"
        authority = H2::HeadCodec.pseudo(tuples, ":authority") || @relay.host
        host, port = Upstream.split_host_port(authority, @relay.port)
        protocol = method == "CONNECT" ? H2::HeadCodec.pseudo(tuples, ":protocol") : nil
        capture = @req.body
        body = capture.total == 0 ? nil : capture.to_slice
        stub = @stub
        captured = Store::CapturedRequest.new(
          created_at: @created_at, scheme: H2::HeadCodec.pseudo(tuples, ":scheme") || SCHEME,
          host: host, port: port, method: method, target: H2::HeadCodec.pseudo(tuples, ":path") || "/",
          http_version: "HTTP/3", head: HeadCodec.synth_request(tuples, authority, @req.trailers, protocol: protocol),
          body: body, sni: @relay.host, alpn: "h3", tls_version: "TLSv1.3",
          body_truncated: capture.truncated?, body_size: capture.total,
          # The frame log's link (`h2_*` are the columns' names; the log is both protocols').
          h2_conn_id: @relay.frames_id > 0 ? @relay.frames_id : nil, h2_stream_id: @client.id,
          advisory: advisory, connect_protocol: protocol, source: FlowSource::Kind::Proxy,
          intercept_original: with_passed_body(@req, body),
          short_circuited: !stub.nil?, source_ref: stub.try(&.ref.presence))
        captured.rewrite = @req.rewrite
        @flow = @relay.sink.on_request_deferred(captured)
      end

      private def emit_response(state : Store::FlowState, error : String?) : Nil
        flow_id = self.flow_id || return
        fields = @resp.fields || return
        tuples = storable(fields.map(&.to_tuple), "response")
        capture = @resp.body
        body = capture.total == 0 ? nil : capture.to_slice
        stub = @stub
        captured = Store::CapturedResponse.new(
          flow_id: flow_id, status: (H2::HeadCodec.pseudo(tuples, ":status") || "0").to_i? || 0,
          head: HeadCodec.synth_response(tuples, @resp.trailers), body: body,
          body_truncated: capture.truncated?, body_size: capture.total,
          content_type: H2::HeadCodec.pseudo(tuples, "content-type"),
          content_encoding: H2::HeadCodec.pseudo(tuples, "content-encoding"),
          state: state, error: error || stub.try(&.error),
          # A stub had no round trip to measure.
          ttfb_us: stub ? nil : ttfb_us, duration_us: stub ? nil : elapsed_us,
          advisory: advisory, interims: @interims)
        captured.rewrite = @resp.rewrite
        captured.intercept_original = with_passed_body(@resp, body)
        if capture.is_a?(LiveCapture)
          captured.live = true
          captured.event_times = capture.event_times
        end
        @relay.sink.on_response_deferred(captured)
      end

      # An Intercept original whose hold covered the head only, completed with the body that
      # passed untouched.
      private def with_passed_body(leg : Leg, body : Bytes?) : Bytes?
        original = leg.intercept_original
        return original unless original && leg.intercept_head_only? && body && !body.empty?
        original + body
      end

      # Write the flow off, once, however the exchange ended.
      private def settle : Nil
        return if @settled
        @settled = true
        return unless @req.fields
        emit_request
        reason = @failure
        # A body cut short is still offered, as HTTP/1.1 offers a truncated one.
        offer_extract_body
        if @final_seen && @resp.fields
          emit_response(reason ? Store::FlowState::Aborted : Store::FlowState::Complete, reason)
        else
          flow_id = self.flow_id || return
          @relay.sink.on_response_deferred(FlowMapper.aborted_response(flow_id,
            reason || "the origin ended the stream without a response",
            ttfb_us: ttfb_us, duration_us: elapsed_us, interims: @interims))
        end
      rescue ex
        ::Log.warn(exception: ex) { "h3 #{@relay.host}: a flow could not be recorded" }
      end
    end
  end
{% end %}
