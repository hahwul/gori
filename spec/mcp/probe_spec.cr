require "../spec_helper"

# --- a store whose custom-rule UPDATE answers false --------------------------------------
#
# `store.close` is the lever spec/commit_confirmation_spec.cr uses, and it cannot reach this
# guard: `update_probe_rule` reads `probe_custom_rules` first to reject an unknown id, and that
# read rescues to `[]` on a closed store — so a closed store comes back NOT_FOUND and the write
# never runs. This injects the other shape `exec_task_ok` answers false for, and the one the
# guard exists for: a cross-process SQLite lock (a capturing TUI on the same project) taking
# hold for this one writer batch while the read pool still serves the id check.
private class RuleUpdateFailingStore < Gori::Store
  property fail_update = false
  property fail_delete = false

  # No return annotation on purpose. With src/gori/store/probe_rules.cr reverted this infers
  # `Bool | Nil` and still COMPILES, so the example below fails on its assertion instead of
  # taking the whole spec run down with a type error.
  def update_probe_custom_rule(id : Int64, title : String, description : String, side : String,
                               region : String, kind : String, pattern : String, severity : Gori::Store::Severity)
    return false if @fail_update
    super
  end

  # The DELETE twin of the injection above, for the same cross-process-lock shape: the id
  # check (`probe_custom_rules`) still serves the row from the read pool while this one writer
  # batch is rolled back. No return annotation, for the same compile-on-revert reason.
  def delete_probe_custom_rule(id : Int64)
    return false if @fail_delete
    super
  end

  property? fail_status_update = false

  def update_probe_issue_status(id : Int64, status : Gori::Store::Status)
    return false if fail_status_update?
    super
  end
end

# Opened the long way round (the `Store.open` recipe minus the subclass), like
# spec/probe/persist_failure_spec.cr's `open_failing_store`.
private def with_rule_update_failing_store(&)
  path = File.tempname("gori-mcp-probeupd", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&synchronous=normal&busy_timeout=5000")
  Gori::SafeRegexp.install(db)
  Gori::Store::Schema.migrate!(db)
  store = RuleUpdateFailingStore.new(db)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def call_json(tools : Gori::MCP::Tools, name : String, args : String) : JSON::Any
  r = tools.call(name, JSON.parse(args))
  fail "tool #{name} errored: #{r.text}" if r.is_error
  JSON.parse(r.text)
end

# A flow whose URL carries a token → the SecretInUrl passive rule (High, infoleak).
# scan_flows skips a flow with no response_head, so the response is required.
private def seed_secret_flow(store) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/login?token=supersecretvalue123", http_version: "HTTP/1.1",
    head: "GET /login?token=supersecretvalue123 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
  id
end

describe "MCP probe_scan tool" do
  it "passively scans and returns grouped issues with the documented fields" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)
      res = call_json(tools, "probe_scan", "{}")
      res["active"].as_bool.should be_false
      res["flows_scanned"].as_i.should eq(1)
      res["issue_count"].as_i.should be > 0
      issue = res["issues"].as_a.find { |g| g["code"].as_s == "secret_in_url" }.not_nil!
      %w(code category host title severity hit_count affected affected_count evidence sample_flow_id cwe).each do |k|
        issue.as_h.has_key?(k).should be_true
      end
      issue["host"].as_s.should eq("acme.test")
      issue["category"].as_s.should eq("infoleak")
      # The rule text rides once per reply, keyed by code, not on the row.
      issue.as_h.has_key?("remediation").should be_false
      res["codes"]["secret_in_url"]["remediation"].as_s.should eq(Gori::Probe.remediation("secret_in_url"))
      res["codes"]["secret_in_url"]["cwe_name"].as_s.should eq(Gori::Probe.cwe_name("secret_in_url"))
    end
  end

  # A finding lists its first affected URLs; `affected_count` keeps the whole list's size and
  # `affected_limit` asks for more of it.
  it "lists the first affected URLs and serves more on affected_limit" do
    with_store do |store|
      8.times do |i|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64 + i, scheme: "https", host: "acme.test", port: 443, method: "GET",
          target: "/login/#{i}?token=supersecretvalue123", http_version: "HTTP/1.1",
          head: "GET /login/#{i}?token=supersecretvalue123 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      end
      tools = tools_for(store)
      find = ->(res : JSON::Any) { res["issues"].as_a.find { |g| g["code"].as_s == "secret_in_url" }.not_nil! }
      row = find.call(call_json(tools, "probe_scan", "{}"))
      row["affected"].as_a.size.should eq(Gori::MCP::Tools::PROBE_AFFECTED_LIMIT.default)
      row["affected_count"].as_i.should eq(8)
      find.call(call_json(tools, "probe_scan", %({"affected_limit":50})))["affected"].as_a.size.should eq(8)
      row["affected_capped"]?.should be_nil
    end
  end

  # The fold stops collecting at PROBE_AFFECTED_CAP, so past it `affected_count` is a floor and
  # the row has to say so rather than read as "these are all of them".
  it "marks a row whose affected list hit the cap" do
    cap = Gori::Store::PROBE_AFFECTED_CAP
    with_store do |store|
      (cap + 5).times do |i|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64 + i, scheme: "https", host: "acme.test", port: 443, method: "GET",
          target: "/login/#{i}?token=supersecretvalue123", http_version: "HTTP/1.1",
          head: "GET /login/#{i}?token=supersecretvalue123 HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      end
      row = call_json(tools_for(store), "probe_scan", "{}")["issues"].as_a.find { |g| g["code"].as_s == "secret_in_url" }.not_nil!
      row["hit_count"].as_i.should eq(cap + 5)
      row["affected_count"].as_i.should eq(cap)
      row["affected_capped"].as_bool.should be_true
    end
  end

  # #1649: a scan has no cursor, so past the reply budget the report says `truncated` and the
  # budget's `cut_by`, with `issue_count` still the whole scan's.
  it "holds the report to the reply budget and says it was truncated" do
    with_store do |store|
      200.times do |i|
        target = "/login/#{"p" * 1000}?token=supersecretvalue123"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h#{i}.acme.test", port: 443,
          method: "GET", target: target, http_version: "HTTP/1.1",
          head: "GET #{target} HTTP/1.1\r\nHost: h#{i}.acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      end
      res = call_json(tools_for(store), "probe_scan", %({"limit":2000}))
      res.to_json.bytesize.should be < Gori::MCP::Tools::REPLY_ROWS_BUDGET + 4096
      res["cut_by"].as_s.should eq("bytes")
      res["truncated"].as_bool.should be_true
      res["issue_count"].as_i.should be > res["issues"].as_a.size
    end
  end

  it "filters by severity" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)
      res = call_json(tools, "probe_scan", %({"severity":"critical"}))
      codes = res["issues"].as_a.map { |g| g["code"].as_s }
      codes.should_not contain("secret_in_url") # it's High, below Critical
    end
  end

  it "rejects an active scan without write access (read-only)" do
    with_store do |store|
      seed_secret_flow(store)
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      r = tools.call("probe_scan", JSON.parse(%({"active":true})))
      r.is_error.should be_true
      r.text.should contain("read-only")
    end
  end

  it "passively scans even under --read-only (passive needs no write access)" do
    with_store do |store|
      seed_secret_flow(store)
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      res = call_json(tools, "probe_scan", "{}")
      res["issue_count"].as_i.should be > 0
    end
  end

  it "refuses an active scan when no scope is configured (SCOPE_BLOCKED, no network)" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)
      r = tools.call("probe_scan", JSON.parse(%({"active":true})))
      r.is_error.should be_true
      r.text.should contain("scope")
    end
  end

  it "accepts unsafe/aggressive params, inert (not echoed) under a passive scan" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)
      # active defaults false → the two knobs parse but do nothing and are not echoed.
      res = call_json(tools, "probe_scan", %({"unsafe":true,"aggressive":true}))
      res["active"].as_bool.should be_false
      res.as_h.has_key?("active_unsafe_methods").should be_false
      res.as_h.has_key?("active_aggressive").should be_false
      res["issue_count"].as_i.should be > 0 # passive scan still runs normally
    end
  end

  it "refuses an active scan with an excludes-only scope (no include rule would send anything)" do
    with_store do |store|
      seed_secret_flow(store)
      Gori::Scope.load(store).add("exclude", "host", "evil.test") # configured, but zero includes
      tools = tools_for(store)
      r = tools.call("probe_scan", JSON.parse(%({"active":true})))
      r.is_error.should be_true # was: silently ran zero active probes and reported success
      r.text.should contain("include")
    end
  end
end

# Persist a probe finding the way the live Analyzer does, so triage has a row to act on.
private def seed_probe_issue(store, code = "secret_in_url", host = "acme.test",
                             severity = Gori::Store::Severity::High,
                             flow_id : Int64? = nil, repeater_id : Int64? = nil) : Gori::Store::ProbeIssue
  store.upsert_probe_issue(Gori::Probe::Detection.new(
    code: code, category: "infoleak", host: host, title: "token in URL",
    severity: severity, url: "https://#{host}/login", evidence: "token",
    flow_id: flow_id, repeater_id: repeater_id))
  store.probe_issues.find { |i| i.code == code && i.host == host }.not_nil!
end

describe "MCP probe triage tools" do
  it "lists persisted findings open-only by default, and all under include_closed" do
    with_store do |store|
      issue = seed_probe_issue(store)
      tools = tools_for(store)

      res = call_json(tools, "probe_issues", "{}")
      res["total"].as_i.should eq(1)
      row = res["issues"].as_a.first
      row["id"].as_i64.should eq(issue.id)
      row["status"].as_s.should eq("open")
      %w(id code category host title severity status hit_count sample_flow_id).each do |k|
        row.as_h.has_key?(k).should be_true
      end
      res["codes"][row["code"].as_s]["remediation"].as_s.should_not be_empty

      call_json(tools, "probe_dismiss", %({"id":#{issue.id}}))["status"].as_s.should eq("false-positive")
      call_json(tools, "probe_issues", "{}")["total"].as_i.should eq(0) # gone from the default lens
      call_json(tools, "probe_issues", %({"include_closed":true}))["total"].as_i.should eq(1)
    end
  end

  it "toggles a single finding dismissed then back open" do
    with_store do |store|
      issue = seed_probe_issue(store)
      tools = tools_for(store)
      call_json(tools, "probe_dismiss", %({"id":#{issue.id}}))["status"].as_s.should eq("false-positive")
      call_json(tools, "probe_dismiss", %({"id":#{issue.id}}))["status"].as_s.should eq("open")
    end
  end

  it "returns a busy error when toggling dismiss fails to land in the store" do
    with_rule_update_failing_store do |store|
      issue = seed_probe_issue(store)
      tools = tools_for(store)
      store.fail_status_update = true
      res = tools.call("probe_dismiss", JSON.parse(%({"id":#{issue.id}})))
      res.is_error.should be_true
      res.text.should contain("finding #{issue.id} is unchanged")
    end
  end

  it "bulk-dismisses by code and by host" do
    with_store do |store|
      seed_probe_issue(store, code: "secret_in_url", host: "a.test")
      seed_probe_issue(store, code: "secret_in_url", host: "b.test")
      seed_probe_issue(store, code: "other_code", host: "b.test")
      tools = tools_for(store)

      call_json(tools, "probe_dismiss", %({"code":"secret_in_url"}))["dismissed"].as_i.should eq(2)
      open_now = call_json(tools, "probe_issues", "{}")["issues"].as_a
      open_now.size.should eq(1)
      open_now.first["code"].as_s.should eq("other_code")

      call_json(tools, "probe_dismiss", %({"host":"b.test"}))["dismissed"].as_i.should eq(1)
      call_json(tools, "probe_issues", "{}")["total"].as_i.should eq(0)
    end
  end

  it "rejects zero or multiple dismiss selectors" do
    with_store do |store|
      seed_probe_issue(store)
      tools = tools_for(store)
      tools.call("probe_dismiss", JSON.parse("{}")).is_error.should be_true
      tools.call("probe_dismiss", JSON.parse(%({"id":1,"code":"x"}))).is_error.should be_true
    end
  end

  it "promotes a finding to an Issue exactly once" do
    with_store do |store|
      issue = seed_probe_issue(store)
      tools = tools_for(store)

      res = call_json(tools, "probe_promote", %({"id":#{issue.id}}))
      res["promoted"].as_bool.should be_true
      issue_id = res["issue_id"].as_i64
      created = store.get_issue(issue_id).not_nil!
      created.title.should eq(issue.title)
      created.severity.should eq(Gori::Store::Severity::High)
      created.host.should eq("acme.test")
      store.get_probe_issue(issue.id).not_nil!.status.confirmed?.should be_true

      # A second call must NOT mint a duplicate Issue.
      again = call_json(tools, "probe_promote", %({"id":#{issue.id}}))
      again["promoted"].as_bool.should be_false
      again["issue_id"].as_i64.should eq(issue_id) # a retry still learns which Issue it is
      store.issues.size.should eq(1)
    end
  end

  it "carries Repeater-only evidence across a promotion as an entity link" do
    with_store do |store|
      rid = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, false, true, nil, 0)
      issue = seed_probe_issue(store, repeater_id: rid)
      issue.sample_flow_id.should be_nil
      tools = tools_for(store)

      issue_id = call_json(tools, "probe_promote", %({"id":#{issue.id}}))["issue_id"].as_i64
      links = store.list_links(Gori::Store::LinkOwnerKind::Issue, issue_id)
      links.any? { |l| l.ref_kind.repeater? && l.ref_id == rid }.should be_true
    end
  end

  it "deletes one finding and clears them all" do
    with_store do |store|
      a = seed_probe_issue(store, code: "secret_in_url", host: "a.test")
      seed_probe_issue(store, code: "secret_in_url", host: "b.test")
      tools = tools_for(store)

      call_json(tools, "probe_delete", %({"id":#{a.id}}))["deleted"].as_i.should eq(1)
      store.count_probe_issues.should eq(1)

      call_json(tools, "probe_delete", %({"all":true,"confirm":true}))["deleted"].as_i.should eq(1)
      store.count_probe_issues.should eq(0)
    end
  end

  it "refuses triage under --read-only" do
    with_store do |store|
      issue = seed_probe_issue(store)
      ro = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      ro.call("probe_dismiss", JSON.parse(%({"id":#{issue.id}}))).is_error.should be_true
      ro.call("probe_promote", JSON.parse(%({"id":#{issue.id}}))).is_error.should be_true
      ro.call("probe_delete", JSON.parse(%({"id":#{issue.id}}))).is_error.should be_true
      # …but LISTING them stays available: triage state is read-only-safe.
      call_json(ro, "probe_issues", "{}")["total"].as_i.should eq(1)
    end
  end
end

describe "MCP probe rules + mode tools" do
  it "lists built-in and custom rules with their enabled state and the project mode" do
    with_store do |store|
      tools = tools_for(store)
      res = call_json(tools, "list_probe_rules", "{}")
      res["mode"].as_s.should eq("passive") # the fresh-project default
      # Three built-ins ship OFF by default (the opt-in request-smuggling detector and the two
      # time-based blind rules, SQLi and OS command injection), so a fresh project already reports
      # them disabled — see Probe::DEFAULT_DISABLED_RULES.
      res["disabled_count"].as_i.should eq(3)
      rules = res["rules"].as_a
      rules.size.should be > 0
      kinds = rules.map { |r| r["kind"].as_s }.uniq
      kinds.should contain("passive")
      kinds.should contain("active")
      # An active rule advertises its per-flow request cost; a passive one sends nothing.
      active = rules.find { |r| r["kind"].as_s == "active" }.not_nil!
      active.as_h.has_key?("requests_per_flow").should be_true
      rules.find { |r| r["kind"].as_s == "passive" }.not_nil!.as_h.has_key?("requests_per_flow").should be_false
    end
  end

  it "filters the catalog by kind" do
    with_store do |store|
      tools = tools_for(store)
      res = call_json(tools, "list_probe_rules", %({"kind":"active"}))
      res["rules"].as_a.map { |r| r["kind"].as_s }.uniq.should eq(["active"])
      tools.call("list_probe_rules", JSON.parse(%({"kind":"bogus"}))).is_error.should be_true
    end
  end

  it "disables a built-in and the change is what a scan actually honours" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)

      before = call_json(tools, "probe_scan", "{}")["issues"].as_a.map { |g| g["code"].as_s }
      before.should contain("secret_in_url")

      call_json(tools, "set_probe_rule_enabled", %({"id":"secret_in_url","enabled":false}))["enabled"].as_bool.should be_false
      # 4 = secret_in_url (just disabled) + request_smuggling, sqli_time_based and
      # cmd_injection_time_based (off by default).
      call_json(tools, "list_probe_rules", "{}")["disabled_count"].as_i.should eq(4)

      after = call_json(tools, "probe_scan", "{}")["issues"].as_a.map { |g| g["code"].as_s }
      after.should_not contain("secret_in_url")

      call_json(tools, "set_probe_rule_enabled", %({"id":"secret_in_url","enabled":true}))
      call_json(tools, "probe_scan", "{}")["issues"].as_a.map { |g| g["code"].as_s }.should contain("secret_in_url")
    end
  end

  it "creates a custom rule that a subsequent scan runs" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        body: "leak sk_live_abc".to_slice, content_type: "text/html"))
      tools = tools_for(store)

      created = call_json(tools, "create_probe_rule",
        %({"title":"stripe key","pattern":"sk_live_[a-z]+","match_kind":"regex","severity":"high"}))
      rule_id = created["id"].as_s
      rule_id.should start_with("custom_p_")

      found = call_json(tools, "probe_scan", "{}")["issues"].as_a.find { |g| g["code"].as_s == rule_id }.not_nil!
      found["severity"].as_s.should eq("high")
      found["title"].as_s.should eq("stripe key")

      call_json(tools, "set_probe_rule_enabled", %({"id":"#{rule_id}","enabled":false}))
      call_json(tools, "probe_scan", "{}")["issues"].as_a
        .none? { |g| g["code"].as_s == rule_id }.should be_true

      call_json(tools, "delete_probe_rule", %({"id":"#{rule_id}"}))["deleted"].as_i.should eq(1)
      store.probe_custom_rules.empty?.should be_true
    end
  end

  it "refuses to enable a custom rule whose kind this build does not know, and never runs it" do
    with_store do |store|
      seed_secret_flow(store)
      tools = tools_for(store)
      row = store.insert_probe_custom_rule("future", "", "request", "whole", "wasm", "supersecretvalue123",
        Gori::Store::Severity::High, enabled: false)
      r = tools.call("set_probe_rule_enabled", JSON.parse(%({"id":"custom_p_#{row}","enabled":true})))
      r.is_error.should be_true
      r.text.should contain("inert")
      store.probe_custom_rules.find! { |c| c.id == row }.enabled?.should be_false
      # Even enabled behind the tool's back, the engine does not read 'wasm' as a substring match.
      store.set_probe_custom_rule_enabled(row, true)
      call_json(tools, "probe_scan", "{}")["issues"].as_a
        .none? { |g| g["code"].as_s == "custom_p_#{row}" }.should be_true
    end
  end

  it "refuses a regex PCRE rejects instead of saving a rule that can never match" do
    with_store do |store|
      tools = tools_for(store)
      r = tools.call("create_probe_rule", JSON.parse(%({"title":"x","pattern":"[unclosed","match_kind":"regex"})))
      r.is_error.should be_true
      r.text.should contain("missing terminating ]") # the compiler's reason, as create_rule says it (#1793)
      store.probe_custom_rules.empty?.should be_true
    end
  end

  it "refuses to delete a built-in (disable is the only option)" do
    with_store do |store|
      tools = tools_for(store)
      r = tools.call("delete_probe_rule", JSON.parse(%({"id":"secret_in_url"})))
      r.is_error.should be_true
      r.text.should contain("set_probe_rule_enabled")
      tools.call("set_probe_rule_enabled", JSON.parse(%({"id":"no_such_rule","enabled":false}))).is_error.should be_true
    end
  end

  it "says an unknown id is no rule, instead of pointing it at the toggle" do
    with_store do |store|
      r = tools_for(store).call("delete_probe_rule", JSON.parse(%({"id":"totally_made_up"})))
      r.is_error.should be_true
      r.text.should contain("no project custom rule")
      r.text.should_not contain("set_probe_rule_enabled")
    end
  end

  it "updates a custom rule's fields" do
    with_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "create_probe_rule", %({"title":"a","pattern":"AAA"}))["id"].as_s
      call_json(tools, "update_probe_rule",
        %({"id":"#{id}","title":"b","pattern":"BBB","side":"request","region":"header","severity":"low"}))
      row = store.probe_custom_rules.first
      row.title.should eq("b")
      row.pattern.should eq("BBB")
      row.side.should eq("request")
      row.region.should eq("header")
      row.severity.should eq(Gori::Store::Severity::Low)
    end
  end

  it "keeps the spaces around a pattern, and refuses one of nothing else" do
    with_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "create_probe_rule", %({"title":"a","pattern":" v0 "}))["id"].as_s
      store.probe_custom_rules.first.pattern.should eq(" v0 ")
      call_json(tools, "update_probe_rule", %({"id":"#{id}","pattern":" v1 "}))
      store.probe_custom_rules.first.pattern.should eq(" v1 ")
      tools.call("create_probe_rule", JSON.parse(%({"title":"a","pattern":"  "}))).is_error.should be_true
      tools.call("create_probe_rule", JSON.parse(%({"title":"a"}))).is_error.should be_true
    end
  end

  # Partial, like every other update_* tool: an omitted field keeps its stored value instead of
  # snapping back to create's defaults (string / info / "" / response / body).
  it "keeps every field an update omits" do
    with_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "create_probe_rule",
        %({"title":"a","pattern":"A+","match_kind":"regex","severity":"high","description":"d","side":"request","region":"header"}))["id"].as_s
      call_json(tools, "update_probe_rule", %({"id":"#{id}","title":"renamed"}))
      row = store.probe_custom_rules.first
      row.title.should eq("renamed")
      row.pattern.should eq("A+")
      row.kind.should eq("regex")
      row.severity.should eq(Gori::Store::Severity::High)
      row.description.should eq("d")
      row.side.should eq("request")
      row.region.should eq("header")
    end
  end

  # A custom probe rule IS a detection. Reporting the new title over a rolled-back batch tells
  # the agent the rule now carries its widened pattern while every later scan still runs the OLD
  # one — a false negative it was told not to expect. PROJECT_BUSY/retryable, like the
  # `set_probe_rule_enabled` twin, because calling again is the right move.
  it "refuses to report an edit the store did not commit" do
    with_rule_update_failing_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "create_probe_rule", %({"title":"a","pattern":"AAA"}))["id"].as_s

      store.fail_update = true
      r = tools.call("update_probe_rule", JSON.parse(%({"id":"#{id}","title":"b","pattern":"BBB"})))
      r.is_error.should be_true
      r.error_code.should eq("PROJECT_BUSY")
      r.retryable.should be_true
      r.text.should contain("NOT updated")

      # And the rule the next scan runs is still the one it was.
      row = store.probe_custom_rules.first
      row.title.should eq("a")
      row.pattern.should eq("AAA")
    end
  end

  # A delete the store rolled back used to come back `{"deleted":1}` — the phantom success this
  # server refuses everywhere else, and worse here because delete_probe_rule is an
  # AGENT_ACTION_TOOLS verb, so a delete that never landed also logged `delete_probe_rule ok`
  # into the human's Activity feed. The CLI twin (cli/run/probe.cr) has always checked it.
  it "refuses to report a delete the store did not commit" do
    with_rule_update_failing_store do |store|
      tools = tools_for(store)
      id = call_json(tools, "create_probe_rule", %({"title":"a","pattern":"AAA"}))["id"].as_s

      store.fail_delete = true
      r = tools.call("delete_probe_rule", JSON.parse(%({"id":"#{id}"})))
      r.is_error.should be_true
      r.error_code.should eq("PROJECT_BUSY")
      r.retryable.should be_true
      r.text.should contain("NOT deleted")

      # And the rule the next scan runs is still there.
      store.probe_custom_rules.map(&.title).should eq(["a"])
    end
  end

  it "round-trips the scan mode and rejects an unknown label" do
    with_store do |store|
      tools = tools_for(store)
      store.probe_mode.passive?.should be_true

      res = call_json(tools, "set_probe_mode", %({"mode":"aggressive"}))
      res["mode"].as_s.should eq("aggressive")
      res["probes_actively"].as_bool.should be_true
      store.probe_mode.aggressive?.should be_true

      call_json(tools, "set_probe_mode", %({"mode":"off"}))["scanning"].as_bool.should be_false

      # Mode.from_setting falls back to Passive on an unknown label — a typo must NOT be
      # reported as a successful mode change.
      tools.call("set_probe_mode", JSON.parse(%({"mode":"agressive"}))).is_error.should be_true
      store.probe_mode.off?.should be_true
    end
  end

  it "refuses rule/mode mutation under --read-only but still lists" do
    with_store do |store|
      ro = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      ro.call("set_probe_rule_enabled", JSON.parse(%({"id":"secret_in_url","enabled":false}))).is_error.should be_true
      ro.call("create_probe_rule", JSON.parse(%({"title":"x","pattern":"y"}))).is_error.should be_true
      ro.call("set_probe_mode", JSON.parse(%({"mode":"off"}))).is_error.should be_true
      call_json(ro, "list_probe_rules", "{}")["rules"].as_a.size.should be > 0
    end
  end
end

describe "MCP probe_delete guards" do
  it "refuses all:true without confirm, and refuses id+all together" do
    with_store do |store|
      a = seed_probe_issue(store, code: "secret_in_url", host: "a.test")
      seed_probe_issue(store, code: "secret_in_url", host: "b.test")
      tools = tools_for(store)

      # all:true wipes every SUPPRESSION too, so a rescan re-discovers everything — gated.
      r = tools.call("probe_delete", JSON.parse(%({"all":true})))
      r.is_error.should be_true
      r.text.should contain("2")
      store.count_probe_issues.should eq(2)

      # `all` must not silently win over an explicit `id`: an agent that sets it defensively
      # alongside a specific finding would otherwise lose the whole table.
      both = tools.call("probe_delete", JSON.parse(%({"id":#{a.id},"all":true})))
      both.is_error.should be_true
      store.count_probe_issues.should eq(2)

      call_json(tools, "probe_delete", %({"all":true,"confirm":true}))["deleted"].as_i.should eq(2)
      store.count_probe_issues.should eq(0)
    end
  end

  it "accepts category:custom, which scans now emit and persisted rows have always held" do
    with_store do |store|
      store.upsert_probe_issue(Gori::Probe::Detection.new(
        code: "custom_p_1", category: "custom", host: "acme.test", title: "stripe key",
        severity: Gori::Store::Severity::High, url: "https://acme.test/x"))
      tools = tools_for(store)

      res = call_json(tools, "probe_issues", %({"category":"custom"}))
      res["total"].as_i.should eq(1)
      res["issues"].as_a.first["code"].as_s.should eq("custom_p_1")
    end
  end
end

# --- probe_scan must say what an active scan did not test ----------------------------------
describe "MCP probe_scan — coverage" do
  it "names the checks that did not run, and is absent from a passive scan" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    spawn do
      while conn = server.accept?
        Gori::Proxy::Codec::Http1.read_head(conn) rescue nil
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok" rescue nil
        conn.close rescue nil
      end
    end
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "http",
        host: "127.0.0.1", port: port, method: "GET", target: "/p?id=1&a=x&b=x&c=x&d=x&e=x&f=x", http_version: "HTTP/1.1",
        head: "GET /p?id=1&a=x&b=x&c=x&d=x&e=x&f=x HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice, body: "ok".to_slice,
        content_type: "text/plain", duration_us: 1_i64))
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = tools_for(store)
      scan = call_json(tools, "probe_scan", %({"active":true}))
      scan["active_tested"].as_bool.should be_true
      coverage = scan["coverage"]
      coverage["out_of_scope"]?.should be_nil
      off = coverage["not_run"].as_a.select(&.["why"].as_s.includes?("off by default")).map(&.["rule"].as_s)
      off.should contain("sqli_time_based")
      coverage["partly_tested"].as_a.map(&.["rule"].as_s).should contain("sqli_boolean_based")
      call_json(tools, "probe_scan", "{}")["coverage"]?.should be_nil

      # A scope that names some other host: nothing goes out, and the reply says so.
      store.scope_rules.each { |r| store.remove_scope_rule(r[0]) }
      store.add_scope_rule("include", "host", "other.test")
      scan = call_json(tools, "probe_scan", %({"active":true}))
      scan["active_tested"].as_bool.should be_false
      scan["coverage"]["out_of_scope"]["endpoints"].as_i.should eq(1)
    end
  ensure
    server.try &.close
  end
end

# --- probe_scan must say when the out-of-band rules were inert ---------------------------
#
# An OOB rule closes its loop through a third-party interaction server, not on the sending
# socket, so it needs an `oast_sessions` row to mint against (`OutOfBand::StoreMinter`). With
# none it plans nothing, sends nothing, and finds nothing — and an agent reading an empty
# `issues` array records "no blind SSRF" for a check that never ran. `gori run probe` prints
# this as a notice and the TUI's Rules sub-tab badges it "needs OAST"; MCP was the one surface
# that stayed silent, and it is the surface where a clean-looking result is believed without a
# human reading the run.
describe "MCP probe_scan — out-of-band reachability" do
  # The QUERY matches nothing on purpose: the notice is a property of the project's OAST
  # state, not of what was scanned, so this needs no flow — and an active scan over a real one
  # would put this example on the wire.
  it "names the enabled OOB rules and says an empty result is not an answer about them" do
    with_store do |store|
      seed_secret_flow(store)
      store.add_scope_rule("include", "host", "acme.test")
      tools = tools_for(store)
      res = call_json(tools, "probe_scan", %({"active":true,"query":"host:nothing.invalid"}))
      oob = res["out_of_band"]
      oob["session"].as_bool.should be_false
      rules = oob["inert_rules"].as_a.map(&.as_s)
      Gori::Probe::OOB_RULE_IDS.each { |id| rules.should contain(id) }
      oob["note"].as_s.should contain("NOT evidence")
      oob["note"].as_s.should contain("persist:true")
    end
  end

  it "says nothing once a session exists to mint against" do
    with_store do |store|
      seed_secret_flow(store)
      store.add_scope_rule("include", "host", "acme.test")
      # Stamped, as every register path stamps the row it saves.
      store.touch_oast_session(store.insert_oast_session(nil, "custom-http", "https://oob.example/hits", "corr", "", nil, nil))
      store.flush
      res = call_json(tools_for(store), "probe_scan", %({"active":true,"query":"host:nothing.invalid"}))
      res.as_h.has_key?("out_of_band").should be_false
    end
  end

  # A PASSIVE scan plants nothing by design, so reporting a missing listener there would be
  # noise on the one mode that never sends.
  it "stays silent on a passive scan" do
    with_store do |store|
      seed_secret_flow(store)
      res = call_json(tools_for(store), "probe_scan", "{}")
      res.as_h.has_key?("out_of_band").should be_false
    end
  end
end
