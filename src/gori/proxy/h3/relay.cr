require "./conn"
require "./exchange"
require "../extractor"
require "../head_rewriter"
require "../sink"
require "../../interceptor"

{% unless flag?(:without_http3) %}
  module Gori::Proxy::H3
    # One intercepted HTTP/3 connection: the client's QUIC connection, on which gori is the
    # server, and the one gori opened to the origin for it.
    #
    # ## What crosses, and what is gori's own
    #
    # HTTP/2 is relayed frame by frame over two TCP sockets, so its connection-level frames
    # cross too. Two QUIC connections share nothing below HTTP: each has its own control
    # stream, its own SETTINGS and its own QPACK state, and gori is a real endpoint of both.
    # What crosses is the request streams — one `Exchange` each, in its own fiber, so a held
    # or slow request stalls nothing but itself (P6).
    #
    # ## Field sections cross byte for byte
    #
    # Both legs are told `SETTINGS_QPACK_MAX_TABLE_CAPACITY = 0` (`CONFIG`). A peer that may
    # not use the dynamic table writes field sections that depend on nothing but the static
    # table, so the HEADERS frame a client sent is one the origin can read as it stands, and
    # gori forwards those bytes untouched whenever no rule, strip or edit changed a field
    # (P7). The alternative — a table per leg, every section decoded and re-encoded — would
    # make gori the author of every header block it relays.
    class Relay
      CONFIG = Config.new(qpack_table_capacity: 0_u64, qpack_blocked_streams: 0_u64)

      OPEN_TIMEOUT = 10.seconds
      KEEP_ALIVE   = 10.seconds

      getter host : String
      getter port : Int32
      getter sink : FlowSink
      getter rewriter : HeadRewriter?
      getter interceptor : Gori::Interceptor?
      getter extractor : ResponseExtract?
      # Set once either leg has ended: a hold released after that has no stream to go to.
      getter? closing : Bool = false

      @held = Set(Int64).new
      @open = 0
      @goaway_sent : UInt64?
      # The connection's row in the frame log; 0 when the sink keeps none.
      getter frames_id : Int64 = 0_i64
      # The id the client's next request stream will have (they count up by four).
      @next_request = 0_i64
      @warned = Set(Symbol).new
      @ws_captures = 0

      # `host` and `port` are the origin this connection is for — the name the client's
      # ClientHello asked for (or a reverse listener's configured origin) and the port gori
      # dialled.
      def initialize(@client : Conn, @upstream : Conn, @host : String, @port : Int32, @sink : FlowSink, *,
                     @rewriter : HeadRewriter? = nil, @interceptor : Gori::Interceptor? = nil,
                     @extractor : ResponseExtract? = nil)
        # Both peers' control streams go in the log too — SETTINGS and GOAWAY are the frames
        # an operator reads a connection by. Set here, BEFORE the caller starts the two
        # connections, so the SETTINGS that opens each stream is not already past.
        @frames_id = @sink.on_h2_open(@host, @port, "h3")
        @client.control_tap = ->(type : UInt64, stream : Int64, payload : Bytes) { log_frame("out", type, stream, payload) }
        @upstream.control_tap = ->(type : UInt64, stream : Int64, payload : Bytes) { log_frame("in", type, stream, payload) }
      end

      # Serve the connection until either leg ends, then end the other (the cross-close
      # `Pump` does for TCP: one leg's end must not leave the other's socket and streams up).
      def run : Nil
        spawn(name: "gori-h3-origin-watch") { watch_origin }
        @upstream.on_goaway = ->(_id : UInt64) { spawn(name: "gori-h3-goaway") { origin_going_away } }
        origin_going_away if @upstream.goaway_id
        while request = @client.accept_request
          @next_request = request.id + 4
          start(request)
        end
      ensure
        shutdown
      end

      # One frame for the connection's log (History's FRAMES pane, #825). `out` is toward the
      # origin and `in` toward the client, as in HTTP/2's log; `stream` is the CLIENT's stream
      # id on both, which is the one a flow is recorded under.
      def log_frame(direction : String, type : UInt64, stream : Int64, payload : Bytes) : Nil
        @sink.on_h3_frame(@frames_id, direction, type, stream, payload)
      end

      # The origin said GOAWAY: it will open no new request on this connection. The client is
      # told the same at once, with the id of the first request gori has NOT yet taken from
      # it, so the ones in flight finish and the next one goes to a new connection — instead
      # of the client finding out one refused request at a time.
      private def origin_going_away : Nil
        origin_refuses(@next_request)
      end

      # In a method so the fiber captures a parameter, never the loop's variable (the hazard
      # `Server#serve_connection` documents).
      private def start(request : RequestStream) : Nil
        spawn(name: "gori-h3-exchange") do
          busy(1)
          Exchange.new(self, request).run
        ensure
          busy(-1)
        end
      end

      # QUIC ends a connection nothing has crossed for its idle timeout, and an exchange can
      # be legitimately silent for longer than that on BOTH legs: a request held at Intercept
      # has sent the origin nothing, and its client is waiting. So both are kept alive while
      # any exchange is open — and only then, so an unused connection still ends on its own.
      private def busy(delta : Int32) : Nil
        was = @open
        @open += delta
        return if (was == 0) == (@open == 0)
        {@client.quic, @upstream.quic}.each do |quic|
          # Well inside the leg's own idle timeout, whatever it is.
          quic.keep_alive = @open > 0 ? Math.min(KEEP_ALIVE, quic.limits.idle_timeout / 3) : nil
        end
      end

      # The origin leg has nothing to accept — a server never opens a request stream (RFC
      # 9114 §6.1) — so waiting on it is waiting for the leg to end.
      private def watch_origin : Nil
        while stray = @upstream.accept_request
          stray.abort(Code::STREAM_CREATION_ERROR)
        end
        @client.close(Code::NO_ERROR, "the origin connection closed") unless @closing
      rescue IO::Error
      end

      private def shutdown : Nil
        return if @closing
        @closing = true
        # A message held at Intercept has a fiber waiting on its decision. Settling it here is
        # what lets that fiber finish and write the flow off.
        if ic = @interceptor
          @held.to_a.each { |id| ic.drop(id) }
        end
        @upstream.close
        @client.close
      rescue IO::Error
      end

      # ---- what an exchange asks of its connection --------------------------------------------

      def open_upstream : RequestStream
        @upstream.open_request(OPEN_TIMEOUT)
      end

      # An h3 connection can multiplex many tunnels; bound the frame reassemblers as h2 does.
      def claim_ws_capture : Bool
        return false if @ws_captures >= H2::WsCapture::MAX_STREAMS
        @ws_captures += 1
        true
      end

      def release_ws_capture : Nil
        @ws_captures -= 1 if @ws_captures > 0
      end

      # The origin will take no request at or past the one on client stream `id` (it sent
      # GOAWAY, or its connection is gone). Told to the client once, so it opens its next
      # request on a new connection instead of on this one.
      def origin_refuses(id : Int64) : Nil
        return if @goaway_sent
        @goaway_sent = id.to_u64
        @client.send_goaway(id.to_u64)
      rescue IO::Error
      end

      # Wait for the operator's decision on `item`. The connection's end settles it as a drop.
      def await(item : Gori::Interceptor::Item) : Gori::Interceptor::Decision
        @held << item.id
        item.reply.receive
      ensure
        @held.delete(item.id)
      end

      # Log `message` once per connection per `kind`: a peer that does the same odd thing on
      # every stream is one fact about the connection.
      def warn_once(kind : Symbol, & : -> String) : Nil
        return unless @warned.add?(kind)
        ::Log.warn { "h3 #{@host}: #{yield}" }
      end
    end
  end
{% end %}
