require "../support/tui_contract"
require "../support/fake_host"
require "../support/smuggling_lab"

include Gori::Tui

# The TUI half of the smuggling confirm check: it asks, runs off the UI fiber and hands the Runner
# one report. The engine is pinned in spec/smuggling_confirm_spec.cr.
private def issue_on(store : Gori::Store, port : Int32, code = "request_smuggling_clte") : Gori::Store::ProbeIssue
  flow = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port, method: "GET", target: "/",
    http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  store.upsert_probe_issue(Gori::Probe::Detection.new(code, "active", "127.0.0.1", "http://127.0.0.1:#{port}/", "lead",
    Gori::Store::Severity::High, "probe hung", flow))
  store.probe_issues.find!(&.code.==(code))
end

private def with_checks(&)
  TuiContract.with_session("smuggling") do |session|
    lab = SmugglingLab.new(:cl, :te)
    host = FakeHost.new(session)
    begin
      yield SmugglingChecks.new(host), host, session, lab
    ensure
      lab.close
    end
  end
end

private def drain(checks : SmugglingChecks) : Nil
  deadline = Time.instant + 10.seconds
  until checks.drain
    raise "the check never landed" if Time.instant > deadline
    sleep 1.millisecond
  end
end

describe SmugglingChecks do
  it "asks first, naming the target, the bound and the risk, and sends nothing until answered" do
    with_checks do |checks, host, session, lab|
      host.accept_confirms = false
      checks.ask(issue_on(session.store, lab.port))
      title, message = host.confirms.first
      title.should eq("CONFIRM SMUGGLING · CL.TE")
      message.should contain("→ POST http://127.0.0.1:#{lab.port}/")
      message.should contain("Sends up to 48 requests")
      message.should contain("another user may get a wrong page")
      checks.running?.should be_false
      lab.answered.should be_empty
    end
  end

  it "runs off the UI fiber, hands the report out once and keeps it as a notification" do
    with_checks do |checks, host, session, lab|
      issue = issue_on(session.store, lab.port)
      checks.ask(issue)
      checks.running?.should be_true
      host.jobs.active.map(&.kind).should eq([:smuggling])
      checks.take_finished.should be_nil

      drain(checks)
      checks.running?.should be_false
      host.jobs.active.should be_empty
      done = checks.take_finished.not_nil!
      done.issue_id.should eq(issue.id)
      done.report.verdict.confirmed?.should be_true
      checks.take_finished.should be_nil
      host.notifications.all.last.detail.to_s.should contain("404 ×2")
      # Saving is the card's Enter, never the check's.
      session.store.get_probe_issue(issue.id).not_nil!.severity.high?.should be_true
    end
  end

  it "offers to stop the running check instead of starting a second one" do
    with_checks do |checks, host, session, lab|
      issue = issue_on(session.store, lab.port)
      checks.ask(issue)
      checks.ask(issue)
      host.confirms.last[0].should eq("STOP CHECK")
      drain(checks)
      checks.take_finished.should be_nil
      host.statuses.last.should contain("stopped")
      host.jobs.active.should be_empty
    end
  end

  it "says why a finding has nothing to check" do
    with_checks do |checks, host, session, lab|
      checks.ask(issue_on(session.store, lab.port, "missing_hsts"))
      host.confirms.should be_empty
      host.statuses.last.should contain("not a request smuggling finding")
    end
  end
end
