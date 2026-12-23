# History (list + detail pane) — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # Toggle whitespace reveal (·→␍␊) in the req/res views — for smuggling tests.
  def toggle_reveal : Nil
    @reveal = !@reveal
    @toast = "whitespace: #{@reveal ? "on (·→␍␊)" : "off"}"
  end

  # Toggle pretty-print of req/res bodies (display only) — global like reveal, so a
  # single `p` flips both History detail and the Repeater response.
  def toggle_pretty : Nil
    @pretty = !@pretty
    @toast = "pretty bodies: #{@pretty ? "on" : "off"}"
    return unless @overlay.detail?
    view = history_controller.view
    view.pretty = @pretty # the per-frame push lands after this toast; the answer needs it now
    @toast = "pretty bodies: on — no pretty view for this body" if view.pretty_missing?
  end

  # --- History / detail ExecContext --- (delegated to HistoryController)
  def move_selection(delta : Int32) : Nil
    history_controller.move_selection(delta)
  end

  forward open_detail : Nil, to: history_controller

  # Pins the flow on screen for the rest of this event (`@detail_pin`, runner.cr): the verbs
  # that close the detail and then jump resolve their target AFTER this returns, when the
  # overlay is gone and the resolvers would answer with the marks instead.
  def close_detail : Nil
    @detail_pin = history_controller.view.detail_flow_id if @overlay.detail?
    history_controller.close_detail
  end

  # `⇧N`/`⇧P` in the drill-in — the next/previous flow, in place. `@detail_pin` is deliberately
  # NOT set: unlike `close_detail`, this stays in the detail, and the pin exists for verbs
  # that leave it and then resolve a target.
  def detail_step_item(delta : Int32) : Nil
    history_controller.detail_step_item(delta)
  end

  forward toggle_follow : Nil,
    back_to_live : Nil,
    selected_flow_id : Int64?,
    to: history_controller

  # --- multi-select marks (#442) ---
  def selected_flow_ids : Array(Int64)
    history_target_flow_ids
  end

  def history_awaiting_traffic? : Bool
    history_controller.view.project_empty?
  end

  forward marked_flow_count : Int32,
    history_mark_toggle : Nil,
    history_mark_all : Nil,
    history_mark_clear : Nil,
    to: history_controller

  def history_mark_extend(delta : Int32) : Nil
    history_controller.history_mark_extend(delta)
  end

  # The cursor copies a raw request; marks copy URLs, even with a single mark.
  def copy_selection : Nil
    ids = history_target_flow_ids
    return if !ids.empty? && history_hidden_marks_gate?("COPY", "Copy the URLs of") { copy_selection }
    if history_mark_menu_count > 0 && !history_cursor_pick?
      history_controller.copy_urls(ids)
    else
      history_controller.copy_selection(ids.first?)
    end
  end

  forward history_query : Nil, to: history_controller

  def history_sort(rank : Store::Rank?) : Nil
    history_controller.sort_history(rank)
  end

  def history_toggle_timing_column(kind : Symbol) : Nil
    history_controller.toggle_timing_column(kind)
  end

  # A flow id is an object selector, not a QL field (#1369). Keep the prompt separate from
  # History's `/` bar. Resolve the detail while the card is still open, then perform the
  # cross-tab hop from on_close: the generic modal dispatcher would otherwise erase :detail
  # after a successful commit. A refusal leaves the card open so the id can be corrected.
  def open_flow_goto : Nil
    prompt = NamePromptOverlay.new("GO TO FLOW", "Open a flow in this project", "",
      action: "open", noun: "flow id")
    opening = false
    prompt.on_commit = -> {
      id = prompt.name.to_i64?
      if !id || id <= 0
        prompt.error = "enter a positive integer"
        false
      elsif history_controller.view.open_detail_id(id, @session.store)
        opening = true
        true
      else
        prompt.error = "flow ID not found"
        false
      end
    }
    prompt.on_close = -> {
      if opening
        goto_tab(:history)
        @overlay = OverlayKind::Detail
      end
    }
    open_overlay(prompt)
  end

  # `v` — see runner/views.cr for the picker and the whole view-editing surface.
  def history_view_pick : Nil
    open_history_view_picker
  end

  # See runner/columns.cr for the list card, the per-column form and the store writes.
  def history_columns_edit : Nil
    open_history_columns
  end

  # See HistoryController#grpc_reflect — the target is the selected row's, so the verb has
  # nothing to prompt for, and the fetch runs off the UI fiber.
  def history_grpc_reflect : Nil
    history_controller.grpc_reflect
  end

  # See HistoryController#unpack_sourcemap — fetch the selected flow's source map and recover
  # the endpoints hidden in its original sources (#1932). Off the UI fiber.
  def history_unpack_sourcemap : Nil
    history_controller.unpack_sourcemap
  end

  def history_cache_deception : Nil
    return (@toast = "no flow selected") unless id = history_controller.selected_flow_id
    return (@toast = "flow no longer available") unless detail = @session.store.get_flow(id)
    cache_checks.deception(detail)
  end

  forward history_delete : Nil,
    history_clear : Nil,
    to: history_controller

  def scroll_detail(delta : Int32) : Nil
    # The two-level detail (HistoryController#handle_detail_body_key/strip_key) now owns
    # the ↑/↓ ladder — ↑-at-top-of-body ascends to the STRIP, ↑-on-strip closes to the
    # tab bar — so this ExecContext method (kept for the abstract def + the shadowed
    # detail.up/down verbs) is a plain delegate. PageUp/Down still route here via the
    # controller directly.
    history_controller.scroll_detail(delta)
  end

  forward detail_copy : Nil,
    toggle_detail_pane : Nil,
    to: history_controller

  def move_detail_pane(dir : Int32) : Nil
    history_controller.move_detail_pane(dir)
  end

  forward toggle_detail_hex : Nil, to: history_controller

  # Request beside response — a saved layout preference, so it outlives this session.
  def toggle_detail_split : Nil
    Settings.history_split_detail = !Settings.history_split_detail?
    saved = Settings.save
    state = Settings.history_split_detail? ? "on" : "off"
    # Turned on in a pane too narrow to split, nothing moves on screen and the toast alone
    # said "on". It is saved either way, so say what it is waiting for.
    if Settings.history_split_detail? && !history_controller.view.split_room?
      state += " — shows on a pane #{HistoryView::DETAIL_SPLIT_MIN_W} columns or wider"
    end
    @toast = saved ? "request beside response: #{state}" : "request beside response: #{state} — could not save to #{Settings.path}"
  end

  # What a response repeats from its request — one saved preference for both response panes.
  def toggle_reflected : Nil
    Settings.show_reflected = !Settings.show_reflected?
    saved = Settings.save
    state = Settings.show_reflected? ? "on" : "off"
    @toast = saved ? "reflected values: #{state}" : "reflected values: #{state} — could not save to #{Settings.path}"
  end

  def toggle_unicode_escapes : Nil
    history_controller.toggle_unicode_decoding
  end

  def detail_messages_pane? : Bool
    @overlay.detail? && history_controller.view.messages_pane?
  end

  forward toggle_ws_narrow : Nil, to: history_controller

  # --- Inject frame (#1630): the TUI's door to `Proxy::WS::Live.inject` ---------------------

  # The open drill-in's flow, while this process still relays its WebSocket (`HistoryView#ws_open`
  # asks `Proxy::WS::Live`, which holds only h1 relays): an h2 socket and a closed one are never
  # offered.
  def detail_ws_injectable? : Bool
    return false unless @overlay.detail?
    view = history_controller.view
    !!view.detail_flow_id.try { |id| view.ws_open.call(id) }
  end

  def detail_inject_frame : Nil
    return unless detail_ws_injectable? && (id = history_controller.view.detail_flow_id)
    ov = WsInjectOverlay.new(id)
    ov.on_commit = -> { inject_ws_frame(ov) }
    open_overlay(ov)
  end

  # Outcomes the inject fiber hands back, raised on the UI fiber (`drain_ws_inject_outcomes`).
  @ws_inject_outcomes = [] of {String, Symbol}

  # The drain's own call, gated the same way: Layer 2 on the socket's host inside
  # `Live.inject`, no Layer 1 up front (`Outbound.interactive`), one budget slot. Off the UI
  # fiber, since a data frame can wait up to 5 s for a message boundary. A payload that is
  # not hex keeps the card open (false), so a fix is an edit.
  private def inject_ws_frame(ov : WsInjectOverlay) : Bool
    unless payload = ov.payload
      status("inject: #{ov.hex_hint}", :error)
      return false
    end
    sink = @session.proxy.sink
    outbound = Outbound.interactive(@session.scope)
    out = @ws_inject_outcomes
    # Only a data frame waits for a boundary; a control frame goes in at once.
    wait = ov.opcode >= 0x8_u8 ? "injecting" : "waiting for a message boundary"
    status("inject: #{wait} on flow ##{ov.flow_id}…", :busy)
    spawn(name: "gori-ws-inject") do
      out << ov.inject(sink, outbound, payload)
    rescue ex
      out << {"inject failed: #{ex.message}", :error}
    end
    true
  end

  # Raise what the inject fiber reported. True when anything arrived (→ a frame).
  private def drain_ws_inject_outcomes : Bool
    return false if @ws_inject_outcomes.empty?
    @ws_inject_outcomes.each { |(msg, kind)| status(msg, kind) }
    @ws_inject_outcomes.clear
    true
  end
end
