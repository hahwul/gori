require "./pool"
require "./conn_pool"
require "./h2_pool"
require "./h3_engine"

module Gori::Repeater
  # The keep-alive pool of a sweep over HTTP/3: `H2Pool`'s contract (`Pool` says what the
  # counters mean) over `H3Engine::Conn`s.
  #
  # Connections are checked out one request at a time, as the HTTP/2 pool's are, though
  # nothing in QUIC requires it: a sweep's concurrency is its worker count on every
  # transport, and N workers sharing one connection's congestion window would make a
  # response time measured at concurrency 8 mean something different over h3 than over h2.
  #
  # One thing is simpler here than on TCP. A QUIC connection the origin closed, or that
  # idled out, is known dead locally the moment it happens — the transport runs its own
  # timers — so `usable?` is the staleness probe and there is no socket to peek at. What
  # remains of the stale-retry question is the genuine race: a close that arrives while a
  # request is in flight, which HTTP/3 answers explicitly when it can (H3_REQUEST_REJECTED
  # promises the request was not processed).
  class H3Pool < Pool
    def initialize(@host : String, @port : Int32, @verify : Bool, @sni : String?,
                   @timeout : Time::Span?, @overrides : Gori::HostOverrides?, @max_idle : Int32,
                   @tls_preset : String? = nil, @sse : StreamBound? = nil,
                   @preserve_field_case : Bool = false)
      @idle = [] of H3Engine::Conn
    end

    def send(bytes : Bytes) : Repeater::Result
      method = Repeater::Engine.request_method(bytes)
      keepable = @pooling && H2Pool.reusable_request?(method)
      while keepable && (conn = @idle.pop?)
        unless conn.usable?
          conn.close
          @stale_checkouts += 1
          note_stale(unsent: true)
          next
        end
        started = Time.instant
        result = H3Engine.exchange_request(conn, bytes, scheme: "https", host: @host, port: @port,
          started: started, timeout: @timeout,
          preserve_field_case: @preserve_field_case, sse: @sse)
        if stale?(result, conn)
          conn.close
          note_stale
          unless ConnPool.replayable?(method)
            @unsafe_stale += 1
            @pooling = false
            drain
            return unsafe_stale_result(result, method)
          end
          return result if resend_refused?
          return dial_and_send(bytes, keepable, retried: true)
        end
        @consecutive_stale = 0
        @reused += 1
        recycle(conn, result, keepable)
        return result
      end
      dial_and_send(bytes, keepable)
    end

    # The connection died under a request it never answered: a parked connection going away
    # exactly as it was reused, not a verdict on the request.
    private def stale?(result : Repeater::Result, conn : H3Engine::Conn) : Bool
      !result.error.nil? && result.response.nil? && !result.timed_out? && !conn.unsent? && !conn.usable?
    end

    private def unsafe_stale_result(result : Repeater::Result, method : String) : Repeater::Result
      why = "the parked HTTP/3 connection to #{@host}:#{@port} was closed by the origin " \
            "while this #{method} was being sent, and #{method} is not idempotent, so gori did " \
            "NOT re-send it — this request may or may not have reached the origin"
      detail = ConnPool.transport_detail(result.error)
      Repeater::Result.new(result.head, result.body, result.response, result.duration_us,
        detail ? "#{why} (#{detail})" : why, result.incomplete?,
        delivered: result.delivered?, timed_out: result.timed_out?, retried: result.retried?)
    end

    private def dial_and_send(bytes : Bytes, keepable : Bool, retried : Bool = false) : Repeater::Result
      started = Time.instant
      conn, err = H3Engine.dial(@host, @port, @verify, @sni, @timeout, @overrides, @tls_preset)
      return Repeater::Engine.error(err || "h3 connect failed", started) unless conn
      @stale_retries += 1 if retried
      @dialed += 1
      result = H3Engine.exchange_request(conn, bytes, scheme: "https", host: @host, port: @port,
        started: started, timeout: @timeout,
        preserve_field_case: @preserve_field_case, sse: @sse)
      recycle(conn, result, keepable)
      retried ? result.as_retried : result
    end

    # Park only a connection whose last exchange ended cleanly. An error on ONE stream does
    # not condemn a QUIC connection the way it would a TCP one, but a response cut short
    # usually means the origin is on its way out, and a fresh dial is cheap next to a second
    # request lost to the same cause.
    private def recycle(conn : H3Engine::Conn, result : Repeater::Result, keepable : Bool) : Nil
      clean = conn.unsent? || (result.error.nil? && !result.incomplete?)
      if @pooling && keepable && conn.usable? && clean && @idle.size < @max_idle
        @idle.push(conn)
        @last_parked = Time.instant
      else
        conn.close
      end
    end

    private def drain : Nil
      while conn = @idle.pop?
        conn.close
      end
    end

    private def drop_dead : Nil
      parked, @idle = @idle, [] of H3Engine::Conn
      @idle = keep_living(parked, &.usable?).concat(@idle)
    end
  end
end
