require "./frame"
require "./assembler"
require "./head_rewrite"
require "./stream_gate"
require "./extract"
require "./connect_offer"
require "../head_rewriter"
require "../extractor"
require "../sink"
require "../socket_tuning"
require "../../time_slice"
require "../../interceptor"

module Gori::Proxy::H2
  # A transparent HTTP/2 relay. Once ALPN negotiated "h2" on BOTH the client and
  # upstream legs, gori forwards the client preface and every subsequent frame in
  # both directions byte-faithfully (P7), capturing each raw frame to the sink.
  #
  # Forwarding happens BEFORE capture so a slow writer never delays the peer (same
  # discipline as the WebSocket relay). The ONE exception is a header block when a
  # `rewriter` is wired in: a rewritten head does not exist to forward until END_HEADERS
  # has arrived and the rules have run. See `HeadRewrite` for why that costs nothing here
  # and why DATA deliberately keeps the forward-first path (#492 step 2).
  #
  # With neither a `rewriter` nor an `interceptor` this is exactly the byte-faithful relay it
  # has always been — no head pipeline, and no locking on the frame path.
  #
  # An `interceptor` adds a `StreamGate` per direction, which holds streams INDIVIDUALLY: the
  # pump never blocks on a human, so a held stream does not freeze the connection (#492 step 3).
  # The same gates carry Match&Replace BODY rules (#1628) when one is live for this host.
  #
  # One connection-level frame is not relayed as read when the operator asks: the origin's
  # SETTINGS frame, minus its extended CONNECT offer (`next_frame`, #1896).
  class Relay
    @stop : Channel(Nil)?

    # `scheme` is the TRANSPORT's ("https" over the TLS tunnel, "http" for h2c), which is what
    # the gates judge a stream's URL on (`StreamGate#@scheme`).
    def self.run(client : IO, upstream : IO, host : String, port : Int32, sink : FlowSink,
                 rewriter : Proxy::HeadRewriter? = nil, interceptor : Gori::Interceptor? = nil,
                 extractor : Proxy::ResponseExtract? = nil, scheme : String = "https") : Nil
      new(client, upstream, host, port, sink, rewriter, interceptor, extractor, scheme).run
    end

    def initialize(@client : IO, @upstream : IO, @host : String, @port : Int32, @sink : FlowSink,
                   @rewriter : Proxy::HeadRewriter? = nil, @interceptor : Gori::Interceptor? = nil,
                   @extractor : Proxy::ResponseExtract? = nil, @scheme : String = "https")
      @client_socket = SocketTuning.underlying_socket(@client).as?(TCPSocket)
      @stop = @client_socket.try(&.gori_proxy_stop_signal)
    end

    def run : Nil
      conn_id = @sink.on_h2_open(@host, @port, "h2")
      assembler = Assembler.new(@sink, @host, @port, conn_id, scheme: @scheme)
      begin
        return if capture_stopped?
        @client_socket.try { |socket| socket.gori_proxy_upstream = SocketTuning.underlying_socket(@upstream) }
        # The client preface (RFC 7540 §3.5) precedes any frame; forward verbatim.
        preface = Frame.read_preface(@client)
        return if capture_stopped?
        @upstream.write(preface)
        @upstream.flush

        out_gate, in_gate = gates(conn_id, assembler)
        done = Channel(Nil).new(2)
        spawn { pump(@client, @upstream, conn_id, "out", assembler, out_gate); done.send(nil) }
        spawn { pump(@upstream, @client, conn_id, "in", assembler, in_gate); done.send(nil) }
        await_pumps(done)
      rescue
        # handshake/preface failure: nothing decodable to relay
      ensure
        # Flush any stream still open at connection close (never got END_STREAM on
        # both halves) so it doesn't sit Pending forever. Runs after BOTH pumps have closed
        # their gates, so a stream held at teardown has already been projected.
        @client_socket.try(&.gori_proxy_upstream = nil)
        assembler.finalize_all(capture_stopped? ? "capture stopped during the h2 connection" : "h2 connection closed")
      end
    end

    private def capture_stopped? : Bool
      @stop.try(&.closed?) || false
    end

    private def await_pumps(done : Channel(Nil)) : Nil
      2.times do |finished|
        if stop = @stop
          select
          when done.receive
          when stop.receive?
            # The listener shut down both raw sockets. Close the relay transports to wake
            # reads that can still be parked on Windows, then let both pumps settle their gates.
            @client.close rescue nil
            @upstream.close rescue nil
            (2 - finished).times { done.receive }
            return
          end
        else
          done.receive
        end
      end
    end

    # The two gates, PAIRED — a drop has to reset the opposite leg, and each gate reaches the
    # other only through `peer`. {nil, nil} when intercept is off, so a relay without it keeps
    # exactly the frame path (and the zero locking) it has today.
    #
    # A body or short-circuit rule live for this host turns on the gates' rule path
    # (`body_rule.cr`, `stub.cr`), and so do the DOM hooks (`page_hook.cr`): all three make gori
    # a sender of DATA, which needs the flow-control accounting. Asked ONCE, here, on the CONNECT host — the question the HTTP/1.1 downgrade
    # used to ask (`Tls::Tunnel#h2_downgrade_reason`) — so a connection no such rule matched
    # keeps the frame path it always had, and a rule enabled later reaches the next connection
    # (`HeadRewrite` says so). The hooks do not wait for one: they retire the connection. Every
    # `Session` wires an Interceptor; a relay built without one
    # has no gates to carry the path, and neither rule reaches it.
    private def gates(conn_id : Int64, assembler : Assembler) : {StreamGate?, StreamGate?}
      ic = @interceptor
      return {nil, nil} unless ic
      hook = @rewriter.try(&.page_hook)
      body = @rewriter if hook.try(&.active_for_host?(@host)) ||
                          @rewriter.try { |rw| rw.rewrites_body_for_host?(@host) || rw.short_circuits_for_host?(@host) }
      out_gate = StreamGate.new("out", @upstream, conn_id, @sink, assembler, @host, @port, ic,
        HeadRewrite.new("out", @rewriter, assembler, @host, !body.nil?), body_rewriter: body, scheme: @scheme, stop: @stop, page_hook: hook)
      in_gate = StreamGate.new("in", @client, conn_id, @sink, assembler, @host, @port, ic,
        HeadRewrite.new("in", @rewriter, assembler, @host, !body.nil?), extract_for(assembler), body, @scheme, stop: @stop, page_hook: hook)
      out_gate.peer = in_gate
      in_gate.peer = out_gate
      {out_gate, in_gate}
    end

    private def pump(src : IO, dst : IO, conn_id : Int64, direction : String,
                     assembler : Assembler, gate : StreamGate?) : Nil
      origin = direction == "in"
      if gate
        pump_gated(src, gate, origin)
      else
        pump_plain(src, dst, conn_id, direction, assembler, origin)
      end
    ensure
      dst.close rescue nil # propagate close so the opposite pump unblocks
    end

    private def pump_gated(src : IO, gate : StreamGate, origin : Bool) : Nil
      frames = 0_i64
      loop do
        frames &+= 1
        TimeSlice.tick(frames)
        frame = next_frame(src, origin)
        break if frame.nil? || capture_stopped?
        gate.accept(frame)
      end
    rescue
      # peer reset / parse error ends this direction
    ensure
      # Releases the rewriter's partial block, hands every still-held item back to the
      # Interceptor, and projects what was held.
      gate.close rescue nil
    end

    # The response-side extract observer, or nil when no extract rule could ever fire. Built per
    # connection because it carries a once-per-connection warning latch.
    private def extract_for(assembler : Assembler) : Extract?
      ex = @extractor
      ex ? Extract.new(ex, assembler, @host, @port, @scheme) : nil
    end

    private def pump_plain(src : IO, dst : IO, conn_id : Int64, direction : String,
                           assembler : Assembler, origin : Bool) : Nil
      rw = @rewriter
      # The RESPONSE direction always gets the pipeline, rewriter or not. Everything gori has to
      # say about `Alt-Svc` — the strip when the switch is on, the kept-notice when it is off
      # (#835) — lives inside `HeadRewrite#finish`, the only point in the response path where
      # the decoded fields exist and nothing has been written yet. Gating it on `@rewriter`
      # would make "on both transports" a claim that depends on an unrelated object being
      # present; gating it on `strip_alt_svc?` would read the switch ONCE per connection for a
      # setting that is read live per response, so a switch thrown mid-connection would be
      # honoured on h1 and silently ignored here.
      #
      # The REQUEST direction needs it only for a rule to run (`notice_unreachable` included),
      # and `strip_alt_svc?` was never a reason: `Alt-Svc` is a response header.
      #
      # Costs the passthrough case nothing either way: the block is decoded exactly once (the
      # assembler is handed `pre`), `head_text` is gated on having a consumer, and holding a
      # header block until END_HEADERS delays the peer by zero (see `HeadRewrite`'s class
      # comment).
      heads = if rw || direction == "in"
                HeadRewrite.new(direction, rw, assembler, @host)
              end
      extract = direction == "in" ? extract_for(assembler) : nil
      frames = 0_i64
      begin
        loop do
          frames &+= 1
          TimeSlice.tick(frames)
          frame = next_frame(src, origin)
          break if frame.nil? || capture_stopped?
          if heads
            heads.accept(frame) { |f, pre| emit(dst, conn_id, direction, assembler, f, pre, extract) }
          else
            emit(dst, conn_id, direction, assembler, frame, nil, extract)
          end
        end
      rescue
        # peer reset / parse error ends this direction
      ensure
        # A header block still buffered at teardown never got END_HEADERS — release it
        # rather than swallowing frames the peer did send (P7). The write can itself fail
        # (this path is usually reached BECAUSE the peer went away), which is fine: the
        # capture and the projection are what still matter here.
        unless capture_stopped?
          heads.try(&.drain { |f, pre| emit(dst, conn_id, direction, assembler, f, pre, extract) rescue nil })
        end
      end
    end

    # The next frame off `src`, as gori will write it. On the origin's leg, with settings
    # `network.strip_extended_connect` on, a SETTINGS frame loses its extended CONNECT offer
    # (`ConnectOffer`), so a client opens its WebSockets with an HTTP/1.1 Upgrade. Everything
    # downstream (the head pipeline, the gates, the frame log, the assembler) sees the frame
    # gori writes, not the one it read: P7 logs what gori actually wrote.
    #
    # The switch is read per frame, before any parsing, so with it off a frame costs one
    # class-var read more than before, and one thrown mid-connection is honoured from the
    # origin's next SETTINGS frame.
    private def next_frame(src : IO, origin : Bool) : Frame::Header?
      frame = Frame.read(src)
      return frame unless frame && origin && Settings.strip_extended_connect?
      withheld = ConnectOffer.withhold(frame) || return frame
      if Settings.first_extended_connect_withheld?(@host, @port)
        ::Log.info do
          "h2 #{@host}:#{@port}: withheld SETTINGS_ENABLE_CONNECT_PROTOCOL from the client " \
          "(settings network.strip_extended_connect), so it opens WebSockets to this origin " \
          "with an HTTP/1.1 Upgrade"
        end
      end
      withheld
    end

    # Forward one frame, then capture it, then project it. Order is deliberate for every
    # frame the rewrite path does not hold back: a slow writer must never delay the peer
    # (P6). `pre` is the already-decoded projection for a header block the rewrite path
    # owns — the assembler must not decode such a block a second time.
    private def emit(dst : IO, conn_id : Int64, direction : String, assembler : Assembler,
                     frame : Frame::Header, pre : Assembler::HeadBlock?, extract : Extract? = nil) : Nil
      dst.write(frame.wire_bytes) # original wire bytes when untouched — no re-serialize/copy
      dst.flush
      @sink.on_h2_frame(conn_id, direction, frame.type, frame.flags, frame.stream_id, frame.payload)
      # Session-binding extraction (#501 slice 2), after the frame is on the wire and BEFORE
      # the assembler is fed. The order is load-bearing: a response head carrying END_STREAM
      # (a 204, a 304, a reply to HEAD, a bodiless 3xx) COMPLETES the exchange inside `feed`,
      # which deletes the stream — so `Extract#observe`'s `request_ref` then found nothing and
      # the descriptor never ran, while `warn_unscopable` blamed the live-stream ceiling.
      # `feed` puts nothing on the wire, so moving it after costs the peer nothing.
      extract.try(&.observe(frame, pre))
      assembler.feed(direction, frame, pre)
    end
  end
end
