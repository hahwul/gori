require "./types"
require "../flow_mapper"
require "../env"
require "../flow_source"
require "../proxy/codec/http1"
require "../repeater/h2_engine"

module Gori
  module Fuzz
    # Records a fuzz RESULT as a History flow — the opt-in evidence half of `record_history`
    # (`none | matched | all`). Shared engine logic so `gori run fuzz --record-history` and MCP
    # `fuzz_start.record_history` project the same request/response the same way.
    #
    # A `Fuzz::Result` only carries its rendered `request` / `body` bytes when the matcher was
    # built with `keep_bodies` other than `:none` (retention is the axis) — a caller that wants
    # to record MUST build the engine with the matching policy, or `request` is nil here and
    # nothing is written.
    module HistoryRecord
      extend self

      # Cap on flows written per run, so `record_history: all` on a huge sweep cannot grow the
      # DB without bound. THE cap — `MCP::Tools::FUZZ_HISTORY_MAX` is an alias of this constant,
      # not a second copy, so the two surfaces cannot drift to different ceilings.
      MAX = 5_000

      # The one sentence every surface uses to refuse recording a WebSocket sweep, so the CLI
      # and MCP cannot word it differently — the same job `CLI::Run.ws_notice_dropped_note` does
      # for the seed side.
      WS_UNSUPPORTED = "recording history (`record_history`/`--record-history`) is HTTP-only: " \
                       "a WebSocket sweep is a framed exchange, " \
                       "not a request/response flow"

      # Record `r`'s rendered request + response as one flow and return the new id, or nil when
      # there is nothing to record (no retained request bytes) or the write did not commit.
      #
      # Never raises: recording must not break a sweep — a failure yields nil. But it must not be
      # SILENT either, or a locked/read-only DB reports as a clean "recorded 0 flows" with no
      # reason (#749 review). The caller supplies the reporting, because the two surfaces rate-
      # limit differently: MCP counts against its per-job drain budget, the CLI says it once.
      # `source` is a PARAMETER and not a hardcoded `Fuzzer`, because `Fuzz::Sender` is not the
      # Fuzzer's sender — the Miner, the Sequencer, Authorize, Minimize and Probe's active rules
      # all sweep through it (`Fuzz::Engine`). Hardcoding would make the first of those to learn
      # recording label its flows `fuzzer`, which is the drift these columns exist to stop.
      # `surface` names which of gori's three faces asked for the sweep.
      # `websocket` says the RUN took the framed WebSocket path, and it is the whole of the
      # WebSocket test here. A variation of such a run is not a flow: recording one would write
      # a request head declaring `Upgrade: websocket` — so `Store::FlowDetail#websocket?` answers
      # TRUE — with a 101 response carrying a SYNTHESIZED body no 101 ever has, and ZERO
      # `ws_messages` rows beside it. That is a manufactured flow: it renders in History as a
      # WebSocket with an empty transcript, and re-seeding a repeater from it yields a session
      # with no frames. `gori run repeater send` refuses the same thing for the same reason.
      #
      # DELIBERATELY NOT a byte test on the request head. `WsEngine.replayable?(request)` is
      # the obvious spelling and it is WRONG here, because the bytes do not say which engine
      # ran: `--ws-http-only` / `ws_http_only:true` sweeps that exact handshake as an ORDINARY
      # HTTP request, and the flow it produces is an ordinary request/response exchange with
      # nothing manufactured about it. Sniffing the bytes silently recorded nothing for that
      # run — while both surfaces' refusal messages point the operator AT `--ws-http-only` as
      # the way to get recording back.
      #
      # The honest version for a real WS run — the handshake as a flow PLUS the transcript
      # through the `ws` of `Store#insert_import_batch_ids` — needs `Fuzz::Result` to retain
      # the transcript under `keep_bodies`, which is a retention-budget change of its own.
      # Refused, not faked.
      #
      # Every surface also refuses `record_history` + WebSocket up front, before the sweep
      # dials: "swept 10,000 sessions, recorded 0" is a refusal that arrives after the traffic.
      # This is the backstop.
      def record(store : Store, r : Result, *, scheme : String, host : String, port : Int32,
                 http2 : Bool, source : FlowSource::Kind, surface : FlowSource::Surface,
                 source_ref : String? = nil, websocket : Bool = false, http3 : Bool = false,
                 preserve_field_case : Bool = false,
                 &on_error : Exception -> _) : Int64?
        p = pair(r, scheme: scheme, host: host, port: port, http2: http2, source: source,
          surface: surface, source_ref: source_ref, websocket: websocket, http3: http3,
          preserve_field_case: preserve_field_case)
        return nil unless p
        fid = nil.as(Int64?)
        batch = Batch(Nil).new(store, ->(ex : Exception) { on_error.call(ex); nil })
        batch.add(p, nil)
        batch.flush { |_, id| fid = id }
        fid
      rescue ex
        on_error.call(ex)
        nil
      end

      # The flow `record` writes, as the request/response pair `Store#insert_import_batch_ids`
      # commits (the response's `flow_id` is a placeholder the batch fills in), or nil when
      # there is nothing to record. See `record` for the `websocket` and `wire` rules. `sent_at`
      # is for a caller that files a row read back from a saved run, which has no time of its own.
      def pair(r : Result, *, scheme : String, host : String, port : Int32,
               http2 : Bool, source : FlowSource::Kind, surface : FlowSource::Surface,
               source_ref : String? = nil,
               websocket : Bool = false,
               http3 : Bool = false,
               preserve_field_case : Bool = false,
               sent_at : Time = asked_at(r)) : {Store::CapturedRequest, Store::CapturedResponse?}?
        # `wire` FIRST: `request` is the rendered template, and the send seam rewrote it — the
        # `$NAME` pass and the active session slot's header overlay both run below the matcher
        # (`Fuzz::Sender#send`). Recording the template wrote flows without the identity the
        # sweep actually sent under, which is the same defect `Repeater::Sender#wire` names for
        # the Repeater half. Falls back to `request` for a backend that reports no wire (a spec
        # double, a run where nothing rewrote the bytes).
        return nil if websocket
        request = r.wire || r.request
        return nil unless request
        head, body = Env.split_head_body(recorded_request(request, scheme, host, port, http2, http3,
          preserve_field_case))
        # A line `split(' ')` cannot frame is filed the way the proxy files it (#1423).
        method, target, version = FlowMapper.authored_request(head, http2: http2 || http3)
        req = Store::CapturedRequest.new(
          created_at: sent_at.to_unix_ms * 1000_i64,
          scheme: scheme, host: host, port: port,
          method: method, target: target,
          http_version: http3 ? "HTTP/3" : (http2 ? "HTTP/2" : version),
          head: head, body: body, body_size: body.try(&.size.to_i64),
          source: source, source_surface: surface, source_ref: source_ref,
          advisory: redirect_note(r))
        {req, response(r)}
      end

      # When the request went out. A slow answer, which a time-based payload gets, belongs to the
      # moment it was asked for.
      private def asked_at(r : Result) : Time
        (us = r.sent_at_us) ? Time.unix_ms(us // 1000) : Time.utc
      end

      # The request is the payload's and the response the last hop's, which the bytes of neither
      # say. nil for a run that followed no redirect for this row.
      def redirect_note(r : Result) : String?
        return if r.redirects == 0
        "the response is from the last of #{r.redirects} redirect#{r.redirects == 1 ? "" : "s"} gori followed, not from this request"
      end

      # The response half of `pair`: the parsed head when there is one, else the error row.
      private def response(r : Result) : Store::CapturedResponse
        rhead = r.head
        if rhead && !rhead.empty? && (resp = (Proxy::Codec::Http1.parse_response_head(rhead) rescue nil))
          # A body the origin cut short is an Error row, as `Repeater::HistoryRecord` files the
          # same Result; a bound gori chose to stop an event stream at is not (#1631).
          error = r.error
          stream_bound = r.bounded && r.bounded != Result::CAPPED
          error ||= "upstream response body was incomplete" if r.incomplete? && !stream_bound
          FlowMapper.response(resp, flow_id: 0_i64, body: r.body,
            duration_us: r.duration_us,
            state: error ? Store::FlowState::Error : Store::FlowState::Complete,
            error: error, body_size: r.body.try(&.size.to_i64))
        else
          FlowMapper.error_response(0_i64, r.error || "no response recorded",
            duration_us: r.duration_us)
        end
      end

      # Buffers recorded flows so a sweep commits them a chunk at a time, ONE writer
      # transaction per chunk. Recording one result per `insert_flow` + `update_response`
      # round-trip made the writer commit (and fsync) twice per row, which capped a recording
      # sweep at ~1.1k rps against 20k+ without it (P6). `T` is whatever the surface needs to
      # finish the row once its id is known (the CLI prints it, MCP stores it).
      #
      # A chunk is due at `SIZE` rows, at `MAX_BYTES` of bodies (256 rows of 8 MiB bodies held
      # 2 GiB), or once its oldest row is `MAX_AGE` old, checked on each `due?` and by `idle`
      # when the event loop is about to block. The caller flushes once more when the run ends,
      # on every path. A chunk that did not commit (the store rolled back or is closing)
      # reports ONE error to `on_error` and finishes its rows with a nil id, as a failed single
      # insert did.
      class Batch(T)
        SIZE      = 256
        MAX_AGE   = 100.milliseconds
        MAX_BYTES = 32_i64 * 1024 * 1024

        @pairs = [] of {Store::CapturedRequest, Store::CapturedResponse?}
        # Each payload with whether it has a pair (`add_unrecorded` queues one without).
        @payloads = [] of {T, Bool}
        @bytes = 0_i64
        @since : Time::Instant? = nil

        def initialize(@store : Store, @on_error : Exception -> Nil)
        end

        def size : Int32
          @pairs.size
        end

        def add(pair : {Store::CapturedRequest, Store::CapturedResponse?}, payload : T) : Nil
          @since ||= Time.instant
          @pairs << pair
          @payloads << {payload, true}
          @bytes += (pair[0].body.try(&.size) || 0) + (pair[1].try(&.body).try(&.size) || 0)
        end

        # A row that is not recorded but must come out after the ones queued before it, so a
        # surface printing in `flush` order keeps arrival order. `flush` yields it a nil id.
        def add_unrecorded(payload : T) : Nil
          @payloads << {payload, false}
        end

        # Reports a failure that happened before a row reached the batch (its projection
        # raised) through the same handler, so a surface says it once either way.
        def fail(ex : Exception) : Nil
          @on_error.call(ex)
        end

        def due? : Bool
          return true if @pairs.size >= SIZE || @bytes >= MAX_BYTES
          since = @since
          !since.nil? && Time.instant - since >= MAX_AGE
        end

        # For an event loop about to block (`Engine#run`'s `idle`): flushes through the block
        # when due, else answers how long until it is (nil when nothing is queued).
        def idle(& : ->) : Time::Span?
          since = @since || return nil
          left = MAX_AGE - (Time.instant - since)
          return left unless due? || left <= Time::Span.zero
          yield
          nil
        end

        # Commits the buffered flows and yields each payload with its new flow id (nil when the
        # chunk did not commit), in the order they were added.
        def flush(& : T, Int64? ->) : Nil
          return if @payloads.empty?
          pairs, payloads = @pairs, @payloads
          @pairs = [] of {Store::CapturedRequest, Store::CapturedResponse?}
          @payloads = [] of {T, Bool}
          @bytes = 0_i64
          @since = nil
          ids = pairs.empty? ? nil : begin
            @store.insert_import_batch_ids(pairs)
          rescue ex
            @on_error.call(ex)
            nil
          end
          # A store that ROLLED BACK answers empty, it does not raise — the commonest failure
          # here (busy/locked/closed) and, until it was reported, the silent one: every result
          # yielded nil and the run printed "recorded 0 flows" with no reason anywhere.
          if ids && ids.size != pairs.size
            @on_error.call(Gori::Error.new("the flow insert did not commit (project busy or read-only)"))
            ids = nil
          end
          i = 0
          payloads.each do |payload, paired|
            next yield payload, nil unless paired
            yield payload, ids.try(&.[i]?)
            i += 1
          end
        end
      end

      # The request TEXT to file: over h2 the fields `H2Engine` encoded from it (`:path`
      # resolved, `Host:` folded into `:authority`, names lowercased unless the run was
      # verbatim), not the source text no stream carried: `Repeater::Plan#recorded_request`'s
      # rule. No `reframe_grpc`: a sweep's gRPC reframe is already in `request`. The source text when the encoding raises, as the send did.
      private def recorded_request(request : Bytes, scheme : String, host : String, port : Int32,
                                   http2 : Bool, http3 : Bool, preserve_field_case : Bool) : Bytes
        if http3
          return Repeater::H3Engine.encoded_request(request, scheme: scheme, host: host, port: port,
            preserve_field_case: preserve_field_case)
        end
        return request unless http2
        Repeater::H2Engine.encoded_request(request, scheme: scheme, host: host, port: port,
          preserve_field_case: preserve_field_case)
      rescue Gori::Error
        request
      end

      # Whether `policy` (:none | :matched | :all) records this result. `all` records every sent
      # request; `matched` only the ones the matcher kept; `none` records nothing.
      def records?(policy : Symbol, r : Result, websocket : Bool = false) : Bool
        return false if policy == :none
        # Same guard as `record`, so the COUNT a surface reports matches what was written. A
        # `records?` that said yes to a row `record` then dropped would report "recorded 40
        # flows" over an empty table.
        return false if websocket
        policy == :all || r.matched?
      end
    end
  end
end
