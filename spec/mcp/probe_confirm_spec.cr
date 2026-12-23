require "../spec_helper"
require "../support/smuggling_lab"

# MCP `probe_confirm`, the agent's half of the smuggling confirm check. The engine is pinned in
# spec/smuggling_confirm_spec.cr; here it is the gates in front of it and what is written after.
private def seed(store : Gori::Store, port : Int32, code = "request_smuggling_clte") : Int64
  flow = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port, method: "GET", target: "/account",
    http_version: "HTTP/1.1", head: "GET /account HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  store.upsert_probe_issue(Gori::Probe::Detection.new(code, "active", "127.0.0.1", "http://127.0.0.1:#{port}/", "lead",
    Gori::Store::Severity::High, "probe hung", flow))
  store.probe_issues.find!(&.code.==(code)).id
end

private def with_lab(front : Symbol?, back : Symbol, pool = :shared, &)
  lab = SmugglingLab.new(front, back, pool)
  begin
    yield lab
  ensure
    lab.close
  end
end

private def call(store : Gori::Store, args : String, **opts) : Gori::MCP::Tools::Result
  tools_for(store, **opts).call("probe_confirm", JSON.parse(args))
end

describe "MCP probe_confirm" do
  it "sends nothing until the risk is accepted, and says what it is" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        id = seed(store, lab.port)
        r = call(store, %({"id":#{id},"allow_unscoped":true}))
        r.is_error.should be_true
        r.error_code.should eq("CONFIRM_REQUIRED")
        r.text.should contain("up to 48 requests")
        r.text.should contain("another user")
        lab.answered.should be_empty
      end
    end
  end

  it "refuses a target outside the scope before it sends" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        r = call(store, %({"id":#{seed(store, lab.port)},"confirm":true}))
        r.is_error.should be_true
        r.error_code.should eq("SCOPE_BLOCKED")
        lab.answered.should be_empty
      end
    end
  end

  it "confirms, then sets the finding's severity and files the pair that proves it" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        id = seed(store, lab.port)
        r = call(store, %({"id":#{id},"confirm":true,"allow_unscoped":true}))
        r.is_error.should be_false
        json = JSON.parse(r.text)
        json["verdict"].as_s.should eq("confirmed")
        json["technique"].as_s.should eq("CL.TE")
        json["severity"].as_s.should eq("critical")
        json["saved"].as_bool.should be_true
        json["other_connection"]["normal"].should eq(JSON.parse(%({"200":21})))
        json["other_connection"]["hits"].as_i.should eq(2)
        json["same_connection"]?.should be_nil

        issue = store.get_probe_issue(id).not_nil!
        issue.severity.critical?.should be_true
        ids = json["proof_flow_ids"].as_a.map(&.as_i64)
        issue.proof_flow_id.should eq(ids.first)
        store.get_flow(ids[0]).not_nil!.row.method.should eq("POST")
        store.get_flow(ids[1]).not_nil!.row.status.should eq(404)
      end
    end
  end

  it "lowers a lead that reaches only the sender's connection" do
    with_lab(:cl, :te, :locked) do |lab|
      with_store do |store|
        id = seed(store, lab.port)
        json = JSON.parse(call(store, %({"id":#{id},"confirm":true,"allow_unscoped":true,"timeout_ms":400})).text)
        json["verdict"].as_s.should eq("connection_only")
        store.get_probe_issue(id).not_nil!.severity.medium?.should be_true
      end
    end
  end

  it "leaves the finding alone with save:false, and when nothing was reproduced" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        id = seed(store, lab.port)
        json = JSON.parse(call(store, %({"id":#{id},"confirm":true,"allow_unscoped":true,"save":false})).text)
        json["verdict"].as_s.should eq("confirmed")
        json["saved"].as_bool.should be_false
        json["proof_flow_ids"]?.should be_nil
        store.get_probe_issue(id).not_nil!.severity.high?.should be_true
      end
    end
    with_lab(:cl, :cl) do |lab|
      with_store do |store|
        id = seed(store, lab.port)
        json = JSON.parse(call(store, %({"id":#{id},"confirm":true,"allow_unscoped":true})).text)
        json["verdict"].as_s.should eq("not_reproduced")
        json["saved"].as_bool.should be_false
        store.get_probe_issue(id).not_nil!.severity.high?.should be_true
      end
    end
  end

  it "reports a spent request budget instead of a clean result" do
    with_lab(:cl, :te) do |lab|
      with_store do |store|
        store.set_setting(Gori::Settings::PROJECT_OUTBOUND_MAX_REQUESTS_KEY, "5")
        args = %({"id":#{seed(store, lab.port)},"confirm":true,"allow_unscoped":true})
        json = JSON.parse(call(store, args).text)
        json["verdict"].as_s.should eq("inconclusive")
        json["sent"].as_i.should eq(5)
        json["blocked_reason"].as_s.should contain("budget spent")
        call(store, args).error_code.should eq("BUDGET_EXHAUSTED")
      end
    end
  end

  # A retryable error here would have the agent attack the target a second time.
  it "returns the verdict when the finding was deleted while the check ran" do
    with_store do |store|
      id = 0_i64
      gone = ->(_target : String) { store.delete_probe_issue(id); {404, "not found"} }
      lab = SmugglingLab.new(:cl, :te, missing: gone)
      begin
        id = seed(store, lab.port)
        r = call(store, %({"id":#{id},"confirm":true,"allow_unscoped":true}))
        r.is_error.should be_false
        json = JSON.parse(r.text)
        json["verdict"].as_s.should eq("confirmed")
        json["saved"].as_bool.should be_false
        json["note"].as_s.should contain("NOT updated")
        store.count.should eq(1) # no proof flows without a finding
      ensure
        lab.close
      end
    end
  end

  it "refuses what it cannot check: another finding, 0.CL, a bad path, no such id" do
    with_store do |store|
      other = seed(store, 1, "missing_hsts")
      call(store, %({"id":#{other},"confirm":true})).text.should contain("not a request smuggling finding")
      expect = seed(store, 1, "request_smuggling_expect_0cl")
      call(store, %({"id":#{expect},"confirm":true})).text.should contain("no confirm check")
      clte = seed(store, 1)
      call(store, %({"id":#{clte},"confirm":true,"path":"x y"})).text.should contain("must start with /")
      call(store, %({"id":999,"confirm":true})).error_code.should eq("NOT_FOUND")
      call(store, %({"id":#{clte},"confirm":true}), allow_actions: false).is_error.should be_true
    end
  end
end
