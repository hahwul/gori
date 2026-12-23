# Sequencer (token randomness) — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # CROSS-TAB: open the config popup for History's selected flow (space → Send flow to… → Sequencer).
  def sequence_selected : Nil
    id = history_target_flow_id
    return (@toast = "select a flow first") unless id
    open_sequence_config(sequencer_controller.build_seed_from_flow(id))
  end

  # CROSS-TAB: open the config popup for the current Repeater request.
  def sequence_from_repeater : Nil
    return unless v = repeater_controller.current_view
    v.flush_decoded_edits
    if why = v.field_list_refusal
      return @toast = "sequencer: #{why}"
    end
    open_sequence_config(sequencer_controller.build_seed_from_request(v.target, v.draft_seed_text, v.http2?, v.sni_override, v.http3?))
  end

  # CROSS-TAB: open the config popup for the selected Sitemap endpoint's captured flow.
  def sequence_from_sitemap : Nil
    ep = sitemap_controller.view.selected_endpoint
    return (@toast = "select an endpoint to send") unless ep
    if id = sitemap_flow_id(ep)
      open_sequence_config(sequencer_controller.build_seed_from_flow(id))
    else
      @toast = "no captured request for this path — capture it, or use Discover"
    end
  end

  forward sequence_run : Nil, to: sequencer_controller

  # The strip's raw `e` rename / ^W close, promoted to verbs — `Runner#renameable_subtabs?`
  # and `#subtab_close` have listed :sequencer all along, but there were no verbs, so this
  # tab had NO `:subtab` menu group at all and neither key could be rebound.
  def sequencer_rename_subtab : Nil
    open_rename(current_subtab_index)
  end

  def sequencer_close_subtab : Nil
    sequencer_controller.request_close
  end

  forward sequence_stop : Nil, to: sequencer_controller

  def sequence_configure : Nil
    reconfigure_sequence
  end

  # Open the destination-path popup, then write the randomness report there. `format` is
  # :markdown | :json — the same pair `issues_export` offers, and the same overlay.
  def sequence_export(format : Symbol) : Nil
    view = sequencer_controller.current_view || return (@toast = "open a sequencer session first")
    report = view.report
    return (@toast = "nothing to export — collect tokens first (#{shortcut_label("sequence.run")})") if report.usable_count == 0
    subject = view.subject
    json = format == :json
    kind = json ? :sequence_json : :sequence_md
    open_export(kind, File.join(Dir.current, "sequence-report.#{json ? "json" : "md"}")) do |dest|
      sequencer_controller.sequencer_export_to(format, dest, report, subject)
    end
  end

  def sequence_promote : Nil
    sequencer_controller.sequencer_promote
  end

  # A session with a finished analysis is open — the gate for the export / file-as-issue verbs,
  # so neither offers itself on an empty tab where it could only report "nothing to export".
  def sequence_report_ready? : Bool
    sequencer_controller.sequencer_report_ready?
  end

  # The ANALYSIS report holds focus — the gate for its read verbs.
  forward sequencer_analysis_readable? : Bool, to: sequencer_controller

  forward sequencer_samples_readable? : Bool, to: sequencer_controller
end
