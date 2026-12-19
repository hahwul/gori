# gRPC repeater mode (an `application/grpc` h2 flow): the editor holds the editable request
# HEAD and the framed message body is sent byte-exact — or, for the unary case the hex editor
# can reach, with its length prefix recomputed while ` FRAME ` is on — plus the deframed
# response transcript and status row.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  getter? grpc_mode : Bool
  getter? grpc_reframable : Bool # a unary gRPC call whose payload is hex-editable
  getter grpc_msg_count : Int32  # deframed request-message count (gates/explains hex availability)

  # Whether a reframable call's 5-byte length prefix is RECOMPUTED over the payload on send.
  # Split off `grpc_reframable?` in PR 13: "unary, so hex-editable" is a fact about the
  # capture, "reframe on send" is a decision, and fusing them meant the TUI could not send
  # what `gori run repeater send` sends by default. ON here, OFF headless — see the ivar's
  # comment in repeater_view.cr and DESIGN.md §7.
  getter? grpc_reframe : Bool

  # ` FRAME ` / `repeater.toggle-grpc-reframe`. Refused unless this is a gRPC tab holding a
  # REFRAMABLE body: there is otherwise no unary prefix to recompute, and a flag that cannot
  # change what goes on the wire is worse than a toast saying so.
  #
  # The transcript cache is deliberately NOT dropped: those rows describe the send that
  # produced the result on screen, and `apply` already rebuilds them per send. Dropping them
  # here would re-report a PAST send's byte count under the toggle's new state — the same
  # reason `^X` does not drop them either.
  def toggle_grpc_reframe : Bool
    return @grpc_reframe unless @grpc_mode && @grpc_reframable
    @grpc_reframe = !@grpc_reframe
  end

  # Load a captured gRPC flow (an application/grpc HTTP/2 call) for repeater. The request
  # HEAD is seeded into the editor (editable — metadata headers). The message body is wire
  # protobuf, not text, so it isn't text-editable — but a UNARY call (exactly one framed
  # message) exposes its payload for HEX editing (^X), with the 5-byte length prefix
  # recomputed on send while ` FRAME ` is on (see grpc_request_bytes; the toggle defaults on
  # here and off headless). A 0- or multi-message body is kept byte-exact in @grpc_body and
  # re-appended verbatim. The response renders as a deframed gRPC transcript + grpc-status,
  # each payload decoded schema-lessly (`p` swaps the tree for a hex preview) — the wire
  # format names every field's number and type without a `.proto`.
  def load_grpc(detail : Store::FlowDetail) : Nil
    @flow = detail
    @evidence = true
    @markers_declared = false
    @grpc_mode = true
    @ws_http_only = false # in lockstep with @ws_mode below — a gRPC tab holds no handshake
    @ws_mode = false
    # The flow's OWN transport, not a constant. gRPC-Web is gRPC framing over HTTP/1.1, and
    # forcing h2 here re-sent a captured h1 call over a protocol its origin may not speak —
    # while the tab was only reachable for h2 flows, `true` was merely redundant; now that
    # grpc-web opens too, it would be a lie about the request.
    @http2 = detail.http_version == "HTTP/2"
    @http3 = false # the toggle refuses a gRPC tab (h2 by specification), so a seed never sets it
    @grpc_body = detail.request_body || Bytes.empty
    @grpc_web_text = Proxy::H2::Grpc.web_text?(Gori::MediaType.of(detail.request_head))
    # `scan`, not `messages`: the residual is the REQUEST side of the same report. A capture
    # whose length prefix over-claims used to count as "0 messages" and be described in the
    # transcript as `→ sent 0 request messages (10b)` — the byte count and the message count
    # disagreeing, with nothing saying why.
    #
    # Deframed off `framed`, which is `@grpc_body` itself except for grpc-web-text, where
    # the frames are base64 on the wire. `@grpc_body` stays the CAPTURED bytes — it is what
    # a non-reframable tab re-sends verbatim (P7).
    framed = grpc_framed_body
    msgs, @grpc_req_residual = Proxy::H2::Grpc.scan(framed)
    @grpc_msg_count = msgs.size
    # Per LOAD, like `@ws_keep_key`: a freshly seeded tab starts at this tab's own default
    # (on), whatever the previous flow in this view left it at.
    @grpc_reframe = true
    # Reframable only when the body is EXACTLY one clean message: then a hex edit of the
    # payload can be re-length-prefixed unambiguously. (A partial trailing frame would
    # leave msgs shorter than the wire, so require the framing to be lossless too.)
    if msgs.size == 1 && Proxy::H2::Grpc.frame(msgs[0].compressed, msgs[0].data) == framed
      @grpc_reframable = true
      @grpc_compressed = msgs[0].compressed
      @grpc_payload = msgs[0].data
    else
      @grpc_reframable = false
      @grpc_compressed = false
      @grpc_payload = Bytes.empty
    end
    @grpc_encoding = Proxy::H2::Grpc.encoding(detail.request_head)
    @grpc_recompressed = false
    @grpc_lines_cache = nil
    # A fresh flow: the FIELDS form starts closed and its rows start stale, like the hex
    # buffer below. `@grpc_payload_rev` is what the rows cache keys on — see grpc_fields.cr.
    exit_grpc_fields
    @grpc_field_sel = 0
    @grpc_field_scroll = 0
    invalidate_grpc_fields
    @grpc_sent_target = "" # no send yet on this tab; the transcript has nothing to describe
    seed_target(detail)
    @editor.set_text(origin_head_text(detail))
    seed_draft_baselines
    @original_lines = [] of String
    fresh_panes(:request, diffable: false)
  end

  # The replayable request bytes for a gRPC tab: the edited head + the canonical
  # CRLFCRLF terminator (what H2Engine.parse_request splits on) + the message body.
  # A reframable (unary) call sends the current payload — hex-edited via @req_hex_edit while
  # in hex mode, else the stored @grpc_payload — behind either a RECOMPUTED length prefix
  # (` FRAME ` on, the default) or the CAPTURED one (off, which is how a deliberately-stale
  # prefix is sent); a non-reframable body is the pristine @grpc_body, verbatim.
  # Auto-Content-Length never applies over h2 (it frames by DATA/END_STREAM).
  private def grpc_request_bytes : Bytes
    raw = expanded_editor_bytes
    n = raw.size
    while n > 0 && (raw[n - 1] == 0x0A_u8 || raw[n - 1] == 0x0D_u8) # trim trailing CR/LF
      n -= 1
    end
    body = grpc_send_body
    head = String.new(raw[0, n])
    # Over HTTP/1.1 (gRPC-Web) the body is delimited by Content-Length, not by a DATA frame
    # with END_STREAM — so a reframed payload that changed size leaves a header the origin
    # will read as the message boundary, and the call hangs or is cut. h2 keeps the header
    # untouched, exactly as before. Honours the Auto-Content-Length toggle: a deliberate
    # desync is a test, and turning the toggle off is how the operator asks for one.
    head = sync_cl_head(head, body.size) if !field_framed? && @auto_content_length
    io = IO::Memory.new(head.bytesize + body.size + 4)
    io << head << "\r\n\r\n"
    io.write(body)
    io.to_slice
  end

  # Rewrite an existing Content-Length in a CRLF- or LF-terminated head to `size`. Absent
  # header → unchanged (adding one is a decision about framing the operator did not make).
  # The sibling of `sync_cl_text`, which takes a whole LF-joined envelope and measures the
  # body it already contains; a gRPC tab holds only the HEAD, and its body is built after.
  private def sync_cl_head(head : String, size : Int32) : String
    eol = head.includes?("\r\n") ? "\r\n" : "\n"
    lines = head.split(eol)
    idx = resyncable_cl_index(lines) || return head
    lines[idx] = "Content-Length: #{size}"
    lines.join(eol)
  end

  # The captured request body with grpc-web-text's base64 removed — the bytes `scan`
  # deframes. Identity for native gRPC and binary grpc-web.
  private def grpc_framed_body : Bytes
    return @grpc_body unless @grpc_web_text
    Proxy::H2::Grpc.decode_web_text(@grpc_body) || @grpc_body # P7: undecodable → show as captured
  end

  # The message body to send, IN WIRE FORM: a reframable call frames the live payload (hex
  # buffer if editing, else the stored payload) and re-applies grpc-web-text's base64;
  # everything else is the captured body verbatim.
  #
  # `@grpc_reframe` picks WHICH prefix goes in front of that payload — recomputed, or the
  # captured five bytes kept as-is. Both are one message; the difference is whether the
  # declaration follows the edit (an ordinary call the origin should accept) or stays where
  # the capture left it (the P7 default headless, where the mismatch IS the test).
  private def grpc_send_body : Bytes
    return @grpc_body unless @grpc_reframable
    payload = (h = @req_hex_edit) ? h.to_bytes : @grpc_payload
    framed = @grpc_reframe ? Proxy::H2::Grpc.frame(@grpc_compressed, payload) : grpc_stale_frame(payload)
    return framed unless @grpc_web_text
    # Frames identical to the capture's go out as the CAPTURED text (P7). Re-encoding them
    # would normalise what the operator never touched: a body of separately padded chunks
    # (`AAAAAA==AUE=`, the shape `decode_web_text` exists for), a trailing CRLF, or the
    # URL-safe alphabet all came back as one canonical strict-base64 string — a different
    # request than `gori run repeater send` and MCP `send_request` put on the wire.
    return @grpc_body if framed == grpc_framed_body
    Base64.strict_encode(framed).to_slice
  end

  # The CAPTURED 5-byte prefix in front of the live payload — the reframe toggle's OFF half.
  # Flag byte and all four length octets are copied from the capture, so with no hex edit the
  # result is the captured body byte-for-byte, and after one it is the same stale declaration
  # `gori run repeater send` (no `--reframe-grpc`) would put on the wire.
  #
  # A reframable tab always has ≥ 5 framed bytes (load_grpc proved the body re-frames to
  # itself); the guard is there so a future caller cannot make this read past the slice.
  private def grpc_stale_frame(payload : Bytes) : Bytes
    captured = grpc_framed_body
    return Proxy::H2::Grpc.frame(@grpc_compressed, payload) if captured.size < 5
    stale = Bytes.new(5 + payload.size)
    captured[0, 5].copy_to(stale)
    payload.copy_to(stale[5, payload.size])
    stale
  end

  # The gRPC transcript as {text, colour} rows (cached): the request message count,
  # the HTTP status, the deframed response messages (hex preview), and grpc-status.
  private def grpc_transcript_lines : Array({String, Color})
    drop_transcript_cache_on_theme_change
    @grpc_lines_cache ||= begin
      rows = [] of {String, Color}
      result = @result
      if result && !result.ok?
        rows << {"✗ #{result.error}", Theme.red}
      elsif result
        reqn = @grpc_msg_count # already deframed once in load_grpc
        # Report the bytes actually put on the wire — a reframed (edited) unary payload
        # differs from the captured @grpc_body.
        # A FIELDS edit of a compressed payload re-compressed it (#1629): the octets are gori's
        # deflate stream now, not the capture's, and the line that reports the send says so.
        recompressed = @grpc_recompressed && @grpc_reframable ? ", re-compressed #{@grpc_encoding}" : ""
        rows << {"→ sent #{reqn} request message#{reqn == 1 ? "" : "s"} (#{grpc_send_body.size}b#{recompressed})", Theme.muted}
        rows << {"⚠ #{Proxy::H2::Grpc.framing_error(@grpc_req_residual)}", Theme.yellow} if @grpc_req_residual > 0
        st = result.response.try(&.status) || 0
        # `status_color`, not a local `>= 400 ? red`. This line painted a 404 RED while
        # line ~4812 of this same file painted it yellow, and every other status cell in
        # gori (flow_status, the Fuzzer results, Discover) reads the shared ladder. Red is
        # 5xx; a 4xx that shows as red says "the server broke" about a 404.
        rows << {"HTTP #{st}", Theme.status_color(st)}
        grpc_response_rows(result).each { |r| rows << r }
        rows << grpc_status_row(result)
      end
      rows
    end
  end

  # `scan`, not `messages`: `messages` throws away the residual — the tail bytes that are
  # not a complete frame — so a deliberately-wrong length prefix (a standard gRPC parser
  # test) rendered as a bare "(no complete gRPC messages)" with no byte count, which reads
  # identically to "this response is not gRPC at all". `gori run show --format json`
  # already reports it; this is the pane that shows the same response.
  private def grpc_response_rows(result : Repeater::Result) : Array({String, Color})
    rows = [] of {String, Color}
    # Keyed on the RESPONSE's own content-type: a grpc-web-text reply is base64 on the wire
    # (and a server may answer `-text` to a binary request), so the framing lives one decode
    # below the bytes.
    # `scan_wire`: and one HTTP content-coding below that, when the origin gzipped it.
    msgs, residual = Proxy::H2::Grpc.scan_wire(result.head, result.body || Bytes.empty)
    # The `.proto` lens for the RESPONSE half of this rpc (#823), keyed on the path that was
    # SENT — not the captured flow's (the editor is where an operator retargets a call) and not
    # the one currently typed. These rows describe a PAST response, and the transcript cache
    # outlives an editor keystroke: retarget the request line without sending, then let the
    # cache drop for any other reason (a theme switch, a schema load) and the old response
    # would be redrawn under the OTHER rpc's field names. nil (no descriptor set, an undeclared
    # rpc) leaves the transcript exactly as it was.
    binding = Protobuf::Schemas.resolve(@grpc_sent_target, request: false)
    if msgs.empty? && residual == 0
      rows << {"← (no complete gRPC messages)", Theme.muted}
    else
      # Each compressed message inflated ONCE under the response's `grpc-encoding` (#1629).
      encoding = Proxy::H2::Grpc.encoding(result.head)
      plains = Proxy::H2::Grpc.payloads(msgs, encoding)
      # One legend above the messages, and only when a tree will actually be drawn — see
      # ProtobufTree::NOTE. Same rule as the History framing pane, from the same predicate.
      if ProtobufTree.legend?(msgs, plains, @pretty)
        rows << {binding ? ProtobufTree.schema_note(binding) : ProtobufTree::NOTE, Theme.muted}
      end
      msgs.each_with_index do |m, i|
        if m.trailer
          rows << {"← trailer  #{m.data.size}b", Theme.green}
          plain = plains[i]
          if plain.is_a?(String)
            rows << {"    ⚠ #{plain}", Theme.yellow}
            next
          end
          Proxy::H2::Grpc.trailer_headers(plain).each do |k, v|
            if k == "grpc-status"
              ok = Proxy::H2::Grpc.parse_status(v) == 0
              rows << {"    #{k}: #{Proxy::H2::Grpc.status_label(v)}", ok ? Theme.green : Theme.red}
            else
              rows << {"    #{k}: #{v}", Theme.muted}
            end
          end
        else
          rows << {"← message ##{i + 1}  #{m.data.size}b #{ProtobufTree.compression_note(m, plains[i], encoding)}".rstrip, Theme.green}
          grpc_payload_rows(m, plains[i], binding).each { |r| rows << r }
        end
      end
    end
    rows << {"⚠ #{Proxy::H2::Grpc.framing_error(residual)}", Theme.yellow} if residual > 0
    rows
  end

  # grpc-status/grpc-message arrive as response trailers (absorbed into the synth
  # head by H2Engine), so they're plain response headers here.
  #
  # …for NATIVE gRPC. grpc-web has no HTTP trailers to absorb: it carries the same two keys
  # as a TRAILER frame inside the body, which `grpc_response_rows` has already drawn one row
  # up. Reading only the head therefore printed `⚠ no grpc-status trailer` directly beneath
  # the trailer it was looking for — the transcript contradicting itself about the one fact a
  # gRPC operator is reading it for, since the HTTP status is 200 for a denial as much as for
  # a grant. `Grpc.wire_trailer_status` is the reader the Miner/Sequencer verdict uses too.
  private def grpc_status_row(result : Repeater::Result) : {String, Color}
    resp = result.response
    if code = resp.try(&.headers.get?("grpc-status"))
      return grpc_status_line(code, resp.try(&.headers.get?("grpc-message")))
    end
    n, msg = Proxy::H2::Grpc.wire_trailer_status(result.head, result.body)
    return {"⚠ no grpc-status trailer", Theme.yellow} unless n
    grpc_status_line(n.to_s, msg)
  end

  # One status row, however the code was found. `shown` is the value as the wire spelled it,
  # and `status_label` names it — a non-numeric `grpc-status` is an origin's own answer, so it
  # is printed as itself rather than repeated as its own "name".
  private def grpc_status_line(shown : String, msg : String?) : {String, Color}
    ok = Proxy::H2::Grpc.parse_status(shown) == 0
    {"#{ok ? "✓" : "✗"} grpc-status: #{Proxy::H2::Grpc.status_label(shown)}#{msg ? " · #{msg}" : ""}",
     ok ? Theme.green : Theme.red}
  end

  # One response message's payload, under its `← message #N` header. PRETTY (`p`, the same
  # global toggle that reflows a JSON response body) picks the reading: the schema-less
  # protobuf tree, or the hex preview that is the honest view when the decoder can make no
  # sense of the bytes. `ProtobufTree` is shared with the History framing pane so the two
  # cannot drift — #496 deferred this precisely so it would be answered once.
  #
  # `ProtobufTree.decode?` owns the compressed/trailer carve-outs the CLI and MCP make, so
  # this pane and the History framing pane cannot disagree about which payloads are protobuf.
  private def grpc_payload_rows(m : Proxy::H2::Grpc::Message, plain : Bytes | String,
                                binding : Protobuf::Schemas::Binding? = nil) : Array({String, Color})
    if m.json && plain.is_a?(Bytes) && @pretty
      return ProtobufTree.json_lines(plain, "    ").map { |line| {line, Theme.text} }
    end
    unless plain.is_a?(Bytes) && ProtobufTree.decode?(m, plain, @pretty)
      hex = grpc_hex_preview(m.data).map { |h| {h, Theme.muted} }
      return plain.is_a?(String) && @pretty ? [{"    ⚠ #{plain}", Theme.yellow}] + hex : hex
    end
    ProtobufTree.lines(Protobuf.decode(plain), indent: "    ",
      schema: binding.try(&.schema), type: binding.try(&.type)).map { |l| {l, Theme.text} }
  end

  # The rpc a send is aimed at, taken from the request line as it stands at SEND time.
  # `RepeaterView#apply` records the result of calling this into `@grpc_sent_target`, which is
  # what the transcript then reads — see `grpc_response_rows`. `summary` and `request_method`
  # read the same line live, because those describe the tab rather than a past send.
  def grpc_method_target : String
    (@editor.first_nonblank_line || "").strip.split(' ')[1]? || ""
  end

  private def grpc_hex_preview(data : Bytes, max : Int32 = 32) : Array(String)
    slice = data[0, {data.size, max}.min]
    lines = [] of String
    slice.each_slice(16) do |chunk|
      hex = chunk.map(&.to_s(16).rjust(2, '0')).join(' ')
      ascii = chunk.map { |b| 0x20 <= b <= 0x7e ? b.unsafe_chr : '.' }.join
      lines << "    #{hex.ljust(48)} #{ascii}"
    end
    lines << "    … (#{data.size - max} more)" if data.size > max
    lines
  end
end
