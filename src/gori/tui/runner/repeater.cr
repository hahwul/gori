# Repeater workbench — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # --- Repeater ExecContext --- (delegated to RepeaterController; cross-tab mediators kept)
  # CROSS-TAB mediator: load History's selection into a new Repeater tab.
  # Batch-capable (#442): one sub-tab per marked flow, capped (BATCH_SUBTAB_CAP) since ⇧T
  # over a filtered list can mark up to a full page. Nothing is SENT here — a Repeater
  # session only fires on ^R — so the >1 case just confirms the sub-tab count.
  def repeater_selected : Nil
    ids = history_target_flow_ids
    return (@toast = "select a flow first") if ids.empty?
    return unless ids = batch_within_cap(ids, "Repeater")
    # Too many marks is refused BEFORE the hidden-marks card: its "all N" answer could only be
    # refused. Its cursor-row answer would pass, but that is one press of clearing the marks.
    return if history_hidden_marks_gate?("SEND TO REPEATER", "Open in Repeater") { repeater_selected }
    return repeater_controller.repeater_flow(ids.first) if ids.size == 1
    targets = ids
    # Already asked on the hidden-marks card, which named the same set.
    return repeater_open_flows(targets) if history_marks_picked?
    confirm("SEND TO REPEATER", "Open #{targets.size} flows as #{targets.size} Repeater sub-tabs?",
      confirm_label: "open", danger: false) do
      repeater_open_flows(targets)
    end
  end

  private def repeater_open_flows(targets : Array(Int64)) : Nil
    opened = 0
    targets.each do |id|
      next unless @session.store.flow_row(id) # a stale mark: skip, report in the summary
      repeater_controller.repeater_flow(id)
      opened += 1
    end
    @toast = batch_summary("opened", opened, targets.size)
  end

  forward repeater_new : Nil, to: repeater_controller

  def repeater_paste_curl : Nil
    open_curl_paste(:repeater)
  end

  forward repeater_send : Nil,
    repeater_stop : Nil,
    repeater_toggle_ws_session : Nil,
    repeater_toggle_ws_heartbeat : Nil,
    repeater_ws_send_binary : Nil,
    to: repeater_controller

  # `Host#open_repeater_send`: the action runs from `on_close`, once the card is gone, because
  # the timing mode opens a prompt of its own.
  def open_repeater_send(card : RepeaterSendCard, &action : RepeaterSendCard::Mode -> Nil) : Nil
    picked = nil.as(RepeaterSendCard::Mode?)
    card.on_commit = -> { picked = card.mode; true }
    card.on_close = -> { picked.try { |mode| action.call(mode) }; nil }
    open_overlay(card)
  end

  # `Host#prompt_timing_pairs`: how many A/B pairs a timing run sends (#1246).
  def prompt_timing_pairs(subject : String, &action : Int32 -> Nil) : Nil
    default_n = Gori::Repeater::Timing::Stats::DEFAULT_ITERATIONS
    max_n = Gori::Repeater::Timing::Stats::MAX_ITERATIONS
    np = NamePromptOverlay.new("TIMING ANALYSIS", subject, default_n.to_s, action: "run", noun: "pairs")
    np.on_commit = -> {
      action.call((np.name.to_i? || default_n).clamp(1, max_n))
      true
    }
    open_overlay(np)
  end

  # The request message as proto3 JSON in `$EDITOR` (#1632). A refused apply keeps its text
  # for the next open, and its sentence is the toast.
  def repeater_grpc_json_edit : Nil
    view = repeater_controller.current_view || return
    if why = view.grpc_edit_begin(schema: true)
      return @toast = "JSON edit: #{why}"
    end
    text = view.grpc_json_text || return
    run_external_editor(text, :json) { |t| view.grpc_json_apply(t) }
  end

  # One `path=value` set or added on the request message, or `-path` removed (#1632). The card
  # stays up on a refusal, with the spec in it to correct.
  def repeater_grpc_add_field : Nil
    view = repeater_controller.current_view || return
    if why = view.grpc_edit_begin(schema: false)
      return @toast = "add gRPC field: #{why}"
    end
    subject = if b = view.grpc_field_binding
                "#{b.type.full_name}: name=value (role=ROLE_ADMIN, profile.age=30), number:type=value, or -name to remove"
              else
                "no .proto loaded — number:type=value (-number removes), type #{Gori::Protobuf::Edit::TYPE_HINT}"
              end
    np = NamePromptOverlay.new("ADD gRPC FIELD", subject, "", action: "set", noun: "path=value")
    np.on_commit = -> {
      if err = view.grpc_add_field(np.value)
        @toast = err
        false
      else
        @toast = np.name.starts_with?('-') ? "gRPC field removed: #{np.name.lchop('-').lstrip}" : "gRPC field set: #{np.name}"
        true
      end
    }
    open_overlay(np)
  end

  # Open the Repeater sub-tab search picker (`repeater.find-subtab`, space → f). Snapshots
  # the open sessions; the picker filters them in memory and jumps on ↵.
  def repeater_find_subtab : Nil
    subtab_search_open
  end

  # This tab's past sends, newest first (#1808); ↵ puts the tab back to the picked one. The
  # picker holds the VIEW it opened on, so a tab switch under it cannot restore another tab.
  def repeater_past_sends : Nil
    return unless view = repeater_controller.current_view
    return @toast = "past sends: not on a WebSocket, gRPC or decoded tab" unless view.send_history_kind?
    sends = view.send_history
    if sends.empty?
      # A reopened tab shows its last answer, but the list is this session's.
      return @toast = "past sends: #{view.sent_result ? "none this session — see History" : "nothing sent from this tab yet"}"
    end
    choices = sends.each_with_index.map do |(e, i)|
      line = (view.field_list_summary(e.request) || e.request.each_line.first?.to_s).split(' ')
      changed = i > 0 ? e.changed_since(sends[i - 1]) : ""
      label = "##{i + 1}  #{e.at.to_s("%H:%M:%S")}  " \
              "#{Repeater::SubtabFilter::Subject.status_token(e.result.error, e.result.head).ljust(6)}" \
              "#{Fmt.size(e.result.body.try(&.size.to_i64)).rjust(6)}  #{line[0]?} #{line[1]?}"
      ChoicePicker::Choice.new(label, nil, e.result.ok? ? Theme.text : Theme.muted, i, changed)
    end.to_a.reverse!
    picker = ChoicePicker.new("PAST SENDS · #{sends.size}", choices, -1, :past_sends)
    # A snapshot, read by the picked row's value: a send landing while the picker is up shifts
    # the live list once it is at its cap, and an index into it would restore a neighbour.
    snapshot = sends.dup
    open_choice_picker(picker) { |p| repeater_controller.restore_send(view, snapshot[p.selected_value]) }
  end

  def repeater_subtab_count : Int32
    repeater_controller.count
  end

  # Space-menu (:subtab) counterparts of the strip's `e` rename chord / ^W close —
  # reuse the SAME shell-owned rename prompt / confirm-gated close, not a new path.
  def repeater_rename_subtab : Nil
    open_rename(current_subtab_index)
  end

  # Space-menu counterparts of the strip's `t` tag chord / `/` filter chord (issue
  # #121) — reuse the SAME shell-owned tag prompt / controller-owned filter bar.
  def repeater_tag_subtab : Nil
    open_tag_edit(current_subtab_index)
  end

  def repeater_filter_subtabs : Nil
    repeater_controller.start_subtab_filter
  end

  def repeater_close_subtab : Nil
    repeater_controller.request_close
  end

  def repeater_duplicate_subtab : Nil
    repeater_controller.repeater_duplicate
  end

  forward repeater_toggle_hex : Nil,
    repeater_toggle_decoded : Nil,
    to: repeater_controller

  def repeater_toggle_sni : Nil
    repeater_controller.toggle_sni
  end

  forward repeater_toggle_auto_content_length : Nil,
    repeater_toggle_http2 : Nil,
    repeater_toggle_http3 : Nil,
    repeater_toggle_ws_deflate : Nil,
    repeater_toggle_ws_key : Nil,
    repeater_toggle_grpc_fields : Nil,
    repeater_cycle_tls_preset : Nil,
    repeater_toggle_grpc_reframe : Nil,
    to: repeater_controller

  # Space-menu (:response) counterparts of the response pane's raw `d`/`x` keys —
  # same RepeaterView toggles, just reachable without memorizing the key.
  def repeater_toggle_resp_diff : Nil
    # Pane-gated: plain `d` is a response-only tool (request has other uses).
    return unless (v = repeater_controller.current_view) && v.focus == :response
    v.toggle_resp_mode
  end

  forward repeater_toggle_resp_hex : Nil, to: repeater_controller

  def repeater_toggle_unicode_escapes : Nil
    return unless (v = repeater_controller.current_view) && v.focus == :response
    v.toggle_unicode_decoding
  end

  forward repeater_pretty_request : Nil, to: repeater_controller

  def repeater_graphql_introspection(legacy : Bool) : Nil
    repeater_controller.repeater_graphql_introspection(legacy)
  end

  def repeater_graphql_multiply(alias_form : Bool) : Nil
    repeater_controller.repeater_graphql_multiply(alias_form)
  end

  forward repeater_change_method : Nil,
    repeater_open_field_list : Nil,
    to: repeater_controller

  def repeater_convert_body(to : Gori::Repeater::Transform::Encoding) : Nil
    repeater_controller.repeater_convert_body(to)
  end

  forward repeater_minimize : Nil,
    repeater_auto_mark : Nil,
    repeater_mark_word : Nil,
    repeater_insert_marker : Nil,
    to: repeater_controller

  def repeater_clear_marks : Nil
    repeater_controller.clear_marks
  end

  # ^Q: jump focus DOWN into the visible CHAIN pane (the marker under the cursor). The
  # controller gates on the request pane + cursor-in-marker and toasts otherwise.
  def repeater_attach_chain : Nil
    repeater_controller.repeater_focus_chain_pane
  end

  forward repeater_read_mode? : Bool, to: repeater_controller

  def repeater_stoppable? : Bool
    current_tab == :repeater && repeater_controller.stoppable?
  end

  forward repeater_follow_redirect : Nil, to: repeater_controller

  def repeater_redirect_followable? : Bool
    current_tab == :repeater && repeater_controller.redirect_followable?
  end

  def repeater_ws_session_connected? : Bool
    current_tab == :repeater && repeater_controller.ws_session_connected?
  end

  def repeater_split_request? : Bool
    return false unless current_tab == :repeater && (v = repeater_controller.current_view)
    v.decode_mode? || v.ws_mode?
  end

  def repeater_saml_tab? : Bool
    current_tab == :repeater && !!repeater_controller.current_view.try(&.saml_mode?)
  end

  # The variant picker over the active SAML tab. It opens from either pane; the pick lands in
  # DECODED with the focus on it, so undo there takes it back.
  def repeater_saml_attacks : Nil
    return unless view = repeater_controller.current_view
    source = view.saml_attack_source
    return status("SAML variants: #{source}") if source.is_a?(String)
    ov = SamlAttackPicker.new(source)
    ov.on_commit = -> {
      if (attack = ov.selected_attack) && (xml = attack.xml)
        request_focus(:body)
        view.focus_pane(:request)
        status(view.place_saml_attack(attack.name, xml, source.xml, ov.name_id))
      end
      true
    }
    open_overlay(ov)
  end

  def repeater_ws_tab? : Bool
    current_tab == :repeater && !!repeater_controller.current_view.try(&.ws_mode?)
  end

  def repeater_grpc_tab? : Bool
    current_tab == :repeater && !!repeater_controller.current_view.try(&.grpc_mode?)
  end
end
