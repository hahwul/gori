# The FIELD LIST tab: the request as the exact HTTP/2 / HTTP/3 field list rather than an
# HTTP/1.1 text gori derives one from. The one editor holds the JSON document
# `gori run repeater h2 --fields` reads (`Repeater::FieldList`), so a CR, LF or NUL inside a
# field is typed as its JSON escape, and undo, paste and `^E` are the editor's own.
#
# Session-only, like a gRPC tab: the `repeaters` row stores an HTTP/1.1 request text, and a
# document saved there would be read back, fuzzed or exported as one (DESIGN.md §7, 2026-12-22).
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  getter? field_list_mode : Bool = false

  # The document parsed at editor revision `@field_list_rev`, or why it does not parse. Every
  # chip, filter row and send reads it, and an unchanged buffer is parsed once.
  @field_list_memo : (Repeater::FieldList | String)? = nil
  @field_list_rev : Int32 = -1

  # Fill this tab from `list`, taking the dial tuple of the tab it was opened from.
  def load_field_list(list : Repeater::FieldList, src : RepeaterView) : Nil
    @flow = nil
    @evidence = false
    @markers_declared = false
    @http3 = src.http3?
    @http2 = !@http3
    @target = src.target
    @tcx = @target.size
    @sni = src.@sni
    @scx = @sni.size
    @target_field = :url
    @tls_preset = src.tls_preset
    enter_field_list_mode
    @editor.set_text(list.to_document)
    @original_lines = [] of String
    fresh_panes(:request, diffable: false)
  end

  # What a field-list editor turns off: no `$NAME` resolves on this path, so none is offered or
  # peeked, and a Content-Length is a field like any other.
  private def enter_field_list_mode : Nil
    @field_list_mode = true
    @auto_content_length = false
    @editor.env_complete = false
    @editor.conceal_spans = [] of {Int32, Int32}
    @editor.bg_regions = [] of {Int32, Int32, Color}
    @editor.chain_peek_text = nil
  end

  # The list `^R` sends, or the sentence saying why the document is not one.
  def field_list : Repeater::FieldList | String
    memo = @field_list_memo
    return memo if memo && @field_list_rev == @editor.edits
    @field_list_rev = @editor.edits
    @field_list_memo = parse_field_list(@editor.wire_text)
  end

  private def parse_field_list(text : String) : Repeater::FieldList | String
    Repeater::FieldList.parse(text)
  rescue ex : Repeater::FieldList::Error
    ex.message || "not a field list"
  end

  # This tab's request as the field list `^R` would put on HTTP/2 or HTTP/3 today, or why there
  # is none. Resolved the way a send resolves it, because nothing resolves after this point.
  def field_list_seed : Repeater::FieldList | String
    if why = field_list_seed_refusal
      return why
    end
    scheme, host, port = parse_target
    return "invalid target — use scheme://host[:port]/path" if host.empty?
    fields, body = Repeater::H2Engine.parse_request(field_list_source(scheme, host), scheme, host, port)
    Repeater::FieldList.new(fields, body)
  rescue ex : Gori::Error
    ex.message || "this request has no field list"
  end

  # `request_bytes` with the send seam's half of the `$$` escape consumed: that pass is what turns
  # `$$BIND.X` into `$BIND.X`, and a field list never reaches it. Every name is withheld, so no
  # binding value is spent on a document. A capture's `$$` is the origin's, as at the seam.
  private def field_list_source(scheme : String, host : String) : Bytes
    wire = request_bytes
    return wire if @evidence
    Env.expand_bindings(wire, generation: Env::Generation.for_dial(host, scheme, @tls_preset),
      literal: Env.literal_keys(String.new(wire)))
  end

  private def field_list_seed_refusal : String?
    return "this tab is one already" if @field_list_mode
    return "hex mode active — leave it first" if request_hex?
    return "a WebSocket tab sends frames after its handshake — switch it to HTTP first" if ws_mode?
    return "not on a gRPC tab" if @grpc_mode
    return "request holds a %%% separator — open each request in its own tab" if group_document?(@editor.wire_lines)
    nil
  end

  # Why an action that reads the tab as HTTP/1.1 request text cannot run here, or nil. ONE
  # sentence for all of them: the document is not that text, and the projection of it would be a
  # different request with nothing on screen saying so.
  def field_list_refusal : String?
    "a field-list tab has no HTTP/1.1 request text" if @field_list_mode
  end

  # HTTP/2 ⇄ HTTP/3, the two transports a field list has.
  def toggle_field_list_transport : Nil
    @http3 = !@http3
    @http2 = !@http3
    @dirty = true
  end

  # "METHOD path" of request text `text` as this tab's kind reads it, for a chip or a Past sends
  # row; nil where this is not a field list or the document does not name them. On one line, a CR
  # or LF as its escape. For the screen only: see `mcp_summary`.
  def field_list_summary(text : String? = nil) : String?
    return nil unless @field_list_mode
    list = text ? parse_field_list(text) : field_list
    return nil if list.is_a?(String)
    "#{list.method} #{list.path}".scrub.inspect_unquoted.strip.presence
  end

  # `summary` and `label` for the UI state row. A field list's `:path` holds what its `$ENV` tokens
  # and `¦chains` resolved to, and no mask recognises an encoded value, so it is not published.
  def mcp_summary(max : Int32) : String
    @field_list_mode ? "field list" : summary(max)
  end

  def mcp_label(max : Int32) : String
    @field_list_mode && @name.try(&.strip).presence.nil? ? "field list" : label(max)
  end

  # The request in the MCP snapshot, which is stored in the project database. A field list is
  # only named there: an ordinary tab's text keeps its `$ENV` tokens, this document holds their
  # values, and the snapshot's redactor reads header lines rather than JSON pairs.
  private def write_mcp_request(j : JSON::Builder) : Nil
    @field_list_mode ? j.field("field_list_mode", true) : j.field("request", request_text)
  end
end
