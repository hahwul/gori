# The send path: what leaves the tab as WIRE BYTES — the editor text expanded (`$KEY`),
# marker chains rendered (`§…§`), the head terminated and Content-Length finalised — plus the
# h1/h2 and Auto-CL toggles that change those bytes, and where a Result lands on the way back.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # {head, body} strings of the last HTTP response (nil until a send lands, or where the
  # "response" is a transcript rather than raw head+body bytes). Feeds the RESPONSE pane's
  # "copy as X" options (status+headers / body / raw).
  #
  # A WebSocket tab reading its HANDSHAKE RESPONSE card is NOT one of those cases: that card
  # shows a real HTTP 101 head (`apply_ws` seeds `@result` with it), so it gets the same
  # head/body/raw options every other response head gets. It is only the TRANSCRIPT that has
  # no head+body to split, and that is what `@resp_pane` distinguishes.
  def response_parts : {String, String}?
    return nil if @grpc_mode
    return nil if ws_mode? && !resp_handshake_active?
    res = shown_result
    return nil unless res
    {String.new(res.head), (b = res.body) ? String.new(b) : ""}
  end

  # The last HTTP response's raw {head, body} bytes — for the manual "Run active scan" action,
  # which rebuilds a synthetic flow from the current request + this response. nil until a send
  # lands (a response head is required), or in WS/gRPC mode where the active rules don't apply.
  def last_http_response : {Bytes, Bytes?}?
    return nil if ws_mode? || @grpc_mode
    res = shown_result
    return nil unless res
    return nil if res.head.empty? || @field_list_mode
    {res.head, res.body}
  end

  # This tab's last send as ONE side of a Comparer diff — the request that went out, the
  # response that came back, and the status/time the sender measured.
  #
  # It has to be built here rather than resolved from a flow, because a Repeater send does
  # not become one: WS, gRPC and split-decode tabs are session-only (`db_id` nil) and even
  # an ordinary send leaves no capture row. Comparing "the captured request" against "the
  # same request with one header changed" was the obvious use for this tab and the one
  # thing it could not reach.
  #
  # nil until a send lands. The request is the one the response answers, not the editor's, which
  # the operator may have changed since. `request_bytes` can refuse (an unresolved `$ENV`), which
  # is a statement about SENDING, not about reading: fall back to the response half alone rather
  # than withholding the whole slot.
  def comparer_slot : ComparerSlot?
    res = shown_result
    return nil unless res
    answered = shown_answered
    req = begin
      answered_bytes(answered)
    rescue
      nil
    end
    # The request is one wire blob; split it so its body is projected as a body (#1162).
    req_head, req_body = req ? Env.split_head_body(req) : {nil, nil}
    ComparerSlot.from_exchange(
      "repeater", ComparerSlot.method_of(req), answered.try(&.target) || @target,
      req_head, req_body, res.head.empty? ? nil : res.head, res.body,
      status: res.response.try(&.status), duration_us: res.duration_us, error: res.error)
  end

  # The bytes of the answered request. Editor text becomes wire bytes the way a send makes them;
  # `request_bytes` itself does it while the editor still holds that text, markers and all. After
  # an edit its markers stay as typed: rendering them here could run an operator's command.
  private def answered_bytes(answered : Answered?) : Bytes
    return request_bytes if answered.nil? || @field_list_mode
    return answered.request if answered.wire
    text = String.new(answered.request)
    request_text_matches?(text) ? request_bytes : finalize_wire(expanded_text_to_bytes(text))
  end

  def request_bytes : Bytes
    if why = field_list_refusal
      raise Fuzz::ChainError.new(why)
    end
    # Every mode below expands the editor except the hex buffer, so each is checked
    # (`env_refusal`). The DECODED pane is spliced in first, so a token typed there is read too.
    unless @req_hex_edit && !@grpc_mode
      commit_decoded if @decode_kind && !@grpc_mode
      if why = env_refusal
        raise Fuzz::ChainError.new(why)
      end
    end
    return grpc_request_bytes if @grpc_mode                  # edited head + reframed body (owns its own hex buffer)
    return @req_hex_edit.not_nil!.to_bytes if @req_hex_edit  # byte-exact; NO auto-CL in hex mode
    return decoded_request_bytes if @decode_kind             # envelope + re-encoded decoded payload
    return marked_request_bytes unless marker_regions.empty? # §…§ inline Decoder chains applied on send
    finalize_wire(expanded_editor_bytes)
  end

  # Why this DRAFT may not be sent, or nil: it names an `$ENV` var with no value, which every
  # surface's plan refuses (#1666, `Env.unresolved_env`). An evidence tab sends the capture's
  # tokens as they arrived.
  def env_refusal : String?
    return nil if @evidence
    return nil unless detail = Env.unresolved_env(@editor.wire_text)
    Tui.unresolved_env_status(detail)
  end

  # `wire_text`, NOT `text`: `text` is the LF projection, and joining the buffer with LF
  # throws away every CR the capture carried in its BODY — where 0x0D is data, not a line
  # ending. expand_wire below normalizes the HEAD to CRLF either way, so the only thing this
  # changes is that body bytes now survive the round trip through the editor.
  private def expanded_editor_bytes : Bytes
    expanded_text_to_bytes(@editor.wire_text)
  end

  # The same bytes for a buffer `render_template` renders as a §…§ template.
  private def marked_editor_bytes : Bytes
    expanded_text_to_bytes(@editor.wire_text, marked: true)
  end

  # Head terminator + auto-Content-Length: the last two steps every plain-text send shares.
  private def finalize_wire(raw : Bytes) : Bytes
    raw = ensure_head_terminator(raw)
    @auto_content_length ? sync_content_length(raw) : raw
  end

  # Append the CRLFCRLF head terminator to a request that carries none. Editor text with
  # no trailing blank line produced a request the origin could only wait on — it has no
  # way to know the headers ended — until something timed out, which the user saw as
  # "no response" and the origin logged as a 400/408.
  #
  # Only a HEAD-ONLY buffer can reach the append (expand_wire turns the editor's blank
  # line into CRLFCRLF, so a request WITH a body always has a terminator), which is why
  # trailing newlines here are line noise rather than body bytes: trim them, terminate once.
  private def ensure_head_terminator(raw : Bytes) : Bytes
    return raw if has_head_terminator?(raw)
    n = raw.size
    while n > 0 && (raw[n - 1] == 0x0A_u8 || raw[n - 1] == 0x0D_u8)
      n -= 1
    end
    terminate_head(raw[0, n])
  end

  # True when the wire bytes already carry a CRLFCRLF head/body separator (so appending
  # a terminator would be wrong). expand_wire normalizes to CRLF, so CRLFCRLF is the only
  # separator to look for.
  private def has_head_terminator?(bytes : Bytes) : Bool
    i = 0
    while i + 3 < bytes.size
      return true if bytes[i] == 0x0d_u8 && bytes[i + 1] == 0x0a_u8 && bytes[i + 2] == 0x0d_u8 && bytes[i + 3] == 0x0a_u8
      i += 1
    end
    false
  end

  # Append the CRLFCRLF head terminator to a head-only request (no body separator present).
  private def terminate_head(raw : Bytes) : Bytes
    term = "\r\n\r\n".to_slice
    buf = Bytes.new(raw.size + term.size)
    raw.copy_to(buf)
    term.copy_to(buf[raw.size, term.size])
    buf
  end

  # `ensure_head_terminator`'s blank line, written into the BUFFER at send prep (beside
  # `downgrade_h2_request_line`), the way auto-CL is reflected: the row ^R saves is then the
  # request it sends. Otherwise the tab sent a terminated head while the saved text stayed
  # unterminated, and `gori run repeater send`, MCP `{repeater_id}`, retest steps and macros
  # sent that row as written and waited on an origin waiting for more headers.
  def terminate_head_in_editor : Nil
    return if @req_hex_edit || @grpc_mode || ws_mode? || @decode_kind
    wire = @editor.wire_text
    return if wire.strip.empty? || has_head_terminator?(text_wire_form(wire))
    @editor.replace_all("#{wire.rstrip("\r\n")}\n\n", @editor.cursor_offset)
    @dirty = true
  end

  # Env-expand the LF editor text and normalize to CRLF wire form. Uses
  # `Env.expand_wire` (gsub `/\r?\n/`) — NOT `split('\n').join("\r\n")` — so a `$KEY`
  # whose value itself carries a CRLF isn't doubled into `\r\r\n`, which would corrupt
  # the header line (or the head/body separator). Shared logic with the CLI/MCP repeater
  # send paths so the TUI can't disagree with them on the bytes it puts on the wire.
  #
  # Plus the one body-level fixup the editor OWES the wire: `expand_wire` normalizes the
  # head alone (a raw 0x0A in a body is a byte, not a line ending), but this editor holds
  # the request as an LF-joined line buffer, so a multipart body could never reach an
  # origin with the CRLF delimiters RFC 2046 requires. See
  # `FlowRequest.normalize_multipart_body` for why that step is opt-in here and not
  # inside `expand_wire`.
  #
  # For an EVIDENCE tab the `$KEY` half is off and only the CRLF half runs. `expand_wire`
  # is two passes welded together — substitute, then promote the head's bare LFs — and only
  # the second is something this editor owes the wire. The first is a draft-time policy:
  # a capture's `$filter`/`$top`/`$where`/`$IFS`/`$user.name` are bytes the origin sent,
  # and substituting a project value into one sends a request nobody captured, which is
  # precisely what `Repeater::PlanOptions#evidence?` and `FuzzerView#evidence_template`
  # already say for the same bytes on every other surface. The CRLF promotion is kept and
  # done explicitly because `TextArea#insert_newline` gives a typed line a bare LF and
  # names `expand_wire` as what promotes it — shipping one inside a head is itself a
  # front-end/back-end desync primitive, i.e. a different test than the one on screen.
  #
  # `marked`: the result is parsed as a §…§ template, so each env value is spliced as a literal
  # (`Fuzz::Template.literal_splice`) and cannot add a position or a `¦chain` of its own.
  private def expanded_text_to_bytes(text : String, marked : Bool = false) : Bytes
    # `unescape: Owns::None` on the evidence branch, and it is not belt-and-braces. `Escape::Preserve`
    # is a BARE-mode knob: under the namespaced grammar `unescape_set` ignores it and returns the
    # pass's own `resolve` set, so this call consumed `$$ENV.X` — and a replay of captured bytes
    # holding `$$ENV.PATH` shipped `$ENV.PATH`. An evidence path expands nothing the capture brought
    # and unescapes nothing either: a `$$` in captured bytes is two bytes the origin sent.
    splice = marked ? Fuzz::Template.literal_splice(text) : nil
    wire = @evidence ? Env.expand_wire(text, operator_env_vars, unescape: Env::Owns::None, splice: splice) : Env.expand_wire(text, splice: splice)
    Repeater::FlowRequest.normalize_multipart_body(wire)
  end

  # `expanded_text_to_bytes` MINUS the `$KEY` pass: the line-ending fixups the editor owes
  # the wire, and nothing else. The `^X` hex snapshot seeds from this so a peek shows the
  # bytes text mode sends (#1427).
  private def text_wire_form(text : String) : Bytes
    Repeater::FlowRequest.normalize_multipart_body(Env.normalize_wire(text))
  end

  # The env vars an EVIDENCE tab may substitute: every registered name EXCEPT the ones the
  # CAPTURE itself brought in (`@evidence_env_names`).
  #
  # The blanket "evidence expands no `$` at all" this replaces was right about the capture
  # and wrong about the operator. A tab opened with ^R off History is the commonest place
  # there is to add an `Authorization: $TOKEN` — and that header went out to the origin as
  # the six literal bytes `$TOKEN`, while the editor's own value peek sat under the caret
  # showing the resolved secret. Display promising a substitution the wire does not make is
  # the worst way round for a tool whose job is telling the operator what it sent.
  #
  # Per NAME, not per keystroke or per tab. A capture's `$filter`/`$top`/`$where`/`$IFS`
  # stays literal for the life of the tab even if the project happens to define `filter` —
  # that is the whole point of `Repeater::PlanOptions#evidence?` and it is untouched here.
  # A name the capture never mentioned cannot be an origin byte, so it is the operator's.
  #
  # Deliberately conservative where the two collide: type `$filter` into a tab whose capture
  # already had one and it stays literal, because gori cannot tell the two occurrences apart
  # and evidence wins when it cannot. `$$` escapes to a literal `$` on every path already,
  # so the operator has a spelling for either intent.
  # Through the METHOD, not the ivar: the baseline re-derives itself from the seed bytes when the
  # token grammar has moved since the seed (`evidence_env_names`), and this is the path where
  # answering the old grammar's question sends a project value the capture never carried.
  private def operator_env_vars : Hash(String, String)
    Env.vars_without(evidence_env_names)
  end

  # §…§ marker send: parse the CRLF wire form as a Fuzz template and render each marked
  # position's default through its inline Decoder chain (Template#apply_chains), then
  # resync Content-Length as usual. Parsing the CRLF form (not @editor.text, which is LF)
  # keeps render's output in wire form so the existing CRLF-based sync_content_length works
  # unchanged. A chain-less `§v§` renders `v`.
  #
  # `refuse: true` — this is the ONE path that puts these bytes on the wire, so a `¦chain`
  # that cannot run is REFUSED here (`Fuzz::Plan.refuse_unrunnable_chains` for a chain that
  # could never run, `refuse_failed_chains` for one that failed on this value) rather than let
  # `Template#apply_chains` drop the raw, untransformed value onto the socket.
  #
  # Refused, too, when the expanded markers are not the ones the editor wrote, or an env value
  # or the capture supplied a chain step that runs a local command (`Fuzz::Plan.env_splice_refusal`,
  # `captured_commands`).
  private def marked_request_bytes : Bytes
    bytes = marked_editor_bytes
    if refusal = marker_env_refusal(bytes)
      raise Fuzz::ChainError.new(Fuzz::Plan.env_splice_message(refusal))
    end
    if why = captured_command_refusal(bytes)
      raise Fuzz::ChainError.new(why)
    end
    finalize_wire(render_template(Fuzz::Template.parse(String.new(bytes)), refuse: true))
  end

  # `Fuzz::Plan.env_splice_refusal` for this editor: `expanded` is `marked_editor_bytes`, and the
  # fragment pass is the one `expanded_text_to_bytes` ran, without the splice.
  private def marker_env_refusal(expanded : Bytes) : Symbol?
    fragment =
      if @evidence
        vars = operator_env_vars
        ->(frag : String) { Env.expand(frag, vars, unescape: Env::Owns::None) }
      else
        ->(frag : String) { Env.expand(frag) }
      end
    Fuzz::Plan.env_splice_refusal(@editor.wire_text, String.new(expanded), fragment)
  end

  # Render the §…§ template `tmpl` (each marked default through its inline Decoder
  # chain), returning wire-form bytes with the markers stripped. Shared by the marker
  # send AND the CL reflection so both derive Content-Length from the SAME rendered body —
  # otherwise the visible header showed a CL for the raw marked text while ^R sent one for
  # the rendered body.
  #
  # `refuse` is OFF for the render/CL-reflection caller and ON only for the send: this runs
  # on every frame while the operator types, so a broken chain must NOT raise here (it would
  # crash the tab the operator is using to FIX the chain). The send path alone refuses.
  private def render_template(tmpl : Fuzz::Template, refuse : Bool = false) : Bytes
    registry = Decoder.shared_registry
    # The template-level chain guard is ONE validator now, and it lives in `fuzz/`
    # (`Fuzz::Plan.refuse_unrunnable_chains`) with this surface calling it — §2.1: `tui/` may
    # depend on `fuzz/`, never the reverse. It used to be a verbatim twin here.
    Fuzz::Plan.refuse_unrunnable_chains(tmpl.positions, registry) if refuse
    # ONE pass, and the refusal reads ITS report. The per-value check used to run the chain a
    # second time, ahead of this one: free while every step was pure compute, but since #818 a
    # step can be an `exec:` — the operator's own command — and running it twice per send both
    # doubles whatever side effect it has and makes the verdict be about a DIFFERENT invocation
    # than the one whose output ships. `apply_chains_reported` already names the per-value
    # failure; refusing on that name is the same answer, measured on the bytes actually going out.
    # `name_chain: false` because the envelope below already opens with the chain — the framed
    # form a fuzz ROW needs would stutter here ("cannot run: chain 'x' step 'x' failed: …").
    reported = tmpl.apply_chains_reported(tmpl.default_payloads, registry, name_chain: false)
    refuse_failed_chains(reported) if refuse
    tmpl.render(reported.map(&.[0]))
  end

  # The per-VALUE half: `base64-decode` over a value that isn't base64, a hook that exited
  # non-zero. Read off `apply_chains_reported`'s own report — the single pass that produced the
  # bytes this send would put on the socket — so the refusal is about that exact invocation
  # rather than a second, earlier one (see `render_template`). `reported` carries nil for every
  # position whose chain ran, or had none.
  private def refuse_failed_chains(reported : Array({String, String?})) : Nil
    refuse_chains(reported.compact_map(&.[1]))
  end

  # The per-value refusal raises the SAME envelope the template-level guard does — one author,
  # in `fuzz/` (`Fuzz::ChainError.unrunnable`) — so a template-level and a per-value failure
  # cannot drift into two different explanations of the same consequence.
  private def refuse_chains(bad : Array(String)) : Nil
    return if bad.empty?
    raise Fuzz::ChainError.unrunnable(bad)
  end

  # A repeater round-trip is outstanding (set/cleared by the Runner around the
  # background send fiber) — used to refuse a second concurrent send.
  def inflight? : Bool
    @inflight
  end

  # A send went out and its answer has not reached the pane. Outlasts `inflight?`, which the
  # send fiber clears as it hands the answer over, by the moment until the run loop drains it.
  getter? answer_undrawn : Bool = false

  def inflight=(value : Bool) : Nil
    @inflight_since = Time.instant if value && !@inflight
    @ws_dialed = Answered.new(@target, ws_upgrade_bytes, true) if value && ws_mode?
    @inflight = value
    @answer_undrawn = true if value
  end

  # The handshake of the WebSocket send in flight. Taken here because a live connect sets no
  # `sent_request`, and every send path comes through `inflight=`.
  @ws_dialed : Answered? = nil

  ANSWER_DUE = 2.seconds

  # A send young enough that the run loop's idle wait would be a real part of the time its
  # response takes to appear. An older one is waiting on the origin, not on gori.
  def answer_due? : Bool
    @inflight && Time.instant - @inflight_since < ANSWER_DUE
  end

  # This tab went out with the last marked send: the strip shows its answer beside its name for
  # as long as it stays marked (`RepeaterController#strip_answer`).
  property? sent_marked = false

  # The answer in as few cells as the strip has: a status code, `err`, or `…` while in flight.
  # nil when there is nothing to say (an answer another version stored has no parsed status).
  def answer_token : String?
    return "…" if inflight?
    if ws_mode?
      return @ws_result.try { |r| r.ok? ? "ok" : "err" }
    end
    return nil unless res = @result
    status = res.response.try(&.status)
    status ? status.to_s : (res.error ? "err" : nil)
  end

  # When the send in flight started: the empty RESPONSE pane's clock (`not_sent_hint`), redrawn
  # by the spinner tick that runs while any send is in flight (P6: no timer of its own). Every
  # send path goes through `inflight=`, so a member of a marked send and a WebSocket connect have
  # one too.
  property inflight_since = Time.instant

  # Did the LAST send's wire go out with an unterminated head (#1075)?
  #
  # Set by the controller on the UI fiber from `plan.wire_bytes` — the bytes the socket got —
  # and read back when the result lands, so the toast that reports the origin's answer can
  # say what gori knew about the request before the origin ever saw it. It cannot be derived
  # in the drain: by then the operator may have typed a terminator into the editor, and the
  # question is about the message that was sent, not about what is on screen now.
  #
  # Never a refusal or a repair: an unterminated head is a legitimate thing to put on a
  # socket and the repeater exists to send non-standard HTTP. The toast says it with
  # `CLI::Run.unterminated_head_chip`, the short spelling of the sentence the CLI and MCP
  # print — one owner, so the wording cannot drift between surfaces.
  #
  # Only ever true for an HTTP/1.1 send: h2 re-encodes the head as a field list with no
  # terminator in it, and a framed WebSocket handshake is re-terminated by `WsEngine`, so
  # neither can be accused of putting a truncated head on the wire.
  property? sent_head_unterminated : Bool = false

  getter? auto_content_length : Bool

  def toggle_auto_content_length : Bool
    return @auto_content_length if @req_hex_edit || @field_list_mode # meaningless on raw bytes — refuse in hex mode
    @dirty = true
    commit_decoded # an edit still waiting in DECODED is part of the body this length counts
    # Reflected on BOTH sides of the flip, and both with the hook gate lifted. Exactly one of
    # the two runs (the flag is on for one of them), so `^L` costs at most one reflection.
    #
    # Turning it OFF is the half that matters: from the next line on the operator owns the
    # header — `finalize_wire` stops resyncing — so this is the last moment gori can make the
    # number true, and a tab whose `§…§` chain runs a command has been declining to update it
    # on every keystroke (see `length_source`). It must run BEFORE the flip, or
    # the reflection's own `return unless @auto_content_length` swallows it. An explicit `^L`
    # may spend one run of the operator's command; a keystroke may not.
    reflect_content_length_in_editor(allow_hooks: true) if @auto_content_length
    @auto_content_length = !@auto_content_length
    reflect_content_length_in_editor(allow_hooks: true) if @auto_content_length
    @auto_content_length
  end

  # Flip the transport between HTTP/1.1 and HTTP/2 (`^V`). Drives which engine
  # `repeater_send` dials (Engine vs H2Engine) and lets the user OVERRIDE the captured
  # protocol — e.g. resend an h1 request as h2, or force an h2 flow down to h1 for a
  # downgrade/smuggling probe. Refused in the intrinsic-protocol modes: WebSocket is
  # HTTP/1.1 by definition and gRPC rides h2, so their flag is fixed. Rewrites the
  # request-line version token to match so the editor display agrees with the wire (and
  # the verbatim h1 send doesn't ship a stray "HTTP/2"). Dirties so the choice persists.
  #
  # It stays two-state when the tab is on HTTP/3 (#825): pressed there it leaves HTTP/3 for
  # HTTP/1.1, the state the key's own ○ names, rather than jumping to HTTP/2.
  def toggle_http2 : Bool
    return @http2 if ws_mode? || @grpc_mode
    if @http3
      @http3 = false
    else
      @http2 = !@http2
    end
    retarget_request_version unless @req_hex_edit # hex is byte-exact — leave its bytes alone
    @dirty = true
    @http2
  end

  # Put the tab on HTTP/3 or take it back to HTTP/1.1 (Protocol… → HTTP/3, #825). Turning it on
  # turns HTTP/2 off: the engines take one transport, and `^V` and this row show ●/○ apart.
  # Refused on a tab whose transport is not the operator's to pick — a WebSocket tab (gori has
  # no RFC 9220 client) and a gRPC one (h2 by specification); the controller says why.
  def toggle_http3 : Bool
    return @http3 if ws_content? || @grpc_mode
    @http3 = !@http3
    @http2 = false if @http3
    retarget_request_version unless @req_hex_edit # hex is byte-exact — leave its bytes alone
    @dirty = true
    @http3
  end

  # Does `^R` send this request as a field list (HTTP/2 or HTTP/3) rather than h1 bytes? The
  # h1-only machinery — the one-connection send, the version-line downgrade, `sync_cl_head` — asks this.
  def field_framed? : Bool
    @http2 || @http3
  end

  # Rewrite the request line's HTTP-version token to match the transport (see FlowRequest.
  # retarget_version_line). A no-op when the first line isn't a recognizable request line
  # or is already correct. replace_line keeps the cursor/undo intact (vs set_text).
  private def retarget_request_version : Nil
    first = @editor.text.split('\n', 2).first? || return
    updated = Repeater::FlowRequest.retarget_version_line(first, @http2, @http3) || return
    @editor.replace_line(0, updated)
    reflect_content_length_in_editor if @auto_content_length
  end

  # Bring a request line down to HTTP/1.1 before an h1 send when it declares a version h1
  # cannot carry — a request line pasted from another tool's HTTP/2 view. Returns true
  # when it changed anything.
  #
  # Runs at SEND PREP (like `sync_host_to_target_once`) rather than on edit: there is no
  # paste event to hook, and rewriting mid-typing would fight the cursor. Rewriting the
  # VISIBLE line rather than only the wire bytes is the point — the editor is what the
  # user reads, so display and wire must agree, exactly as ^V and auto-CL already keep
  # them. Refused in the byte-exact/own-framing modes; `downgrade_version_line` is itself
  # narrow enough to leave a deliberate version alone.
  def downgrade_h2_request_line : Bool
    return false if field_framed? || @req_hex_edit || @grpc_mode || ws_mode?
    lines = @editor.lines_snapshot
    return false unless i = lines.index { |l| !l.strip.empty? }
    return false unless updated = Repeater::FlowRequest.downgrade_version_line(lines[i])
    @editor.replace_line(i, updated)
    @dirty = true
    reflect_content_length_in_editor if @auto_content_length
    true
  end

  def pretty_print_request : String?
    return field_list_refusal if @field_list_mode
    return "hex mode active" if request_hex?
    if ws_mode? && @req_pane == :decoded
      return "websocket messages editor doesn't support pretty-printing"
    end
    commit_decoded # the body to format is the one with the DECODED edit in it

    text = @editor.text
    sep = text.index("\n\n") || return "no request body"
    head = text[0, sep]
    body = text[sep + 2..]
    return "request body is empty" if body.strip.empty?

    if formatted_body = Pretty.format_request(head, body)
      # The head keeps the terminators it was written with (`X-A: 1\r\r\n` stays one), in one ^Z.
      @editor.replace_all_keeping_head_eols("#{head}\n\n#{formatted_body}", 0)
      @dirty = true
      reflect_content_length_in_editor if @auto_content_length
      nil # success
    else
      "failed to pretty-print (unsupported or malformed body)"
    end
  end

  # `repeater.graphql-introspection[-legacy]`: rewrite this tab's request into a POST of the
  # introspection query to the same endpoint (`Graphql::Introspection.rewrite_request`). Only
  # the request text changes: the target, the session slot and the operator's other headers
  # stay as they are, so the query goes out with the session under test. Returns the status.
  def insert_graphql_introspection(legacy : Bool) : String
    if refusal = graphql_introspection_refusal
      return refusal
    end
    graphql_split = @decode_kind == :graphql
    # A GraphQL split tab: the ENVELOPE is the request. A pending decoded edit goes into it
    # first, so what the rewrite keeps (the headers) is what the operator last typed.
    commit_decoded if graphql_split
    begin
      # `wire_text`, so every kept header keeps the terminator it was written with.
      rewritten = Graphql::Introspection.rewrite_request(@editor.wire_text, legacy)
    rescue ex : Gori::Error
      return ex.message || "the request could not be rewritten"
    end
    # ONE undoable edit: a wrong palette row is a ^Z away, not a lost request.
    @editor.replace_all(rewritten, 0)
    # Re-decode so the DECODED pane shows the new query and the splice target is the JSON body
    # it now lives in — a GET binding's `?query=` is gone from the request line.
    refresh_decoded if graphql_split
    @dirty = true
    "inserted the #{legacy ? "legacy " : ""}introspection query — send it with #{send_hint}"
  end

  # `repeater.graphql-multiply-{batch,alias}`: grow this tab's one GraphQL operation into N
  # copies in a single request body — a batched JSON array, or the top-level field repeated
  # under `aN:` aliases — for a per-request rate-limit / brute-force-bypass test. Like the
  # introspection rewrite, only the body changes and it is ONE undoable edit; the N-copy body
  # is operator bytes produced on operator request (P7). Returns the status.
  def insert_graphql_multiply(count : Int32, form : Graphql::MultiplyForm) : String
    if refusal = graphql_rewrite_refusal("multiply the operation")
      return refusal
    end
    graphql_split = @decode_kind == :graphql
    commit_decoded if graphql_split
    env = @editor.text
    sep = env.index("\n\n")
    return "no request body to multiply — add a GraphQL body first" unless sep
    head = env[0, sep]
    body = env[(sep + 2)..]
    begin
      multiplied = Graphql.multiply(body, MediaType.of(head.to_slice), count, form)
    rescue ex : Gori::Error
      return ex.message || "the operation could not be multiplied"
    end
    rewritten = "#{head}\n\n#{multiplied}"
    rewritten = sync_cl_text(rewritten) if @auto_content_length
    # Only the body changed: every head line keeps the terminator it was written with (P7).
    @editor.replace_all_keeping_head_eols(rewritten, 0)
    refresh_decoded if graphql_split
    @dirty = true
    "multiplied into #{count} #{form.batch? ? "batched" : "aliased"} operations — send it with #{send_hint}"
  end

  # `repeater.change-method` / `repeater.body-to-*` (DESIGN.md §7, 2026-11-29): rewrite this
  # tab's request with `Repeater::Transform` — GET ↔ POST, or the body in another encoding — as
  # ONE undoable edit. A refusal is the status line and changes nothing; so is a conversion to
  # the encoding the body already has. The auto-Content-Length toggle decides whether the
  # conversion frames the new body. Tokens and `§…§` markers are text to the transform and still
  # expand at ^R. Returns the status.
  def transform_request(change_method : Bool = false, body_as : Repeater::Transform::Encoding? = nil) : String
    action = change_method ? "change method" : "convert body"
    if refusal = transform_refusal
      return "#{action}: #{refusal}"
    end
    graphql_split = @decode_kind == :graphql
    # The ENVELOPE is the request on a GraphQL split tab, as for the introspection rewrite. A
    # pending decoded edit is committed only once the rewrite is known to go ahead: committing
    # rewrites the envelope, so a refusal decided after it would still have changed the tab.
    if graphql_split && @decoded_dirty
      spliced = graphql_splice_text(@editor.text)
      if refusal = transform_dry_run(@auto_content_length ? sync_cl_text(spliced) : spliced, change_method, body_as)
        return "#{action}: #{refusal}"
      end
    end
    commit_decoded if graphql_split
    before = @editor.wire_text
    begin
      # `markers_live?`: an evidence tab whose `§` the operator never declared sends it as a byte,
      # so the transform must treat it as one too (split it, encode it, never refuse it). Tokens
      # stay live (the default) on every tab: even an evidence tab expands the names its capture
      # did not arrive with (`operator_env_vars`, `evidence_send_literals`), and a `$name` decoded
      # out of `%24name` is exactly such a name.
      outcome = Repeater::Transform.apply(before, change_method: change_method, body_as: body_as,
        sync_length: @auto_content_length, markers_live: markers_live?)
    rescue ex : Repeater::Transform::Refused
      return "#{action}: #{ex.message}"
    end
    summary = outcome.notes.join(" · ")
    return summary if outcome.text == before
    @editor.replace_all(outcome.text, 0)
    split_note = graphql_split ? follow_graphql_after_transform : nil
    @dirty = true
    "#{summary}#{split_note} — send it with #{send_hint}"
  end

  # After a transform on a GraphQL split tab: when the envelope still reads as GraphQL the split
  # is refreshed (the DECODED pane and the splice target follow the new body, `refresh_decoded`);
  # when it no longer does — the body is XML or multipart now — the split ENDS, so nothing can
  # splice the stale decoded operation back over the converted body. Returns the status tail.
  private def follow_graphql_after_transform : String?
    tgt, head, body = envelope_parts
    if Graphql.from_flow(tgt, head, body)
      refresh_decoded
      return nil
    end
    @decode_kind = nil
    @graphql_location = :none
    @req_pane = :envelope
    @decoded_dirty = false
    @decoded.set_text("")
    " · no longer a GraphQL request, so the decoded pane is closed"
  end

  # The transform's refusal for `text`, or nil when it would go ahead. Line endings do not
  # change its answer, so the LF form of a not-yet-committed envelope is enough to ask.
  private def transform_dry_run(text : String, change_method : Bool,
                                body_as : Repeater::Transform::Encoding?) : String?
    Repeater::Transform.apply(text, change_method: change_method, body_as: body_as,
      sync_length: @auto_content_length, markers_live: markers_live?)
    nil
  rescue ex : Repeater::Transform::Refused
    ex.message
  end

  # Why this tab cannot be transformed, or nil: the kinds with no HTTP request text to rewrite,
  # or whose rewrite would drop siblings — the GraphQL rewrites' gate, in the transform's words.
  private def transform_refusal : String?
    return field_list_refusal if @field_list_mode
    return "hex mode active — leave it first" if request_hex?
    return "a WebSocket tab has no HTTP body or method to change" if ws_mode?
    return "a gRPC tab sends protobuf, not a form, JSON, multipart or XML body" if @grpc_mode
    return "a SAML tab — change the request in a tab of its own" if @decode_kind == :saml
    legacy_group_refusal("the rewrite would drop every request after the first")
  end

  # Why this tab cannot take the introspection query, or nil. `ws_mode?`, not `@ws_mode`: a
  # handshake the operator switched to plain HTTP sends as one, so it rewrites as one.
  private def graphql_introspection_refusal : String?
    graphql_rewrite_refusal("insert the introspection query")
  end

  # The shared gate for a GraphQL request-pane rewrite (introspection, multiply): the tab
  # kinds that have no GraphQL HTTP body to rewrite, or whose rewrite would drop siblings.
  # `action` is the verb phrase so the reason names what was declined.
  private def graphql_rewrite_refusal(action : String) : String?
    return field_list_refusal if @field_list_mode
    return "hex mode active — leave it to #{action}" if request_hex?
    return "a WebSocket tab has no HTTP body to #{action} in" if ws_mode?
    return "a gRPC tab sends protobuf, not a GraphQL query" if @grpc_mode
    return "a SAML tab — open the GraphQL endpoint in a tab of its own" if @decode_kind == :saml
    legacy_group_refusal("the rewrite would drop every request after the first")
  end

  # The answer about to be replaced becomes the diff baseline. A failed send has no response to
  # diff against, so the last good one stays: a timeout between two sends does not lose it. Once
  # there is one, the captured original is never the baseline again and is let go.
  private def retire_result : Nil
    return unless (result = @result) && result.ok?
    @prev_result = result
    @original = nil
  end

  # `remember: false` for a send gori refused before dialling: it never reached the wire, so it
  # is no attempt to go back to (#1808), and a run of scope refusals would push real sends out.
  # The last applied result ended on the operator's own Stop (`LiveBody#stop`). The engine
  # reports the socket gori closed as an ordinary read failure, which drew a red transport
  # error for something nobody's connection did.
  getter? result_stopped : Bool = false

  def apply(result : Repeater::Result, remember : Bool = true) : Nil
    # The prior send becomes the diff baseline (diff vs the *previous* request,
    # not always the original captured flow). For the first send we still fall
    # back to the captured original (when loaded from History).
    @answer_undrawn = false
    retire_result
    # A resend is read against the last answer, so the pane stays where it was; the first draw
    # brings it back inside a shorter response (`settle_resend`).
    kept = {@scroll, @scroll_sub} if result.ok? && !undrawn_stream?(result)
    mode = @resp_mode
    @result = result
    @answered = sent_side # before `remember_send` too
    @sent_wire = nil
    @follows_peer = false
    @result_stopped = @live.try(&.stopped?) || false # before `remember_send`, which keeps it
    remember_send(result) if remember
    @result_times = @live.try(&.times) # the stream this result ends keeps its arrival times
    live_end
    # The rpc path this result belongs to, frozen at send time so the gRPC transcript's `.proto`
    # lens describes the response it is drawing rather than whatever the editor says later (#823).
    @grpc_sent_target = grpc_method_target
    reset_result_caches # new response → drop the styled/lines/diff caches
    # Stay on whichever response tab the user last had open — a send no longer
    # force-jumps to the diff. Fall back to :response only when a diff can't be
    # shown: an errored send (its error lives in the response view) or no
    # baseline to compare against yet. Focus (target/request/response) is also
    # left untouched, keeping the user where they were.
    @resp_mode = :response unless @resp_mode == :diff && result.ok? && diff_baseline?
    resp_wrap_reset
    kept = nil unless @resp_mode == mode
    @scroll, @scroll_sub = kept || {0, 0}
    @resend_unsettled = !kept.nil?
  end
end
