# `§…§` markers and the Decoder chains they carry: marking verbs, the declare/adopt rules that
# keep a CAPTURE's own `§` inert until the operator asks, the CHAIN sub-pane that edits the
# chain under the cursor, the structure guards that stop a delete from breaking a delimiter,
# and the cached spans/regions the editor is tinted from.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # Whether the CHAIN sub-pane currently owns keyboard input (focused + actually on the
  # request column). The controller routes body keys here when true.
  def chain_pane_active? : Bool
    @chain_focused && @focus == :request && !request_hex?
  end

  # ^Q: drop focus into the CHAIN pane for the marker under the request cursor. Returns
  # a hint string when it can't (surfaced by the controller), nil on success.
  def focus_chain_pane : String?
    return "not available in hex edit" if request_hex?
    return "move to the REQUEST pane first (↹)" unless @focus == :request
    return mark_hint unless markable?
    return literal_marker_hint unless markers_live?
    chain = Fuzz::Template.chain_at(@editor.text, @editor.cursor_offset)
    return "put the cursor in a §…§ marker · #{Shortcut.badge(@menu_registry, "repeater.auto-mark", "^A")} mark all · Insert marker to add §" if chain.nil?
    @chain_marker_cursor = @editor.cursor_offset
    @chain_pane.load(chain)
    @chain_focused = true
    nil
  end

  include ChainPaneHost # commit / discard / key routing, shared with the Fuzzer

  # --- marking (§…§ Decoder-chain positions) -------------------------------
  # These mirror the Fuzzer's marking helpers, gated on the REQUEST pane (a marked value
  # renders through its chain on send). All delegate to the shared Fuzz::Template helpers.
  # Each of the three that CREATES a marker also declares the buffer a template — see
  # `markers_live?` for why an evidence tab needs to be told.
  #
  # They write back through `remark_keeping_eols`, never plain `set_text`: the Template
  # helpers take (and must take) `@editor.text`, the CR-free LF projection every offset here
  # indexes, and a plain `set_text` of that result would store the projection — flattening
  # the capture's body CRLFs before the tab has sent anything, with auto-CL resyncing the
  # shortened length behind it. That is exactly what `edit_buffer_text` documents for ^E,
  # and the Fuzzer's identical five helpers write back the same way.
  def auto_mark : String
    return mark_hint unless markable?
    # `Fuzz::Template.auto_mark` is a documented no-op once the text holds ANY `§`, so on a
    # capture that carries one there is nothing to gain by declaring — and everything to
    # lose: the capture's own `§` would become live positions in exchange for zero new ones.
    # Name that instead of doing it silently.
    return "the capture's own § would become markers and auto-mark adds none — Insert marker marks at the cursor" if literal_markers?
    declare_markers
    @editor.remark_keeping_eols(Fuzz::Template.auto_mark(@editor.text))
    @dirty = true
    n = Fuzz::Template.parse(@editor.text).position_count
    # A marker does nothing on its own here: it is where a Decoder chain attaches, so the
    # toast names the way to that. A `{space:verb.id}` token; the controller expands it.
    marked = "auto-marked #{Gori.plural(n, "position")}"
    n.zero? ? marked : "#{marked} · {space:repeater.attach-chain} encodes one on send"
  end

  def mark_word : String
    return mark_hint unless markable?
    before = @editor.text
    after = Fuzz::Template.mark_word(before, @editor.cursor_offset)
    return "no word at the cursor — place it on a token (or auto-mark)" if after == before
    note = adopted_literals_note
    declare_markers
    @editor.remark_keeping_eols(after)
    @dirty = true
    msg = Fuzz::Template.parse(after).position_count < Fuzz::Template.parse(before).position_count ? "unmarked position" : "marked position"
    "#{msg}#{note}"
  end

  def insert_marker : String
    return mark_hint unless markable?
    note = adopted_literals_note
    before = @editor.text
    if span = marker_selection
      case refused = mark_selection(span, live: markers_live?)
      when String then return refused
      when nil
        declare_markers(before)
        return "marked selection — #{Gori.plural(Fuzz::Template.parse(@editor.text).position_count, "position")}#{note}"
      end
    end
    if refused = place_marker
      return refused
    end
    declare_markers(before)
    if @editor.text.count(Fuzz::Template::MARKER).odd?
      "marker opened — move the cursor and mark again to close the region#{note}"
    else
      n = Fuzz::Template.parse(@editor.text).position_count
      "marked point — #{Gori.plural(n, "position")}#{note}"
    end
  end

  # What `insert_marker` wraps: the selection of the mode the pane is in. nil in DECODED and
  # MESSAGES, whose buffers hold no markers.
  private def marker_selection : {Int32, Int32, Int32, Int32}?
    return nil unless req_editor.same?(@editor)
    pane_insert?(:request) ? @editor.selection_span : @req_read.selection_span(@editor)
  end

  # NOT a declaring action: `Template.clear_markers` renders the defaults, i.e. it DELETES
  # every `§` in the buffer. On an evidence tab those are the capture's bytes, so running
  # it would do exactly the damage this whole gate exists to prevent — refuse by name.
  def clear_marks : String
    return mark_hint unless markable?
    return literal_marker_hint unless markers_live?
    # `set_text_keeping_eols`, not the undoable `remark_keeping_eols`: this un-declares the
    # markers below, so an undo would bring back `§…§` the send then reads as literal bytes.
    @editor.set_text_keeping_eols(Fuzz::Template.clear_markers(@editor.text))
    @markers_declared = false # back to a buffer with no markers of its own
    forget_marker_steps
    invalidate_marker_caches
    @dirty = true
    "cleared all § markers"
  end

  # PROVENANCE: `§…§` (and its `¦chain`) is the operator's DRAFT language, not a value the
  # wire can carry. A `§` that arrived as captured evidence is DATA — U+00A7 is ordinary
  # text, ubiquitous in German and legal bodies — and rendering it as syntax deletes two
  # bytes the origin really sent, silently, with `Content-Length` re-synced behind it so
  # the loss leaves no trace. `gori run repeater <id>` and MCP `send_request` both replay
  # those bytes exactly; the TUI was the one surface that did not.
  #
  # So on an EVIDENCE tab markers start INERT and the operator declares them — by marking
  # (^A / ^T / insert §), the same explicit act the Fuzzer's ⇧I → ^A workflow already is.
  # Declaring is per-buffer and monotone: from then on every `§` in the buffer is a marker
  # (the status line says so when the capture carried one), which is the honest reading of
  # "this buffer is now a template".
  #
  # Deliberately NOT keyed on `@dirty`. `evidence?` documents that an operator edit does
  # not clear provenance — editing a header does not make the `§` in the body something the
  # operator typed — and gating on the first keystroke would put the deletion straight back
  # on the commonest workflow there is (seed a capture, tweak a header, send).
  #
  # A restore()/reconcile lands undeclared: the persisted row carries the request text and
  # its `flow_id`, and nothing that says which `§` in it the operator typed. gori does not
  # know, and for evidence the answer when gori does not know is the wire's. The REQUEST
  # border chip says which state the tab is in whenever a `§` is present at all.
  private def markers_live? : Bool
    return false if @field_list_mode # a field value's `§` is two octets of the message
    !@evidence || @markers_declared
  end

  # Public for the send-path guards that live in the controller (the one-connection, race and timing sends):
  # "are there §…§ regions this send has to render?", provenance included, so a capture's
  # own `§` neither renders nor blocks an unrelated action.
  def markers_active? : Bool
    !marker_regions.empty?
  end

  # True when the buffer holds a `§` that is being treated as literal capture bytes — the
  # only state the REQUEST border needs a chip for (a marker-free request renders exactly
  # as before).
  def literal_markers? : Bool
    !@field_list_mode && !markers_live? && marker_bytes?
  end

  # Whether the buffer holds a `§` at all, live or not. Every frame and every edit asks, so it
  # is kept per editor revision and read line by line: `@editor.text` joins the whole request.
  private def marker_bytes? : Bool
    if @editor.edits != @marker_bytes_rev
      @marker_bytes_rev = @editor.edits
      @marker_bytes = @editor.each_line.any? { |line| Fuzz::Template.marker_bytes_in?(line.to_slice) }
    end
    @marker_bytes
  end

  # What each edit that changed `@markers_declared` replaced: the text it started from (hashed,
  # since a request can be megabytes) and whether the `§` were markers there. Newest last. The
  # editor's undo knows only the text, so without this an undo left a capture's own `§` live in a
  # buffer that looks untouched, and one over a restored send left the operator's markers inert.
  # Marking, a Past sends… restore and a followed redirect make such an edit.
  @marker_undo = [] of {UInt64, Bool}
  # The same for redo: what each undone edit had made.
  @marker_redo = [] of {UInt64, Bool}

  # `before` is the text the declaring edit started from.
  private def declare_markers(before : String = @editor.text) : Nil
    declare_markers_as(true, before)
  end

  # Make the `§` in the buffer markers, or data, as part of the edit that started from `before`.
  private def declare_markers_as(live : Bool, before : String) : Nil
    return if @markers_declared == live
    @markers_declared = live
    if @evidence # a draft's markers are live either way
      @marker_undo << {before.hash, !live}
      @marker_undo.shift if @marker_undo.size > RETARGET_UNDO_CAP
      @marker_redo.clear
    end
    invalidate_marker_caches
  end

  # The text an undo or redo in the request pane is about to leave, hashed, or nil when no edit it
  # could step over changed what the `§` are. The DECODED pane's own steps never do.
  private def markers_left(ed : TextArea, redo : Bool) : UInt64?
    return nil unless ed.same?(@editor)
    @marker_redo.clear unless ed.redoable?
    @editor.text.hash unless (redo ? @marker_redo : @marker_undo).empty?
  end

  # After an undo or a redo took the text away from the one hashing to `left`.
  private def markers_stepped(left : UInt64, redo : Bool) : Nil
    from, to = redo ? {@marker_redo, @marker_undo} : {@marker_undo, @marker_redo}
    text = @editor.text.hash
    at = from.rindex { |r| r[0] == text && r[1] != @markers_declared } || return
    _, live = from[at]
    from.truncate(0, at)
    to << {left, !live}
    @markers_declared = live
    invalidate_marker_caches
  end

  # Put `text`, a request this tab sent, in the editor as one undoable edit, its `§` read as that
  # send read them: a capture's own stay data, the operator's markers stay markers.
  private def replace_with_sent(text : String, markers : Bool) : Nil
    before = @evidence && markers != @markers_declared ? @editor.text : nil
    @editor.replace_all(text, 0)
    declare_markers_as(markers, before) if before
  end

  # The editor's undo history is gone, so no recorded edit can be stepped over again.
  private def forget_marker_steps : Nil
    @marker_undo.clear
    @marker_redo.clear
  end

  # The command steps in `expanded`, the marked bytes a send renders, that may have come with the
  # capture. Marking anything makes every `§` in the buffer live, and a page can write
  # `§x¦exec:…§`, so such a step waits until the operator saves it in the chain editor.
  #
  # Asked of the `¦`, which no chain is without, and not of the chain's text: converting the body
  # decodes, joins and re-escapes that text (`CapturedText`).
  private def captured_commands(expanded : Bytes) : Array(String)
    seed = captured_seed
    return [] of String unless seed && CapturedText.spells?(seed.to_slice, Fuzz::Template::CHAIN_SEP)
    positions = Fuzz::Template.parse(String.new(expanded)).positions
    Fuzz::Template.command_chains(positions, Decoder.shared_registry).reject { |c| @own_chains.includes?(c) }
  end

  # The same refusal for a tool that takes this buffer as its template (Send to Fuzzer).
  def captured_command_refusal : String?
    return nil if marker_regions.empty?
    captured_command_refusal(marked_editor_bytes)
  end

  private def captured_command_refusal(expanded : Bytes) : String?
    return nil unless chain = captured_commands(expanded).first?
    step = SeededSession.clip(Fuzz::Template.command_step(chain), 32)
    "#{step} may be the capture's own — {space:repeater.attach-chain} on its marker, then Enter, allows it"
  end

  # Re-derive provenance for a REOPENED evidence tab from the flow it was seeded off.
  #
  # `restore`/`apply_peer_request` land undeclared because the repeater row says nothing
  # about which `§` in its text the operator typed. That is true of the ROW — and it made a
  # tab the operator had marked by hand come back with its own markers inert, `^T:MARK` on
  # the border, and a `^R` that would put `§…§` on the wire as literal bytes. The operator
  # marked it; gori just forgot between two runs.
  #
  # But the row is not the only evidence. The CAPTURE is still in the store, and it answers
  # the question directly: a `§` that is in this buffer and was NOT in the origin's bytes can
  # only have been typed here. So:
  #
  #   * capture had NO `§` → every `§` in the buffer is the operator's → declare.
  #   * capture HAD a `§` → gori genuinely cannot tell one from the other, so the markers
  #     stay inert and the border chip says so. That is the case `markers_live?` exists for,
  #     and it keeps its guard.
  #   * no capture to read (flow deleted, seed lost) → inert, for the same reason.
  #
  # Idempotent, and never UNdeclares: the operator's own act outranks a re-derivation.
  #
  # Head AND body, because a `§` in either is one gori cannot attribute — and the seed read
  # the same stored bytes this reads, truncation included, so the two sides are comparable
  # even for a capture whose body was cut at the cap.
  def adopt_capture_markers(capture_head : Bytes?, capture_body : Bytes?) : Nil
    return if !@evidence || @markers_declared
    return unless capture_head
    return if Fuzz::Template.marker_bytes_in?(capture_head)
    return if (b = capture_body) && Fuzz::Template.marker_bytes_in?(b)
    return unless marker_bytes?
    @markers_declared = true # no edit declared them, so there is none to undo back to
    invalidate_marker_caches
  end

  # The caches key on `@editor.edits`, which a pure state flip does not bump.
  private def invalidate_marker_caches : Nil
    @marker_regions_rev = -1
    @marker_spans_rev = -1
    @chain_rev = -1
  end

  # Named in the status line when declaring adopts `§` the capture brought with it: those
  # bytes stop being data on the very next send, and that is not something to discover from
  # a 4-byte-shorter request.
  private def adopted_literals_note : String
    literal_markers? ? " — the capture's own § are markers now (^Z undoes)" : ""
  end

  private def literal_marker_hint : String
    "§ here is captured data, not a marker — Insert marker marks at the cursor (the capture's § become markers too)"
  end

  # Insert an OAST payload URL at the caret (cross-tab "Insert OAST payload"), in the sub-pane
  # that holds it. False when the request pane has no text caret: unfocused, or showing hex bytes
  # or the gRPC FIELDS form, which both stand in front of an editor the operator cannot see.
  def insert_oast_payload(url : String) : Bool
    return false unless @focus == :request && !request_hex? && !@grpc_fields
    req_editor.insert_string(url)
    req_editor.set_preedit("")
    mark_req_edit
    true
  end

  private def markable? : Bool
    @focus == :request && !request_hex? && !@field_list_mode
  end

  private def mark_hint : String
    return "§…§ markers do not apply — a field list goes out as written" if @field_list_mode
    return "marking isn't available in hex edit" if request_hex?
    "marking works on the REQUEST pane — ↹ to it"
  end

  # --- marker structure guards (delimiter delete / nesting) --------------------
  # When a backspace here would delete a §/¦ that structures a closed marker, the {a, b}
  # span of that marker (fed to the strip-confirm) — else nil. Only in the plain-HTTP
  # request envelope, where §…§ markers render + conceal.
  def marker_break_on_backspace : {Int32, Int32}?
    return nil if !req_marker_editable? || marker_spans.empty?
    Fuzz::Template.structural_marker_at(@editor.text, @editor.cursor_offset - 1, marker_spans)
  end

  # Same, for a forward-delete (the char UNDER the caret).
  def marker_break_on_delete : {Int32, Int32}?
    return nil if !req_marker_editable? || marker_spans.empty?
    Fuzz::Template.structural_marker_at(@editor.text, @editor.cursor_offset, marker_spans)
  end

  # 1-based ordinal of the closed marker at `span` — for the confirm copy ("marker §N").
  def marker_ordinal(span : {Int32, Int32}) : Int32
    (marker_spans.index(span) || 0) + 1
  end

  # Confirmed strip: drop the whole marker at `span`, keeping only its raw value; caret to
  # the freed value's end. One undoable edit, so prior edits stay undoable. Dirties the tab.
  def strip_marker_span(span : {Int32, Int32}) : Nil
    return unless @focus == :request
    new_text, caret = Fuzz::Template.strip_marker(@editor.text, span)
    # LF projection in, terminators back on — see the marking-helpers note above; the
    # `replace_all` variant so this stays ONE undoable edit and the caret survives.
    @editor.replace_all_keeping_eols(new_text, caret)
    mark_req_edit
  end

  # "§N" label for the marker under the cursor (1-based), or "§" when not in one.
  private def marker_label : String
    cur = @editor.cursor_offset
    idx = marker_spans.index { |(a, b)| a <= cur && cur <= b }
    idx ? "§#{idx + 1}" : "§"
  end

  # §…§ char-offset spans for the current request buffer, cached on the editor revision —
  # marker_label + the CHAIN title both read it, so an unchanged buffer joins/scans once.
  # The request editor is the plain-HTTP envelope where §…§ markers render + conceal —
  # the only place the delimiter-delete / nesting guards apply. Hex, gRPC, WS and the
  # decoded split pane all have their own byte semantics and CLEAR concealment, so a §
  # there is literal payload, not a marker.
  private def req_marker_editable? : Bool
    @focus == :request && !request_hex? && !@grpc_mode && !ws_mode? &&
      !@field_list_mode && @decode_kind.nil? && req_editor.same?(@editor)
  end

  private def marker_spans : Array({Int32, Int32})
    regions = marker_regions
    return NO_SPANS if regions.empty?
    if @editor.edits != @marker_spans_rev
      @marker_spans_rev = @editor.edits
      @marker_spans_cache = regions.map { |(open, _, close)| {open, close + 1} }
    end
    @marker_spans_cache
  end

  # The chain (`¦…`) of the marker under the cursor, or nil (not in a marker) / "" (marker,
  # no chain). Cached on {editor revision, cursor} so a stationary cursor doesn't re-join +
  # re-scan the whole buffer every render frame the CHAIN pane is visible.
  private def chain_under_cursor : String?
    return nil if marker_regions.empty? # nor over evidence: a captured `¦` isn't a chain
    cur = @editor.cursor_offset
    if @editor.edits != @chain_rev || cur != @chain_cursor
      @chain_rev = @editor.edits
      @chain_cursor = cur
      @chain_cache = Fuzz::Template.chain_at(@editor.text, cur, marker_spans)
    end
    @chain_cache
  end

  # §…§ marker tinting: colour each marker in the request editor — the value in the
  # position hue, the ¦chain segment over-painted dimmer. Always on (like the Fuzzer):
  # a marker-free request yields no regions, so this is a no-op paint then.
  private def update_request_marker_tint : Nil
    bg = [] of {Int32, Int32, Color}
    conceal = [] of {Int32, Int32}
    marker_regions.each_with_index do |region, i|
      a, sep, close = region
      bg << {a, close + 1, Theme.marker_bg(i)} # band spans the whole marker; the conceal-aware paint skips hidden cells
      conceal << {sep, close} if sep < close   # hide the ¦chain inline (kept in the buffer → tooltip + ^Q overlay)
    end
    @editor.bg_regions = bg
    @editor.conceal_spans = conceal
    # A marker WITHOUT a chain gets the tooltip too (`""` → "no chain yet · ^Q edit"). The
    # chain pane is reachable by exactly one key that appears nowhere on this pane, so the
    # state with no chain — the one where the operator has nothing on screen to work from —
    # was the state that said nothing at all, while a marker that already had one explained
    # itself. nil (caret outside every marker) still draws nothing.
    chain = chain_under_cursor
    @editor.chain_peek_text = chain
    @editor.chain_peek_hint = ChainPeek.hints(@menu_registry, fuzzer: false, typing: request_insert?) if chain
  end

  # {open, sep, close} marker regions cached on the editor revision — update_request_marker_tint
  # (and request_bytes / chain_split_visible?) read it every render, and `marker_spans` is
  # derived from it.
  #
  # Empty while the markers are INERT (see `markers_live?`), which is the one place that
  # decision has to live: every consumer — the send (`request_bytes`), the Content-Length
  # reflection, the tint/conceal paint, `minimize_refusal`, the editor's delimiter guards —
  # reads it, and they must not be able to disagree about whether a `§` in this buffer is
  # syntax or data.
  private def marker_regions : Array({Int32, Int32, Int32})
    return NO_REGIONS unless markers_live? && marker_bytes?
    if @editor.edits != @marker_regions_rev
      @marker_regions_rev = @editor.edits
      @marker_regions_cache = Fuzz::Template.marker_regions(@editor.text)
    end
    @marker_regions_cache
  end

  NO_REGIONS = [] of {Int32, Int32, Int32}
  NO_SPANS   = [] of {Int32, Int32}
end
