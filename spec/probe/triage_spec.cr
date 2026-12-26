require "../spec_helper"

private def triage_flow(store : Gori::Store, target : String, method = "GET") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
  id
end

private def triage_hit(store : Gori::Store, url : String, flow_id : Int64?, code = "secret_in_url",
                       category = "infoleak") : Nil
  store.upsert_probe_issue(Gori::Probe::Detection.new(
    code: code, category: category, host: "acme.test", url: url, title: "token in URL",
    severity: Gori::Store::Severity::High, evidence: "token", flow_id: flow_id))
end

# A promoted finding is the start of a report, so the Issue must carry what the finding knew —
# not only its title, severity and one flow (#1377).
describe "Gori::Probe::Triage.promote report carry-over" do
  it "writes the CWE, detail, remediation and every affected URL into the notes" do
    with_store do |store|
      a = triage_flow(store, "/a?token=1")
      b = triage_flow(store, "/b?token=2")
      triage_hit(store, "https://acme.test/a?token=1", a)
      triage_hit(store, "https://acme.test/b?token=2", b)
      issue = store.probe_issues.first

      res = Gori::Probe::Triage.promote(store, issue)
      notes = store.get_issue(res.issue_id.not_nil!).not_nil!.notes
      notes.should contain("secret_in_url")
      notes.should contain(Gori::Probe.cwe_id("secret_in_url").not_nil!)
      notes.should contain(Gori::Probe.cwe_name("secret_in_url").not_nil!)
      notes.should contain("Detail: token")
      notes.should contain(Gori::Probe.remediation("secret_in_url"))
      notes.should contain("- https://acme.test/a?token=1")
      notes.should contain("- https://acme.test/b?token=2")
    end
  end

  # The notes go into the Markdown report verbatim, where `![x](…)` is a request to whoever wrote it.
  # Two processes read the finding while it was open, and each opened an Issue.
  it "opens one Issue when another gori promoted the finding meanwhile" do
    with_store do |store|
      triage_hit(store, "https://acme.test/a", triage_flow(store, "/a"))
      read_open = store.probe_issues.first
      first = Gori::Probe::Triage.promote(store, read_open)
      first.promoted?.should be_true
      second = Gori::Probe::Triage.promote(store, read_open)
      second.outcome.already_promoted?.should be_true
      second.issue_id.should eq(first.issue_id)
      store.issues.size.should eq(1)
      store.probe_issues.first.status.confirmed?.should be_true
    end
  end

  it "writes nothing for a finding deleted meanwhile" do
    with_store do |store|
      triage_hit(store, "https://acme.test/a", nil)
      read_open = store.probe_issues.first
      store.delete_probe_issue(read_open.id)
      Gori::Probe::Triage.promote(store, read_open).outcome.failed?.should be_true
      store.issues.should be_empty
    end
  end

  it "keeps a target's own text in the notes from being Markdown" do
    issue = Gori::Store::ProbeIssue.new(7_i64, "tech_disclosure", "infoleak", "acme.test", "t",
      Gori::Store::Severity::Info, Gori::Store::Status::Open, 1_i64,
      ["https://acme.test/a_b?x[]=1", "https://acme.test/<img src=//e.test>"], nil,
      "X-Powered-By: PHP ![x](http://e.test/i.png)\n## b", 1_i64, 1_i64)
    notes = Gori::Probe::Triage.report_notes(issue, "Drop **the** header.")
    notes.should contain("\nDetail: X-Powered-By: PHP !\\[x\\](http://e.test/i.png) ## b\n")
    notes.should contain("\n- https://acme.test/a_b?x[]=1\n- `https://acme.test/<img src=//e.test>`")
    notes.should contain("Drop **the** header.")
  end

  it "links every affected URL's captured flow as evidence, the sample once" do
    with_store do |store|
      a = triage_flow(store, "/a?token=1")
      b = triage_flow(store, "/b?token=2")
      triage_flow(store, "/b?token=2", method: "POST") # same URL, another endpoint
      triage_hit(store, "https://acme.test/a?token=1", a)
      triage_hit(store, "https://acme.test/b?token=2", b)
      triage_hit(store, "https://acme.test/gone?token=3", nil) # nothing captured for it
      issue = store.probe_issues.first

      res = Gori::Probe::Triage.promote(store, issue)
      links = store.list_links(Gori::Store::LinkOwnerKind::Issue, res.issue_id.not_nil!)
      links.map(&.ref_id).sort!.should eq([a, b].sort!)
      links.all?(&.ref_kind.flow?).should be_true
    end
  end

  it "does not link a newer flow at the sample's own URL that the finding never fired on (#1673)" do
    with_store do |store|
      a = triage_flow(store, "/a?token=1")
      triage_flow(store, "/a?token=1") # later request at the same URL, no hit
      triage_hit(store, "https://acme.test/a?token=1", a)
      issue = store.probe_issues.first

      res = Gori::Probe::Triage.promote(store, issue)
      links = store.list_links(Gori::Store::LinkOwnerKind::Issue, res.issue_id.not_nil!)
      links.map(&.ref_id).should eq([a])
    end
  end

  # The planting flow is read back from the rendering flow's stored response and the ledger.
  # The finding's evidence text is capped at 12 labels and carries no token, so it cannot be
  # what names the flow: here it is overwritten and the link still lands.
  it "links the flow that planted a second-order marker beside the one that rendered it" do
    with_store do |store|
      planted = triage_flow(store, "/profile?name=alice")
      rendered = triage_flow(store, "/admin/users")
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: rendered, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, body: "<td>gq5ec0de01</td>".to_slice,
        content_type: "text/html"))
      Gori::Probe::Planted.record(store, "reflected_param",
        [Gori::Probe::Active::Param.new("query", "name", "gq5ec0de01", minted: true)], "acme.test", planted)
      triage_hit(store, "https://acme.test/admin/users", rendered, code: "second_order_reflection", category: "active")
      store.@db.exec("UPDATE probe_issues SET evidence = 'twelve other labels'")
      store.@db.exec("UPDATE probe_planted_tokens SET created_at = 1")

      res = Gori::Probe::Triage.promote(store, store.probe_issues.first)
      links = store.list_links(Gori::Store::LinkOwnerKind::Issue, res.issue_id.not_nil!)
      links.map(&.ref_id).should eq([rendered, planted])
    end
  end

  it "uses a custom rule's own description in place of the built-in remediation" do
    with_store do |store|
      rid = store.insert_probe_custom_rule("Internal hostname", "Strip internal hostnames from responses.",
        "response", "body", "string", "corp.internal", Gori::Store::Severity::Low)
      triage_hit(store, "https://acme.test/x", nil, code: "custom_p_#{rid}", category: "custom")
      issue = store.probe_issues.first

      res = Gori::Probe::Triage.promote(store, issue)
      notes = store.get_issue(res.issue_id.not_nil!).not_nil!.notes
      notes.should contain("Description:\nStrip internal hostnames from responses.")
      notes.should_not contain("CWE-")
    end
  end
end
