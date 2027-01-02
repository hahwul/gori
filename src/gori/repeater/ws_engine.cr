require "base64"
require "../proxy/upstream"
require "../proxy/codec/http1"
require "../proxy/ws/frame"
require "../proxy/ws/handshake"
require "./flow_request"
require "./ws_deflate"
require "./h2_ws_stream"
require "../time_slice"
require "./conn_pool" # `Result` scrubs its error with `ConnPool.transport_detail`

module Gori
  module Repeater
    # Re-establishes a WebSocket session to an origin and repeaters recorded
    # client→server messages, capturing the server's responses. Unlike Engine /
    # H2Engine (one request → one buffered response), this does the HTTP/1.1
    # upgrade handshake, then a scripted exchange: send ONE outbound message as a
    # masked client frame, drain the server's answer until it goes idle, send the
    # next — until the script runs out, the server sends Close, the socket dies, a
    # capture cap trips, or the drain deadline is reached (see DRAIN_DEADLINE: the
    # idle gap between turns is the engine's own waiting and is not charged to it).
    #
    # INTERLEAVED, not send-all-then-drain. Every recorded client→server message used to go
    # out back to back and only then were the responses read, so a protocol whose Nth message
    # depends on the answer to the (N-1)th — a subscribe/ack exchange, a challenge/response
    # auth, anything request/response-shaped over one socket — was replayed as a burst the
    # server was answering out of step, and the transcript listed every "out" row ahead of
    # every "in" row whatever the wire order had actually been. Draining between messages is
    # also what lets the engine learn MID-script that the peer closed (§5.5.1: nothing follows
    # a CLOSE) or went away, so it stops and reports how far it got instead of writing into a
    # socket nobody is reading.
    #
    # Compression is opt-in and limited to independent messages; captured proxy frames stay raw.
    module WsEngine
      GUID = Proxy::WS::Handshake::ACCEPT_GUID

      DEFAULT_IDLE      = 3.seconds           # gap of server silence that ends the drain
      HANDSHAKE_TIMEOUT = 15.seconds          # generous read bound for the connect + 101 upgrade
      FRAME_PATIENCE    = 15.seconds          # longest pause inside a frame that has begun
      MAX_RECV_MESSAGES = 1000                # cap captured server messages (anti-flood)
      MAX_RECV_BYTES    = 8_i64 * 1024 * 1024 # cap total captured server payload bytes
      MAX_DRAIN_FRAMES  = 100_000             # hard ceiling on frames processed (ping/empty-fragment flood)
      # Ceiling on ACTIVE drain time across the whole exchange — the time spent reading
      # frames, not the time spent waiting for one. Every read that ends in the idle
      # timeout is credited back (`DrainState#credit_idle`), because that gap is the
      # engine taking its turn and not the origin costing it anything: charged, a
      # healthy origin answering promptly still burned `idle` per message, so at the
      # TUI's 3s default a script longer than 20 messages stopped mid-run and blamed
      # a cap the operator could not raise. What it still bounds is an origin that
      # never goes idle — a steady sub-idle ping cadence stays under MAX_DRAIN_FRAMES
      # and would otherwise pin the tab "inflight" for hours. Unlike the three capture
      # caps above, this one is not about how much was captured; `with_unsent_note`
      # therefore names the deadline rather than "a capture cap".
      DRAIN_DEADLINE    = 60.seconds
      MAX_CONTROL_BYTES = 125 # RFC 6455 §5.5: control-frame payload limit (caps Pong echo)
      # Ping/pong rows kept in the transcript. A server's control frames were dropped
      # entirely, which is why a CLOSE reason and a PING payload never reached the operator —
      # but `recv_count` bounds DATA messages only, so an origin pinging under the idle
      # timeout would grow the transcript to MAX_DRAIN_FRAMES rows of keepalive. A CLOSE is
      # exempt from this: there is at most one, and it is the row that matters.
      MAX_CONTROL_MESSAGES = 64

      # THE gate: is this a WebSocket `send` can re-open, over either transport?
      #
      # One predicate rather than a two-clause test spelled out at each of the dozen-odd sites
      # that ask (the TUI's three seeds, `gori run repeater`/`fuzz`, four MCP tools, both
      # Minimize surfaces, `Repeater::Plan` and `Fuzz::Plan`). Those sites were written when
      # `Proxy::WS.upgrade_request?` — the HTTP/1.1 `Upgrade:` half ONLY — WAS the answer, and
      # every one of them would otherwise have had to be taught the second transport
      # separately — which is exactly how the h1 predicate itself ended up with three copies
      # (#390, #394, #397).
      def self.replayable?(request : String) : Bool
        Proxy::WS.upgrade_request?(request) || Proxy::WS.extended_connect_request?(request)
      end

      # An outbound message to resend. `opcode` is the RFC 6455 opcode as-is — 0 CONT,
      # 1 TEXT, 2 BIN, 8 CLOSE, 9 PING, 10 PONG, and anything else the operator names — and
      # `shape` carries FIN, the RSV nibble, the masking decision and a declared length that
      # may disagree with the payload.
      #
      # The engine used to fold every message to `opcode == 2 ? OP_BIN : OP_TEXT`, FIN=1,
      # RSV=0, masked with a fresh key. That is one frame shape out of the dozen a WebSocket
      # test needs, so a captured session of twelve distinct shapes replayed as seven
      # identical ones and the difference was never reported.
      #
      # `evidence` is PROVENANCE, the same axis `Repeater::PlanOptions#evidence?` carries for
      # the HTTP half: true when these bytes were CAPTURED (a session seeded from a flow),
      # false when the operator typed them here and now (`--message`, MCP `messages`, a line
      # added to the pane). It is per-message and not per-send because the two populations mix
      # in one list — `--message` overrides a seed, and the TUI pane is a splice over one.
      #
      # A captured frame is replayed as recorded or not at all. `{"$where":"this.a==1"}` is a
      # MongoDB injection test, `{"$ref":…}` is a JSON-Schema document and `$filter` is OData;
      # with the draft policy on, the capture was unreplayable without project env vars, and
      # taking the refusal's own advice sent `{"WHEREVAL":"this.a==1"}` — a JSON object with a
      # key nobody wrote, in place of the payload the whole test was about.
      record OutMsg, opcode : Int32, payload : Bytes,
        shape : Proxy::WS::Shape = Proxy::WS::Shape::DEFAULT,
        evidence : Bool = false

      # One message in the replayed transcript. `direction` is "out" (we sent) or
      # "in" (server sent); `opcode` is the RFC 6455 opcode, no longer folded to 1 or 2.
      #
      # `shape` says how the frame was FRAMED. On an "out" row that is what gori put on the
      # wire — including a FIN the operator cleared, RSV bits they set, a mask key they
      # pinned, and a declared length that disagrees with the payload — so the transcript can
      # be read as evidence instead of being taken on trust. On an "in" row it is the first
      # frame's header as it arrived.
      # With negotiated compression, payload is the logical transcript view; wire_payload
      # retains the compressed octets and shape retains RSV1. Proxy captures are unchanged.
      record Message, direction : String, opcode : Int32, payload : Bytes,
        shape : Proxy::WS::Shape = Proxy::WS::Shape::DEFAULT,
        wire_payload : Bytes? = nil

      struct Result
        getter handshake_head : Bytes # the server's upgrade response head (empty on connect failure)
        getter messages : Array(Message)
        getter duration_us : Int64
        getter error : String? # a real failure (no connection / no upgrade / IO error)
        getter note : String?  # a non-fatal advisory (e.g. handshake accept mismatch)
        getter close_code : Int32?
        getter? upgraded : Bool
        # A cap-driven truncation of the inbound transcript, as the operator-facing sentence
        # (nil when the drain ran to a clean CLOSE/EOF/idle). DISTINCT from `note`: `note` is a
        # delivery/handshake advisory about a run that is otherwise complete, whereas this says
        # the captured `messages` are SHORT of what the server sent — messages/bytes/frames/
        # deadline/control cap. `drain` also appends ONE synthetic NOTICE_PREFIX `Message` row
        # carrying the same sentence, so the truncation is visible in the transcript on every
        # surface without each serializer having to special-case it; this field is the summary.
        getter truncated : String?
        # The upgrade request AS WRITTEN to the socket: `build_handshake`'s bytes, which differ
        # from the caller's (origin-form request line, only an opted-in extension offer, a fresh
        # Sec-WebSocket-Key unless `keep_key`). A seam that records a send's wire reads this,
        # not the bytes it handed in: the server's Accept answers this key. Nil when nothing was
        # written, and on the RFC 8441 path, whose head goes out HPACK-encoded.
        getter sent_head : Bytes?

        def initialize(@handshake_head, @messages, @duration_us, @error = nil,
                       @note = nil, @close_code = nil, @upgraded = false, @truncated = nil)
          # `Repeater::Result`'s seam, for the same leak (#1696): a raw `IO::Error` message
          # carries the socket's heap address.
          @error = @error.try { |e| ConnPool.transport_detail(e) || e }
        end

        # A struct, so this sets the field on the copy it returns.
        def with_sent_head(bytes : Bytes?) : Result
          @sent_head = bytes
          self
        end

        def ok? : Bool
          @error.nil?
        end

        # Did the origin ANSWER the handshake — with anything at all? True for a 101 and for
        # the 403/401/426 that `ok?` calls a failure, false only when there was no response to
        # read (a refused dial, a TLS handshake that never completed, a silent origin).
        #
        # It is the predicate the three surfaces persist a repeater's last response on.
        # `ok?` alone was too narrow in one direction and absent in the other: writing
        # unconditionally let a failed re-send replace a good stored 101 with an empty head,
        # and writing only on `ok?` would keep that stale 101 forever at an origin that has
        # started answering 403 — the TUI handshake card, `repeater list` and `repeater send
        # --diff`'s baseline all going on showing a handshake the origin no longer performs.
        def answered? : Bool
          !@handshake_head.empty?
        end
      end

      # Re-open the socket and run the script over it. WHICH transport is read off the bytes,
      # never passed in: an RFC 8441 extended CONNECT head and an HTTP/1.1 `Upgrade:` head are
      # two different handshakes for one protocol, the capture says which it was, and a flag
      # beside the bytes would let a surface disagree with them. The same rule the h1 path
      # already followed — `Repeater::Plan` picks this engine over `Engine` by reading the
      # FINAL wire and not the stored text.
      #
      # Everything after the handshake is ONE implementation for both: `send_over_h1` and
      # `send_over_h2` differ only in how they produce an `IO` and the response head, and
      # `run_session` is the scripted exchange, the caps, the reassembly and the notes.
      def self.send(upgrade_request : Bytes, out_messages : Array(OutMsg), *,
                    scheme : String, host : String, port : Int32,
                    verify_upstream : Bool, sni : String? = nil,
                    idle : Time::Span = DEFAULT_IDLE,
                    overrides : Gori::HostOverrides? = nil,
                    keep_key : Bool = false,
                    deadline : Time::Span = DRAIN_DEADLINE,
                    tls_preset : String? = nil,
                    cancel : Proc(Bool)? = nil,
                    deflate : Bool = false) : Result
        if Proxy::WS.extended_connect_request?(String.new(upgrade_request))
          return send_over_h2(upgrade_request, out_messages, scheme: scheme, host: host,
            port: port, verify_upstream: verify_upstream, sni: sni, idle: idle,
            overrides: overrides, keep_key: keep_key, deadline: deadline, tls_preset: tls_preset,
            cancel: cancel, deflate: deflate)
        end
        send_over_h1(upgrade_request, out_messages, scheme: scheme, host: host, port: port,
          verify_upstream: verify_upstream, sni: sni, idle: idle, overrides: overrides,
          keep_key: keep_key, deadline: deadline, tls_preset: tls_preset, cancel: cancel, deflate: deflate)
      end

      # The HTTP/1.1 Upgrade transport — what `send` has always been, unchanged below the
      # handshake.
      private def self.send_over_h1(upgrade_request : Bytes, out_messages : Array(OutMsg), *,
                                    scheme : String, host : String, port : Int32,
                                    verify_upstream : Bool, sni : String? = nil,
                                    idle : Time::Span = DEFAULT_IDLE,
                                    overrides : Gori::HostOverrides? = nil,
                                    keep_key : Bool = false,
                                    deadline : Time::Span = DRAIN_DEADLINE,
                                    tls_preset : String? = nil,
                                    cancel : Proc(Bool)? = nil,
                                    deflate : Bool = false) : Result
        started = Time.instant
        opened = open_h1(upgrade_request, scheme: scheme, host: host, port: port,
          verify_upstream: verify_upstream, sni: sni, overrides: overrides, keep_key: keep_key,
          tls_preset: tls_preset, cancel: cancel, started: started, deflate: deflate)
        return opened if opened.is_a?(Result)
        begin
          run_session(opened.io, opened.head, out_messages, idle, deadline, started, opened.note, deflate: deflate).with_sent_head(opened.sent_head)
        rescue ex
          # Once upgraded, drain swallows mid-exchange IO errors itself, so reaching here is
          # the same "ws repeater error" the handshake's own rescue in `open_h1` reports.
          err(ex.message || "ws repeater error", started).with_sent_head(opened.sent_head)
        ensure
          opened.watcher.try(&.stop)
          opened.io.close rescue nil
        end
      end

      # An upgraded HTTP/1.1 socket, handed over by `open_h1`. The caller owns `io` (it closes
      # it) and `watcher` (the cancel watch armed before the handshake; it stops it).
      record H1Open, io : IO, head : Bytes, note : String?, sent_head : Bytes,
        watcher : Proxy::Upstream::CancelWatch?

      # The dial and the 101, and nothing after it: the half of `send_over_h1` that the
      # scripted exchange and the persistent `WsSession` share. Every failure comes back as the
      # same `Result` `send` has always reported it as, with the socket already closed.
      def self.open_h1(upgrade_request : Bytes, *, scheme : String, host : String, port : Int32,
                       verify_upstream : Bool, sni : String? = nil,
                       overrides : Gori::HostOverrides? = nil, keep_key : Bool = false,
                       tls_preset : String? = nil, cancel : Proc(Bool)? = nil,
                       started : Time::Instant = Time.instant,
                       deflate : Bool = false) : H1Open | Result
        # The connect + handshake reads get a generous io_timeout so a slow-but-valid
        # upgrade (cold start / auth / slow proxy) isn't mistaken for a dead origin;
        # the read_timeout is narrowed to `idle` only once we enter the drain, where a
        # read that times out is the EXPECTED "server went quiet → stop" signal.
        ht = HANDSHAKE_TIMEOUT
        tls = scheme == "https" || scheme == "wss"
        # `*_result` rather than the socket-only dial: a WebSocket target fails to come up for
        # exactly the reasons every other send path fails, and `Engine.connect_error` is where
        # those sentences live. Dropping the `DialError` here left this one surface saying
        # "connect failed: host:port" for an untrusted certificate, a plaintext port and an
        # origin that accepts the connection and then goes silent.
        upstream, dial_error = if tls
                                 Proxy::Upstream.dial_tls_result(host, port, verify: verify_upstream,
                                   sni: sni, io_timeout: ht, overrides: overrides,
                                   tls_preset: tls_preset, cancel: cancel)
                               else
                                 Proxy::Upstream.dial_result(host, port, io_timeout: ht, overrides: overrides)
                               end
        return err(Engine.connect_error(scheme, host, port, verify_upstream, dial_error), started) unless upstream

        watcher = Proxy::Upstream.watch_cancel(upstream, cancel)
        upgraded = false
        begin
          handshake, keys = build_handshake(upgrade_request, keep_key, deflate)
          upstream.write(handshake)
          upstream.flush
          # Bounded like every other origin head read (`Engine.read_response_head`, and
          # `ClientConn#safe_read_head` on the proxy path): the per-read `io_timeout` armed on
          # the dial is reset by every byte, so an origin dripping its 101 handshake one byte at
          # a time pins this fiber for as long as it cares to trickle. `underlying_socket`
          # returns nil for an IO with no settable socket, in which case the deadline is skipped
          # and the behaviour is unchanged.
          head_result = Proxy::Codec::Http1.read_response_head_result(upstream,
            deadline: Proxy::SocketTuning::HEAD_DEADLINE,
            timeout_sock: Proxy::SocketTuning.underlying_socket(upstream))
          # `Engine.no_response_error`, not a local copy of the sentence: a plain `ws://` target
          # behind a proxy that answers the CONNECT and then closes without relaying anything is
          # the same shape as the h1 repeater's clean-EOF case, and a hand-duplicated string here
          # would silently miss the proxy-tunnel clause that builder now carries.
          # `dial_tls_result` resolves its environment route as `https`, while the cleartext
          # dialer resolves it as `http`. Keep the diagnostic on that same origin-scheme axis:
          # a `wss://` no-response must mention HTTPS_PROXY when that is the proxy that carried
          # the successful CONNECT tunnel.
          head = head_result.head?
          unless head
            message = if head_result.state == Proxy::Codec::Http1::HeadReadResult::State::Empty
                        Engine.no_response_error(host, port, tls ? "https" : "http")
                      else
                        detail = head_result.failure_message("response head",
                          deadline: Proxy::SocketTuning::HEAD_DEADLINE)
                        "#{detail} from #{host}:#{port}"
                      end
            return Result.new(head_result.bytes, [] of Message, Engine.elapsed(started), error: message).with_sent_head(handshake)
          end

          resp = Proxy::Codec::Http1.parse_response_head(head)
          unless resp.status == 101
            return Result.new(head, [] of Message, Engine.elapsed(started),
              error: "server did not upgrade (status #{resp.status})", upgraded: false).with_sent_head(handshake)
          end
          opened = H1Open.new(upstream, head, verify_accept(resp, keys), handshake, watcher)
          upgraded = true # only now: a raise above must still close the socket and the watcher
          opened
        rescue ex
          # A failure BEFORE/at the upgrade is a real error.
          err(ex.message || "ws repeater error", started).with_sent_head(handshake)
        ensure
          unless upgraded
            watcher.try(&.stop)
            upstream.close rescue nil
          end
        end
      end

      # THE scripted exchange, once, for both transports. Everything from the first outbound
      # frame to the last note is here, and `send_over_h1` / `send_over_h2` differ only in how
      # they produced `io` and `head`.
      #
      # That split is the whole point of #733: RFC 8441 §5.1 replaces the HANDSHAKE and nothing
      # else, so a second copy of this method for h2 would have been a second set of caps, a
      # second `DrainState`, a second §5.4 reassembly and a second answer to "did the peer
      # close" — for a protocol whose frames are byte-identical on both. `H2WsStream` is an
      # `IO`, so the transport really is a parameter.
      #
      # `io` is closed by the CALLER's `ensure`, which is where it has always been closed.
      private def self.run_session(io : IO, head : Bytes, out_messages : Array(OutMsg),
                                   idle : Time::Span, deadline : Time::Span,
                                   started : Time::Instant, note : String?, deflate : Bool = false) : Result
        compressed = begin
          WsDeflate.negotiated?(head, deflate)
        rescue ex : WsDeflate::Error
          return Result.new(head, [] of Message, Engine.elapsed(started), error: ex.message, upgraded: true)
        end
        if compressed
          compression_note = "permessage-deflate negotiated (no context takeover); transcript payloads are decoded, RSV1 marks compressed wire messages"
          note = note ? "#{note}; #{compression_note}" : compression_note
        end
        messages = [] of Message
        # ONE accounting object for the whole exchange, threaded through every per-message
        # drain: the caps (messages / bytes / frames / deadline / control rows) bound the
        # SESSION, not each gap in it. Per-drain state would have multiplied every one of
        # them by the number of recorded messages, so a 20-message script could have
        # captured 20 × MAX_RECV_BYTES and run for 20 × DRAIN_DEADLINE.
        # `deadline` and not the constant directly, for the same reason `idle` is a parameter:
        # the two bounds are only meaningful against each other (a script of more than
        # `deadline / idle` messages is the regression this pairing exists to catch), and a
        # spec cannot assert that in a run it is willing to wait for. Nothing in the product
        # passes it; every surface takes DRAIN_DEADLINE.
        st = DrainState.new(deadline, compressed)
        # Narrow the read bound to `idle` BEFORE the first message goes out. The handshake
        # bound is a PER-READ timeout, and an interleaved replay reads between every pair of
        # messages: left in place, an origin that simply does not answer message 1 would hold
        # message 2 back for HANDSHAKE_TIMEOUT, and a ten-message script for two and a half
        # minutes of nothing. The generous window is not lost — it is spent once, at the end,
        # and only if the exchange produced no inbound frame at all (below).
        set_read_timeout(io, idle)
        sent, last_sent_op = exchange(io, out_messages, messages, idle, st)
        # The generous first-reply window, spent ONCE and only when nothing ever arrived: a
        # slow-but-alive origin (cold start, auth, a slow proxy in front of it) is not a dead
        # one, which is what the handshake bound protected and what narrowing to `idle` above
        # would otherwise have cost. It is also the ONLY drain a session with no outbound
        # messages gets, which is exactly the single generous drain that shipped before.
        if st.frames == 0 && st.open?
          set_read_timeout(io, HANDSHAKE_TIMEOUT)
          drain(io, messages, idle, st)
        end
        # Moment 3 (see `drain`) plus the ONE truncation marker row — at the end of the whole
        # exchange rather than of each gap in it, so neither is emitted per message.
        finish(messages, st)
        # Only when the operator did not send one themselves. §5.5.1 allows exactly one
        # CLOSE per direction, so appending gori's after theirs would put a second one on
        # the wire that they did not ask for — and the second frame, not the first, is what
        # the server would be answering. `last_sent_op` and not `out_messages.last?`: an
        # interleaved run can stop early, so the last message SCRIPTED is no longer
        # necessarily the last one SENT.
        send_close(io) unless last_sent_op == Proxy::WS::OP_CLOSE.to_i
        # The "out" rows above are appended before the flush and with no delivery evidence —
        # WebSocket has no ack, so a transcript row means "gori wrote this", never "the peer
        # got it". When the origin closes right after the handshake the drain breaks at EOF and
        # `send_close` is rescued, so the run reported `upgraded: true`, `error: null` and
        # listed messages the origin never received (verified at the origin: handshake only,
        # no frame). Say so instead. A NOTE and not an error: a one-way protocol that never
        # answers is legitimate, and in both cases the honest statement is the same —
        # delivery is unconfirmed.
        note = with_delivery_note(note, sent, messages.size, st.close_code)
        note = with_unsent_note(note, sent, out_messages.size, st)
        note = with_transport_note(note, sent, out_messages.size, st)
        Result.new(head, messages, Engine.elapsed(started), error: st.decode_error, note: note,
          close_code: st.close_code, upgraded: true, truncated: st.truncated)
      end

      # The RFC 8441 transport: a WebSocket opened by an extended CONNECT over HTTP/2 (#733).
      #
      # `H2WsStream` does the handshake and then IS the socket, so the only thing this method
      # owns beyond `send_over_h1` is the dial and the four ways an h2 WebSocket fails to come
      # up. Every one of them is REPORTED — a refused negotiation, a non-2xx, a reset stream, a
      # peer that hung up — because the failure mode this exists to remove is a replay that
      # looks like a clean run with an empty transcript.
      private def self.send_over_h2(request : Bytes, out_messages : Array(OutMsg), *,
                                    scheme : String, host : String, port : Int32,
                                    verify_upstream : Bool, sni : String? = nil,
                                    idle : Time::Span = DEFAULT_IDLE,
                                    overrides : Gori::HostOverrides? = nil,
                                    keep_key : Bool = false,
                                    deadline : Time::Span = DRAIN_DEADLINE,
                                    tls_preset : String? = nil,
                                    cancel : Proc(Bool)? = nil,
                                    deflate : Bool = false) : Result
        started = Time.instant
        # `ws`/`wss` fold to the scheme the dial and the `:scheme` pseudo-header both need.
        # `Fuzz::Origin` folds at construction and `Repeater::Plan` on its tuple path; a WS
        # scheme reaching here unfolded would dial cleartext at a TLS port (the #-844 shape).
        dial_scheme = case scheme
                      when "ws"  then "http"
                      when "wss" then "https"
                      else            scheme
                      end
        # The SAME dial `H2Engine`/`H2Pool` use — TLS+ALPN "h2" for https, h2c prior knowledge
        # for http — so an origin that has no h2, an untrusted certificate and a plaintext port
        # addressed as https all report in the words every other h2 send reports them in.
        conn, dial_error = H2Engine.dial(dial_scheme, host, port, verify_upstream, sni,
          HANDSHAKE_TIMEOUT, overrides, tls_preset, cancel)
        return err(dial_error || "h2 connect failed", started) unless conn
        watcher = Proxy::Upstream.watch_cancel(conn.io, cancel)
        begin
          opened = H2WsStream.open(conn, request, scheme: dial_scheme, host: host, port: port,
            stall: idle, deflate: deflate)
          stream = opened.stream
          unless stream
            # A refusal gori can name is an ERROR with the origin's own head attached when
            # there was one — `answered?` then reports that the origin replied, exactly as a
            # 403 to an h1 upgrade does.
            reason = opened.error || "server did not upgrade (status #{opened.status})"
            return Result.new(opened.head, [] of Message, Engine.elapsed(started),
              error: reason, note: opened.note, upgraded: false)
          end
          # `keep_key` has no RFC 8441 form to honour: §5.1 drops `Sec-WebSocket-Key` and
          # `Sec-WebSocket-Accept` entirely, so there is no key to keep and no accept to check.
          # Said rather than ignored — the operator asked for a specific handshake byte. It
          # joins whatever the handshake itself had to report (an unsendable body under the
          # head), in the one `note` field every surface already reads.
          note = opened.note
          if keep_key
            kk = "keep-key was ignored: RFC 8441 §5.1 has no Sec-WebSocket-Key — " \
                 "an extended CONNECT carries no handshake key to preserve"
            note = note ? "#{note}; #{kk}" : kk
          end
          begin
            run_session(stream, opened.head, out_messages, idle, deadline, started, note, deflate: deflate)
          ensure
            stream.close rescue nil
          end
        rescue ex
          # Reaching here means the handshake itself raised; once the session is running,
          # `run_session`'s drain swallows mid-exchange IO errors and reports them as notes.
          err(ex.message || "ws-over-h2 repeater error", started)
        ensure
          watcher.try(&.stop)
          conn.close rescue nil
        end
      end

      # The interleaved script: one message out, its answer drained, the next out. Returns
      # {how many were actually sent, the opcode of the last one} — the two facts `send` needs
      # afterwards and cannot recover from `out_messages`, because an interleaved run can stop
      # early. Extracted from `send` for its own readability, not because it has another caller.
      private def self.exchange(upstream : IO, out_messages : Array(OutMsg),
                                messages : Array(Message), idle : Time::Span,
                                st : DrainState) : {Int32, Int32?}
        sent = 0
        last_sent_op = nil.as(Int32?)
        out_messages.each do |m|
          # A CLOSE from the server (§5.5.1 forbids data frames after one), a dead socket or
          # a hard capture cap ends the script here. Only an interleaved replay can know any
          # of this mid-run; `with_unsent_note` then says how far it got, rather than listing
          # "out" rows for bytes gori never wrote.
          break unless st.open?
          op = (m.opcode & 0x0f).to_u8
          # The opcode goes out AS GIVEN — the `m.opcode == 2 ? OP_BIN : OP_TEXT` fold that
          # used to live here is why a PING, a PONG, a CLOSE with a chosen code and a lone
          # CONT were inexpressible from every surface at once. `mask: true` is still the
          # DEFAULT (§5.3 requires it of a client), but it is only a default:
          # `shape.masked == false` sends the unmasked client frame that §5.1 says the server
          # must reject, which is the most common WebSocket hardening probe there is.
          #
          # A CLOSE the OPERATOR wrote does NOT stop the loop: "data frames after a CLOSE" is
          # a §5.5.1 test this engine deliberately lets them run, exactly as it lets them send
          # a lone CONT or an unmasked frame. Only the SERVER's close stops it.
          # Framed OUTSIDE the rescue below: that rescue means "the peer is gone", and a frame
          # the encoder could not build is not that.
          compressed_payload = st.deflate? && op.in?(Proxy::WS::OP_TEXT, Proxy::WS::OP_BIN) && m.shape.default? ? WsDeflate.compress(m.payload) : nil
          payload = compressed_payload || m.payload
          shape = compressed_payload ? m.shape.copy_with(rsv: 4) : m.shape
          bytes = Proxy::WS.encode(op, payload, shape, mask: true)
          begin
            upstream.write(bytes)
            upstream.flush
          rescue ex : IO::Error | OpenSSL::Error
            # BOTH hierarchies, not `IO::Error` alone — see `DrainState#gone_reason`. Kept to
            # the two the transport can actually raise rather than a bare `rescue`: anything
            # else reaching here is a gori bug, and folding one into `peer_gone` would report
            # it as an exchange that merely lost its socket — `ok? == true`, exit 0.
            st.peer_gone = true
            st.gone_reason ||= transport_reason(ex)
            break
          end
          messages << Message.new("out", op.to_i, m.payload, shape, compressed_payload)
          sent += 1
          last_sent_op = op.to_i
          # Drain this message's answer before the next one leaves. `st` carries the caps,
          # the reassembly buffer and the close/EOF verdict across the calls, so a message the
          # origin fragments ACROSS an idle gap still comes back as one row.
          drain(upstream, messages, idle, st)
        end
        {sent, last_sent_op}
      end

      # Append the unconfirmed-delivery advisory to whatever `note` already says. Kept out of
      # `send` so that method's branch count stays where it was.
      private def self.with_delivery_note(note : String?, sent : Int32, total : Int32,
                                          close_code : Int32?) : String?
        return note unless sent > 0 && total == sent && close_code.nil?
        unreplied = "sent #{sent} message(s) but the peer sent no frame and no close — delivery unconfirmed"
        note ? "#{note}; #{unreplied}" : unreplied
      end

      # The advisory for a script that ended before every recorded message went out. Only an
      # INTERLEAVED replay can produce it: draining between messages is what lets gori learn
      # mid-run that the server closed, that the socket died, or that a capture cap tripped,
      # and stopping is the honest answer to all three — §5.5.1 forbids data frames after a
      # CLOSE, and a write into a dead socket would put "out" rows in the transcript for bytes
      # no peer will ever see. The send-all engine could not detect any of this until it was
      # already over, so it silently claimed to have sent everything.
      private def self.with_unsent_note(note : String?, sent : Int32, total : Int32,
                                        st : DrainState) : String?
        return note if sent >= total
        why = if st.close_code
                "the server sent CLOSE (§5.5.1: no data frames may follow it)"
              elsif st.peer_gone?
                (r = st.gone_reason) ? failed_clause(r) : "the connection ended"
              elsif st.deadline_reached?
                # NOT "a capture cap": the deadline is a bound on how long the engine spent
                # reading, and saying "cap" sent operators looking at MAX_RECV_* — the wrong
                # knob for a run that was cut short by time.
                "the #{st.deadline.total_seconds.to_i}s drain deadline was reached"
              elsif st.stalled?
                "a server frame stopped arriving partway"
              else
                "a capture cap was reached"
              end
        unsent = "stopped after #{sent} of #{total} message(s): #{why}"
        note ? "#{note}; #{unsent}" : unsent
      end

      # The same fact for a run in which every recorded message DID go out: `with_unsent_note`
      # is silent there (nothing was left unsent), so a transport failure during the LAST
      # drain — the commonest shape, since that drain is where the exchange spends its time —
      # had nothing at all to report it. Guarded on `sent >= total` so the two never say it
      # twice.
      #
      # `total == 0` gets its own sentence rather than the tail: a session with no messages at
      # all (`messages: []`, or a seed whose every stored row was a `[gori]` advisory
      # `ws_seed_rows` dropped) passes `sent < total` — 0 < 0 is false — and would otherwise
      # be told the connection failed "after the last message was written" when nothing was
      # ever written. Its one drain is the generous first-reply pass, so that is what failed.
      private def self.with_transport_note(note : String?, sent : Int32, total : Int32,
                                           st : DrainState) : String?
        return note if sent < total # `with_unsent_note` already named it
        reason = st.gone_reason || return note
        line = total == 0 ? "#{failed_clause(reason)} while waiting for the origin; no message was sent" : "#{failed_clause(reason)} after the last message was written; the transcript ends there"
        note ? "#{note}; #{line}" : line
      end

      # The clause both notes are built from, in ONE place: they describe a single fact from
      # two vantage points and were written in the same round, so a later edit to the wording
      # would otherwise reach one and not the other — and which one an operator sees depends
      # on whether the script ran out of messages first.
      private def self.failed_clause(reason : String) : String
        "the connection failed (#{reason})"
      end

      # A raised transport failure as one short clause. `ex.message` is the useful half
      # (`SSL_read: error:0A000119:… bad record mac`, `Broken pipe`); the class name is the
      # fallback for the exceptions that carry none, because "the connection failed ()" names
      # nothing at all.
      private def self.transport_reason(ex : Exception) : String
        ex.message.presence || ex.class.name
      end

      # Everything the drain accumulates, carried ACROSS the per-message drains an interleaved
      # replay performs. It exists because every one of these is a property of the SESSION and
      # not of one gap in it: the caps must bound the whole run, the reassembly buffer must
      # survive an idle gap that falls mid-message, and `open?` is the verdict the send loop
      # consults before each write.
      #
      # Not a `record`: the drain mutates every field, and a struct copied by value into the
      # loop would have lost each drain's accounting the moment it returned.
      class DrainState
        getter deadline : Time::Span # the DRAIN_DEADLINE this exchange runs under

        getter? deflate : Bool
        property decode_error : String? = nil

        def initialize(@deadline : Time::Span = DRAIN_DEADLINE, @deflate : Bool = false)
        end

        property assembling = IO::Memory.new             # the fragments of the message being reassembled
        property msg_opcode : UInt8 = Proxy::WS::OP_TEXT # that message's FIRST frame's opcode
        property shape = Proxy::WS::MessageShape.new     # and its accumulated framing
        property ctl_count = 0                           # ping/pong rows kept (MAX_CONTROL_MESSAGES)
        property recv_bytes = 0_i64                      # captured server payload bytes (MAX_RECV_BYTES)
        property recv_count = 0                          # captured server DATA messages (MAX_RECV_MESSAGES)
        property frames = 0                              # every inbound frame, control included (MAX_DRAIN_FRAMES)
        property close_code : Int32? = nil               # the server's CLOSE status, once it sends one
        property truncated : String? = nil               # the cap sentence, once any cap has fired
        property? marked = false                         # the ONE truncation marker row has been appended
        property? peer_gone = false                      # EOF / IO error / failed write — nothing more can be sent
        property? capped = false                         # a HARD cap ended the drain (the control cap does not)
        property? deadline_reached = false               # ...and that cap was DRAIN_DEADLINE, not a capture cap
        property? stalled = false                        # ...or a frame that stopped partway (FRAME_PATIENCE)

        # WHY the socket ended, when it ended in a RAISE rather than a clean EOF. nil for an
        # ordinary EOF (the peer closed; "the connection ended" is the whole story) and for a
        # run that never lost the socket.
        #
        # It exists because the two rescues that set `peer_gone` used to catch `IO::Error`
        # ALONE, and a `wss://` origin does not fail that way: Crystal raises
        # `OpenSSL::SSL::Error`, which is not an `IO::Error`, so a bad record mac / decryption
        # failure / a write into a torn-down TLS session unwound past BOTH of them and out of
        # `exchange` into `send`'s rescue — the one whose comment says "reaching here means the
        # handshake failed". It had not: measured against a TLS origin that answered the 101,
        # echoed a frame and then wrote a bogus TLS record, gori reported
        # `upgraded:false, messages:[], error:"SSL_read: … bad record mac"` — the upgrade
        # denied, and the frame the origin really sent thrown away. The IDENTICAL event on a
        # `ws://` socket was (and is) a note with the transcript intact, so one protocol's
        # findings were being deleted by the other's exception type. Keeping the reason is what
        # lets that stay a NOTE without going silent about the failure.
        property gone_reason : String? = nil

        # DRAIN_DEADLINE runs from here, over the whole exchange — but ADVANCED past every idle
        # gap by `credit_idle`, so what it measures is active drain time and not wall clock.
        getter started : Time::Instant = Time.instant

        # Give back a gap that produced nothing. An interleaved replay ends each message's turn
        # on `IO::TimeoutError` after the full `idle`, and charging those gaps to DRAIN_DEADLINE
        # made the deadline a cap on SCRIPT LENGTH: at the TUI's 3s idle, message 21 of a healthy
        # 30-message subscribe/ack exchange was dropped and reported as a capture cap. Waiting is
        # not work. Pushing `started` forward by exactly the elapsed wait keeps the deadline
        # bounding what the engine actually did, while an origin that never goes idle — the case
        # the deadline exists for — is never credited anything and still trips it.
        def credit_idle(gap : Time::Span) : Nil
          @started += gap
        end

        # Whether the next recorded message may still go out. A server CLOSE, a dead socket and
        # a hard cap each mean "no" for a different reason, and `with_unsent_note` names which.
        def open? : Bool
          !peer_gone? && !capped? && @close_code.nil?
        end
      end

      # Read inbound frames until the server sends Close, this message's answer goes idle
      # (read timeout), the socket ends or a cap trips. Reassembles fragmented data messages;
      # answers Ping with a Pong. Every verdict lands in `st`, which the caller carries into
      # the NEXT message's drain — this returns nothing.
      #
      # The idle timeout is no longer the end of the run, it is the end of THIS message's
      # answer: `break` here hands control back to the send loop, which puts the next recorded
      # message on the wire. Only `st.peer_gone` / `st.close_code` / `st.capped` end the
      # exchange, which is why each is recorded rather than inferred from "the loop stopped".
      # `IO::TimeoutError` is split out of `IO::Error` for exactly that reason: they used to
      # share one `break` because both meant "stop", and now one means "your turn" and the
      # other means "there is no peer left to take a turn". Only the wait for a frame's FIRST
      # byte can go idle. Once a frame has begun it is read to its end under `FRAME_PATIENCE`:
      # leaving partway and coming back to a fresh header read took the rest of its payload for
      # frames, and the transcript filled with messages the origin never sent. A frame that
      # stops for longer than that ends the exchange, and `st.truncated` says so.
      #
      # Truncating at a cap and reporting a CLEAN result is the bug `st.truncated` fixes
      # (#10 L8-F1): a bare `break` recorded only the close code, so a drain that stopped
      # short of the server's frames was indistinguishable from one that ran to the end. The
      # sibling `Relay.capture_control` (proxy/ws/relay.cr:465) already does the honest thing —
      # ONE synthetic NOTICE_PREFIX row so the truncation shows in the transcript and can never
      # be replayed (`Store::WsMessage#notice?` refuses it). `finish` does the same at the end
      # of the exchange. The break-site caps set the reason UNCONDITIONALLY (the cap that ended
      # the run is the salient one); the control cap, which does not break, only fills it in if
      # nothing else has (`||=`).
      #
      # Reassembly has THREE moments, not one, and this method used to have only the last:
      #
      #   1. a new data frame arriving while the previous message never sent its FIN — an
      #      RFC 6455 §5.4 violation, and the whole point of pointing a repeater at a server;
      #   2. FIN, the ordinary end of a message;
      #   3. the exchange ending with a fragment still unterminated (CLOSE / EOF / idle / a cap).
      #
      # Without 1 the two messages were concatenated, so `TEXT fin=0 "AAA"` then
      # `TEXT fin=1 "BBB"` was reported as one well-formed `AAABBB` that never existed; without
      # 3 an origin that died mid-message left the bytes it did send nowhere at all. The
      # capture relay has had all three since #552 and reported the same origin bytes
      # correctly, so the two surfaces disagreed about the same protocol. `emit_pending` is
      # 1 and 3, `Proxy::WS::MessageShape` is the accumulator both now share, and the flushed
      # fragment carries `fin: false` — gori reports the violation rather than repairing it.
      # Moment 3 lives in `finish` and not at the tail of this loop, because an idle gap is a
      # turn boundary now: a message the origin fragments across one is still ONE message.
      private def self.drain(io : IO, messages : Array(Message), idle : Time::Span,
                             st : DrainState) : Nil
        patience = {idle, FRAME_PATIENCE}.max
        loop do
          TimeSlice.tick(st.frames)
          # Count EVERY frame, not just completed messages: an origin flooding pings or
          # empty/non-fin fragments faster than `idle` trips neither the data caps nor
          # the read timeout, so this frame ceiling is what guarantees termination.
          # A deadline also caps total drain time: a steady sub-idle ping cadence stays under
          # MAX_DRAIN_FRAMES yet could otherwise pin the tab "inflight" for hours. Both run
          # from the START of the exchange and not of this message's turn — the frame ceiling
          # over wall clock, the deadline over active drain time only (see `credit_idle`).
          if Time.instant - st.started > st.deadline
            st.truncated = "the #{st.deadline.total_seconds.to_i}s drain deadline was reached; later server frames were not captured"
            st.deadline_reached = true
            st.capped = true
            break
          end
          # Timed from HERE and not from the top of the loop: what gets credited back below is
          # the wait that returned no frame, never time spent reading one.
          read_started = Time.instant
          # Split the frame read into the wait for it, HEADER then BODY, rather than the buffered
          # `Proxy::WS.read_frame`, for two reasons `read_frame` cannot serve:
          #   * it returns nil for an OVERSIZED (> MAX_FRAME) frame exactly as it does for
          #     EOF, so a genuine large reply read as "the connection ended" — the fact, and
          #     the frame, both vanished from the transcript. Reading the header first lets an
          #     oversized frame be recorded and capped instead.
          #   * its payload read has no wall-clock bound, so a peer trickling one byte per
          #     sub-idle gap pinned it forever. `read_body(deadline:)` caps the whole payload.
          begun = false
          header = begin
            if first = io.read_byte
              begun = true
              set_read_timeout(io, patience)
              Proxy::WS.read_header(io, first)
            end
          rescue IO::TimeoutError
            break stall(st, "its header") if begun
            # The idle gap — this message's answer is done; the next one goes out. The gap is
            # the engine's turn, so it is credited back rather than charged to DRAIN_DEADLINE.
            st.credit_idle(Time.instant - read_started)
            break
          rescue ex : IO::Error | OpenSSL::Error
            st.peer_gone = true
            st.gone_reason ||= transport_reason(ex)
            break
          end
          if header.nil? # EOF / truncated header
            st.peer_gone = true
            break
          end
          if header.len > Proxy::WS::MAX_FRAME
            # The peer ANSWERED, with a frame too large to buffer. Record that (the socket is
            # now desynced — the payload sits unread — so end the exchange) rather than reading
            # the un-buffered frame as EOF and reporting "the connection ended".
            st.truncated = "a server frame declared #{header.len} bytes, over the " \
                           "#{Proxy::WS::MAX_FRAME // (1024 * 1024)} MiB per-frame cap — it was not captured"
            st.capped = true
            break
          end
          frame = begin
            # Bounded by the active-drain deadline (idle gaps credited back, so this is drain
            # time, not wall clock), with `patience` the per-read cap — a trickled frame trips
            # the deadline instead of hanging.
            Proxy::WS.read_body(io, header, deadline: st.started + st.deadline, idle: patience)
          rescue IO::TimeoutError
            # Either the drain deadline was reached (a trickle `read_body` cut) or the origin
            # stopped partway. `st.started` only advances on credited idle, so `now - started`
            # IS active drain time.
            if Time.instant - st.started > st.deadline
              st.truncated = "the #{st.deadline.total_seconds.to_i}s drain deadline was reached mid-frame; later server frames were not captured"
              st.deadline_reached = true
              st.capped = true
            else
              stall(st, "the #{header.len} bytes its header declared")
            end
            break
          rescue ex : IO::Error | OpenSSL::Error
            # RST, broken pipe, or a TLS-layer failure — end the exchange, keep what we have.
            # BOTH hierarchies and no more: `OpenSSL::Error` is not an `IO::Error` (which is
            # the whole gap — see `DrainState#gone_reason`), while a parse bug raising
            # `IndexError` out of the read must stay LOUD. Swallowed here it would come back as
            # `ok? == true` with a note blaming the peer, and (once the repeater row is written
            # from it) overwrite the session's stored handshake with the wreckage.
            st.peer_gone = true
            st.gone_reason ||= transport_reason(ex)
            break
          end
          if frame.nil? # EOF mid-payload
            st.peer_gone = true
            break
          end
          st.frames += 1
          if st.frames > MAX_DRAIN_FRAMES
            st.truncated = "the #{MAX_DRAIN_FRAMES}-frame drain ceiling was reached; later server frames were not captured"
            st.capped = true
            break
          end
          # Back to `idle` for the wait between frames: reading this one widened it, and so did
          # the first-reply grace pass.
          set_read_timeout(io, idle)

          if frame.data?
            if frame.opcode != Proxy::WS::OP_CONT
              if st.shape.frames > 0
                # Moment 1: the previous message never FIN'd. Its bytes are the finding, so
                # they get their own row instead of being merged into this one's — and that
                # row counts against the same caps a completed message does. Without the
                # count, an origin that simply never sends a FIN would buy an unbounded
                # transcript: the byte cap lives on `assembling`, which this flush empties.
                st.recv_count += 1
                st.recv_bytes += st.assembling.bytesize
                st.assembling = emit_pending(messages, st.assembling, st.msg_opcode, st.shape)
                if reason = recv_caps_reason(st.recv_count, st.recv_bytes)
                  st.truncated = reason
                  st.capped = true
                  break
                end
              end
              st.msg_opcode = frame.opcode
            elsif st.shape.frames == 0
              # A CONT with no message to continue (§5.4 violation): opcode 0, not the previous
              # message's — what `WsSession#on_data` and the capture relay record for it too.
              st.msg_opcode = Proxy::WS::OP_CONT
            end
            st.shape.note(frame)
            st.assembling.write(frame.payload)
            if st.assembling.bytesize > MAX_RECV_BYTES # runaway fragmented message
              # gori — not the origin — stops accumulating here, so the fragment `finish`
              # flushes with `fin: false` is OUR truncation, not the origin's §5.4 violation.
              # Marking it (the adjacent marker row + this sentence) is what keeps that row
              # from being MISread as a server that never sent a FIN.
              st.truncated = bytes_cap_sentence
              st.capped = true
              break
            end
            if frame.fin?
              payload = st.assembling.to_slice.dup
              shape = st.shape.take
              wire_payload = nil.as(Bytes?)
              if st.deflate? && shape.rsv & 4 != 0
                wire_payload = payload
                begin
                  payload = WsDeflate.inflate(payload, (MAX_RECV_BYTES - st.recv_bytes).to_i)
                rescue ex : WsDeflate::Error
                  messages << Message.new("in", st.msg_opcode.to_i, payload, shape)
                  st.assembling = IO::Memory.new
                  st.decode_error = ex.message
                  st.truncated = "compressed server message was not decoded: #{ex.message}"
                  st.capped = true
                  break
                end
              end
              # The transcript retains both views; incompressible/empty-block input must
              # spend the session budget too, not only its expanded output (#1897).
              st.recv_bytes += Math.max(payload.size, wire_payload.try(&.size) || 0)
              st.recv_count += 1
              # First frame's RSV/mask (§5.2 puts an extension's flags there), last frame's
              # FIN, and how many frames it took — the same accounting the capture relay does,
              # so the two agree about identical bytes.
              messages << Message.new("in", st.msg_opcode.to_i, payload, shape, wire_payload)
              st.assembling = IO::Memory.new
              if reason = recv_caps_reason(st.recv_count, st.recv_bytes)
                st.truncated = reason
                st.capped = true
                break
              end
            end
          elsif frame.close?
            # The CLOSE frame itself joins the transcript, not just its status code. The code
            # was already reported; the REASON — the free-text half of §5.5.1, and where a
            # server actually explains itself — was dropped on the floor, and a PING payload
            # (a real covert channel, and a real length-check bug site) with it.
            #
            # A half-assembled message ahead of it is flushed HERE and not left to `finish`,
            # so the CLOSE row lands AFTER the fragment the origin sent before it — arrival
            # order, which is the order the relay records the same bytes in. That is exactly
            # how `TEXT fin=0 "UNTERMINATED"` followed by a CLOSE left the 12 bytes nowhere.
            st.close_code = close_status(frame.payload)
            st.assembling = emit_pending(messages, st.assembling, st.msg_opcode, st.shape)
            messages << Message.new("in", frame.opcode.to_i, frame.payload.dup, frame.shape)
            break
          else
            # PING/PONG, bounded: `recv_count` only counts DATA messages, so an origin
            # pinging under the idle timeout would otherwise grow this array until
            # MAX_DRAIN_FRAMES — 100k transcript rows for a keepalive. A CLOSE is exempt
            # above; there is at most one, and it is the row that matters.
            if st.ctl_count < MAX_CONTROL_MESSAGES
              st.ctl_count += 1
              messages << Message.new("in", frame.opcode.to_i, frame.payload.dup, frame.shape)
            else
              # Past the cap the ping/pong is still ANSWERED (see send_pong below) but no longer
              # recorded — a drop that otherwise looks exactly like an origin that stopped
              # pinging. `||=`, not `=`: this does not end the exchange, so a hard cap that DOES
              # end it later should own the summary; control only fills in when nothing else
              # fired. It leaves `capped` false for the same reason — the script keeps going.
              st.truncated ||= "the #{MAX_CONTROL_MESSAGES}-control-frame cap was reached; later ping/pong frames were not recorded"
            end
            send_pong(io, frame.payload) if frame.opcode == Proxy::WS::OP_PING
          end
        end
      end

      # A frame that began and did not finish. Nothing after it can be framed, so it ends the run.
      private def self.stall(st : DrainState, missing : String) : Nil
        st.truncated = "a server frame stopped arriving before #{missing} came in; it and anything after it were not captured"
        st.stalled = true
        st.capped = true
      end

      # Moment 3, plus the ONE truncation marker — once, after the LAST drain of the exchange.
      #
      # Both used to sit at the tail of `drain`, which was the end of the run when there was
      # exactly one drain per session. With a drain per message that would have flushed a
      # half-assembled message at every idle gap (splitting a message the origin fragments
      # slowly into two `fin: false` rows) and appended a marker row per drain instead of the
      # single one the relay sibling emits.
      #
      # The marker goes AFTER the flush so it sits adjacent to (just after) any `fin: false`
      # fragment the runaway-byte cap left behind — the row that says WHY that fragment ends
      # unterminated. NOTICE_PREFIX + an "in" TEXT frame mirrors the relay sibling exactly: it
      # renders in the inbound transcript like the rows it caps, yet a WS repeater seed can
      # never put gori's own sentence back on the wire.
      private def self.finish(messages : Array(Message), st : DrainState) : Nil
        st.assembling = emit_pending(messages, st.assembling, st.msg_opcode, st.shape)
        return if st.marked?
        if reason = st.truncated
          messages << truncation_marker(reason)
          st.marked = true
        end
      end

      # The synthetic row a capped drain leaves behind. Built from `NOTICE_PREFIX` (what
      # `Store::WsMessage#notice?` reads to refuse a replay) so it is a diagnostic and not
      # traffic, and carrying the SAME sentence the Result's `truncated` field does so the row
      # and the summary can never disagree. Direction "in"/OP_TEXT matches `Relay`'s notices.
      private def self.truncation_marker(reason : String) : Message
        Message.new("in", Proxy::WS::OP_TEXT.to_i, "#{Proxy::WS::NOTICE_PREFIX}#{reason}".to_slice)
      end

      # Whatever fragments are buffered, as ONE message, and a fresh buffer. A no-op when
      # nothing is being reassembled. `fin: false` is the point: the origin never sent the
      # FIN, so gori does not invent one — the row says the message ended unterminated, which
      # is the finding. `shape.frames` and not `assembling.bytesize` decides, because a
      # leading fragment with an empty payload is still a fragment that never ended.
      private def self.emit_pending(messages : Array(Message), assembling : IO::Memory,
                                    opcode : UInt8, shape : Proxy::WS::MessageShape) : IO::Memory
        return assembling if shape.frames == 0
        messages << Message.new("in", opcode.to_i, assembling.to_slice.dup, shape.take)
        IO::Memory.new
      end

      # The recv-cap sentence when a DATA cap has tripped, else nil — so the caller both learns
      # it must stop AND which cap to name, in one check. Message count is tested first because
      # a flood of tiny messages and one giant payload are different findings.
      private def self.recv_caps_reason(count : Int32, bytes : Int64) : String?
        if count >= MAX_RECV_MESSAGES
          "the #{MAX_RECV_MESSAGES}-message capture cap was reached; later server messages were not captured"
        elsif bytes >= MAX_RECV_BYTES
          bytes_cap_sentence
        end
      end

      # The byte-cap sentence, in ONE place: the accumulated-recv path (`recv_caps_reason`) and
      # the single-fragment runaway path both hit the same 8 MiB limit and must word it
      # identically. A byte-identical literal in two spots is precisely the "two copies and one
      # omission" the sibling relay's header warns produced its merged-row/dropped-bytes bugs.
      private def self.bytes_cap_sentence : String
        "the #{MAX_RECV_BYTES // (1024 * 1024)} MiB server-payload cap was reached; the transcript is truncated"
      end

      # The per-read bound on the drain. Set both DOWN (to `idle`, before the first message and
      # again once the first frame arrives) and back UP (to HANDSHAKE_TIMEOUT, for the one
      # first-reply grace pass), which is why it is no longer named for narrowing.
      # Both socket types respond; responds_to? keeps the union's IO type happy.
      private def self.set_read_timeout(io : IO, span : Time::Span) : Nil
        io.read_timeout = span if io.responds_to?(:read_timeout=)
      end

      # Echo a Ping as a masked Pong, but never amplify: a control frame's payload is
      # ≤125 bytes (RFC 6455 §5.5), so clamp a hostile oversized ping before reflecting.
      private def self.send_pong(io : IO, ping_payload : Bytes) : Nil
        pong = ping_payload.size > MAX_CONTROL_BYTES ? ping_payload[0, MAX_CONTROL_BYTES] : ping_payload
        io.write(Proxy::WS.encode(Proxy::WS::OP_PONG, pong, mask: true))
        io.flush
      rescue
        # peer gone mid-drain — ignore; the next read ends the drain gracefully
      end

      # 2-byte big-endian status code at the start of a Close payload, if present.
      def self.close_status(payload : Bytes) : Int32?
        return nil if payload.size < 2
        (payload[0].to_i << 8) | payload[1].to_i
      end

      # Best-effort Close (1000 Normal) so the server tears down cleanly.
      private def self.send_close(io : IO) : Nil
        io.write(Proxy::WS.encode(Proxy::WS::OP_CLOSE, Bytes[0x03, 0xE8], mask: true)) # 1000
        io.flush
      rescue
        # socket already gone — nothing to close gracefully
      end

      # Rebuilds the upgrade request for repeater: origin-form request line, Sec-WebSocket-
      # Extensions stripped unless deflate was opted in, and — unless
      # `keep_key` — a FRESH Sec-WebSocket-Key. Everything else (Host, Cookie,
      # Authorization, Origin, …) is kept so the repeater carries the original session.
      # Header VALUE bytes are copied verbatim (only the ASCII request line + header NAMES
      # are decoded) so a non-UTF-8-bearing cookie/auth token survives byte-exact, mirroring
      # FlowRequest.origin_form_bytes.
      #
      # Regenerating the key is the DEFAULT and stays the default: a replayed handshake that
      # reuses a captured key looks to a server like a replay, which is what a repeater guard
      # is watching for, and every session that does not ask keeps exactly today's bytes.
      #
      # But the key line was also DELETED and re-appended at the end of the block, so the
      # operator could not send an absent key, a short one, a non-base64 one, two of them, or
      # the same one twice — all handshake tests — and could not control header ORDER either,
      # because their line moved. `keep_key` is the opt-in: their block goes out as written,
      # key line and position included — all but `Sec-WebSocket-Extensions` (see below). It is opt-in rather than the new default
      # because honouring the typed key also means `Sec-WebSocket-Accept` can no longer be
      # asserted (see `verify_accept`), and losing that check silently on every session would
      # trade one blind spot for another.
      #
      # Returns {request bytes, the Sec-WebSocket-Key VALUES actually on the wire}. That is a
      # list and not a String because zero and two are both shapes an operator can now send,
      # and the accept check has to be able to say which it saw.
      private def self.build_handshake(head : Bytes, keep_key : Bool = false, deflate : Bool = false) : {Bytes, Array(String)}
        lines = head_lines(head)
        keys = [] of String

        io = IO::Memory.new(head.size + 64)
        req_line = lines.empty? ? "GET / HTTP/1.1" : String.new(lines[0])
        io << (Repeater::FlowRequest.rewrite_request_line(req_line) || req_line) << "\r\n"
        # `skip(1)`, not `lines[1..]`: `head_lines` pops trailing blanks, so an empty or
        # all-blank editor yields `[]` and the Range index raises IndexError. That raise
        # landed AFTER the dial, so the operator got "Index out of bounds" for a connection
        # gori had already opened. The line above already declares the intent — synthesize a
        # request line and let the origin answer — and this negated it.
        lines.skip(1).each do |line|
          next if line.empty?
          name = header_name(line)
          # The offer is generated from the opt-in, never copied from a captured handshake.
          next if name == "sec-websocket-extensions"
          if name == "sec-websocket-key"
            next unless keep_key
            keys << header_value(line)
          end
          io.write(line) # value bytes verbatim (never round-tripped through String)
          io << "\r\n"
        end
        unless keep_key
          key = Base64.strict_encode(Random::Secure.random_bytes(16))
          keys << key
          io << "Sec-WebSocket-Key: " << key << "\r\n"
        end
        io << "Sec-WebSocket-Extensions: " << WsDeflate::OFFER << "\r\n" if deflate
        io << "\r\n"
        {io.to_slice, keys}
      end

      # Splits a head into its lines (LF-delimited, trailing CR stripped per line) as
      # raw byte slices — no String round-trip — dropping the trailing blank line(s).
      private def self.head_lines(head : Bytes) : Array(Bytes)
        lines = [] of Bytes
        start = 0
        head.each_with_index do |b, i|
          next unless b == 0x0A_u8 # LF
          lines << strip_cr(head[start, i - start])
          start = i + 1
        end
        lines << strip_cr(head[start, head.size - start]) if start < head.size
        while !lines.empty? && lines.last.empty?
          lines.pop
        end
        lines
      end

      private def self.strip_cr(line : Bytes) : Bytes
        line.size > 0 && line[line.size - 1] == 0x0D_u8 ? line[0, line.size - 1] : line
      end

      # The (ASCII) header field name — the bytes before the first ':' — lower-cased
      # for the strip comparison. Only the NAME is decoded; the value stays bytes.
      private def self.header_name(line : Bytes) : String
        ci = line.index(0x3A_u8) # ':'
        String.new(ci ? line[0, ci] : line).strip.downcase
      end

      # The header field VALUE as the operator wrote it, minus the OWS after the colon.
      # Decoded — this feeds the SHA-1 accept computation, which is defined over the key's
      # characters — but never re-sent: `build_handshake` copies the whole line's bytes.
      private def self.header_value(line : Bytes) : String
        ci = line.index(0x3A_u8) # ':'
        return "" unless ci
        String.new(line[ci + 1, line.size - ci - 1]).strip
      end

      # The server's Sec-WebSocket-Accept must be base64(sha1(key + GUID)) (RFC 6455 §4.2.2).
      # A mismatch is surfaced as a non-fatal note (the frames still relayed), since a
      # quirky/misbehaving origin shouldn't abort an otherwise-useful capture.
      #
      # Every branch here says something. The old body opened `return nil unless got` — a
      # server that upgraded with NO accept header at all produced the same silence as a
      # server that answered correctly, which is precisely backwards: the missing header is
      # the finding. And with `keep_key` an operator can now send zero keys or two, at which
      # point there is no single key to derive an expected accept from — so that case reports
      # that it cannot check, rather than quietly not checking.
      private def self.verify_accept(resp : Proxy::Codec::RawResponse, keys : Array(String)) : String?
        got = resp.headers.get?("Sec-WebSocket-Accept")
        if keys.size != 1
          sent = keys.empty? ? "no Sec-WebSocket-Key" : "#{keys.size} Sec-WebSocket-Key headers"
          return "handshake accept NOT verified: the request carried #{sent}, so there is no " \
                 "single key to derive one from (the server answered #{got ? got.inspect : "none"})"
        end
        want = Proxy::WS::Handshake.accept_value(keys[0])
        unless got
          return "handshake accept MISSING: the server sent 101 with no Sec-WebSocket-Accept " \
                 "header (RFC 6455 §4.2.2 requires #{want.inspect})"
        end
        got == want ? nil : "handshake accept mismatch (got #{got.inspect}, want #{want.inspect})"
      end

      private def self.err(message : String, started : Time::Instant) : Result
        Result.new(Bytes.new(0), [] of Message, Engine.elapsed(started), error: message)
      end
    end
  end
end
