require "./engine"
require "./h2_engine"
require "./stream_bound"
require "../proxy/quic/lib"
require "../proxy/quic/error"
require "../proxy/h3/frame"
require "../proxy/h3/head_codec"
{% unless flag?(:without_http3) %}
  require "../proxy/upstream_quic"
  require "../proxy/h3/conn"
{% end %}

module Gori
  module Repeater
    # One request over HTTP/3 (#825 stage 1): QUIC through ngtcp2, QPACK through nghttp3,
    # framing gori's own (`Proxy::H3`).
    #
    # The shape is `H2Engine`'s on purpose — `send` from HTTP/1.1 request text, `send_fields`
    # from an exact field list, `dial` + `exchange_request` for a pool — so `Sender` picks a
    # transport and nothing above it learns a third one exists. HTTP/3 kept HTTP/2's message
    # model (the same four request pseudo-headers, lowercase names, no connection-specific
    # fields), so the text-to-fields step IS `H2Engine.parse_request`, and a request reads the
    # same in History whichever of the two carried it.
    #
    # What is different is underneath, and it is why this file is a fifth the size of that
    # one. QUIC gives every request its own stream with its own flow control and its own
    # reset, so there is no shared window to carry between requests, no frame of another
    # stream to step over, and no HPACK table that a skipped block corrupts.
    #
    # A build made with `-Dwithout_http3` keeps every entry point and answers each with
    # `Quic.unavailable_reason`, so a surface needs no compile-time branch of its own.
    module H3Engine
      # The response read ceiling, the HTTP/2 engine's (and for its reason).
      MAX_BODY              = H2Engine::MAX_BODY
      DEFAULT_BUDGET_FACTOR = H2Engine::DEFAULT_BUDGET_FACTOR

      # Whether this binary can send HTTP/3 at all.
      def self.available? : Bool
        Proxy::Quic::AVAILABLE
      end

      # Whether an AUTOMATED replay of a flow captured over HTTP/3 (Authorize, an active Probe
      # check) goes out over HTTP/3 itself. When this build has no QUIC, or the host is routed
      # through an upstream proxy that cannot carry UDP, such a replay rides HTTP/2 instead:
      # the same field-framed message on the transport that can reach the origin. A send the
      # operator authors is never rerouted this way — it is refused, with the reason.
      def self.replays_flow?(scheme : String, host : String, port : Int32) : Bool
        available? && scheme == "https" && Settings.upstream_route(host, scheme, port).direct?
      end

      # The transport pair `{http2, http3}` an automated replay of a flow captured as
      # `http_version` uses — see `replays_flow?`.
      def self.replay_transport(http_version : String, scheme : String, host : String,
                                port : Int32) : {Bool, Bool}
        return {http_version.starts_with?("HTTP/2"), false} unless http_version.starts_with?("HTTP/3")
        replays_flow?(scheme, host, port) ? {false, true} : {true, false}
      end

      # HTTP/3 has no cleartext form: QUIC's handshake IS TLS 1.3 (RFC 9001), so there is no
      # `h3c` to fall back on the way `http://` + HTTP/2 falls back on prior knowledge.
      def self.scheme_refusal(scheme : String) : String?
        return nil if scheme == "https"
        "#{SCHEME_REFUSAL_PREFIX}QUIC is always encrypted, so #{scheme}:// has no HTTP/3 form " \
        "(send this request as HTTP/1.1 or HTTP/2)"
      end

      private SCHEME_REFUSAL_PREFIX = "HTTP/3 needs https: "

      # Why a plan that asks for HTTP/3 cannot be built for `scheme`, or nil when it can: this
      # binary has no QUIC, or the target is cleartext. Asked by every tool's `Plan.build`, so
      # a sweep is refused once, before it starts, rather than once per payload.
      def self.plan_refusal(scheme : String) : String?
        Proxy::Quic.unavailable_reason || scheme_refusal(scheme)
      end

      # Is `message` one of `plan_refusal`'s sentences? What `PlanError#http3_refusal` asks.
      def self.plan_refusal?(message : String?) : Bool
        return false unless message
        message == Proxy::Quic.unavailable_reason || message.starts_with?(SCHEME_REFUSAL_PREFIX)
      end

      # HTTP/1.1 request text → the field list QPACK will encode. `H2Engine.parse_request`
      # with its refusals reworded: the rules are identical (RFC 9114 §4.2 restates RFC 9113
      # §8.2), but a sentence telling an operator their HTTP/3 send "cannot go over h2" would
      # send them looking at the wrong toggle.
      def self.parse_request(request : Bytes, scheme : String, host : String, port : Int32,
                             preserve_field_case : Bool = false,
                             reframe_grpc : Bool = false) : {Array({String, String}), Bytes?}
        H2Engine.parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
      rescue ex : Gori::Error
        raise Gori::Error.new(h3_words(ex.message || "cannot send over h3"))
      end

      private def self.h3_words(message : String) : String
        message.gsub(/\bh2\b/, "h3").gsub("HTTP/2", "HTTP/3").gsub("RFC 9113 §8.2.1", "RFC 9114 §4.2")
      end

      # The h1-text projection of the fields this engine WILL encode (`H2Engine.encoded_request`
      # says why a send records this and not the operator's text), as an `HTTP/3` head.
      def self.encoded_request(request : Bytes, *, scheme : String, host : String, port : Int32,
                               preserve_field_case : Bool = false,
                               reframe_grpc : Bool = false) : Bytes
        fields, body = parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
        pseudo = Proxy::H2::HeadCodec
        head = Proxy::H3::HeadCodec.synth_request(fields, pseudo.pseudo(fields, ":authority") || "",
          protocol: pseudo.pseudo(fields, ":protocol"), authority_line: true)
        return head unless body && !body.empty?
        joined = Bytes.new(head.size + body.size)
        head.copy_to(joined)
        body.copy_to(joined + head.size)
        joined
      end

      # The pseudo-explicit dump of a field-native request (`H2Engine.field_dump`): the fields
      # are the same list whichever codec compresses them.
      def self.field_dump(fields : Array({String, String}), body : Bytes?) : Bytes
        H2Engine.field_dump(fields, body)
      end

      # A synthetic `METHOD PATH HTTP/3` head for the scope and extract path only; never sent.
      def self.field_scope_line(fields : Array({String, String})) : Bytes
        method, path = H2Engine.scope_tokens(fields)
        "#{method} #{path} HTTP/3\r\n\r\n".to_slice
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
        if refusal = scheme_refusal(scheme)
          return failure(refusal, started)
        end
        # Parsed BEFORE the dial: a request with no HTTP/3 form should cost no handshake.
        headers, body = begin
          parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
        rescue ex
          return failure(ex.message || "h3 repeater error", started)
        end
        one_shot(headers, body, host, port, verify_upstream, sni, timeout, overrides, tls_preset,
          cancel, sse, started)
      end

      # Send a hand-authored request as its EXACT field list (`H2Engine.send_fields`): every
      # field in the given order, pseudo-headers included, nothing folded, added or refused.
      def self.send_fields(fields : Array({String, String}), body : Bytes?, *, scheme : String,
                           host : String, port : Int32, verify_upstream : Bool, sni : String? = nil,
                           timeout : Time::Span? = nil, overrides : Gori::HostOverrides? = nil,
                           tls_preset : String? = nil,
                           cancel : Proc(Bool)? = nil,
                           sse : StreamBound? = nil) : Result
        started = Time.instant
        if refusal = scheme_refusal(scheme)
          return failure(refusal, started)
        end
        one_shot(fields, body, host, port, verify_upstream, sni, timeout, overrides, tls_preset,
          cancel, sse, started)
      end

      private def self.failure(message : String, started : Time::Instant) : Result
        Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started), message)
      end

      # Why an HTTP/3 send has no connection. The certificate, DNS and proxy cases are
      # `Engine.connect_error`'s, word for word, for `H2Engine.connect_error`'s reason: they
      # fail the same whatever runs on top, and one function is what keeps three transports
      # from disagreeing about one origin. What is HTTP/3's own arrives as the dialer's
      # `detail`: a UDP port that refused or never answered.
      def self.connect_error(host : String, port : Int32, verify : Bool,
                             err : Proxy::Upstream::DialError?) : String
        text = Engine.connect_error("https", host, port, verify, err)
        # `Engine.connect_error` words a certificate-less timeout as a TLS one. Over UDP the
        # dialer has already said what the silence means; its sentence is the whole answer.
        err.try(&.detail) ? text.sub("connect failed: ", "h3 not available: ") : text
      end

      {% if flag?(:without_http3) %}
        # The stand-in connection of a build without QUIC. Never instantiated: `dial` has none.
        class Conn
          property? poisoned : Bool = false
          property? unsent : Bool = false

          def usable? : Bool
            false
          end

          def close : Nil
          end
        end

        def self.dial(host : String, port : Int32, verify : Bool, sni : String?,
                      timeout : Time::Span?, overrides : Gori::HostOverrides?,
                      tls_preset : String?, cancel : Proc(Bool)? = nil) : {Conn?, String?}
          {nil, Proxy::Quic.unavailable_reason}
        end

        def self.exchange_request(conn : Conn, request : Bytes, *, scheme : String, host : String,
                                  port : Int32, started : Time::Instant,
                                  timeout : Time::Span? = nil,
                                  preserve_field_case : Bool = false,
                                  reframe_grpc : Bool = false,
                                  sse : StreamBound? = nil) : Result
          failure(Proxy::Quic.unavailable_reason || "HTTP/3 is not built in", started)
        end

        private def self.one_shot(headers, body, host, port, verify, sni, timeout, overrides,
                                  tls_preset, cancel, sse, started) : Result
          failure(Proxy::Quic.unavailable_reason || "HTTP/3 is not built in", started)
        end

        def self.single_packet(wires : Array(Bytes), *, scheme : String, host : String, port : Int32,
                               verify_upstream : Bool, sni : String? = nil,
                               timeout : Time::Span? = nil,
                               overrides : Gori::HostOverrides? = nil,
                               preserve_field_case : Bool = false,
                               reframe_grpc : Bool = false,
                               tls_preset : String? = nil) : Array(Result)
          why = Proxy::Quic.unavailable_reason || "HTTP/3 is not built in"
          wires.map { failure("race: #{why}", Time.instant) }
        end
      {% else %}
        # One HTTP/3 connection a caller holds across requests.
        #
        # Unlike `H2Engine::Conn` there is no per-request state to carry forward: a request's
        # flow control, its field section and its failure all live on its own QUIC stream.
        # What a holder has to ask is only whether the CONNECTION is still good.
        class Conn
          getter h3 : Proxy::H3::Conn
          # A raise mid-exchange left the connection in a state nobody checked.
          property? poisoned : Bool = false
          # The last exchange was refused before a byte of it was written.
          property? unsent : Bool = false

          def initialize(@h3 : Proxy::H3::Conn)
          end

          # Whether another request may go on this connection: it is up, and the origin has
          # not sent GOAWAY (RFC 9114 §5.2 — it would be refused, or silently dropped).
          def usable? : Bool
            !@poisoned && !@h3.dead? && @h3.goaway_id.nil?
          end

          def close : Nil
            @h3.close
          end
        end

        # Open one HTTP/3 connection, or say why there isn't one — the seam `H3Pool` dials
        # through. The sentence is the one a one-shot `send` returns for the same failure.
        def self.dial(host : String, port : Int32, verify : Bool, sni : String?,
                      timeout : Time::Span?, overrides : Gori::HostOverrides?,
                      tls_preset : String?, cancel : Proc(Bool)? = nil) : {Conn?, String?}
          quic, err = Proxy::Upstream.dial_quic_result(host, port, verify, sni,
            timeout || Settings.connect_timeout, overrides: overrides, tls_preset: tls_preset,
            cancel: cancel)
          return {nil, connect_error(host, port, verify, err)} unless quic
          h3 = Proxy::H3::Conn.new(quic, server: false)
          begin
            h3.start(timeout || Settings.connect_timeout)
          rescue ex
            quic.close
            return {nil, "h3 connect failed: #{host}:#{port} — #{ex.message}"}
          end
          {Conn.new(h3), nil}
        end

        private def self.one_shot(headers : Array({String, String}), body : Bytes?, host : String,
                                  port : Int32, verify : Bool, sni : String?, timeout : Time::Span?,
                                  overrides : Gori::HostOverrides?, tls_preset : String?,
                                  cancel : Proc(Bool)?, sse : StreamBound?,
                                  started : Time::Instant) : Result
          conn, err = dial(host, port, verify, sni, timeout, overrides, tls_preset, cancel)
          return failure(err || "h3 connect failed", started) unless conn
          begin
            exchange(conn, headers, body, host, port, started, timeout, sse, cancel)
          rescue ex
            failure(ex.message || "h3 repeater error", started)
          ensure
            conn.close
          end
        end

        # One request over a connection the CALLER owns, from raw HTTP/1.1 request bytes.
        def self.exchange_request(conn : Conn, request : Bytes, *, scheme : String, host : String,
                                  port : Int32, started : Time::Instant,
                                  timeout : Time::Span? = nil,
                                  preserve_field_case : Bool = false,
                                  reframe_grpc : Bool = false,
                                  sse : StreamBound? = nil) : Result
          conn.unsent = false
          headers, body = begin
            parse_request(request, scheme, host, port, preserve_field_case, reframe_grpc)
          rescue ex
            # A refusal of THIS request, raised before anything was written: no news about
            # the connection, which stays as good as it was.
            conn.unsent = true
            return failure(ex.message || "h3 repeater error", started)
          end
          exchange(conn, headers, body, host, port, started, timeout, sse)
        rescue ex
          conn.poisoned = true
          failure(ex.message || "h3 repeater error", started)
        end

        # What reading one response produced. `H2Engine::Reply`'s fields, less the ones that
        # describe a shared connection.
        private record Reply,
          status : Int32,
          headers : Array({String, String}),
          body : Bytes?,
          clean_eos : Bool,
          # Why the read ended early, in the origin's or QUIC's words. nil on a clean end.
          reason : String?,
          trailers : Array(String)?,
          timed_out : Bool,
          final_seen : Bool,
          late_interim : Int32? = nil,
          trailer_pseudo : Array(String)? = nil,
          bounded : String? = nil,
          event_times : Array(Int64)? = nil,
          # The request was refused in a way that promises it was not processed
          # (H3_REQUEST_REJECTED, RFC 9114 §8.1): safe to send again.
          rejected : Bool = false,
          # Why the request did not go out whole, when it did not.
          unsent : String? = nil

        # `IO#close` is what `Upstream::CancelWatch` knows how to do to stop an exchange, so
        # this is a request stream wearing that one method.
        private class Abortable < IO
          def initialize(@request : Proxy::H3::RequestStream)
          end

          def read(slice : Bytes) : Int32
            0
          end

          def write(slice : Bytes) : Nil
          end

          def close : Nil
            @request.abort
          end
        end

        # Write the request, read the response, shape a `Result`. Shared by the text path and
        # the field-native one, and PUBLIC because `H3Pool` drives it on a connection it owns.
        def self.exchange(conn : Conn, headers : Array({String, String}), body : Bytes?,
                          host : String, port : Int32, started : Time::Instant,
                          timeout : Time::Span? = nil, sse : StreamBound? = nil,
                          cancel : Proc(Bool)? = nil) : Result
          patience = timeout || Settings.io_timeout
          budget = timeout || Settings.io_timeout * DEFAULT_BUDGET_FACTOR
          request = begin
            conn.h3.open_request(patience)
          rescue ex : IO::Error
            conn.poisoned = true
            return Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started),
              "no h3 response from #{host}:#{port} — #{ex.message}")
          end
          request.read_timeout = patience
          request.write_timeout = patience
          sent = false
          reply = Proxy::Upstream.with_cancel(Abortable.new(request), cancel) do
            unsent = begin
              write_request(conn, request, headers, body)
              sent = true
              nil
            rescue ex : IO::Error
              # The origin may answer a request it stopped reading (a 413 mid-upload sends
              # STOP_SENDING and a response): the read below still runs, and reports both.
              # After a write that ran out its own timeout, only what has already arrived is
              # worth waiting for, or the send takes its timeout twice.
              budget = {budget, Engine::EARLY_ANSWER_WAIT}.min if ex.is_a?(IO::TimeoutError)
              ex.message || "the request could not be written"
            end
            read_response(request, Time.instant + budget, patience, sse, cancel).copy_with(unsent: unsent)
          end
          conn.poisoned = true if conn.h3.dead?
          request.abort unless reply.clean_eos
          result_of(reply, sent, host, port, started)
        end

        private def self.result_of(reply : Reply, sent : Bool, host : String, port : Int32,
                                   started : Time::Instant) : Result
          unless reply.final_seen
            return Result.new(Bytes.new(0), nil, nil, Engine.elapsed(started),
              no_response(reply, host, port),
              delivered: sent && !reply.rejected, timed_out: reply.timed_out)
          end
          head = synth_head(reply)
          Result.new(head, reply.body, Proxy::Codec::Http1.parse_response_head(head),
            Engine.elapsed(started), error: response_reason(reply),
            incomplete: !reply.clean_eos, delivered: true, timed_out: reply.timed_out,
            bounded: reply.bounded, event_times: reply.event_times)
        end

        # The single-packet attack over HTTP/3: N requests whose LAST BYTES leave in one burst,
        # so the origin's handlers start within one datagram's processing of each other.
        #
        # HTTP/2's version withholds each stream's final frame and releases them in one TCP
        # segment. QUIC has no ordering between streams to exploit, but it has the same lever
        # one layer down: a request is not complete until its stream's last byte and FIN
        # arrive, and ngtcp2 packs STREAM frames of many streams into one datagram. So every
        # request is written whole except its final byte, the connection is flushed, and then
        # all N final bytes go out with their FINs under one cork. With N tiny STREAM frames
        # that is one datagram for dozens of requests; `Quic::Conn#flush` spills into a second
        # only when they outgrow a 1200-byte payload.
        #
        # The withheld byte is the last of whatever the request ends with — its body, or the
        # HEADERS frame of a bodyless one — because a server may start a handler on complete
        # HEADERS without waiting for the stream to end.
        def self.single_packet(wires : Array(Bytes), *, scheme : String, host : String, port : Int32,
                               verify_upstream : Bool, sni : String? = nil,
                               timeout : Time::Span? = nil,
                               overrides : Gori::HostOverrides? = nil,
                               preserve_field_case : Bool = false,
                               reframe_grpc : Bool = false,
                               tls_preset : String? = nil) : Array(Result)
          return [] of Result if wires.empty?
          n = wires.size
          if refusal = scheme_refusal(scheme)
            return Array(Result).new(n) { failure("race: #{refusal}", Time.instant) }
          end
          conn, err = dial(host, port, verify_upstream, sni, timeout, overrides, tls_preset)
          unless conn
            return Array(Result).new(n) { failure("race: dial failed — #{err}", Time.instant) }
          end
          begin
            patience = timeout || Settings.io_timeout
            budget = timeout || Settings.io_timeout * DEFAULT_BUDGET_FACTOR
            results = Array(Result?).new(n) { nil }
            prepared = [] of {Int32, Proxy::H3::RequestStream, Bytes}
            wires.each_with_index do |wire, index|
              held = prepare_racer(conn, wire, scheme, host, port, preserve_field_case, reframe_grpc, patience)
              case held
              in String
                results[index] = failure(held, Time.instant)
              in Tuple(Proxy::H3::RequestStream, Bytes)
                prepared << {index, held[0], held[1]}
              end
            end
            begin
              conn.h3.quic.flush
            rescue ex : IO::Error
              prepared.each { |(index, _, _)| results[index] = failure("race: flush failed — #{ex.message}", Time.instant) }
              return finalize(results, n, "race: no result")
            end
            if prepared.size < 2
              prepared.each { |(_, request, _)| request.abort }
              return finalize(results, n, "#{Engine::RACE_UNDERFILLED} streams (#{prepared.size} of #{n})")
            end
            started = Time.instant
            begin
              conn.h3.quic.corked do
                prepared.each do |(_, request, last)|
                  request.write_raw(last)
                  request.finish
                end
              end
            rescue ex : IO::Error
              prepared.each { |(index, _, _)| results[index] = failure("race: release write failed — #{ex.message}", started) }
              return finalize(results, n, "race: no result")
            end
            done = Channel({Int32, Result}).new(prepared.size)
            prepared.each { |(index, request, _)| race_reader(done, index, request, host, port, started, budget, patience) }
            prepared.size.times do
              index, result = done.receive
              results[index] = result
            end
            finalize(results, n, "race: no result")
          ensure
            conn.close
          end
        end

        # One race member written up to, and not including, its final byte. The stream and the
        # byte held back, or the sentence that says why this member is not in the race.
        private def self.prepare_racer(conn : Conn, wire : Bytes, scheme : String, host : String,
                                       port : Int32, preserve_field_case : Bool, reframe_grpc : Bool,
                                       patience : Time::Span) : {Proxy::H3::RequestStream, Bytes} | String
          headers, body = parse_request(wire, scheme, host, port, preserve_field_case, reframe_grpc)
          unless conn.h3.can_open_request?
            return "race: the origin's HTTP/3 stream limit left no stream for this request"
          end
          request = conn.h3.open_request(patience)
          request.read_timeout = patience
          request.write_timeout = patience
          fields = headers.map { |(name, value)| Proxy::H3::Qpack::Field.new(name, value) }
          payload = IO::Memory.new
          payload.write(request.headers_frame(fields))
          if body && !body.empty?
            payload.write(Proxy::H3::Frame.header(Proxy::H3::Frame::DATA, body.size.to_u64))
            payload.write(body)
          end
          bytes = payload.to_slice
          request.write_raw(bytes[0, bytes.size - 1])
          {request, bytes[bytes.size - 1, 1]}
        rescue ex
          "race: #{ex.message || "the request could not be prepared"}"
        end

        # A method, not a block in the caller's loop: a `spawn` there would share one `request`
        # variable between every reader.
        private def self.race_reader(done : Channel({Int32, Result}), index : Int32,
                                     request : Proxy::H3::RequestStream, host : String, port : Int32,
                                     started : Time::Instant, budget : Time::Span,
                                     patience : Time::Span) : Nil
          spawn do
            result = begin
              reply = read_response(request, Time.instant + budget, patience, nil, nil)
              request.abort unless reply.clean_eos
              result_of(reply, true, host, port, started)
            rescue ex
              failure(ex.message || "h3 repeater error", started)
            end
            done.send({index, result})
          end
        end

        private def self.finalize(results : Array(Result?), n : Int32, missing : String) : Array(Result)
          (0...n).map { |index| results[index]? || Result.new(Bytes.new(0), nil, nil, 0_i64, missing) }
        end

        # Fields and body go out in one burst (`Quic::Conn#corked`): a small request is one
        # datagram, HEADERS, DATA and FIN together, which is also the shape a server's
        # request-smuggling and race defences see from a browser.
        private def self.write_request(conn : Conn, request : Proxy::H3::RequestStream,
                                       headers : Array({String, String}), body : Bytes?) : Nil
          fields = headers.map { |(name, value)| Proxy::H3::Qpack::Field.new(name, value) }
          conn.h3.quic.corked do
            request.write_headers(fields)
            request.write_data(body) if body && !body.empty?
            request.finish
          end
        end

        private def self.read_response(request : Proxy::H3::RequestStream, hard : Time::Instant,
                                       patience : Time::Span, sse : StreamBound?,
                                       cancel : Proc(Bool)?) : Reply
          headers = [] of {String, String}
          body = IO::Memory.new
          status = 0
          final_seen = false
          trailers = nil.as(Array(String)?)
          late_interim = nil.as(Int32?)
          trailer_pseudo = nil.as(Array(String)?)
          clean_eos = false
          timed_out = false
          rejected = false
          reason = nil.as(String?)
          run = nil.as(StreamRun?)
          budget = H2Engine::FieldBudget.new
          loop do
            left = hard - Time.instant
            if left <= Time::Span.zero
              timed_out = true
              break
            end
            if run && (span = run.remaining)
              break if span <= Time::Span.zero
              left = span if span < left
            end
            # The deadline, because one `read_event` can wait many times: a frame sent a byte
            # at a time, or empty DATA frames, which it skips without returning.
            request.read_timeout = patience
            request.read_deadline = Time.instant + left
            event = begin
              request.read_event
            rescue ex : IO::TimeoutError
              break if run.try(&.stop_on_error)
              timed_out = true
              break
            rescue ex : Proxy::Quic::Error
              break if run.try(&.stop_on_error)
              rejected = ex.code == Proxy::H3::Code::REQUEST_REJECTED
              reason = stream_reason(ex)
              break
            rescue ex : IO::Error
              break if run.try(&.stop_on_error)
              reason = ex.message
              break
            end
            unless event
              clean_eos = true
              break
            end
            case event
            when Proxy::H3::Headers
              before = headers.size
              block_status, names, pseudo = absorb(event.fields, headers, budget)
              if final_seen
                if block_status && interim?(block_status)
                  # RFC 9110 §15.2: an interim response after the final one. Dropped and
                  # reported, never allowed to become the answer (`H2Engine.merge_block`).
                  late_interim = block_status
                  headers.pop(headers.size - before)
                else
                  (trailers ||= [] of String).concat(names) unless names.empty?
                  trailer_pseudo = H2Engine.note_pseudo(trailer_pseudo, pseudo)
                end
              else
                status = block_status || status
                final_seen = !interim?(status)
                headers.clear unless final_seen
                run ||= start_bound(sse, status, headers, cancel) if final_seen
              end
              break reason = H2Engine::FieldBudget::REASON if budget.spent?
            when Proxy::H3::Data
              data = event.bytes
              data = data[0, run.take(data)] if run
              body.write(data) if body.bytesize < MAX_BODY
              break if run.try(&.stopped?)
              break if body.bytesize >= MAX_BODY
            end
          end
          Reply.new(status, headers, final_seen ? body.to_slice : nil, clean_eos, reason, trailers,
            timed_out, final_seen, late_interim, trailer_pseudo, run.try(&.reason), run.try(&.times), rejected)
        end

        # Fold one decoded field section into `headers`: the regular fields are appended, and
        # this block's own `:status` (never a running one), regular names and pseudo names
        # come back for the caller to judge — `H2Engine.absorb`, off QPACK.
        private def self.absorb(fields : Array(Proxy::H3::Qpack::Field),
                                headers : Array({String, String}),
                                budget : H2Engine::FieldBudget) : {Int32?, Array(String), Array(String)}
          names = [] of String
          pseudo = [] of String
          status = nil.as(Int32?)
          seen_status = false
          fields.each do |field|
            budget.charge(field.name, field.value)
            if field.name.starts_with?(':')
              pseudo << field.name
              if field.name == ":status" && !seen_status
                seen_status = true
                status = field.value.to_i?
              end
            else
              headers << {field.name, field.value}
              names << field.name
            end
          end
          {status, names, pseudo}
        end

        private def self.interim?(status : Int32) : Bool
          100 <= status < 200
        end

        private def self.start_bound(sse : StreamBound?, status : Int32,
                                     headers : Array({String, String}), cancel : Proc(Bool)?) : StreamRun?
          return nil unless sse && Sse.sse?(headers.find { |(name, _)| name == "content-type" }.try(&.[1]))
          sse.start(Proxy::H3::HeadCodec.synth_response([{":status", status.to_s}] + headers, nil), false, cancel)
        end

        private def self.stream_reason(ex : Proxy::Quic::Error) : String
          if (code = ex.code) && ex.application?
            ex.kind.stream? ? "stream reset by origin (#{Proxy::Quic.h3_error_name(code)})" : "connection closed by origin (#{Proxy::Quic.h3_error_name(code)})"
          else
            ex.message || "the QUIC connection failed"
          end
        end

        private def self.synth_head(reply : Reply) : Bytes
          fields = [{":status", reply.status.to_s}]
          fields.concat(reply.headers)
          Proxy::H3::HeadCodec.synth_response(fields, reply.trailers)
        end

        # A response arrived and something still went wrong around it: the cause rides
        # alongside the head and body instead of being dropped because bytes came back.
        private def self.response_reason(reply : Reply) : String?
          parts = [] of String
          reply.unsent.try { |text| parts << "the origin answered before the request was fully sent (#{text})" }
          reply.reason.try { |text| parts << "h3 response cut short: #{text}" }
          reply.late_interim.try do |status|
            parts << "the origin sent an interim #{status} response after the final one (RFC 9110 §15.2); it was dropped"
          end
          reply.trailer_pseudo.try do |names|
            parts << "the trailer section carried #{names.join(", ")}, which RFC 9114 §4.1.2 forbids; the response keeps its own status"
          end
          parts.empty? ? nil : parts.join("; ")
        end

        private def self.no_response(reply : Reply, host : String, port : Int32) : String
          where = "#{host}:#{port}"
          if unsent = reply.unsent
            return "no h3 response from #{where} — #{reply.reason || unsent}"
          end
          if reply.timed_out
            interim = reply.status == 0 ? "" : " after an interim #{reply.status}"
            return "no h3 response from #{where}#{interim} — the origin kept the stream open and sent no final response before the timeout"
          end
          if reason = reply.reason
            return "no h3 response from #{where} — #{reason}"
          end
          if reply.status != 0
            return "no h3 response from #{where} — the origin ended the stream after an interim #{reply.status} and sent no final response"
          end
          "no h3 response from #{where} — the origin ended the stream without sending a response"
        end
      {% end %}
    end
  end
end
