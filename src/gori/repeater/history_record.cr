require "./plan"
require "../flow_mapper"
require "../env"
require "../flow_source"

module Gori
  module Repeater
    # Writes a repeater SEND to History as a captured flow — the "punch a hole" between the
    # workbench (Repeater/Fuzz) and the evidence store (History/Sitemap/HAR/compare).
    #
    # The two used to be entirely separate universes, the way Burp Repeater stays out of Proxy
    # history, and every surface was opt-in. The TUI now records by default
    # (`Settings.repeater_record_history?`), because the tester driving a request by hand is the
    # one whose evidence goes missing; `gori run repeater send --record-history` (off by
    # default) and MCP `send_request`'s `record_history` (on by default) keep the explicit
    # arguments they already had, so no script's behaviour moves under it.
    #
    # Every row this writes carries `source: repeater` (see `Gori::FlowSource`), so History,
    # QL `src:`, the Sitemap lens and Authorize's passive watcher can all tell a send gori made
    # from traffic the target's own client produced.
    #
    # MCP `send_request` has its OWN recorder (`Tools#record_outbound_request`), because it
    # records from a `RequestBuilder::Built` before a `Plan` exists. This one records from a
    # `Plan` + `Result`, the shape the CLI `repeater send` and any future TUI verb already hold.
    module HistoryRecord
      extend self

      # Record `plan`'s outbound request and `result`'s response as one History flow; returns the
      # new flow id. Raises `Gori::Error` when the request row could not be written (a busy/locked
      # store), because a caller that asked to record MUST NOT be told a send is on the record
      # when it is not — the same contract MCP's recorder keeps.
      #
      # `created_at` is passed in (not read here) so a caller can align the stored timestamp with
      # the send it just made, and so this stays free of a wall-clock read on the hot path.
      #
      # `wire` is the request AS IT WENT OUT — `Plan#wire_bytes`, taken by the caller and handed
      # to `Plan#send_wire`, so the row holds the same slice the socket got. REQUIRED, not a
      # defaulted `plan.wire_bytes`: re-deriving it here is precisely what the parameter exists
      # to stop, because the seam it comes through substitutes session bindings and those values
      # can rotate between two reads. A caller that has not been threaded through is a compile
      # error rather than a row that silently differs from the send — the same argument
      # `Sender` makes for requiring an `Outbound` in its constructor.
      # `surface` names which of gori's three faces issued the send, and `source_ref` the
      # repeater session it came from (so a History row can point back at the tab that sent it).
      # `surface` is required for the same reason `wire` is: every caller of this recorder lives
      # inside one surface's own file and knows the answer, and a defaulted one would let a
      # fourth surface record under a third's name.
      # `kind` is WHICH TOOL put the request on the wire. It defaults to `Repeater` because
      # that is what this recorder was written for and what three of its four callers still
      # are; an issue retest (#1036) passes `Retest`, because a step of a check gori ran and
      # a request an operator drove by hand are different facts about the same bytes and the
      # History SRC column exists to tell producers apart.
      def record(store : Store, plan : Plan, result : Result, created_at : Int64,
                 wire : Bytes, *, surface : FlowSource::Surface,
                 kind : FlowSource::Kind = FlowSource::Kind::Repeater,
                 source_ref : String? = nil) : Int64
        head, body, method, target, version = request_projection(plan, wire)
        captured = Store::CapturedRequest.new(
          created_at: created_at,
          scheme: plan.scheme,
          host: plan.host,
          port: plan.port,
          method: method,
          target: target,
          http_version: plan.http_version || version,
          head: head,
          body: body,
          body_size: body.try(&.size.to_i64),
          source: kind,
          source_surface: surface,
          source_ref: source_ref,
        )
        captured.rewrite = plan.rewrite
        id = store.insert_flow(captured)
        raise Gori::Error.new("could not record the send in History (project busy) — the send happened, but no flow id was written") if id <= 0
        if resp = result.response
          error = result.error
          # A bound gori chose to stop an event stream at is not a failed response (#1631).
          error ||= "upstream response body was incomplete" if result.incomplete? && !result.bounded
          state = error ? Store::FlowState::Error : Store::FlowState::Complete
          # A bounded stream can finish successfully and still contain only
          # a prefix. Keep that separate from the flow's completion state.
          captured_resp = FlowMapper.response(resp,
            flow_id: id,
            body: result.body,
            body_truncated: result.incomplete?,
            duration_us: result.duration_us,
            state: state,
            error: error)
          captured_resp.event_times = result.packed_event_times
          store.update_response(captured_resp)
        else
          # A send that never got a response (connection refused, TLS failure, timeout) is a
          # visible ERROR flow, not a dangling request — the same shape the fuzz recorder and
          # the proxy record for a failed exchange. `head` keeps the bytes of a head gori could
          # not frame (`Engine.response_head_error`): an SSH banner or a truncated status line
          # is the finding, and dropping it left an Error row with nothing to look at.
          store.update_response(FlowMapper.error_response(id, result.error || "no response recorded",
            duration_us: result.duration_us, head: result.head))
        end
        id
      end

      # The stored request projection: {head, body, method, target, version}. On h2 field-native
      # the wire is an HPACK block with no head text, so — exactly as MCP's recorder does — an
      # h1 PROJECTION is synthesized from the fields a receiver routes on (`:method`/`:path`),
      # so the method/target COLUMNS (list_history / QL / sitemap read them) agree with the head.
      private def request_projection(plan : Plan, wire : Bytes) : {Bytes, Bytes?, String, String, String}
        if fields = plan.h2_fields
          # `FlowRequest.authority`, not `host:port`: an IPv6 literal needs its brackets and a
          # default port is not part of the authority, or the Host line does not re-parse.
          authority = Proxy::H2::HeadCodec.pseudo(fields, ":authority") ||
                      FlowRequest.authority(plan.scheme, plan.host, plan.port)
          # `authority_line` when the fields carry an `:authority`, as `H2Engine.encoded_request` files a
          # text send: beside a `host` field it was dropped, and a replay sent the host's value.
          authority_line = !Proxy::H2::HeadCodec.pseudo(fields, ":authority").nil?
          head = if plan.http3?
                   Proxy::H3::HeadCodec.synth_request(fields, authority, authority_line: authority_line)
                 else
                   Proxy::H2::HeadCodec.synth_request(fields, authority, authority_line: authority_line)
                 end
          method = Proxy::H2::HeadCodec.pseudo(fields, ":method") || ""
          target = Proxy::H2::HeadCodec.pseudo(fields, ":path") || "/"
          {head, plan.h2_body, method, target, plan.http_version || "HTTP/2"}
        else
          # Over h2 the text is only the encoder's input; file the fields that went out.
          head, body = Env.split_head_body(plan.recorded_request(wire))
          # Not the strict parser: the bytes are the operator's and under `--verbatim` a bare-LF
          # terminator is the payload, and a line it cannot frame is filed the way the proxy
          # files it (#1423) — the same call MCP's recorder makes.
          method, target, version = FlowMapper.authored_request(head, http2: plan.field_framed?)
          {head, body, method, target, version}
        end
      end
    end
  end
end
