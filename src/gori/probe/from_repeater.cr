require "../store"
require "../repeater/flow_request"
require "../repeater/ws_engine"
require "../proxy/codec/http1"

module Gori
  module Probe
    # Does this flow plausibly HOLD a WebSocket transcript — i.e. is it worth reading
    # `ws_messages` for? The gate in front of every WS rescan, and it is deliberately WIDER
    # than `Store::FlowDetail#websocket?`.
    #
    # `websocket?` answers "did this flow OPEN a socket", which it settles from the HANDSHAKE:
    # for h1 it requires the stored REQUEST head to carry `Upgrade: websocket`, for h2 an
    # extended CONNECT marker. That is the right question for HAR export and for refusing a
    # one-shot replay. It is the wrong one here, because rows can exist without a handshake
    # that proves them: `Import::Har.ws_messages` has no status or header gate at all — its
    # comment says outright that "every reader asks the ROWS" — so a foreign HAR whose entry
    # carries `_webSocketMessages` beside a request head with the `Upgrade:` line stripped
    # (Chrome's provisional headers) lands real frames on a flow `websocket?` calls false.
    # Gating the scanner on it alone traded the h2 blind spot for an imported-capture one:
    # History's MESSAGES pane still showed the transcript while the probe reported nothing.
    #
    # So: either transport's handshake, OR a bare 101 — the predicate the scanner used before
    # it learned about h2, kept so this only ever WIDENS. Everything it lets through costs one
    # `ws_messages_after` query that returns nothing; nothing it lets through can produce a
    # finding that is not in the rows.
    def self.ws_transcript_possible?(detail : Store::FlowDetail) : Bool
      detail.websocket? || detail.row.status == 101
    end

    # The same question of the row alone, for a caller deciding whether to load the detail: true
    # for every flow the other overload says yes to, and for an ordinary CONNECT besides.
    def self.ws_transcript_possible?(row : Store::FlowRow) : Bool
      row.status == 101 || row.method == "CONNECT"
    end

    # Project a Repeater WebSocket send's captured frames onto the `Store::WsMessage` rows the
    # passive WS rule reads, so a socket driven from a Repeater tab is scanned exactly as one
    # the proxy captured. Ids are unused by the rule (nothing reads them back), so they are 0.
    #
    # It carries each frame's REAL opcode and drops ONLY control frames. That is the whole
    # reason this is a named function rather than a `map` at the call site: the TUI's copy
    # filtered to `opcode == 1` and stamped every row it kept as text, so a BINARY frame never
    # reached `Passive::WsPayloads` — which scans binary frames deliberately (protobuf/msgpack/
    # CBOR is the mainstream realtime encoding, and a credential rides in one as an ordinary
    # ASCII string field). A secret in a binary frame was therefore reported for a socket gori
    # watched and missed for the same socket replayed by hand. Control frames (ping/pong/close)
    # carry no application payload, which is why the rule skips them anyway.
    def self.ws_messages_from(messages : Array(Repeater::WsEngine::Message), *,
                              flow_id : Int64?, repeater_id : Int64,
                              created_at : Int64 = Time.utc.to_unix_ms * 1000) : Array(Store::WsMessage)
      messages.compact_map do |m|
        next if m.opcode >= 8 # control frame — see Store::WsMessage#control?
        next if m.payload.empty?
        Store::WsMessage.new(0_i64, flow_id || 0_i64, repeater_id, created_at, m.direction,
          m.opcode, m.payload)
      end
    end

    # Build a synthetic FlowDetail from a persisted Repeater tab so Passive.analyze can
    # run over Repeater send results the same way it runs over History flows. Returns nil
    # when there is no scorable response (no head, or only an error with empty head).
    #
    # `sent_at` is for the caller that has just sent it. A saved tab does not say when it was sent, and
    # its row then has a `created_at` of 0 (`Passive::Context#dated?`).
    def self.detail_from_repeater(record : Store::RepeaterRecord, *, sent_at : Time? = nil) : Store::FlowDetail?
      head = record.response_head
      return nil if head.nil? || head.empty?

      scheme, host, port = Repeater::FlowRequest.parse_target(record.target)
      return nil if host.empty?

      # The boundary is found in the RAW BYTES, and the two halves are then treated
      # differently — which is the whole point:
      #
      #   * the HEAD is scrubbed and LF→CRLF normalized, because it has to survive a PCRE
      #     (`record.request` can carry invalid UTF-8: the repeater editor seeds from a
      #     captured request head+body without scrubbing) and `Http1.parse_headers` reads
      #     CRLF only. Cf. secret_in_url.cr / issues_export.one_line.
      #   * the BODY is taken VERBATIM. This file used to say the detail was for "PASSIVE
      #     ANALYSIS only (never re-sent), so scrub is lossless here" — and that is false:
      #     `Scan.scan_repeaters` hands it to `Active.analyze`, which puts `plan.request` on
      #     the wire. Scrubbing turned a binary/protobuf/multipart body's `00 ff 41 fe` into
      #     `00 ef bf bd 41 ef bf bd`, so the probe measured a request the operator never
      #     authored — differential rules compared against a differently-framed baseline, and
      #     corrupted bytes reached the origin.
      #
      # `Env.head_body_separator` takes whichever blank-line boundary occurs FIRST — the
      # editor uses bare-LF, so a literal "\r\n\r\n" inside the body must not win over the
      # true earlier "\n\n" head boundary — and `String#index` cannot be used on these bytes:
      # they may not be valid UTF-8, and scrubbing first is exactly what this must not do.
      raw_req = record.request
      sep = Env.head_body_separator(raw_req)
      req_head_s = String.new(sep ? raw_req[0, sep[0]] : raw_req).scrub
      body_start = sep.try { |(offset, width)| offset + width }
      # The Repeater editor serializes request text with BARE-LF line endings, but
      # Http1.parse_headers recognizes only CRLF: without normalizing the internal separators,
      # the first CRLF found is the appended terminator, so parse_headers starts at the blank
      # line and returns an EMPTY header list — every request-side rule (CORS Origin, Basic
      # auth, request tech fingerprints) then silently misses on Repeater/CLI/MCP-sourced scans.
      # Normalize LF→CRLF, then ensure the head ends with a blank line for parse_request_head.
      head_crlf = req_head_s.gsub(/\r?\n/, "\r\n")
      req_head_bytes = (head_crlf.ends_with?("\r\n\r\n") ? head_crlf : "#{head_crlf.rstrip}\r\n\r\n").to_slice
      req_body = body_start.try { |i| i < raw_req.size ? raw_req[i, raw_req.size - i] : nil }

      req = Proxy::Codec::Http1.parse_request_head(req_head_bytes)
      method = req.method.presence || "GET"
      target = req.target.presence || "/"

      resp = Proxy::Codec::Http1.parse_response_head(head)
      status = resp.status
      content_type = resp.headers.get?("Content-Type")
      body = record.response_body
      size = req_head_bytes.size.to_i64 + (req_body.try(&.size) || 0).to_i64 +
             head.size.to_i64 + (body.try(&.size) || 0).to_i64

      # Prefer the source History flow id when the tab was spawned from one; otherwise 0
      # (scan_detail normalizes 0 → nil for sample_flow_id so we don't invent a flow link).
      row_id = record.flow_id || 0_i64
      row = Store::FlowRow.new(
        row_id, sent_at.try { |time| time.to_unix_ms * 1000 } || 0_i64, scheme, method, host, port, target,
        status, size, Store::FlowState::Complete,
        body.try(&.size.to_i64), record.response_duration_us, content_type,
        # The REQUEST's type too, like a captured row carries since V14 — `Proto.classify`
        # reads it, and a synthetic row that left it nil would classify a gRPC repeater send
        # as plain HTTP whenever the response came back without the type (an error, a proxy).
        request_content_type: MediaType.of(req_head_bytes),
        source: FlowSource::Kind::Repeater)

      Store::FlowDetail.new(
        row,
        record.http3? ? "HTTP/3" : (record.http2? ? "HTTP/2" : "HTTP/1.1"),
        req_head_bytes,
        req_body,
        head,
        body,
        sni: record.sni)
    end
  end
end
