require "../proxy/upstream"
require "../proxy/codec/http1"
require "../proxy/codec/body"
require "../proxy/socket_tuning"
require "./stream_bound"
require "./conn_pool" # `Result` scrubs its error with `ConnPool.transport_detail`
require "wait_group"

module Gori
  module Repeater
    # Outcome of one repeater send.
    struct Result
      getter head : Bytes  # response head bytes (empty on error)
      getter body : Bytes? # response body bytes
      getter response : Proxy::Codec::RawResponse?
      getter duration_us : Int64
      getter error : String?
      # The captured `body` is not the whole response the origin framed, for one of
      # two reasons: the origin closed early (a Content-Length cut short, or a chunked
      # body without its terminating 0-chunk), OR the body exceeded Body::CAPTURE_READ_MAX
      # and the read stopped at the ceiling (an oversized or endlessly-streaming origin).
      # Either way the socket has undelivered/unread bytes, so it must not be reused, and
      # a consumer must not treat a half-delivered response as the whole thing. Distinct
      # from a *display* truncation (gori capping what it shows).
      getter? incomplete : Bool
      # Whether ANY response byte (even an interim 1xx) was received before this Result was
      # built. A false value does not by itself permit a retry: a timeout or an invalid head
      # can still follow a delivered request. retryable_stale? carries the narrower read/write
      # outcome the HTTP/1 pool needs.
      getter? delivered : Bool
      # The read ended on an IDLE TIMEOUT — the origin held the socket open and simply stopped
      # sending — rather than on a close or a completed body. `incomplete?` says the captured
      # response is short; this says which of the two events cut it, and without it the
      # renderers of "incomplete — origin closed before the framed body finished" were blaming
      # the origin for a connection it never closed. Set by the h2 engine, which computes it
      # per read, and by BOTH of this engine's exchange rescues — the outer one (no head yet)
      # and the inner one (head read, body stalled), which is the shape a real read timeout
      # usually has and the only one the surfaces above actually render.
      getter? timed_out : Bool

      # This exchange is the SECOND copy of its request on the wire: a parked keep-alive
      # socket turned out closed, and `ConnPool` re-sent on a fresh connection. It is set
      # only for the methods the pool is willing to replay (see `ConnPool.replayable?`), and
      # it must reach the ROW a surface prints, not only the run's connections line — an
      # origin that reads a request and answers nothing has still processed it, so a replayed
      # request may have been acted on twice. `--format json` and MCP `fuzz_results` are where
      # an agent reads this, and both showed a clean single send.
      getter? retried : Bool

      # Whether a reused HTTP/1 socket failed at the request write or at a zero-byte EOF/reset
      # read, the narrow cases ConnPool may replay. A timeout or any received response bytes
      # leave this false even when delivered? is false.
      getter? retryable_stale : Bool

      # The exact request bytes this exchange WROTE, when the sender that made it knows them
      # and a consumer has to hold them. `Fuzz::Sender` sets it because its send seam substitutes
      # bindings and writes the active session slot's header overlay before History records the
      # request. `Discover::Sender` sets it because a `$GEN.*` header is deliberately different
      # on the next reconstruction, while a finding's Exchange must retain the value the origin
      # actually saw. The engines themselves are handed final bytes and leave it nil.
      getter wire : Bytes?

      # The tail is KEYWORD-ONLY (`*`), and that is load-bearing rather than a style choice.
      # `delivered`, `timed_out` and `retried` are three same-typed Bools that were appended one
      # per round by three different fixers; twice, a call site written against the previous
      # arity kept compiling and silently wrote its `true` into the field that had displaced
      # the one it meant (`as_retried` in round 4, `Fuzz::Engine#follow_redirects` in round 5 —
      # the latter still reporting `0 errors` while a row lost its re-send marker and gained a
      # `timed_out` nothing had observed). A grep cannot catch that reliably: the second site
      # was missed because the call spanned two lines and the sweep counted commas on the
      # first. A keyword-only tail turns the whole class of mistake into a compile error, and
      # leaves the sweep to the compiler.
      def initialize(@head, @body, @response, @duration_us, @error = nil, @incomplete = false, *,
                     @delivered = false, @timed_out = false, @retried = false,
                     @wire : Bytes? = nil, @retryable_stale = false, @cut_short = false,
                     @lf_framed = false, @bounded : String? = nil,
                     @event_times : Array(Int64)? = nil)
        # The one seam every engine's failure passes through, so a raw `IO::Error` message
        # (`write (#<TCPSocket:0x…>): Broken pipe`) loses its heap address here rather than at
        # each `#{ex.message}` that builds one (#1696).
        @error = @error.try { |e| ConnPool.transport_detail(e) || e }
      end

      # A 429, or a 503 naming `Retry-After`: the origin is answering the CLIENT, not the
      # request. Discover backs off on it and the Fuzzer counts it (`Fuzz::Progress#limited`).
      def rate_limited? : Bool
        return false unless resp = @response
        resp.status == 429 || (resp.status == 503 && !resp.headers.get?("retry-after").nil?)
      end

      # When each event of an event-stream response arrived (`Sse::Arrivals`), so the History
      # row a send records keeps them (#1631). nil when the response is not one, or untimed.
      getter event_times : Array(Int64)?

      # `event_times` as a recorder stores them (`CapturedResponse#event_times`).
      def packed_event_times : Bytes?
        @event_times.try { |t| Sse::Arrivals.pack(t) unless t.empty? }
      end

      # A `StreamBound` ended this event stream: "events" or "time", or "cancelled" when the
      # send's cancel did — or "budget" when any h1 body was still arriving at the engine's
      # whole-read ceiling (`read_response`). The body holds the events read before the stop, and the result is a
      # success; `incomplete?` is also set, because the socket still carries the rest of the
      # stream. Never `timed_out?`: a Fuzz matcher reads that as a time-based hit.
      getter bounded : String?

      # A head of this exchange — the final one or an interim 1xx before it — ended on a
      # bare-LF blank line, so gori framed it off the lenient reading and the socket must not
      # serve another exchange (`ConnPool.reusable_response?`). The final head alone cannot say
      # so for an interim.
      getter? lf_framed : Bool

      # An h2 single-packet race member whose stream was still open when the read ended (the
      # deadline, a GOAWAY, the socket dropping): its response is kept, incomplete, but its
      # `duration_us` is when the collector closed it — in member order — not an arrival time.
      # `Timing` drops it as a sample; the race itself still reports the response.
      getter? cut_short : Bool

      # The same outcome, carrying the bytes that produced it. A struct, so this returns a
      # copy: the seam that knows the wire (`Fuzz::Sender`) is one layer above the engine that
      # builds the Result.
      def with_wire(wire : Bytes) : Result
        Result.new(@head, @body, @response, @duration_us, @error, @incomplete,
          delivered: @delivered, timed_out: @timed_out, retried: @retried, wire: wire,
          retryable_stale: @retryable_stale, cut_short: @cut_short, lf_framed: @lf_framed,
          bounded: @bounded, event_times: @event_times)
      end

      def ok? : Bool
        @error.nil?
      end

      # The same outcome, flagged as a re-send. A struct, so this returns a copy rather than
      # mutating: `ConnPool` builds the Result through `Engine.exchange` and only then knows
      # it was a retry.
      def as_retried : Result
        # Named, not positional. Two fixers added a field to this constructor in the same round
        # and the merge reordered the tail — a positional `true` here silently set `timed_out`
        # instead, and the pool's re-send marker vanished with the suite still green but for the
        # one spec that asserted it. The constructor now REFUSES a positional tail (see there),
        # so this shape is the only one that compiles.
        Result.new(@head, @body, @response, @duration_us, @error, @incomplete,
          delivered: @delivered, timed_out: @timed_out, retried: true, wire: @wire,
          retryable_stale: @retryable_stale, lf_framed: @lf_framed, bounded: @bounded,
          event_times: @event_times)
      end
    end

    # Sends a request byte-exact to its origin and captures the response (P7).
    # Reuses the proxy's dialer/codec; no proxying — this is a direct send.
    module Engine
      MAX_INTERIM = 64 # cap a run of interim 1xx responses (hostile-origin guard)

      def self.send(request : Bytes, *, scheme : String, host : String, port : Int32,
                    verify_upstream : Bool, sni : String? = nil,
                    timeout : Time::Span? = nil,
                    overrides : Gori::HostOverrides? = nil,
                    tls_preset : String? = nil,
                    cancel : Proc(Bool)? = nil,
                    sse : StreamBound? = nil) : Result
        started = Time.instant
        # `timeout` is a PER-OPERATION bound (connect, and idle between reads/writes), with one
        # whole-read ceiling on the response body (see `read_response`).
        upstream, dial_error = dial_result(scheme, host, port, verify_upstream, sni, timeout,
          overrides, tls_preset, cancel)
        return error(connect_error(scheme, host, port, verify_upstream, dial_error), started) unless upstream

        begin
          Proxy::Upstream.with_cancel(upstream, cancel) do
            exchange(upstream, request, host, port, started, origin_scheme: scheme, sse: sse, cancel: cancel)
          end
        ensure
          upstream.close rescue nil
        end
      end

      # The same dial, paired with WHY there is no socket. Every active send path in gori
      # (repeater, fuzz, mine, sequence, discover, probe, MCP) reaches the network through
      # this one function or through `ConnPool`, which also uses it — so carrying the reason
      # here is what makes an upstream proxy's 407 legible on ALL of them rather than on one.
      # `tls_preset` is the PER-SEND TLS fingerprint override (#844) — the Repeater tab's or
      # the fuzz run's own choice, narrowing the destination policy at the dial (see
      # `Settings.outbound_tls_for`). nil on every path that did not ask for one, which is
      # what keeps the no-override behaviour byte-identical. Plaintext ignores it: there is no
      # ClientHello on an http:// leg, and silently pretending otherwise would let a surface
      # report a fingerprint that was never sent.
      def self.dial_result(scheme : String, host : String, port : Int32, verify_upstream : Bool,
                           sni : String?, timeout : Time::Span?,
                           overrides : Gori::HostOverrides?,
                           tls_preset : String? = nil,
                           cancel : Proc(Bool)? = nil) : {IO?, Proxy::Upstream::DialError?}
        ct = timeout || Settings.connect_timeout
        it = timeout || Settings.io_timeout
        if scheme == "https"
          Proxy::Upstream.dial_tls_result(host, port, verify: verify_upstream, sni: sni,
            connect_timeout: ct, io_timeout: it, overrides: overrides, tls_preset: tls_preset,
            cancel: cancel)
        else
          Proxy::Upstream.dial_result(host, port, connect_timeout: ct, io_timeout: it, overrides: overrides)
        end
      end

      # Sends several requests back-to-back on ONE keep-alive connection, capturing each
      # response in order — the primitive behind Repeater's "One connection" send. Active HTTP
      # request smuggling (CL.TE / TE.CL desync) and keep-alive-reuse probes NEED this: a desync
      # induced by request N surfaces only as a corrupted/misaligned response to request N+1
      # on the SAME socket, which the fresh-connection-per-send path can never reveal.
      #
      # Requests are sent AS GIVEN — the caller owns the framing (a deliberately wrong
      # Content-Length is the whole point), so nothing here rewrites them. Sequential
      # send→receive (write a request, read its one response, then the next). Once an
      # exchange errors the socket is treated as unusable: the remaining requests return a
      # "skipped" Result rather than dialing again (a group is ONE connection by definition).
      #
      # `PIPELINE_SKIPPED` is that Result's error, exact, so a sender can hand back the budget
      # slots of members that never went out.
      PIPELINE_SKIPPED = "skipped — the connection closed earlier in the group"

      def self.send_pipeline(requests : Array(Bytes), *, scheme : String, host : String, port : Int32,
                             verify_upstream : Bool, sni : String? = nil,
                             timeout : Time::Span? = nil,
                             overrides : Gori::HostOverrides? = nil,
                             tls_preset : String? = nil) : Array(Result)
        results = [] of Result
        return results if requests.empty?
        upstream, dial_error = dial_result(scheme, host, port, verify_upstream, sni, timeout, overrides, tls_preset)
        unless upstream
          msg = connect_error(scheme, host, port, verify_upstream, dial_error)
          now = Time.instant
          requests.size.times { results << error(msg, now) }
          return results
        end
        begin
          dead = false
          requests.each do |request|
            if dead
              results << Result.new(Bytes.new(0), nil, nil, 0_i64, PIPELINE_SKIPPED)
              next
            end
            r = exchange(upstream, request, host, port, Time.instant, origin_scheme: scheme)
            results << r
            # A failed OR incomplete exchange leaves the socket unusable for the rest: an
            # error is self-evident; an incomplete body (origin cut it short, or we hit the
            # CAPTURE_READ_MAX ceiling) leaves unread bytes on the wire, so reusing the
            # connection would misframe the next request (response desync). A response framed
            # by a length only a lenient reading gives (`Body.lenient_framing?`) ends the
            # group the same way: what follows it on this socket is not the next answer.
            dead = true if r.error || r.incomplete? ||
                           r.response.try { |resp| Proxy::Codec::Body.lenient_framing?(resp) }
          end
        ensure
          upstream.close rescue nil
        end
        results
      end

      # Fire N DISTINCT requests as close to simultaneously as one process can — the
      # multi-endpoint race / last-byte-sync primitive (#1236). Each member gets its OWN
      # dedicated connection to the shared origin, every member's final byte is held back, and
      # all of them are released in one tight loop, so the requests land within the same narrow
      # window on the server. This is the primitive behind TOCTOU across DISTINCT endpoints
      # (`POST /apply-coupon` racing `POST /checkout`).
      #
      # Contrast the two neighbours: `send_pipeline` is ONE connection, sequential; the Fuzzer
      # race (`Fuzz::Sender#send_race`) is N BYTE-IDENTICAL copies of one template. This is N
      # connections released together carrying N DISTINCT `wires` — so `Fuzz::Sender#send_race`
      # now delegates here, passing N identical wires, and the Repeater passes hand-authored
      # distinct ones.
      #
      # The caller owns GATING: every wire here has already cleared the Layer-2 send gate, and a
      # warm-up (a SECOND, different request on each socket) must be gated by the caller too.
      # `on_warmup` fires once per warm-up exchange actually performed, for callers that count
      # the extra wire sends (`Fuzz::Sender#extra_requests`). The socket-retirement rule after a
      # warm-up (`ConnPool.reusable_response?`) and the release discipline (one tight loop, no
      # I/O between writes; fan-out read only once every byte is on the wire — P6) carry over
      # verbatim from the Fuzzer race.
      #
      # Refuses the whole release if fewer than 2 connections survive assembly — racing one
      # connection proves nothing. A member withdrawn that way (its final byte never written)
      # carries an error starting `RACE_UNDERFILLED`, as an h2 single-packet race's does, so a
      # sender can hand back the budget slots of requests that never went out.
      RACE_UNDERFILLED = "race: could not assemble enough live"

      def self.race_h1(wires : Array(Bytes), *, scheme : String, host : String, port : Int32,
                       verify_upstream : Bool, sni : String? = nil,
                       timeout : Time::Span? = nil,
                       overrides : Gori::HostOverrides? = nil,
                       tls_preset : String? = nil,
                       warmup : Bytes? = nil,
                       on_warmup : (-> Nil)? = nil) : Array(Result)
        return [] of Result if wires.empty?
        n = wires.size
        results = Array(Result?).new(n) { nil }
        sockets = Array(IO?).new(n) { nil }

        # ── assemble: dial, optionally warm up, write everything but the final byte ─────────
        # All at once. Dialled one by one, the first members of a big group held a half-sent
        # request through every handshake after theirs, seconds on a slow link.
        assembled = WaitGroup.new(n)
        n.times do |i|
          spawn do
            sockets[i], results[i] = assemble_race_conn(wires[i], scheme, host, port, verify_upstream, sni,
              timeout, overrides, tls_preset, warmup, on_warmup)
          rescue ex
            results[i] = Result.new(Bytes.new(0), nil, nil, 0_i64, "race: dial failed — #{ex.message}")
          ensure
            assembled.done
          end
        end
        assembled.wait

        live = (0...n).select { |i| sockets[i] }
        if live.size < 2
          live.each { |i| sockets[i].try(&.close) rescue nil }
          return (0...n).map do |i|
            results[i] || Result.new(Bytes.new(0), nil, nil, 0_i64,
              "#{RACE_UNDERFILLED} connections (#{live.size} of #{n})")
          end
        end

        # ── release: one tight loop, no sleep/channel-op/other I/O between writes ───────────
        started = Time.instant
        live.each do |i|
          next unless socket = sockets[i]
          wire = wires[i]
          begin
            socket.write(wire[wire.size - 1, 1])
          rescue ex
            # A broken socket here must not stop writing to the REST of the group — that would
            # desynchronize the release far worse than losing one member.
            results[i] = Result.new(Bytes.new(0), nil, nil, 0_i64, "race: release write failed — #{ex.message}")
            socket.close rescue nil
            sockets[i] = nil
          end
        end

        # ── read: no longer time-critical once every byte is on the wire — fan out ──────────
        released = (0...n).select { |i| sockets[i] }
        done = WaitGroup.new(released.size)
        released.each do |i|
          spawn do
            if socket = sockets[i]
              results[i] = read_response(socket, wires[i], host, port, started, origin_scheme: scheme)
              socket.close rescue nil
            end
          ensure
            done.done
          end
        end
        done.wait

        (0...n).map { |i| (r = results[i]) ? r.with_wire(wires[i]) : Result.new(Bytes.new(0), nil, nil, 0_i64, "race: no result") }
      end

      # Dial one race member's connection, optionally warm it up, and write everything but the
      # final byte — the per-member half of `race_h1`'s assemble loop, split out so the loop
      # itself stays a straight fan-out. Returns `{socket, nil}` on success (the socket holds the
      # withheld last byte), or `{nil, error}` for a member that could not be assembled.
      private def self.assemble_race_conn(wire : Bytes, scheme : String, host : String, port : Int32,
                                          verify_upstream : Bool, sni : String?, timeout : Time::Span?,
                                          overrides : Gori::HostOverrides?, tls_preset : String?,
                                          warmup : Bytes?, on_warmup : (-> Nil)?) : {IO?, Result?}
        if wire.size < 2
          # Nothing to hold back — a hand-built member too short to split. Record an error rather
          # than slice a negative/empty tail; it counts against the live floor in the caller.
          return {nil, Result.new(Bytes.new(0), nil, nil, 0_i64, "race: request too short to hold back a byte")}
        end
        upstream, dial_error = dial_result(scheme, host, port, verify_upstream, sni, timeout, overrides, tls_preset)
        unless upstream
          msg = connect_error(scheme, host, port, verify_upstream, dial_error)
          return {nil, Result.new(Bytes.new(0), nil, nil, 0_i64, "race: dial failed — #{msg}")}
        end
        if w = warmup
          wr = exchange(upstream, w, host, port, Time.instant, origin_scheme: scheme)
          on_warmup.try(&.call)
          # Residue too: bytes past the warm-up's framing would be read as the race member's
          # response. Only what the head reader already buffered, not `SocketResidue.state`: on
          # TLS that also counts unread ciphertext such as a 1.3 NewSessionTicket, which costs
          # `ConnPool` a redial but would fail a race outright.
          unless ConnPool.reusable_response?(wr, request_method(w)) &&
                 !(upstream.is_a?(IO::Buffered) && upstream.gori_buffered_residue?)
            upstream.close rescue nil
            return {nil, Result.new(Bytes.new(0), nil, nil, 0_i64,
              "race: warmup failed — #{wr.error || "the connection will not survive to the race request"}")}
          end
        end
        begin
          upstream.write(wire[0, wire.size - 1]) # sync=true already flushes; no second syscall needed
        rescue ex
          upstream.close rescue nil
          return {nil, Result.new(Bytes.new(0), nil, nil, 0_i64, "race: write failed — #{ex.message}")}
        end
        {upstream, nil}
      end

      # The exact error string a clean EOF before ANY response byte produces. A keep-alive
      # pool matches on it to tell "the origin had already closed this parked socket" (retry
      # once on a fresh connection) apart from a timeout or a mid-response failure (never
      # retried — the origin may well have processed the request).
      #
      # There is no `DialError` to read here — the DIAL succeeded (a proxy that answers `200
      # Connection Established` and then closes is a successful tunnel open, by the CONNECT
      # protocol's own rules); the silence only shows up later, on this first read. So this
      # asks `Settings.upstream_route` directly, the same single decision point `dial_result`
      # itself consults — the only way to reach the fact from here without threading a new
      # value through every dial's return tuple (which would touch `ClientConn`'s live-MITM
      # path and every other engine's signature for a clause only THIS message needs). A plain,
      # unproxied miss keeps today's exact wording: `proxied_via` is nil for a direct route.
      def self.no_response_error(host : String, port : Int32, origin_scheme : String = "http") : String
        "no response from #{host}:#{port}#{Proxy::Upstream.proxy_tunnel_note(Proxy::Upstream.proxied_via(host, origin_scheme, port))}"
      end

      # Writes one request on an already-open connection and reads its single response
      # (skipping interim 1xx). Fully self-contained: any IO/parse failure becomes an error
      # Result rather than propagating, so a group send can decide what to do next. `started`
      # is when timing began (pre-dial for a one-shot send; per-request for a group).
      #
      # Public because `send_pipeline` is not the only multi-request-per-connection caller
      # any more: `Fuzz::ConnPool` reuses one socket across a sweep's requests. Both apply
      # the SAME retirement rule to the socket afterwards (error or incomplete ⇒ unusable).
      def self.exchange(upstream : IO, request : Bytes, host : String, port : Int32,
                        started : Time::Instant, *, origin_scheme : String = "http",
                        sse : StreamBound? = nil, cancel : Proc(Bool)? = nil) : Result
        upstream.write(request)
        upstream.flush
        read_response(upstream, request, host, port, started, origin_scheme: origin_scheme,
          sse: sse, cancel: cancel)
      rescue ex
        if early = early_answer(upstream, request, host, port, started, origin_scheme)
          return Result.new(early.head, early.body, early.response, early.duration_us,
            early.error || "the origin answered before the request was fully sent " \
                           "(#{exchange_error(ex, host, port, nil)})",
            early.incomplete?, delivered: true, lf_framed: early.lf_framed?)
        end
        # A write/flush failure — no response byte was ever attempted, so this is always the
        # pre-delivery case (see `read_response`'s own rescue for the post-head-read one).
        error(exchange_error(ex, host, port, nil), started, delivered: false,
          retryable_stale: true)
      end

      # How long a failed request write waits for an answer already on its way.
      EARLY_ANSWER_WAIT = 500.milliseconds

      # The answer an origin sent before taking the whole request — a 413/431 rejection, the h2
      # engine's R1-F1 — and then stopped reading or reset: that answer is the result, and the
      # request was delivered. Read under a short idle bound rather than probed first: a probe
      # on TLS decrypts and CONSUMES a byte, and a silent socket (the ordinary pre-delivery
      # case) must not cost a second full timeout.
      #
      # Not a 408: on a parked keep-alive that is the server closing a connection it thought
      # unused (RFC 9110 §15.5.9), not an answer to this request, so it stays the stale case
      # the pool replays.
      private def self.early_answer(upstream : IO, request : Bytes, host : String, port : Int32,
                                    started : Time::Instant, origin_scheme : String) : Result?
        sock = Proxy::SocketTuning.underlying_socket(upstream) || return nil
        saved = sock.read_timeout
        begin
          sock.read_timeout = EARLY_ANSWER_WAIT
          r = read_response(upstream, request, host, port, started, origin_scheme: origin_scheme)
          resp = r.response || return nil
          resp.status == 408 ? nil : r
        rescue
          nil
        ensure
          sock.read_timeout = saved rescue nil
        end
      end

      # The read half of `exchange`, split out so a caller can write a request in TWO
      # pieces — most of it now, the rest later — and only call this once the whole thing is
      # actually on the wire. `Fuzz::Sender#send_race` is that caller: a last-byte-sync race
      # group holds back each connection's final byte until every member is ready, then
      # releases them together, and only reads responses afterwards (reading is no longer
      # time-critical once every byte has been written).
      def self.read_response(upstream : IO, request : Bytes, host : String, port : Int32,
                             started : Time::Instant, *, origin_scheme : String = "http",
                             sse : StreamBound? = nil, cancel : Proc(Bool)? = nil) : Result
        head_budget = head_phase_budget(Proxy::SocketTuning.underlying_socket(upstream).try(&.read_timeout))
        head_until = Time.instant + head_budget
        per_head = head_read_deadline(head_budget)
        head_result = read_response_head(upstream, per_head)
        head = head_result.head?
        return response_head_error(head_result, host, port, started, origin_scheme, deadline: per_head) unless head

        resp = Proxy::Codec::Http1.parse_response_head(head)
        lf_framed = Proxy::Codec::Http1.lf_terminated_head?(head)
        # Skip interim 1xx informational responses (RFC 9110 §15.2): a captured request
        # carrying `Expect: 100-continue`, or an origin/CDN that emits 103 Early Hints,
        # would otherwise return the 100/103 as the repeater result. Read on until the final
        # (>=200) status. 101 Switching Protocols is terminal (a protocol upgrade), NOT skipped.
        interim_seen = 0
        # The LAST interim status read, for the rescue below: a raise AFTER a 1xx is a
        # different event from a raise before one, and only this loop knows which happened.
        interim_status = nil.as(Int32?)
        while resp.status >= 100 && resp.status < 200 && resp.status != 101
          # RFC 9112 §6: a 1xx MUST NOT carry content. One that declares a body
          # (Content-Length / Transfer-Encoding) is malformed and a desync vector
          # (its body can embed a fake final response) — refuse it.
          if resp.headers.get?("Content-Length") || resp.headers.get?("Transfer-Encoding")
            return error("malformed interim 1xx response (declared a body) from #{host}:#{port}", started, delivered: true)
          end
          # Cap the run so an origin streaming endless body-less 103s can't hang the
          # repeater/fuzz worker fiber indefinitely. The count alone is no time bound: each
          # interim restarted every per-head clock, so 64 heads dripped inside the idle gap held
          # one send for 64 head deadlines. `head_until` is the phase's single deadline.
          interim_seen += 1
          interim_status = resp.status
          return error("too many interim 1xx responses from #{host}:#{port}", started, delivered: true) if interim_seen > MAX_INTERIM
          left = head_until - Time.instant
          if left <= Time::Span.zero
            return error("no final response from #{host}:#{port} — the origin sent #{interim_seen} interim 1xx " \
                         "responses (the last a #{interim_status}) and the #{span_text(head_budget)} " \
                         "response head phase deadline timed out before a final one (RFC 9110 §15.2: a 1xx " \
                         "precedes the final response, it is not one)", started, delivered: true, timed_out: true)
          end
          per_head = head_read_deadline(left)
          head_result = read_response_head(upstream, per_head)
          head = head_result.head?
          return response_head_error(head_result, host, port, started, origin_scheme,
            interim: interim_status, deadline: per_head) unless head
          resp = Proxy::Codec::Http1.parse_response_head(head)
          lf_framed ||= Proxy::Codec::Http1.lf_terminated_head?(head)
        end
        # A reply whose status-line can't be parsed (no HTTP-version, or a non-numeric status —
        # garbage/non-HTTP, or an h2 stack answering this h1 request) is flagged `malformed?` by
        # parse_response_head but was otherwise returned as {ok:true,status:0} — a false success,
        # and precisely the desync/smuggling anomaly send_pipeline exists to surface. Report it as
        # a failure with a descriptive error, but keep the raw head + parsed projection so the
        # workbench still shows the bytes that came back. No body is read: with no valid framing
        # anything after the head is unstructured, and (in a group) `error` already retires the
        # socket so the next request won't be misframed against these leftovers.
        if resp.malformed?
          return Result.new(head, nil, resp, elapsed(started),
            error: "malformed/non-HTTP response from #{host}:#{port} (status line unparseable)",
            delivered: true)
        end
        capture = nil.as(IO::Memory?)
        begin
          framing, len = Proxy::Codec::Body.response_framing(resp, request_method(request))
          # Cap the capture read at CAPTURE_READ_MAX (parity with the h2 engine's MAX_BODY):
          # without it a streaming origin (SSE/heartbeat) or a multi-GB body hangs or OOMs
          # this single-threaded send. A capped body comes back complete:false → incomplete.
          # An event stream under a bound reads through `BoundedRead`, whose stop is an EOF, so
          # the capture keeps what arrived before it.
          run = if sse && Sse.sse?(resp.headers.get?("Content-Type"))
                  sse.start(head, framing.chunked?, cancel)
                end
          # Any other body gets a WHOLE-READ ceiling of DEFAULT_BUDGET_FACTOR idle timeouts (the
          # h2 engine's factor; h2 bounds the whole exchange, this only the body): the idle
          # bound restarts on every byte, so an origin dribbling one byte per tick held a send —
          # and a stopped fuzz run waiting on it — until 8 MiB came.
          deadline = unless run
            Proxy::SocketTuning.underlying_socket(upstream).try(&.read_timeout).try do |idle|
              StreamRun.new(nil, idle * H2Engine::DEFAULT_BUDGET_FACTOR, framing.chunked?)
            end
          end
          bound = run || deadline
          src = bound ? BoundedRead.new(upstream, bound) : upstream
          body, complete = begin
            capture = Proxy::Codec::Body.presized_capture(framing, len)
            Proxy::Codec::Body.read_complete(src, framing, len, Proxy::Codec::Body::CAPTURE_READ_MAX, capture)
          ensure
            src.restore if src.is_a?(BoundedRead)
          end
          if why = run.try(&.reason)
            return Result.new(head, body, resp, elapsed(started), incomplete: true,
              lf_framed: lf_framed, bounded: why, event_times: run.try(&.times))
          end
          # A stop on gori's own bound, as an event stream's is (`bounded`): the head and what
          # came of the body are the answer, so a matcher still sees the status and nothing
          # re-sends a request the origin is answering.
          if deadline.try(&.reason)
            return Result.new(head, body, resp, elapsed(started), incomplete: true,
              lf_framed: lf_framed, delivered: true, bounded: "budget")
          end
          Result.new(head, body, resp, elapsed(started), incomplete: !complete, lf_framed: lf_framed,
            event_times: run.try(&.times))
        rescue ex
          # The head was already read + parsed. A framing rejection (CL+TE — precisely the
          # ambiguous response a smuggling/desync probe is hunting) or a mid-body read error
          # must NOT throw the head away as a bare error string. Keep the head + parsed
          # response, flag incomplete, and carry the reason so the workbench shows both.
          # `timed_out` for the same reason the outer rescue sets it, and this is the arm that
          # actually reaches the surfaces: a head that arrived promptly and a body that then
          # stalled is the ordinary shape of a read timeout, and `incomplete_reason` was
          # rendering it as "origin closed before the framed body finished" for a socket the
          # origin never closed. It is also the shape a time-based payload produces against an
          # origin that streams its head first, which `Fuzz::Matcher#eligible?` has to see.
          # `delivered`: the origin answered, so a re-send would repeat whatever it did. The
          # body bytes that arrived before the failure are kept, as the h2 engine keeps them —
          # an SSE pane's live events were otherwise erased by the nil body.
          partial = capture.try { |c| c.to_slice unless c.empty? }
          Result.new(head, partial, resp, elapsed(started), error: ex.message || "response read failed",
            incomplete: true, timed_out: ex.is_a?(IO::TimeoutError), lf_framed: lf_framed, delivered: true)
        end
      rescue ex
        # The head reader turns ordinary EOF, reset, timeout, and unfinished-head outcomes into
        # a Result above. This rescue is for exceptions escaping the read or parser: a complete
        # head already read (including an interim 1xx) means the origin got the request, so mark
        # it delivered. Replay eligibility comes only from the explicit stale marker, never
        # from this exception shape.
        # `timed_out` distinguishes "the origin went silent and the read timed out" from every
        # other way an exchange can fail, and its doc on `Result` has always said so — but only
        # the h2 engine ever set it, so on the h1 path (which is most sends, and every
        # keep-alive one) it was false on a read timeout too. Two readers were wrong because of
        # it: the surfaces that render "incomplete — the origin closed" for a socket the origin
        # never closed, and `Fuzz::Matcher#eligible?`, whose whole point is that a timeout is
        # the signal a time-based payload produces.
        error(exchange_error(ex, host, port, interim_status), started, delivered: !head.nil?,
          timed_out: ex.is_a?(IO::TimeoutError))
      end

      # The sentence for a raise DURING the exchange.
      #
      # A bare `ex.message` — `"Read timed out"` — names neither the origin nor the one fact
      # that decides what a caller may do next. An origin that answers `100 Continue` and then
      # goes silent is the h1 twin of the case `H2Engine.no_response` writes a careful sentence
      # for, and it read identically to a plain silent origin. The two are opposite instructions
      # — the interim proves the origin has the whole request, because gori writes it up front.
      #
      # Only the INTERIM case is reworded. With no interim there is nothing gori knows that
      # `ex.message` does not, and inventing a host-shaped sentence for every socket error
      # would blur it into the dialer's own vocabulary.
      private def self.exchange_error(ex : Exception, host : String, port : Int32,
                                      interim : Int32?) : String
        base = ex.message.presence || "repeater error"
        return base unless interim
        tail = ex.is_a?(IO::TimeoutError) ? "nothing more before the read timed out" : "the connection failed (#{base})"
        "no response from #{host}:#{port} — the origin sent an interim #{interim} and then " \
        "#{tail} (RFC 9110 §15.2: a 1xx precedes the final response, it is not one)"
      end

      private def self.response_head_error(result : Proxy::Codec::Http1::HeadReadResult,
                                           host : String, port : Int32, started : Time::Instant,
                                           origin_scheme : String, interim : Int32? = nil,
                                           deadline : Time::Span = Proxy::SocketTuning::HEAD_DEADLINE) : Result
        message = if interim && result.timed_out? && result.bytes.empty?
                    # Keep the established origin-facing wording for an interim response
                    # followed by silence. The detailed head reader reports this timeout as
                    # a result (rather than raising into `read_response`'s rescue), so route
                    # it through the same sentence used by that older exception path.
                    exchange_error(result.error || IO::TimeoutError.new("response head read timed out"),
                      host, port, interim)
                  elsif result.state == Proxy::Codec::Http1::HeadReadResult::State::Empty
                    if interim
                      "upstream closed after interim 1xx from #{host}:#{port}"
                    else
                      no_response_error(host, port, origin_scheme)
                    end
                  else
                    detail = result.failure_message("response head", deadline: deadline)
                    # `failure_message` prints whole seconds, which reads "0 s" for a sub-second bound.
                    detail = detail.sub("head deadline #{deadline.total_seconds.to_i} s", "head deadline #{span_text(deadline)}")
                    interim ? "#{detail} after interim #{interim} from #{host}:#{port}" : "#{detail} from #{host}:#{port}"
                  end
        Result.new(result.bytes, nil, nil, elapsed(started), message,
          incomplete: result.received?, delivered: result.received? || !interim.nil?,
          timed_out: result.timed_out?, retryable_stale: result.retryable_empty_read? && interim.nil?)
      end

      # Read a response head with a TOTAL head-assembly deadline (parity with the proxy's
      # client read, client_conn.cr:111). The per-operation io_timeout only bounds the gap
      # BETWEEN reads, so a slowloris origin dripping the head one byte at a time (each byte
      # inside io_timeout) would pin this read — and, since the MCP server is single-threaded,
      # freeze every other tool. `deadline` caps the whole head, counted from its first byte
      # (the wait for that byte is the idle timeout, as before). underlying_socket returns
      # nil for an IO with no settable socket, in which case read_head simply skips the
      # deadline (unchanged behaviour), so this is safe on every transport.
      #
      # `read_response_head_result` also ends a head on a bare-LF blank line, as the proxy does;
      # a pool never reuses the socket behind one (`ConnPool.reusable_response?`).
      private def self.read_response_head(upstream : IO, deadline : Time::Span) : Proxy::Codec::Http1::HeadReadResult
        Proxy::Codec::Http1.read_response_head_result(upstream,
          deadline: deadline,
          timeout_sock: Proxy::SocketTuning.underlying_socket(upstream))
      end

      # The ONE deadline for the whole response-head phase, interim 1xx heads included: the
      # caller's timeout (the socket's idle bound) times the body's `DEFAULT_BUDGET_FACTOR` —
      # 90 s at the default 30 s, the ceiling the h2 engine gives a whole exchange. Not capped at
      # `HEAD_DEADLINE`: an origin that sends `102 Processing` or a late `100 Continue` while it
      # works may legitimately take longer than one head deadline to reach its final head. What
      # this replaces was a fresh fixed deadline per head, which MAX_INTERIM multiplied into
      # half an hour per send and which ignored a short caller timeout entirely. With no socket
      # timeout to derive from, `HEAD_DEADLINE`.
      def self.head_phase_budget(idle : Time::Span?) : Time::Span
        idle ? idle * H2Engine::DEFAULT_BUDGET_FACTOR : Proxy::SocketTuning::HEAD_DEADLINE
      end

      # What one head read gets, counted from that head's first byte: what is left of the phase,
      # but never more than `HEAD_DEADLINE`, so a single dripped head is still cut where it was.
      def self.head_read_deadline(remaining : Time::Span) : Time::Span
        cap = Proxy::SocketTuning::HEAD_DEADLINE
        remaining < cap ? remaining : cap
      end

      private def self.span_text(span : Time::Span) : String
        secs = span.total_seconds
        secs == secs.to_i ? "#{secs.to_i} s" : "#{secs.round(3)} s"
      end

      # An error Result with no head/body, timed from `started` (shared with the pool, which
      # reports a failed dial the same way `send` does).
      def self.error(message : String, started : Time::Instant, delivered : Bool = false,
                     timed_out : Bool = false, retryable_stale : Bool = false) : Result
        Result.new(Bytes.new(0), nil, nil, elapsed(started), message,
          delivered: delivered, timed_out: timed_out, retryable_stale: retryable_stale)
      end

      # Why the dial produced no socket.
      #
      # `err` is the dialer's own account of it and is used VERBATIM when it has one, because
      # the cases it can name are exactly the cases this function cannot guess: an upstream
      # proxy that answered 407/403/502, or one gori could not reach at all. Guessing was the
      # defect — a corporate proxy refusing the tunnel arrived at the operator as
      # "host unreachable (DNS/refused/timeout)" naming the ORIGIN, so the next hour went on
      # DNS and firewall rules for a host gori had never tried to contact.
      #
      # With no detail the KIND still answers which layer broke, and that is the whole reason
      # `DialErrorKind` exists (`upstream.cr`: "a surface can say WHICH LAYER broke instead of
      # a blanket 'connect failed'"). `dial_tls_result` returns a TLS kind only after the TCP
      # connect SUCCEEDED and the handshake raised, and `Connect` whenever the socket itself
      # never came up — so the cases an operator has to tell apart (a firewall problem, a name
      # that does not resolve, an untrusted origin cert, "this port is not TLS", and an origin
      # that accepts the connection and then says nothing) are already separated by the time
      # this runs. The proxy path has said so since #323
      # (`client_conn.cr#upstream_error_message`); every DIRECT sender — repeater, fuzz, mine,
      # sequence, discover, probe active, and `ConnPool` — collapsed them into one sentence
      # that named the first, which sent operators to debug DNS for a self-signed cert.
      #
      # `verify` is no longer consulted either: the dialer reports `TlsVerify` only when
      # certificate verification is what rejected the origin, so the remedy is offered to the
      # people it can actually help. Guessing it from the flag is what made a black hole and a
      # plaintext port both read as an untrusted certificate under verify-on. It stays in the
      # signature because every send path passes it positionally.
      #
      # `scheme` is not consulted: only an https dial can produce a TLS kind, and a Connect
      # kind means the TCP layer, whatever the scheme. Same reason for keeping it.
      def self.connect_error(scheme : String, host : String, port : Int32, verify : Bool,
                             err : Proxy::Upstream::DialError? = nil) : String
        if detail = err.try(&.detail)
          return "connect failed: #{detail}"
        end
        if err
          case err.kind
          when .tls_verify?
            return "TLS verification failed: #{host}:#{port} — the origin's certificate is not " \
                   "trusted (self-signed/expired/wrong name); retry with -k/--insecure-upstream " \
                   "or set SSL_CERT_FILE#{err.because}"
          when .tls?
            return "TLS handshake failed: #{host}:#{port} — the port may not be TLS, or the origin " \
                   "refused the protocol/cipher#{err.because}#{err.proxy_note}"
          when .timeout?
            return "TLS handshake timed out: #{host}:#{port} — the origin accepted the connection " \
                   "and then sent nothing; no certificate was exchanged, so -k and SSL_CERT_FILE " \
                   "cannot help#{err.because}#{err.proxy_note}"
          when .dns?
            return "connect failed: #{host} — the name did not resolve, so nothing was dialed#{err.because}"
          end
        end
        # Reached only when the TCP layer is what failed, so the TLS clause that used to ride
        # along here (and made this a catch-all) is gone. "DNS" stays in the list because a
        # dial through an upstream proxy resolves at the PROXY, where gori cannot see it —
        # unless what was dialled is an address, which nothing resolves.
        where = err.try(&.dialed(host, port)) || "#{host}:#{port}"
        causes = (err.try(&.override_target) || ::Socket::IPAddress.valid?(host.lchop('[').rchop(']'))) ? "refused/timeout" : "DNS/refused/timeout"
        "connect failed: #{where} — host unreachable (#{causes})"
      end

      # Microseconds since `started` — the `Result` duration the h1, h2 and WebSocket engines
      # all report.
      def self.elapsed(started : Time::Instant) : Int64
        (Time.instant - started).total_microseconds.to_i64
      end

      # First whitespace-delimited token of the request = the method (for framing).
      #
      # NOT private: `exchange` frames the response by this, which decides how many bytes it
      # consumes off the socket, and `Fuzz::ConnPool` must decide whether the socket is
      # REUSABLE from the identical derivation. Two independent guesses at the method would
      # let the pool park a socket with an unread body on it (a HEAD vs GET disagreement is
      # exactly that shape), so there is one function and both callers use it.
      def self.request_method(request : Bytes) : String
        head = String.new(request[0, {request.size, 16}.min])
        head.split.first? || "GET" # no-arg split collapses leading/runs of whitespace
      end
    end
  end
end
