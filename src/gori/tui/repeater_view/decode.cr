# Split-decode repeater mode (SAML / GraphQL): the ENVELOPE editor over the whole request
# and the DECODED payload editor below it, `^T` between them, and the re-encode that splices
# an edited payload back into the envelope with Content-Length resynced.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # A split-decode tab (SAML/GraphQL): the envelope + a decoded payload sub-pane.
  def decode_mode? : Bool
    !@decode_kind.nil?
  end

  getter? decode_kind : Symbol? # nil | :saml | :graphql (the active payload codec)
  getter req_pane : Symbol      # :envelope | :decoded (active request sub-pane)

  # Load a SAML flow into split-decode repeater: the envelope editor holds the FULL
  # request (headers/target/params — all editable); the decoded editor holds the XML,
  # re-encoded back into the param on send (if edited). Sent as a NORMAL request.
  def load_saml(detail : Store::FlowDetail, doc : Saml::Doc) : Nil
    @saml_raw.clear
    @saml_name_id = ""
    @saml_last_attack = nil
    forget_saml_variants
    adopt_saml(doc)
    seed_decode(detail, :saml, doc.xml)
  end

  # Take the parameter the envelope carries now as the splice target, and keep its value when
  # `Saml.encode_value` would not write the same one back.
  private def adopt_saml(doc : Saml::Doc) : Nil
    @saml_raw.clear if doc.binding != @saml_binding # a value of the other binding decodes no more
    @saml_param = doc.param
    @saml_binding = doc.binding
    @saml_location = doc.location == :query ? :query : :body
    value = doc.value
    if value && value != Saml.encode_value(doc.xml, doc.binding)
      @saml_raw[doc.xml] = value
    else
      @saml_raw.delete(doc.xml)
    end
  end

  # The parameter value DECODED stands for. `wire_text`: `text` would turn a CRLF inside the
  # document into LF.
  private def saml_value : String
    xml = @decoded.wire_text
    @saml_raw[xml]? || Saml.encode_value(xml, @saml_binding)
  end

  # Load a GraphQL flow: envelope = full request; decoded = the operation as readable
  # query + variables (Graphql.display), re-composed into the JSON body on send.
  def load_graphql(detail : Store::FlowDetail, op : Graphql::Op) : Nil
    # Record the binding (which side, and in which grammar) so the re-encode targets the
    # right place — mirrors @saml_location. Without it a GET GraphQL edit would splice into a
    # phantom body while the origin reads the stale URL query (the decoded edit would never
    # reach it), and a batch would be written back as a single JSON object.
    @graphql_location = Graphql.location(detail.request_body, detail.request_head)
    seed_decode(detail, :graphql, Graphql.display(op))
  end

  # Shared seeding for a split-decode tab: envelope = the full editable request,
  # decoded = the payload, focus on the envelope, decoded pane clean (so an untouched
  # payload re-sends byte-for-byte). Session-only (db_id nil) — see the controller.
  private def seed_decode(detail : Store::FlowDetail, kind : Symbol, payload : String) : Nil
    @flow_id = detail.row.id
    @evidence = true
    @markers_declared = false
    @decode_kind = kind
    @ws_mode = false
    @ws_http_only = false # in lockstep with @ws_mode — a decode tab holds no handshake
    @grpc_mode = false
    @http2 = detail.http_version == "HTTP/2"
    @http3 = detail.http_version == "HTTP/3"
    seed_target(detail)
    @editor.set_text(origin_form_text(detail))
    adopt_evidence_env_seed
    @decoded.set_text(payload)
    @req_pane = :envelope
    @decoded_dirty = false
    @original = nil
    fresh_panes(:request, diffable: false)
  end

  # The editor the request column's input/cursor targets: the decoded payload when its
  # split sub-pane is active, else the envelope (the only editor in a non-decode tab).
  private def req_editor : TextArea
    (req_split? && @req_pane == :decoded) ? @decoded : @editor
  end

  # ^T: toggle the active request sub-pane (envelope ⇄ decoded). No-op outside a
  # split-decode tab. Returns the new active pane (the controller surfaces a hint).
  def toggle_req_pane : Symbol
    switch_req_pane(@req_pane == :envelope ? :decoded : :envelope)
    @req_pane
  end

  # Flush any pending decoded-pane edit into the envelope — so a consumer reading the
  # envelope as the request (fuzz/mine cross-tab) sees the latest payload edit even if
  # the user hasn't switched panes yet. No-op outside a decode tab / when unchanged.
  def flush_decoded_edits : Nil
    commit_decoded
  end

  # Change the active sub-pane, keeping the two in sync at the boundary: leaving the
  # DECODED pane COMMITS the edited payload into the envelope (so the envelope reflects
  # it); entering DECODED RE-DECODES the envelope's current param (so it reflects any
  # envelope edits). No-op outside a decode tab / when the pane is unchanged.
  private def switch_req_pane(to : Symbol) : Nil
    return unless req_split?
    return if to == @req_pane
    if @decode_kind
      to == :envelope ? commit_decoded : refresh_decoded
    end
    @req_pane = to
    # ONE `@req_read` serves both sub-panes (it is a cursor over whatever `req_editor`
    # returns), so an anchor left over from the pane being left would paint a band across
    # the arriving buffer's text — coordinates from one document applied to another. A
    # single-buffer tab never had this to answer for; a split one does, and the answer is
    # that crossing panes ends the selection, exactly as it would in INS (`edit_move`'s
    # cross-pane branch deliberately does not forward `selecting`).
    @req_read.clear_selection
    req_editor.clear_selection
  end

  # Re-encode the (edited) decoded payload back into the envelope — SAML param via
  # `commit_saml`, GraphQL body via recompose — and resync Content-Length, so the
  # ENVELOPE is always the authoritative wire request. Only when the payload changed.
  private def commit_decoded : Nil
    return unless @decode_kind && @decoded_dirty
    return commit_saml if @decode_kind == :saml
    # Honour the Auto-Content-Length toggle like the plain / MARK send paths do; with
    # Auto-CL off, an intentionally-desynced length (a smuggling test) must survive.
    spliced = graphql_splice_text(@editor.text)
    spliced = sync_cl_text(spliced) if @auto_content_length
    rewrite_envelope { @editor.replace_all_keeping_head_eols(spliced, 0) } unless spliced == @editor.text
    @dirty = true # the envelope holds the edit now
    @decoded_dirty = false
  end

  # Run a commit's `replace_all` with the envelope's caret put back on its line: the operator is
  # in the other pane, or pressed `^L`, and comes back to where they were. One undoable edit, so
  # the envelope's own history is still there too.
  private def rewrite_envelope(&) : Nil
    cy, cx = @editor.cy, @editor.cx
    yield
    @editor.place_cursor(cy, cx)
  end

  # Re-decode the envelope's current param into the DECODED pane (and re-sync the SAML
  # param/binding), so an envelope-side edit shows up decoded. Leaves DECODED untouched
  # when the envelope no longer decodes (a mid-edit break shouldn't clobber it).
  private def refresh_decoded : Nil
    case @decode_kind
    when :saml
      if doc = saml_envelope_doc
        if doc.xml != @decoded.wire_text # another document, and `set_text` drops the undo history
          @saml_raw.clear
          forget_saml_variants
          @decoded.set_text(doc.xml)
        end
        adopt_saml(doc)
      end
    when :graphql
      tgt, head, body = envelope_parts
      if op = Graphql.from_flow(tgt, head, body)
        # Recompute the re-encode target too (mirrors SAML): an envelope edit that moves the
        # op from ?query=… (GET) to a JSON body (POST) must retarget the splice, else commit
        # rewrites the wrong side and the origin reads the old, unedited query.
        @graphql_location = Graphql.location(body, head)
        text = Graphql.display(op)
        @decoded.set_text(text) if text != @decoded.text
      end
    end
  end

  # The envelope editor split into {request-target, head bytes, body bytes} for
  # re-decoding — head/body divide at the first blank line (the editor holds LF).
  private def envelope_parts : {String, Bytes, Bytes?}
    env = @editor.text
    sep = env.index("\n\n")
    head = sep ? env[0, sep] : env
    body = sep ? env[(sep + 2)..] : ""
    target = (head.each_line.first? || "").split(' ')[1]? || "/"
    {target, head.to_slice, body.empty? ? nil : body.to_slice}
  end

  # `commit_decoded` for SAML, over the envelope's own terminators: a raw CR in the body can sit
  # inside the parameter (base64 in lines, a trailing CRLF), and the LF projection loses it.
  private def commit_saml : Nil
    head, body = saml_envelope_split
    lines = head.lines(chomp: false)
    if @saml_location == :query # Redirect: rewrite the request-line query (no body)
      with_line(lines, 0) { |line| saml_query_line(line, saml_value) }
      commit_saml_envelope("#{lines.join}#{body}")
    elsif body # POST: replace the body param, keep the rest
      body = Saml.replace_param(body, @saml_param, saml_value)
      # The Auto-Content-Length toggle decides, as in `commit_decoded`.
      if @auto_content_length && (idx = resyncable_cl_index(lines.map(&.chomp)))
        with_line(lines, idx) { "Content-Length: #{body.bytesize}" }
      end
      commit_saml_envelope("#{lines.join}#{body}")
    end
    @dirty = true # the envelope holds the edit now
    @decoded_dirty = false
  end

  private def commit_saml_envelope(wire : String) : Nil
    rewrite_envelope { @editor.replace_all(wire, 0) } unless wire == @editor.wire_text
  end

  # Replace one line of a head, and leave the terminator it has.
  private def with_line(lines : Array(String), idx : Int32, & : String -> String) : Nil
    return unless line = lines[idx]?
    text = line.chomp
    lines[idx] = "#{yield text}#{line.byte_slice(text.bytesize)}"
  end

  # {head with its blank line, body}: the body is nil without a blank line to start it.
  private def saml_envelope_split : {String, String?}
    wire = @editor.wire_text.to_slice
    return {String.new(wire), nil} unless sep = Env.head_body_separator(wire)
    {String.new(wire[0, sep.sum]), String.new(wire[sep.sum..])}
  end

  # The SAML message in the envelope as it stands, its value read with the terminators it has.
  private def saml_envelope_doc : Saml::Doc?
    target, head, _ = envelope_parts
    Saml.from_flow(target, head, saml_envelope_split[1].presence.try(&.to_slice), nil, nil)
  end

  # Is the parameter DECODED is written back to still there? `Saml.replace_param` would append it
  # to another body, and a request without one takes nothing.
  private def saml_param_present? : Bool
    pairs = @saml_location == :query ? envelope_parts[0].partition('?')[2] : saml_envelope_split[1]
    !!pairs.try(&.split('&').any?(&.starts_with?("#{@saml_param}=")))
  end

  # Rewrite a request line's query with the SAML param re-encoded (Redirect binding),
  # reading the original query from the line itself (single source of truth).
  private def saml_query_line(rl : String, value : String) : String
    sp1 = rl.index(' ')
    sp2 = rl.rindex(' ')
    return rl unless sp1 && sp2 && sp2 > sp1
    target = rl[(sp1 + 1)...sp2]
    qidx = target.index('?')
    path = qidx ? target[0, qidx] : target
    query = Saml.replace_param(qidx ? target[(qidx + 1)..] : "", @saml_param, value)
    "#{rl[0, sp1]} #{path}?#{query} #{rl[(sp2 + 1)..]}"
  end

  private def graphql_splice_text(env : String) : String
    # `:none` — a multipart request, a parse failure, or a decode of a chunked/compressed
    # entity. Those render but do not round-trip (`Graphql::Op#editable?`), so there is
    # nothing to splice: send the envelope the operator sees, byte for byte. The controller
    # already declines to open them split; this is the second gate, because `refresh_decoded`
    # can move a tab into one of those shapes mid-edit and a re-encode from a projection is a
    # request the operator never wrote.
    return env if @graphql_location == :none
    if @graphql_location == :query # GET: rewrite the request-line query, like SAML Redirect
      lines = env.split('\n')
      lines[0] = graphql_query_line(lines[0], @decoded.text) if lines[0]?
      return lines.join('\n')
    end
    # Every remaining binding writes the BODY, and each has its own inverse in `Graphql` —
    # one branch per `location` answer, so the grammar the pane is written back in is never
    # guessed here. A urlencoded body is rewritten as `k=v` pairs, NOT recomposed as JSON,
    # which would leave a JSON body under a Content-Type still declaring urlencoded; a batch
    # goes back as the array it was; an `application/graphql` document IS the body.
    sep = env.index("\n\n") || return env
    body = env[(sep + 2)..]
    encoded = case @graphql_location
              when :form_body      then Graphql.recompose_form(body, @decoded.text)
              when :batch_body     then Graphql.recompose_batch(body, @decoded.text)
              when :persisted_body then Graphql.recompose_persisted(body, @decoded.text)
              when :document_body  then Graphql.recompose_document(@decoded.text)
              else                      Graphql.recompose(body, @decoded.text)
              end
    "#{env[0, sep]}\n\n#{encoded}"
  end

  # Rewrite a request line's query with the edited GraphQL op re-encoded (GET binding),
  # reading the original query from the line itself — mirrors saml_query_line.
  private def graphql_query_line(rl : String, decoded_text : String) : String
    sp1 = rl.index(' ')
    sp2 = rl.rindex(' ')
    return rl unless sp1 && sp2 && sp2 > sp1
    target = rl[(sp1 + 1)...sp2]
    qidx = target.index('?')
    path = qidx ? target[0, qidx] : target
    query = Graphql.recompose_query(qidx ? target[(qidx + 1)..] : "", decoded_text)
    "#{rl[0, sp1]} #{path}?#{query} #{rl[(sp2 + 1)..]}"
  end

  # Rewrite the Content-Length header (if present and rewritable — `resyncable_cl_index`) to
  # the envelope body's byte size. The
  # LF-joined body is byte-identical to the wire body: `expand_wire` normalizes the HEAD to
  # CRLF and leaves the body alone, so an `application/graphql` document's own newlines are
  # counted here exactly as they are sent (a form/JSON body has none to begin with).
  private def sync_cl_text(env : String) : String
    sep = env.index("\n\n") || return env
    body = env[(sep + 2)..]
    lines = env[0, sep].split('\n')
    idx = resyncable_cl_index(lines) || return env
    lines[idx] = "Content-Length: #{body.bytesize}"
    "#{lines.join('\n')}\n\n#{body}"
  end

  # The replayable bytes for a split-decode tab: commit any pending decoded edit into
  # the envelope, then send the envelope (the authoritative request) with CL synced.
  private def decoded_request_bytes : Bytes
    commit_decoded
    finalize_wire(expanded_editor_bytes)
  end

  # The request HEAD as origin-form text (request line rewritten, headers), WITHOUT
  # a trailing blank line — the *_request_bytes builders re-add the head terminator.
  private def origin_head_text(detail : Store::FlowDetail) : String
    lines = String.new(detail.request_head).split('\n').map(&.rstrip('\r'))
    return "" if lines.empty?
    lines[0] = Repeater::FlowRequest.rewrite_request_line(lines[0]) || lines[0]
    while !lines.empty? && lines.last.empty?
      lines.pop
    end
    lines.join('\n')
  end
end
