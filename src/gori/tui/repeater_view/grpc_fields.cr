# The FIELDS editor over a unary gRPC request payload (#828): pick a schema-known field,
# type a value, and the message is re-encoded around it with every other byte copied through.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
#
# ## Why this is a FORM and not the tree
#
# `ProtobufTree` is a report: it lists every reading a payload fits and every note the lens
# has about it, on as many rows as that takes. This is a form — one row per field OCCURRENCE,
# each one either editable or carrying the reason it is not — because a row here has to map
# to a byte span the encoder can replace, and a note has no span.
#
# ## P7 holds: the schema is the lens, the bytes stay the truth
#
#   * Available only when a descriptor set resolves the rpc being SENT. With none loaded the
#     gRPC tab is exactly what it was — head as text, `^X` for the payload's bytes.
#   * A field number the message does not declare is listed, not hidden, and is not editable:
#     there is nothing to type it as. Same for a field whose wire type the schema contradicts
#     — the row names the disagreement, and `^X` is still the way to change those octets.
#   * Every byte outside the edited field is COPIED (`Protobuf::Encoder.replace`), so an edit
#     cannot quietly normalize an undeclared field, a group, or a truncated tail.
#   * `^X` remains reachable and remains the way to send something the schema calls impossible.
class Gori::Tui::RepeaterView
  # One row of the field list. `seed` nil means read-only — it is BOTH the current value in
  # the syntax the editor takes back and the flag that says a value can be typed here, so the
  # two can never disagree.
  record GrpcFieldRow,
    path : Array(Int32),
    label : String, # "  4  profile  Profile" — number/name/type, padded, indented by depth
    value : String, # the value column, as the tree would draw it
    seed : String? = nil,
    note : String? = nil,
    packed : Bool = false,
    defn : Protobuf::Schema::FieldDef? = nil do
    def editable? : Bool
      !seed.nil? && !defn.nil?
    end
  end

  # Rows the form draws before it stops. A form is navigated with a caret, so this is a much
  # smaller budget than `ProtobufTree::MAX_LINES` — past a few hundred rows the payload wants
  # the tree and the hex editor, not a value field.
  GRPC_FIELD_MAX_ROWS = 300

  # Nesting the form descends. One level past the pane's own draw ceiling would only produce
  # rows nothing can show.
  GRPC_FIELD_MAX_DEPTH = 8

  # Column caps, the same two `ProtobufTree` uses — a `google.protobuf.FieldMask` field must
  # not push the value column off a half-width pane.
  GRPC_FIELD_NAME_COL = 20
  GRPC_FIELD_TYPE_COL = 18

  # Characters a value field is willing to be seeded with.
  #
  # `Encoder.seed` answers the ROUND-TRIP question — "does this text re-encode to exactly
  # these bytes?" — and for a `bytes` field its hex always does, however long. But a gRPC
  # `bytes` field routinely carries an image, a nested serialized message or a signed blob,
  # and hex is three characters per octet: a 256 KiB payload seeds 786,431 characters into a
  # ONE-LINE editor that re-slices the whole string on every keystroke and repaints it every
  # frame. The same is true of a `string` field holding a document.
  #
  # So this is the third reading with no one-line form, beside a packed run past
  # `Lens::PACKED_MAX` and a string carrying control bytes: read-only, with the reason on the
  # row and `^X` beside it. The cap lives HERE and not in `Encoder.seed`, because the
  # Fuzzer's `--field` positions seed from the same call and a payload REPLACES the seed
  # there — a large field is a perfectly good position, it is this editor that cannot hold it.
  GRPC_FIELD_MAX_SEED = 4096

  getter? grpc_fields : Bool

  # Whether a value is being TYPED (as opposed to the list being navigated). The two take
  # different keys, so the controller asks this rather than inferring it.
  def grpc_fields_editing? : Bool
    !@grpc_field_input.nil?
  end

  # The `.proto` binding for the request this tab would SEND — read off the request line as
  # it stands, because retargeting the call is how an operator points it at another rpc, and
  # the fields under the old one would be the wrong names for the new one.
  def grpc_field_binding : Protobuf::Schemas::Binding?
    return nil unless @grpc_mode
    Protobuf::Schemas.resolve(grpc_method_target, request: true)
  end

  # Whether the FIELDS form has anything to show. Unary only (same reason `^X` is: a 0- or
  # multi-message body has no single payload to edit), and schema-only.
  #
  # A compressed payload (the frame's `0x01` flag) is a protobuf message only once
  # `grpc_plain_payload` has inflated it under the codec it is in (#1629). One that
  # does not inflate — an unknown codec, a corrupt stream, a bomb — gets no form, the carve-out
  # `ProtobufTree.decode?` makes for every other gRPC surface: running `Protobuf.decode` over a
  # deflate stream lists whatever the compressed bytes happen to parse as, under the `.proto`'s
  # field NAMES.
  def grpc_fields_available? : Bool
    @grpc_mode && @grpc_reframable && grpc_plain_payload.is_a?(Bytes) && !grpc_field_binding.nil?
  end

  # `@grpc_payload` as protobuf: the payload itself, or a compressed one inflated (#1629) — a
  # String says why it is not. Cached because the FIELDS badge asks on every frame; every
  # writer of `@grpc_payload` calls `invalidate_grpc_fields`, which drops it.
  private def grpc_plain_payload : Bytes | String
    return @grpc_payload unless @grpc_compressed
    @grpc_plain ||= Proxy::H2::Grpc.inflate(@grpc_encoding, @grpc_payload)
  end

  # The `grpc-encoding` the head in the editor declares NOW — what an edited compressed
  # payload is re-compressed with, so the frame goes out in the codec the request names.
  private def grpc_head_encoding : String?
    Proxy::H2::Grpc.encoding(@editor.wire_text.to_slice)
  end

  # `␣Pf` / `repeater.toggle-grpc-fields`. Returns the new state; the controller owns the
  # refusal sentences, because "no descriptor set" and "not a unary call" are different
  # problems with different fixes and the view cannot phrase either better than it can.
  def toggle_grpc_fields : Bool
    # `exit_grpc_fields`, not a bare `@grpc_fields = false`: the badge click reaches this with
    # a value field open, and leaving `@grpc_field_input` set with the form gone left
    # `grpc_fields_editing?` true — which locks the tab against a cross-session reconcile
    # forever, prints the value-field footer over a pane that has none, and routes IME
    # composition into a buffer nothing can see.
    if @grpc_fields
      exit_grpc_fields
      return false
    end
    return false unless grpc_fields_available?
    # Hex and FIELDS are two editors over the SAME bytes; leaving hex first commits its
    # buffer into `@grpc_payload`, which is what the form then reads.
    exit_request_hex if @req_hex_edit
    exit_request_insert! # the head editor is off screen; leaving it in INS strands the caret
    @grpc_fields = true
    @grpc_field_error = nil
    @grpc_field_input = nil
    invalidate_grpc_fields
    true
  end

  # Drop the FIELDS mode outright — what `load_grpc` and a tab restore need, and what `esc`
  # does. Separate from the toggle so a caller cannot accidentally turn it ON.
  def exit_grpc_fields : Nil
    @grpc_fields = false
    close_grpc_field_input
  end

  # The rows, rebuilt when the payload, the target rpc, or the loaded schema has moved.
  # Cached because a render pass asks for them on every frame and building one walks the
  # message through the lens.
  def grpc_field_rows : Array(GrpcFieldRow)
    key = "#{@grpc_payload_rev}|#{Protobuf::Schemas.revision}|#{grpc_method_target}"
    if @grpc_field_key != key
      @grpc_field_key = key
      @grpc_field_rows = build_grpc_field_rows
      @grpc_field_sel = @grpc_field_sel.clamp(0, {@grpc_field_rows.size - 1, 0}.max)
    end
    @grpc_field_rows
  end

  # Force the next `grpc_field_rows` to rebuild. THE entry point for it — every writer of
  # `@grpc_payload` calls this (`load_grpc`, `exit_request_hex`, `grpc_field_apply`) rather
  # than inlining the pair, so the next one to be added has one example and not three.
  protected def invalidate_grpc_fields : Nil
    @grpc_plain = nil
    @grpc_payload_rev += 1
    @grpc_field_key = nil
  end

  def grpc_field_selected : GrpcFieldRow?
    rows = grpc_field_rows
    rows[@grpc_field_sel]?
  end

  def grpc_field_move(delta : Int32) : Nil
    rows = grpc_field_rows
    return if rows.empty?
    @grpc_field_sel = (@grpc_field_sel + delta).clamp(0, rows.size - 1)
    @grpc_field_error = nil
  end

  # Open the value field on the selected row. Returns the reason it could not open, or nil
  # on success — every refusal here names what the row IS, because "this field cannot be
  # typed" is only useful next to why.
  def grpc_field_begin : String?
    row = grpc_field_selected || return "no fields to edit"
    seed = row.seed
    return row.note || "this field has no typed value — use hex edit for its bytes" unless seed
    # SNAPSHOT the row and the schema the operator is typing against. `grpc_field_rows`
    # rebuilds whenever the payload, the target rpc or `Schemas.revision` moves, and
    # `@grpc_field_sel` is only CLAMPED across a rebuild, never re-matched — so re-resolving
    # the row at apply time meant a descriptor set loaded mid-edit could land the typed value
    # on a different field, under a success toast. The value goes back where it came from.
    @grpc_field_row = row
    @grpc_field_schema = grpc_field_binding.try(&.schema)
    @grpc_field_input = seed
    @grpc_field_caret = seed.size
    @grpc_field_pre = ""
    @grpc_field_error = nil
    nil
  end

  def grpc_field_cancel : Nil
    close_grpc_field_input
  end

  # Everything the open value field owns, dropped together — so no caller can retire half of
  # it (see `toggle_grpc_fields`).
  private def close_grpc_field_input : Nil
    @grpc_field_input = nil
    @grpc_field_row = nil
    @grpc_field_schema = nil
    @grpc_field_pre = ""
    @grpc_field_error = nil
  end

  # Re-encode the selected field from the typed text and splice it into the payload.
  # Returns an error sentence (left on screen, input kept so the text can be corrected) or
  # nil on success.
  def grpc_field_apply : String?
    text = @grpc_field_input || return refuse_grpc_field("no value is being edited")
    row = @grpc_field_row || return refuse_grpc_field("no field is open for editing")
    d = row.defn || return refuse_grpc_field("this field has no declaration to encode against")
    schema = @grpc_field_schema ||
             return refuse_grpc_field("the descriptor set for this rpc is no longer loaded")
    encoded = Protobuf::Encoder.encode(schema, d, text, packed: row.packed)
    return refuse_grpc_field(encoded) if encoded.is_a?(String)
    rebuilt = grpc_field_splice(row.path, encoded)
    return refuse_grpc_field(rebuilt) if rebuilt.is_a?(String)
    # Only NOW is anything mutated — a refusal above leaves the payload exactly as captured.
    # And an untouched value mutates nothing either (P7), the same `text == seed` skip the
    # Fuzzer's field positions make: text is not a faithful spelling of every wire form — a
    # padded tag or length, a 5-byte negative int32, a bool of 2, a NaN's payload bits — so
    # splicing the re-encoded seed normalised bytes the operator never edited. It is checked
    # AFTER the splice so a payload that changed under the editor is still refused.
    unless text == row.seed
      @grpc_payload = rebuilt
      note_grpc_recompressed
      @dirty = true
    end
    close_grpc_field_input
    invalidate_grpc_fields
    # `@grpc_lines_cache` is deliberately NOT dropped — the same rule `toggle_grpc_reframe`
    # and `exit_request_hex` keep. Those rows describe the send that produced the result on
    # screen, and rebuilding them now would re-label a PAST send with the byte count of a
    # payload it never carried. `apply` rebuilds them per send.
    nil
  end

  # `encoded` spliced into the payload as protobuf, and — for a compressed frame — the result
  # re-compressed with the head's CURRENT codec, so it goes back out behind the same flag in
  # the encoding the request declares (#1629). A String is the refusal.
  private def grpc_field_splice(path : Array(Int32), encoded : Bytes) : Bytes | String
    plain = grpc_plain_payload
    return plain if plain.is_a?(String)
    rebuilt = Protobuf::Encoder.replace(plain, path, encoded)
    return rebuilt if rebuilt.is_a?(String) || !@grpc_compressed
    enc = grpc_head_encoding
    Proxy::H2::Grpc.compress(enc, rebuilt) || "gori cannot re-compress with grpc-encoding #{enc.inspect}"
  end

  # --- whole-message edits: JSON and add-field (#1632) ------------------------

  # Get the payload ready for an edit of the WHOLE message, or say why there is none. Commits
  # a hex buffer first — hex and these editors work on the same bytes — and closes an open
  # FIELDS value, whose snapshot the edit would outdate. `schema`: the JSON edit needs a
  # descriptor set; adding a field by number does not.
  def grpc_edit_begin(*, schema : Bool) : String?
    return "not a gRPC tab — the message editors apply to an application/grpc request" unless @grpc_mode
    unless @grpc_reframable
      return "this call has #{@grpc_msg_count} messages — the message editors need a single-message (unary) body"
    end
    exit_request_hex if @req_hex_edit
    close_grpc_field_input
    plain = grpc_plain_payload
    return "the compressed payload did not inflate: #{plain}" if plain.is_a?(String)
    if schema && grpc_field_binding.nil?
      return "no .proto for #{grpc_method_target} — #{Protobuf::Schemas.status} · Project → Proto schema"
    end
    nil
  end

  # The message as proto3 JSON (`Protobuf::Edit.to_json`) — or the draft a refused apply left.
  # Call after `grpc_edit_begin(schema: true)` answered nil.
  def grpc_json_text : String?
    b = grpc_field_binding || return
    @grpc_json_binding = b
    draft = @grpc_json_draft
    return draft if draft && @grpc_json_rev == @grpc_payload_rev
    @grpc_json_rev = @grpc_payload_rev
    Protobuf::Edit.to_json(grpc_plain_payload.as(Bytes), b.schema, b.type)
  end

  # Apply edited JSON: re-encoded into the payload (every field it left as it was keeps the
  # capture's own octets), re-compressed and reframed on send. The refusal sentence, or nil.
  def grpc_json_apply(text : String) : String?
    b = @grpc_json_binding || return "no JSON edit is open"
    if @grpc_json_rev != @grpc_payload_rev
      return "the message changed while the editor was open — reopen the JSON edit"
    end
    plain = grpc_plain_payload
    return "the compressed payload did not inflate: #{plain}" if plain.is_a?(String)
    edited = Protobuf::Edit.from_json(plain, b.schema, b.type, text)
    # `store_grpc_plain` can refuse too (a codec gori cannot write), and the text survives that.
    err = edited.is_a?(String) ? edited : (edited == plain ? nil : store_grpc_plain(edited))
    if err
      @grpc_json_draft = text
      return "JSON edit refused: #{err} — reopen it to fix (your text is kept)"
    end
    @grpc_json_draft = nil
  end

  # Set or ADD one field from a `path=value` spec, or remove one with `-path` — the same
  # `Protobuf::Edit.set` that `gori run repeater send --grpc-field` and MCP `grpc_fields` call.
  # Names resolve through the loaded `.proto` when there is one; numbers always do. The refusal
  # sentence, or nil.
  def grpc_add_field(spec : String) : String?
    plain = grpc_plain_payload
    return "the compressed payload did not inflate: #{plain}" if plain.is_a?(String)
    b = grpc_field_binding
    edited = Protobuf::Edit.set(plain, b.try(&.schema), b.try(&.type), spec)
    return edited if edited.is_a?(String)
    edited == plain ? nil : store_grpc_plain(edited)
  end

  # An edited PLAIN message becomes the payload — re-compressed with the head's codec when the
  # frame is compressed (#1629).
  private def store_grpc_plain(plain : Bytes) : String?
    if @grpc_compressed
      enc = grpc_head_encoding
      plain = Proxy::H2::Grpc.compress(enc, plain) || return "gori cannot re-compress with grpc-encoding #{enc.inspect}"
    end
    @grpc_payload = plain
    note_grpc_recompressed
    @dirty = true
    invalidate_grpc_fields
    nil
  end

  # A spliced compressed payload is now in the head's codec, and the transcript says it was
  # re-compressed.
  private def note_grpc_recompressed : Nil
    return unless @grpc_compressed
    @grpc_recompressed = true
    @grpc_encoding = grpc_head_encoding
  end

  # Every refusal `grpc_field_apply` can make, recorded so the PANE shows it and returned so
  # the toast does too. The payload is untouched on this path — a refusal must leave the
  # capture exactly as it was, and the typed text stays in the field to be corrected.
  private def refuse_grpc_field(message : String) : String
    @grpc_field_error = message
  end

  # The value field's own keys while it is open. Returns false for the keys the CONTROLLER
  # owns (enter/esc), the same split `ChainPane#handle_key` uses.
  def grpc_field_input_key(ev : Termisu::Event::Key) : Bool
    return false unless value = @grpc_field_input
    key = ev.key
    case
    when key.enter?, key.escape?
      false
    when key.left?
      @grpc_field_caret = {@grpc_field_caret - 1, 0}.max
      true
    when key.right?
      @grpc_field_caret = {@grpc_field_caret + 1, value.size}.min
      true
    when key.home?
      @grpc_field_caret = 0
      true
    when key.end?
      @grpc_field_caret = value.size
      true
    when key.backspace?
      if @grpc_field_caret > 0
        @grpc_field_input = value[0, @grpc_field_caret - 1] + value[@grpc_field_caret..]
        @grpc_field_caret -= 1
      end
      edited_grpc_field_value
    when key.delete?
      @grpc_field_input = value[0, @grpc_field_caret] + value[({@grpc_field_caret + 1, value.size}.min)..]
      edited_grpc_field_value
    else
      return true unless c = LineEdit.typed_char(ev) # refuses Tab ('\t') and raw C0 too
      @grpc_field_input = value[0, @grpc_field_caret] + c.to_s + value[@grpc_field_caret..]
      @grpc_field_caret += 1
      edited_grpc_field_value
    end
  end

  # A keystroke that CHANGED the text drops the standing refusal: it describes a value that
  # is no longer in the field, and a stale error under a corrected value reads as a second
  # rejection of the correction.
  private def edited_grpc_field_value : Bool
    @grpc_field_pre = ""
    @grpc_field_error = nil
    true
  end

  def grpc_field_set_preedit(text : String) : Nil
    @grpc_field_pre = text if @grpc_field_input
  end

  # --- building the rows ----------------------------------------------------

  # A row before its columns are measured. Mutable-free and local: the widths are read off
  # the WHOLE list so a nested field's name lines up under its parent's, which is what makes
  # the form scannable, and that needs two passes.
  private record GrpcFieldDraft,
    path : Array(Int32),
    depth : Int32,
    number : UInt32,
    name : String,
    type : String,
    value : String,
    seed : String? = nil,
    note : String? = nil,
    packed : Bool = false,
    defn : Protobuf::Schema::FieldDef? = nil,
    # A row that is not a field at all: a cut, or the decoder saying it stopped. It skips the
    # number/name/type columns and carries its sentence as the whole label. Every cut this
    # form makes gets one, for the reason `ProtobufTree` gives each of its own: a silently
    # shortened list is a worse lie than a short one that says so.
    marker : String? = nil

  private def build_grpc_field_rows : Array(GrpcFieldRow)
    b = grpc_field_binding || return [] of GrpcFieldRow
    plain = grpc_plain_payload
    return [] of GrpcFieldRow if plain.is_a?(String)
    RepeaterView.grpc_form_rows(plain, b.schema, b.type)
  end

  # The walk itself, with no view state in it: one payload read through one message
  # declaration → the form's rows. Class-level so the row/path model can be exercised
  # against any message in a descriptor set, not only the ones an rpc's REQUEST side
  # happens to use.
  def self.grpc_form_rows(payload : Bytes, schema : Protobuf::Schema,
                          type : Protobuf::Schema::MessageType) : Array(GrpcFieldRow)
    draft = [] of GrpcFieldDraft
    collect_grpc_field_rows(draft, Protobuf.decode(payload), schema, type, [] of Int32, 0)
    format_grpc_field_rows(draft)
  end

  private def self.collect_grpc_field_rows(draft : Array(GrpcFieldDraft), msg : Protobuf::Message,
                                           schema : Protobuf::Schema,
                                           type : Protobuf::Schema::MessageType,
                                           path : Array(Int32), depth : Int32) : Nil
    msg.fields.each_with_index do |f, i|
      if draft.size >= GRPC_FIELD_MAX_ROWS
        draft << grpc_field_marker(path, depth,
          "… (form cut at #{GRPC_FIELD_MAX_ROWS} rows — the History tree and hex edit show the rest)")
        return
      end
      here = path + [i]
      r = Protobuf::Lens.read(schema, type, f)
      unless r
        # Undeclared. Listed — an undocumented field is often why someone is reading the wire
        # at all — and read-only, because there is no declaration to encode a typed value by.
        draft << GrpcFieldDraft.new(here, depth, f.number, ProtobufTree::UNKNOWN_NAME,
          f.wire_name, ProtobufTree.raw_summary(f),
          note: "the schema does not declare field #{f.number} — use hex edit for its bytes")
        next
      end
      d = r.defn
      if r.disagrees
        # The declaration and the octets say different things. The row names both sides and
        # stays read-only: re-encoding here would mean picking the schema over the bytes,
        # which is the guess this whole lens exists to avoid.
        draft << GrpcFieldDraft.new(here, depth, f.number, d.name, d.type_label,
          ProtobufTree.raw_summary(f), note: r.note)
        next
      end
      if nested = r.nested
        draft << GrpcFieldDraft.new(here, depth, f.number, d.name, d.type_label,
          "#{(f.bytes || Bytes.empty).size}b", note: "a message — edit the fields under it")
        if depth + 1 < GRPC_FIELD_MAX_DEPTH
          collect_grpc_field_rows(draft, f.message || Protobuf.decode(f.bytes || Bytes.empty),
            schema, nested, here, depth + 1)
        else
          draft << grpc_field_marker(here, depth + 1, "… (deeper than this form edits — use hex edit for its bytes)")
        end
        next
      end
      packed = f.wire.length_delimited? && d.repeated && d.type.packable?
      seed = Protobuf::Encoder.seed(d, f, r)
      note = r.note
      # See GRPC_FIELD_MAX_SEED: a faithful value that no one can type on one line.
      if (text = seed) && text.size > GRPC_FIELD_MAX_SEED
        cut = "#{text.size} characters — longer than the #{GRPC_FIELD_MAX_SEED} this one-line " \
              "field takes; use hex edit for its bytes"
        note = note ? "#{note}; #{cut}" : cut
        seed = nil
      end
      # A reading with no single-line form: a packed run longer than the lens lists (seeding
      # it would silently DROP the rest on apply), or a type with no text spelling. Read-only
      # with the reason on the row rather than an editor that loses bytes.
      note ||= "no single-line value for this field — use hex edit for its bytes" if seed.nil?
      draft << GrpcFieldDraft.new(here, depth, f.number, d.name, d.type_label,
        ProtobufTree.typed_value(f, r), seed: seed, note: note, packed: packed, defn: d)
    end
    # The decoder stopped mid-field: a truncated capture, a length that overran, an illegal
    # wire type. The rows above it are real; what is NOT real is the impression that they are
    # all of them. `Encoder.replace` copies the undecoded tail through on every splice, so the
    # bytes survive an edit — this row is what says they are there.
    unless msg.complete
      draft << grpc_field_marker(path, depth,
        "⚠ truncated — the rest of these bytes are not valid protobuf (hex edit shows them)")
    end
  end

  private def self.grpc_field_marker(path : Array(Int32), depth : Int32, text : String) : GrpcFieldDraft
    GrpcFieldDraft.new(path, depth, 0_u32, "", "", "", note: text, marker: text)
  end

  private def self.format_grpc_field_rows(draft : Array(GrpcFieldDraft)) : Array(GrpcFieldRow)
    numw = 1
    namew = 1
    typew = 1
    draft.each do |dr|
      next if dr.marker # a sentence, not a row of columns — it must not widen them
      numw = {numw, dr.number.to_s.size}.max
      namew = {namew, {Screen.draw_width_upto(dr.name, GRPC_FIELD_NAME_COL + 1), GRPC_FIELD_NAME_COL}.min}.max
      typew = {typew, {Screen.draw_width_upto(dr.type, GRPC_FIELD_TYPE_COL + 1), GRPC_FIELD_TYPE_COL}.min}.max
    end
    draft.map do |dr|
      label = if marker = dr.marker
                "#{"  " * dr.depth}#{marker}"
              else
                "#{"  " * dr.depth}#{dr.number.to_s.rjust(numw)}  " \
                "#{ProtobufTree.cut(dr.name, namew)}  #{ProtobufTree.cut(dr.type, typew)}"
              end
      GrpcFieldRow.new(dr.path, label, dr.value, dr.seed, dr.note, dr.packed, dr.defn)
    end
  end

  # --- rendering ------------------------------------------------------------

  # The form, inside the GRPC REQUEST card. The last row of the pane is the value field
  # while one is open, and the selected row's status otherwise — a form whose caret is on a
  # row that cannot be edited has to say so without the operator pressing anything.
  private def render_grpc_fields(screen : Screen, inner : Rect, focused : Bool) : Nil
    return if inner.w < 4 || inner.h < 2
    rows = grpc_field_rows
    # Two status rows when a refusal is on screen WITH the value field still open: the field
    # occupies the bottom row, and an error rendered into the same cell would be invisible
    # exactly when it matters — right after an apply the operator has to correct.
    status_h = @grpc_field_input && @grpc_field_error ? 2 : 1
    # …but never at the cost of the last field row. On a two-row pane the error line and the
    # list both landed on `inner.y`, one painted over the other; the value field is the row
    # that has to be there, so the error gives way and the toast carries it instead.
    status_h = 1 if inner.h - status_h < 1
    list_h = inner.h - status_h
    if rows.empty?
      screen.text(inner.x, inner.y, "(no fields in this message)", Theme.muted)
    else
      render_grpc_field_list(screen, Rect.new(inner.x, inner.y, inner.w, list_h), rows, focused)
    end
    render_grpc_field_status(screen, inner, status_h, focused)
  end

  # Row under `my`, from the same scroll offset the list was last drawn at. Out of range —
  # the status row, the padding below the last field — leaves the selection alone.
  def grpc_field_click(inner : Rect, my : Int32) : Nil
    i = @grpc_field_scroll + (my - inner.y)
    return unless 0 <= i < grpc_field_rows.size
    @grpc_field_sel = i
    @grpc_field_error = nil
  end

  private def render_grpc_field_list(screen : Screen, list : Rect,
                                     rows : Array(GrpcFieldRow), focused : Bool) : Nil
    @grpc_field_sel = @grpc_field_sel.clamp(0, rows.size - 1)
    @grpc_field_scroll = @grpc_field_scroll.clamp(0, {rows.size - list.h, 0}.max)
    @grpc_field_scroll = @grpc_field_sel if @grpc_field_sel < @grpc_field_scroll
    @grpc_field_scroll = @grpc_field_sel - list.h + 1 if @grpc_field_sel >= @grpc_field_scroll + list.h
    list.h.times do |k|
      row = rows[@grpc_field_scroll + k]? || break
      selected = @grpc_field_scroll + k == @grpc_field_sel && focused
      bg = selected ? Theme.accent_bg : Theme.bg
      fg = selected ? Theme.text_bright : (row.editable? ? Theme.text : Theme.muted)
      screen.fill(Rect.new(list.x, list.y + k, list.w, 1), bg) if selected
      screen.text(list.x, list.y + k, "#{row.label}  #{row.value}", fg, bg, width: list.w)
    end
    Frame.scroll_gauge(screen, list, rows.size, @grpc_field_scroll, focused) do |pos|
      @grpc_field_sel = pos.row
      @grpc_field_scroll = pos.top
    end
  end

  private def render_grpc_field_status(screen : Screen, inner : Rect, status_h : Int32,
                                       focused : Bool) : Nil
    y = inner.y + inner.h - 1
    row = grpc_field_selected
    if value = @grpc_field_input
      if (err = @grpc_field_error) && status_h > 1
        screen.text(inner.x, y - 1, "⚠ #{err}", Theme.red, Theme.bg, width: inner.w)
      end
      # The prompt names the field the SNAPSHOT opened, not whatever the caret sits on now —
      # `grpc_field_apply` encodes against the snapshot, and a label naming a different field
      # would be the one thing on screen disagreeing with where the value goes.
      prompt = "#{@grpc_field_row.try(&.defn.try(&.name)) || "value"} ▸ "
      # `screen.text` returns the x AFTER its last cell. Adding `prompt.size` instead measured
      # the prompt in CHARACTERS: a descriptor set gori was handed can carry a CJK field name,
      # two cells per char, and the value would then be painted over its own label.
      fx = screen.text(inner.x, y, prompt, Theme.accent, Theme.bg, width: inner.w)
      screen.input_line(fx, y, value, @grpc_field_caret, @grpc_field_pre,
        Theme.text_bright, Theme.bg, width: {inner.right - fx, 1}.max)
      return
    end
    if err = @grpc_field_error
      screen.text(inner.x, y, "⚠ #{err}", Theme.red, Theme.bg, width: inner.w)
      return
    end
    hint = if row.nil?
             ""
           elsif note = row.note
             "⚠ #{note}"
           elsif row.editable?
             back = "#{menu_chip("repeater.toggle-grpc-fields")} back to the head"
             # Said before the edit, not only after the send: the bytes will not match the
             # captured deflate stream (#1629).
             back = "#{back} · edits re-compress as #{grpc_head_encoding}" if @grpc_compressed
             focused ? "↵ edit this field · #{back}" : back
           else
             ""
           end
    screen.text(inner.x, y, hint, Theme.muted, Theme.bg, width: inner.w) unless hint.empty?
  end
end
