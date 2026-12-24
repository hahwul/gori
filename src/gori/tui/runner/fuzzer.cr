require "../fuzz_run_picker"

# Fuzzer workbench — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # CROSS-TAB: open History's selection as a new Fuzzer session (⇧I).
  # Batch-capable (#442): one fuzz session per marked flow, capped like Repeater. Nothing is
  # SENT here — a session only fires on ^R — so the >1 confirm names the session count.
  def fuzz_selected : Nil
    ids = history_target_flow_ids
    return (@toast = "select a flow first") if ids.empty?
    return unless targets = batch_within_cap(ids, "Fuzzer")
    # Too many marks is refused BEFORE the hidden-marks card: its "all N" answer could only be
    # refused. Its cursor-row answer would pass, but that is one press of clearing the marks.
    return if history_hidden_marks_gate?("SEND TO FUZZER", "Open in Fuzzer") { fuzz_selected }
    return fuzzer_controller.fuzz_flow(ids.first) if ids.size == 1
    # Already asked on the hidden-marks card, which named the same set.
    return fuzz_open_flows(targets) if history_marks_picked?
    confirm("SEND TO FUZZER", "Open #{targets.size} flows as #{targets.size} fuzz sessions?",
      confirm_label: "open", danger: false) do
      fuzz_open_flows(targets)
    end
  end

  private def fuzz_open_flows(targets : Array(Int64)) : Nil
    opened = 0
    targets.each do |id|
      next unless @session.store.flow_row(id) # a stale mark: skip, report in the summary
      fuzzer_controller.fuzz_flow(id)
      opened += 1
    end
    @toast = batch_summary("opened", opened, targets.size)
  end

  # CROSS-TAB: turn the current Repeater request into a Fuzzer template.
  #
  # `fuzz_seed_text`, NOT `request_text`: the receiving tab reads `§…§` as TEMPLATE SYNTAX,
  # and a `§` the Repeater is holding as captured DATA (see `RepeaterView#markers_live?`)
  # must not arrive as an injection position the operator never marked. It differs from
  # `request_text` only for such a capture, where it escapes those `§` to the `§§` literal
  # `Fuzz::Template` already defines.
  def fuzz_from_repeater : Nil
    return unless v = repeater_controller.current_view
    v.flush_decoded_edits # a split-decode tab: fold a pending payload edit into the envelope first
    if why = v.field_list_refusal
      return @toast = "fuzzer: #{why}"
    end
    if why = v.captured_command_refusal
      return @toast = "fuzzer: #{Hotkeys.expand_menu_paths(@session.registry, why)}"
    end
    fuzzer_controller.fuzz_from_request(v.target, v.fuzz_seed_text, v.http2?, v.sni_override, v.http3?,
      captured: v.captured_seed)
  end

  forward fuzz_run : Nil,
    fuzz_stop : Nil,
    fuzz_cycle_sort : Nil,
    fuzz_toggle_matched : Nil,
    fuzz_toggle_dist : Nil,
    fuzz_toggle_group : Nil,
    fuzz_save_results : Nil,
    to: fuzzer_controller

  def fuzzer_set_selected? : Bool
    fuzzer_controller.set_selected?
  end

  def fuzz_move_set(dir : Int32) : Nil
    fuzzer_controller.fuzz_move_set(dir)
  end

  def fuzzer_results_saveable? : Bool
    fuzzer_controller.results_saveable?
  end

  def fuzz_run_history : Nil
    rows = fuzzer_controller.saved_runs
    if rows.empty?
      @toast = "no saved fuzz runs for this session"
      return
    end
    picker = Gori::Tui::FuzzRunPicker.new(rows)
    # Arm inside commit/key handling, act from on_close after the shell has dropped this
    # picker. Confirm dialogs then open over the tab body instead of displacing and restoring a
    # stale history card (which allowed duplicate loads and showed deleted rows).
    picker.on_commit = -> { picker.arm_load }
    picker.on_close = -> {
      if action = picker.pending_action
        case action.kind
        when :load   then fuzzer_controller.load_saved_run(action.id)
        when :delete then fuzzer_controller.delete_saved_run(action.id)
        end
      end
    }
    open_overlay(picker)
  end

  forward fuzz_new : Nil, to: fuzzer_controller

  def fuzz_automark : Nil
    (v = fuzzer_controller.current_view) && (@toast = v.auto_mark)
  end

  # ^K / ^T. Delegators rather than `chord_action` arms, so both reach the keymap like every
  # other marker action and show up in the space menu beside auto-mark and clear.
  def fuzz_mark_word : Nil
    (v = fuzzer_controller.current_view) && (@toast = v.mark_word)
  end

  def fuzz_insert_marker : Nil
    (v = fuzzer_controller.current_view) && (@toast = v.insert_marker)
  end

  # ^Q: jump focus DOWN into the visible CHAIN pane (the marker under the template
  # cursor). The controller gates on cursor-in-marker and toasts otherwise.
  def fuzz_attach_chain : Nil
    fuzzer_controller.fuzz_focus_chain_pane
  end

  # ^L: open the multi-line paste popup for the List payload's values (again = apply + close).
  forward fuzz_list_paste : Nil, to: fuzzer_controller

  forward fuzz_pretty_template : Nil,
    fuzz_toggle_http2 : Nil,
    fuzz_toggle_http3 : Nil,
    to: fuzzer_controller

  def fuzz_toggle_sni : Nil
    fuzzer_controller.toggle_sni
  end

  def fuzz_clear_marks : Nil
    fuzzer_controller.clear_marks
  end

  # Space-menu (:subtab) counterparts of the strip's `e` rename chord / ^W close —
  # reuse the SAME shell-owned rename prompt / confirm-gated close, not a new path.
  def fuzzer_rename_subtab : Nil
    open_rename(current_subtab_index)
  end

  def fuzzer_close_subtab : Nil
    fuzzer_controller.request_close
  end

  def fuzzer_duplicate_subtab : Nil
    fuzzer_controller.fuzz_duplicate
  end

  forward fuzzer_read_mode? : Bool, to: fuzzer_controller

  def fuzzer_result_selected? : Bool
    fuzzer_controller.result_selected?
  end

  # CROSS-TAB: open the selected fuzz result's request in Repeater (the Miner's
  # mine_repeater_selected, for a result row instead of a finding).
  def fuzz_repeater_selected : Nil
    seed = fuzzer_controller.selected_repeater_seed
    return (@toast = "select a result first") unless seed
    repeater_controller.repeater_from_request(seed.target, seed.request_text, seed.http2, seed.sni,
      name: seed.label, tls_preset: seed.tls_preset, http3: seed.http3, captured: seed.captured)
    @toast = "repeater ← fuzz: #{seed.label}"
  end
end
