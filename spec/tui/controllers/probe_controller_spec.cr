require "../../spec_helper"
require "../../support/fake_host"
require "../../support/tui_contract"

include Gori::Tui

# ProbeController — the triage toasts. The list itself is pinned in spec/tui/probe_view_spec.cr.

private PROBE_CTL_CA = File.tempname("gori-probe-ctl-ca")
Spec.after_suite { FileUtils.rm_rf(PROBE_CTL_CA) }

private def with_probe_controller(&)
  root = File.tempname("gori-probe-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("probe")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(PROBE_CTL_CA), Gori::Verbs.registry, project)
  begin
    host = FakeHost.new(session)
    yield ProbeController.new(host), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe ProbeController do
  it "keeps the selected URL when the current finding's rail row is clicked" do
    with_probe_controller do |ctl, _host, session|
      store = session.store
      {"/one", "/two"}.each do |path|
        store.upsert_probe_issue(Gori::Probe::Detection.new("sample", "test", "x.test",
          "https://x.test#{path}", "Sample finding", Gori::Store::Severity::High))
      end
      store.upsert_probe_issue(Gori::Probe::Detection.new("other", "test", "x.test",
        "https://x.test/other", "Other finding", Gori::Store::Severity::Low))
      ctl.view.reload(store)
      ctl.view.open_finding(store, 0).should be_true
      ctl.view.detail_move(1, selecting: false)
      url = ctl.view.affected_url.not_nil!
      url.should eq("https://x.test/two")

      area = TuiContract::AREA
      rail = ctl.view.rail_rect(BodyChrome.content_rect(area, strip: true)).not_nil!
      ctl.handle_click(area, rail.x, rail.y + ctl.view.rail_cursor).should be_true

      ctl.view.affected_url.should eq(url)
    end
  end

  it "keeps the current finding and list selection when a neighboring finding was deleted" do
    with_probe_controller do |ctl, host, session|
      store = session.store
      {Gori::Store::Severity::High, Gori::Store::Severity::Low}.each do |severity|
        store.upsert_probe_issue(Gori::Probe::Detection.new(severity.label, "test", "x.test",
          "https://x.test/", "Sample finding", severity))
      end
      ctl.view.reload(store)
      ctl.view.open_finding(store, 0).should be_true
      current = ctl.view.detail_issue.not_nil!.id
      deleted = store.probe_issues.map(&.id).reject(current).first
      store.delete_probe_issue(deleted).should be_true

      ctl.probe_step_item(1)

      ctl.view.detail_issue.not_nil!.id.should eq(current)
      ctl.view.selected_issue.not_nil!.id.should eq(current)
      host.statuses.last.should contain("finding no longer available")
    end
  end

  # A dismissed finding leaves the open-only list at once, so the toast names the way back:
  # the show-closed lens, then the key that re-opens it — both from the live keymap.
  it "says how to get a dismissed finding back" do
    with_probe_controller do |ctl, host, session|
      session.store.upsert_probe_issue(
        Gori::Probe::Detection.new("missing_csp", "headers", "x.test", "https://x.test/", "t", Gori::Store::Severity::High))
      ctl.view.reload(session.store)
      ctl.probe_dismiss
      host.statuses.last.should eq("finding dismissed (a shows closed · c re-opens)")
      ctl.view.toggle_show_closed
      ctl.probe_dismiss
      host.statuses.last.should eq("finding re-opened")
      # Closed rows already shown: the row stayed, and `a` would now HIDE it.
      ctl.probe_dismiss
      host.statuses.last.should eq("finding dismissed (c re-opens)")
    end
  end

  # The list is ~40 rows long and custom rules sit at the bottom, so a new rule the cursor did
  # not follow was off screen until End.
  it "selects a custom rule it just added" do
    with_probe_controller do |ctl, _host, session|
      ctl.rules.reload(session.store)
      ctl.apply_custom_rule(CustomRuleOverlay.new(title: "w3 needle", description: "d", scope: "project",
        side: "response", region: "body", kind: "string", severity: "low", pattern: "zzneedle")).should be_true
      ctl.rules.selected_row.try(&.title).should eq("w3 needle")
    end
  end
end

# A saved custom rule the RULES `/` query hides: "added custom rule" over a list that did not
# change read as a write that never happened, while the rule was scanning every flow.
describe "ProbeController custom rules under a `/` filter" do
  it "says a new rule is hidden by the filter" do
    with_probe_controller do |ctl, host, session|
      ctl.rules.reload(session.store)
      ctl.rules_filter
      "zzqq".each_char { |c| ctl.handle_list_filter_key(TuiContract.plain(c)) }
      ctl.handle_list_filter_key(TuiContract.key(Termisu::Input::Key::Enter))
      ctl.apply_custom_rule(CustomRuleOverlay.new(title: "w3 needle", description: "d", scope: "project",
        side: "response", region: "body", kind: "string", severity: "low", pattern: "zzneedle")).should be_true
      host.statuses.last.should eq("custom rule added · hidden by /")
    end
  end

  it "keeps the plain toast when the query shows the rule" do
    with_probe_controller do |ctl, host, session|
      ctl.rules.reload(session.store)
      ctl.rules_filter
      "needle".each_char { |c| ctl.handle_list_filter_key(TuiContract.plain(c)) }
      ctl.handle_list_filter_key(TuiContract.key(Termisu::Input::Key::Enter))
      ctl.apply_custom_rule(CustomRuleOverlay.new(title: "w3 needle", description: "d", scope: "project",
        side: "response", region: "body", kind: "string", severity: "low", pattern: "zzneedle")).should be_true
      host.statuses.last.should eq("added custom rule")
      ctl.rules.selected_row.try(&.title).should eq("w3 needle")
    end
  end
end

describe "ProbeController custom-rule toasts" do
  it "say an edit the query hides, inside the 80×24 status row" do
    with_probe_controller do |ctl, host, session|
      id = session.store.insert_probe_custom_rule("w3 needle", "d", "response", "body", "string",
        "zzneedle", Gori::Store::Severity::Low)
      ctl.rules.reload(session.store)
      ctl.rules_filter
      "needle".each_char { |c| ctl.handle_list_filter_key(TuiContract.plain(c)) }
      ctl.handle_list_filter_key(TuiContract.key(Termisu::Input::Key::Enter))
      ctl.apply_custom_rule(CustomRuleOverlay.new(title: "renamed", description: "d", scope: "project",
        side: "response", region: "body", kind: "string", severity: "low", pattern: "zzpin",
        edit_id: id.to_s, edit_scope: "project")).should be_true
      host.statuses.last.should eq("custom rule updated · hidden by /")
      host.statuses.each { |toast| Screen.display_width(toast).should be <= RowFilter::TOAST_COLS }
      host.notifications.all.last.detail.not_nil!.should contain("“needle”")
    end
  end
end

describe "ProbeController affected URLs" do
  # The newest capture of the finding's own URL can be a later, harmless answer.
  it "opens the finding's evidence for its own URL, and says when a row has none" do
    with_probe_controller do |ctl, _host, session|
      store = session.store
      capture = ->(target : String) {
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "x.test", port: 443, method: "GET", target: target,
          http_version: "HTTP/1.1", head: "GET #{target} HTTP/1.1\r\nHost: x.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
      }
      evidence = capture.call("/one")
      other = capture.call("/two")
      newest = capture.call("/one")
      {evidence => "/one", other => "/two"}.each do |id, path|
        store.upsert_probe_issue(Gori::Probe::Detection.new("sample", "test", "x.test",
          "https://x.test#{path}", "Sample finding", Gori::Store::Severity::High, flow_id: id))
      end
      issue = store.probe_issues.first
      issue.sample_flow_id.should eq(evidence)
      ctl.affected_flow(issue, "https://x.test/one").should eq({evidence, true})
      ctl.affected_flow(issue, "https://x.test/two").should eq({other, false})
      newest.should_not eq(evidence)
      ctl.affected_flow(issue, "https://x.test/none").should be_nil
    end
  end

  # The sample is the first URL seen and the proof follows the most severe one.
  it "opens a proof only for the URL it was made against" do
    with_probe_controller do |ctl, _host, session|
      store = session.store
      capture = ->(target : String) {
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "x.test", port: 443, method: "GET", target: target,
          http_version: "HTTP/1.1", head: "GET #{target} HTTP/1.1\r\nHost: x.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
      }
      find = ->(code : String, path : String, severity : Gori::Store::Severity, probed : String) {
        flow, proof = capture.call(path), capture.call(probed)
        store.upsert_probe_issue(Gori::Probe::Detection.new(code, "active", "x.test", "https://x.test#{path}",
          code, severity, flow_id: flow, proof_flow_id: proof))
        {flow, proof}
      }
      low = find.call("reflected", "/a?q=1", Gori::Store::Severity::Low, "/a?q=canary")
      high = find.call("reflected", "/b?q=1", Gori::Store::Severity::Medium, "/b?q=canary")
      issue = store.probe_issues.find!(&.code.==("reflected"))
      ctl.affected_flow(issue, "https://x.test/a?q=1").should eq({low[0], true})
      ctl.affected_flow(issue, "https://x.test/b?q=1").should eq({high[1], true})

      # A probe that rewrites the path matches no row, and is the sample's.
      moved = find.call("traversal", "/files/1", Gori::Store::Severity::High, "/files/..%2f1")
      issue = store.probe_issues.find!(&.code.==("traversal"))
      ctl.affected_flow(issue, "https://x.test/files/1").should eq({moved[1], true})
    end
  end
end

describe "ProbeController scan completion" do
  # The Miner's rule (#1379): the start toast said to watch the bottom bar.
  it "answers on the status line unless notify is off, and in the tray only for always" do
    with_probe_controller do |ctl, host, session|
      report = ->(notify : Gori::Miner::NotifyMode) {
        before = {host.statuses.size, host.notifications.all.size}
        session.probe.events.send(Gori::Probe::CompleteEvent.new("x.test", "active scan on x.test: no issues", notify))
        ctl.drain_events
        {host.statuses.size - before[0], host.notifications.all.size - before[1]}
      }
      report.call(Gori::Miner::NotifyMode::WhenFound).should eq({1, 0})
      host.statuses.last.should eq("Probe: active scan on x.test: no issues")
      report.call(Gori::Miner::NotifyMode::Off).should eq({0, 0})
      report.call(Gori::Miner::NotifyMode::Always).should eq({1, 1})
    end
  end
end
