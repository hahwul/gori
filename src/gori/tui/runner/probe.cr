# Probe (passive/active scan issues) — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  def probe_move(delta : Int32) : Nil
    probe_controller.probe_move(delta)
  end

  forward probe_open : Nil,
    probe_close : Nil,
    probe_collapse : Nil,
    probe_toggle_group : Nil,
    to: probe_controller

  # `⇧N`/`⇧P` in the drill-in — the next/previous finding, in place.
  def probe_step_item(delta : Int32) : Nil
    probe_controller.probe_step_item(delta)
  end

  def probe_query : Nil
    probe_controller.view.start_query
  end

  forward probe_clear : Nil,
    probe_delete : Nil,
    to: probe_controller

  # Open the MODE picker (a shell overlay); its injected commit applies it to the analyzer.
  def probe_set_mode : Nil
    open_choice_picker(ChoicePicker.for_probe_mode(@session.probe.mode.value)) { |p| apply_probe_mode(p) }
  end

  forward probe_dismiss : Nil,
    probe_toggle_closed : Nil,
    probe_dismiss_code : Nil,
    probe_dismiss_host : Nil,
    to: probe_controller

  # Jump from an issue to its sample evidence: History flow when present, else the
  # Repeater tab that first produced the hit (Repeater-sourced passive issues).
  def probe_open_flow : Nil
    return unless i = probe_target_now
    if fid = i.evidence_flow_id
      @toast = "evidence no longer captured (pruned)" unless show_flow_detail(fid)
      return
    end
    if rid = i.sample_repeater_id
      navigate_link_ref(Store::LinkRefKind::Repeater, rid)
      return
    end
    @toast = "this finding has no sample evidence"
  end

  # ↵ on the AFFECTED URLS list: open the flow THAT url was captured on, which for a group of
  # 50 is 50 different exchanges — `o` can only ever reach the one sample. CROSS-TAB mediator:
  # reads the Probe controller, drives the History controller + overlay (`navigate_link_ref`'s shape).
  #
  # The list holds bare strings — `upsert_probe_issue` accumulates `Detection#url` and keeps no
  # per-URL flow id — so the row is resolved through the store by URL, narrowed by the issue's
  # own host (the group is keyed by (code, host), so every URL on the list is on it).
  def probe_open_affected : Nil
    return (@toast = "open a finding first") unless issue = probe_controller.view.detail_issue
    return (@toast = "no affected URL selected") unless url = probe_controller.probe_affected_url
    unless found = probe_controller.affected_flow(issue, url)
      # A Repeater-sourced finding (Probe::FromRepeater) has no `flows` row for its URL AT ALL
      # — the send never went through capture — so "no captured flow" would be true and
      # useless: `o`, one key away, navigates to the session that holds it. Say that instead.
      return (@toast = "this URL came from a Repeater send — o opens it") if issue.sample_repeater_id
      # NOT "pruned" either: a finding can be older than the capture it names — a `gori run
      # probe` sweep, an issue that outlived a compact — and telling the operator a flow was
      # deleted when it was never in this project sends them looking for a retention setting.
      return (@toast = "no captured flow for that URL")
    end
    fid, evidence = found
    if show_flow_detail(fid)
      @toast = "latest request to this URL, not the finding's evidence" unless evidence
    else
      @toast = "evidence no longer captured (pruned)"
    end
  end

  # Send an issue's sample flow to Repeater to re-test it (mirrors issue_repeater_flow).
  # When the only evidence is a Repeater tab, jump there instead of re-spawning.
  def probe_repeater_flow : Nil
    return unless i = probe_target_now
    if fid = i.evidence_flow_id
      if @session.store.get_flow(fid)
        repeater_flow(fid)
      else
        @toast = "evidence no longer captured (pruned)"
      end
      return
    end
    if rid = i.sample_repeater_id
      navigate_link_ref(Store::LinkRefKind::Repeater, rid)
      return
    end
    @toast = "this finding has no sample evidence"
  end

  # The same sample flow as a Fuzzer tab. Evidence that lives only in a Repeater tab has no
  # captured flow to seed from.
  def probe_fuzz_flow : Nil
    return unless i = probe_target_now
    fid = i.sample_flow_id
    return (@toast = "this finding has no captured flow to fuzz") unless fid
    return (@toast = "evidence no longer captured (pruned)") unless @session.store.get_flow(fid)
    fuzzer_controller.fuzz_flow(fid)
  end

  # History list / open detail → the selected (or open) flow, or every MARKED flow (#442).
  # The popup then shows the summed per-rule estimate, so N>1 is confirm-gated by a request
  # count exactly as one flow already was.
  def probe_active_selected : Nil
    ids = history_target_flow_ids
    return (@toast = "select a flow first") if ids.empty?
    # Capped like the other batch verbs, and for two reasons at once: the estimate below has to
    # load a FULL detail per flow (bodies included) before it can show a count, and ⇧T can mark
    # a whole page — so an uncapped run would freeze the render loop and then offer to send
    # thousands of requests.
    return unless targets = batch_within_cap(ids, "the active scan")
    # Too many marks is refused BEFORE the hidden-marks card: its "all N" answer could only be
    # refused. Its cursor-row answer would pass, but that is one press of clearing the marks.
    return if history_hidden_marks_gate?("ACTIVE SCAN", "Scan") { probe_active_selected }
    # Through the store, not the view's rows — a mark can outlive the visible window.
    details = targets.compact_map { |id| @session.store.get_flow(id) }
    return (@toast = "flow no longer available") if details.empty?
    open_probe_active_overlay(details)
  end

  # Probe findings list → the selected issue's sample flow (re-test the evidence in place).
  def probe_active_rescan : Nil
    return if probe_controller.refuse_group?
    return (@toast = "select a finding first") unless probe_controller.view.target_issue
    return unless i = probe_target_now
    fid = i.sample_flow_id
    return (@toast = "this finding has no captured flow to re-scan") unless fid
    detail = @session.store.get_flow(fid)
    return (@toast = "evidence no longer captured (pruned)") unless detail
    open_probe_active_overlay(detail)
  end

  # Whom a request smuggling finding reaches: a card that asks first, then the check.
  def probe_confirm_smuggling : Nil
    return unless i = probe_target_now
    smuggling_checks.ask(i)
  end

  def probe_smuggling_finding? : Bool
    issue = probe_controller.view.target_issue
    !issue.nil? && !probe_controller.view.group_selected? && !SmugglingConfirm::Technique.for_code?(issue.code).nil?
  end

  private def open_smuggling_report(done : SmugglingChecks::Finished) : Nil
    @toast = nil # "confirming…" would sit over the hints of the card
    card = SmugglingReportOverlay.new(done.report)
    card.on_commit = -> { card.action.try(&.save?) ? save_smuggling(done) : true }
    card.on_close = -> { open_smuggling_pair(done.report) if card.action.try(&.repeater?) }
    open_overlay(card)
  end

  # False keeps the card up, so a busy project does not cost the result.
  private def save_smuggling(done : SmugglingChecks::Finished) : Bool
    issue = @session.store.get_probe_issue(done.issue_id)
    unless issue
      @toast = "finding no longer exists"
      return true
    end
    unless SmugglingConfirm.save(@session.store, issue, done.report)
      @toast = "NOT saved (project busy), try again"
      return false
    end
    probe_controller.view.reload(@session.store)
    @toast = "finding saved as #{done.report.verdict.severity.try(&.label)}, with the two flows that prove it"
    true
  end

  private def open_smuggling_pair(report : SmugglingConfirm::Report) : Nil
    target = report.target
    {"attack" => report.attack, "next request" => report.follow_up}.each do |name, sent|
      next unless sent
      # The attack's Content-Length is wrong on purpose. Its host and path are the capture's.
      text = String.new(sent.request)
      repeater_controller.repeater_from_request(Repeater::FlowRequest.build_target(target.scheme, target.host, target.port), text,
        target.transport[0], nil, name: name, http3: target.transport[1], captured: text, auto_cl: false)
    end
    repeater_controller.jump_subtab(repeater_controller.subtab_index - 1) # the attack is the one to read
    @toast = "opened the attack and the request that got its answer"
  end

  # Repeater → the current session's last HTTP send (request as edited + its response).
  def probe_active_from_repeater : Nil
    if why = repeater_controller.current_view.try(&.field_list_refusal)
      return @toast = "active scan: #{why}"
    end
    detail = repeater_controller.active_scan_detail
    return (@toast = "send the request first (an active scan needs a response)") unless detail
    open_probe_active_overlay(detail, repeater_id: repeater_controller.current_session_db_id)
  end

  # Promote a machine-found Probe issue to a human-confirmed Issue (the bridge to the
  # Issues report). Probe::Triage.promote carries its severity/host, notes and affected flows over.
  def probe_promote : Nil
    # The row as it is NOW: promotion copies its sample flow into the new Issue and keys
    # "already promoted" off its status.
    return unless i = probe_target_now
    # Same call the CLI/MCP promote paths make. A store-busy Failed must NOT read as
    # "already promoted" — that would tell the user to stop retrying the one thing that
    # would fix it.
    res = Probe::Triage.promote(@session.store, i)
    case res.outcome
    in Probe::Triage::Outcome::AlreadyPromoted
      @toast = res.issue_id.try { |n| "already promoted to issue ##{n}" } || "already promoted to an issue"
    in Probe::Triage::Outcome::Failed
      @toast = "promotion failed (store busy) — nothing was written, try again"
    in Probe::Triage::Outcome::Promoted
      probe_controller.view.reload(@session.store)
      @toast = "promoted to issue — see the Issues tab"
    end
  end

  # The targeted finding as it is NOW, for a verb that follows its sample flow or writes it
  # (see ProbeView#fresh_target_issue). The list is re-read only when a finding moves, and a
  # history clear nulls `sample_flow_id` without moving one — so the listed copy can name a flow
  # id the clear has since handed to a DIFFERENT capture. nil with nothing targeted, and nil
  # with a toast when the row is gone.
  private def probe_target_now : Store::ProbeIssue?
    # A group row is several findings: name the way to one rather than act on any of them.
    return nil if probe_controller.refuse_group?
    return nil unless probe_controller.view.target_issue
    issue = probe_controller.view.fresh_target_issue(@session.store)
    @toast = "finding no longer exists" unless issue
    issue
  end

  def probe_rule_toggle : Nil
    probe_controller.rules_toggle_selected
  end

  def probe_rule_filter : Nil
    probe_controller.rules_filter
  end

  def probe_rule_add : Nil
    probe_controller.rules_add
  end

  def probe_rule_edit : Nil
    probe_controller.rules_edit
  end

  def probe_rule_delete : Nil
    probe_controller.rules_delete
  end

  def probe_custom_rule_selected? : Bool
    probe_controller.rules_custom_selected?
  end

  # A Probe issue's detail is open — the gate for its read panes' verbs (either pane).
  forward probe_detail_readable? : Bool, to: probe_controller

  # An AFFECTED URL is under the caret — `probe_affected_url` already answers nil while
  # DESCRIPTION holds focus, so this reads the same fact `probe_open_affected` acts on rather
  # than a second one that could disagree with it.
  def probe_affected_selected? : Bool
    !probe_controller.probe_affected_url.nil?
  end

  forward probe_issue_selected? : Bool, to: probe_controller
end
