require "../spec_helper"
require "../support/probe_harness"

private def make_issue(code, host = "acme.test") : Gori::Store::ProbeIssue
  Gori::Store::ProbeIssue.new(1_i64, code, "headers", host, "t",
    Gori::Store::Severity::Low, Gori::Store::Status::Open, 1_i64, [] of String, nil, nil, 1_i64, 1_i64)
end

# Flip one built-in probe rule on/off the way the Rules sub-tab does. `Probe.set_rule_enabled`
# (never a bare add/delete) is the single place the DEFAULT-OFF flip lives.
private def set_probe_rule_enabled(store, id : String, enabled : Bool) : Nil
  dis = store.probe_disabled_rules
  Gori::Probe.set_rule_enabled(dis, id, enabled)
  store.set_probe_disabled_rules(dis)
end

describe Gori::Probe::Analyzer do
  # Active only processes live channel events unless backfill re-arms recent History.
  # Without that, switching Passive→Active (or reopening a project already on Active)
  # never probes flows that already completed passive analysis.
  it "set_mode Active and start(Active) re-arm without raising on stored flows" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/search?q=hi", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      feed = Channel(Gori::Store::FlowEvent).new(8)

      # start while already Active (persisted project) — backfill path
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Active, true)
      a.start
      sleep 50.milliseconds # let the backfill fiber run (no network assert — queue may drop)
      a.stop

      # Passive → Active transition mid-session
      feed2 = Channel(Gori::Store::FlowEvent).new(8)
      b = Gori::Probe::Analyzer.new(store, scope, feed2, Gori::Probe::Mode::Passive, true)
      b.start
      b.set_mode(Gori::Probe::Mode::Active)
      sleep 50.milliseconds
      b.stop
    end
  end

  # The disabled-rule list is the ONLY thing between a disabled active rule and a real request.
  # `store.probe_disabled_rules` used to swallow a store/parse failure into an empty set — read
  # as "nothing is disabled" — so a corrupt value made ACTIVE probing send everything. The
  # commit that added the `degraded` flag could never fire because of that swallow.
  it "fails closed on active probing when the disabled-rule list cannot be read" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/reflect?q=hi", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      detail = store.recent_flows(1).first.try { |r| store.get_flow(r.id) }.not_nil!

      # Sanity: a readable (empty) disabled list estimates at least one active rule for this flow.
      feed = Channel(Gori::Store::FlowEvent).new(8)
      ok = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Active, true)
      ok.active_estimate(detail).should_not be_empty

      # Corrupt the stored value to a truncated JSON blob — probe_disabled_rules now RAISES.
      store.@db.exec("INSERT OR REPLACE INTO settings (key, value) VALUES ('probe_disabled_rules', '[\"reflected')")
      expect_raises(JSON::ParseException) { store.probe_disabled_rules_strict } # active-send read raises
      store.probe_disabled_rules.should be_empty                                # display read degrades

      # An analyzer built on the corrupt store is degraded → estimates NOTHING (sends nothing).
      feed2 = Channel(Gori::Store::FlowEvent).new(8)
      degraded = Gori::Probe::Analyzer.new(store, scope, feed2, Gori::Probe::Mode::Active, true)
      degraded.active_estimate(detail).should be_empty
    end
  end

  # AGGRESSIVE drives the SAME automatic pipeline as ACTIVE (probes_actively?), but with widened
  # Options (unsafe methods + raised caps). It stays scope-gated. No network assert — the queue may
  # drop and sends to acme.test won't resolve; this verifies the pipeline re-arms and persists the
  # mode without raising over an in-scope unsafe-method (POST) flow.
  it "AGGRESSIVE mode re-arms the pipeline + persists over an in-scope POST flow" do
    with_store do |store|
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/submit?q=hi", method: "POST", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")

      # start already in AGGRESSIVE (persisted project) — backfill path over the POST
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Aggressive, true)
      a.start
      sleep 50.milliseconds
      a.stop

      # ACTIVE → AGGRESSIVE transition mid-session re-arms and persists the new mode.
      feed2 = Channel(Gori::Store::FlowEvent).new(8)
      b = Gori::Probe::Analyzer.new(store, scope, feed2, Gori::Probe::Mode::Active, true)
      b.start
      b.set_mode(Gori::Probe::Mode::Aggressive)
      store.probe_mode.should eq(Gori::Probe::Mode::Aggressive)
      sleep 50.milliseconds
      b.stop
    end
  end

  it "re-plans blind SQLi probes with aggressive keys when switching from Active to Aggressive" do
    with_store do |store|
      set_probe_rule_enabled(store, "sqli_time_based", true)
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/search?id=42", body: "<p>results</p>")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")

      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Active, true)
      a.start
      sleep 50.milliseconds

      # Active pass planned the default base keys
      a.@active_seen.should contain("sqli_boolean_based|acme.test:443|GET|/search|2:id@query|num:id|comment:id")
      a.@active_seen.should contain("sqli_time_based|acme.test:443|GET|/search|2:id@query")
      a.@active_seen.should_not contain("sqli_boolean_based|acme.test:443|GET|/search|2:id@query|aggr")
      a.@active_seen.should_not contain("sqli_time_based|acme.test:443|GET|/search|2:id@query|aggr")

      # Transition to Aggressive triggers backfill, which must re-plan the wider breakouts / delay families
      a.set_mode(Gori::Probe::Mode::Aggressive)
      sleep 50.milliseconds
      a.stop

      a.@active_seen.should contain("sqli_boolean_based|acme.test:443|GET|/search|2:id@query|aggr")
      a.@active_seen.should contain("sqli_time_based|acme.test:443|GET|/search|2:id@query|aggr")
    end
  end

  it "does not re-count a buffered WebSocket secret on every later frame (incremental rescan)" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      fid = detail.row.id
      store.insert_ws_message(fid, "in", 1, "token=#{PROBE_AWS_KEY_ID}".to_slice) # secret frame
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.start
      feed.send(Gori::Store::FlowEvent.new(fid, :updated)) # initial full scan → detect once
      sleep 120.milliseconds
      store.probe_issues.find(&.code.== "secret_in_ws").not_nil!.hit_count.should eq(1_i64)
      # A later, secret-free frame must NOT re-scan the still-buffered secret frame.
      store.insert_ws_message(fid, "in", 1, "ping".to_slice)
      feed.send(Gori::Store::FlowEvent.new(fid, :updated)) # rescan → only the new frame
      sleep 120.milliseconds
      store.probe_issues.find(&.code.== "secret_in_ws").not_nil!.hit_count.should eq(1_i64)
      a.stop
    end
  end

  it "pages a >WS_MSG_CAP WebSocket backlog without skipping a band (no missed secret)" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      fid = detail.row.id
      store.insert_ws_message(fid, "in", 1, "hello".to_slice) # frame 1 (no secret) → sets hwm
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.start
      feed.send(Gori::Store::FlowEvent.new(fid, :updated)) # initial scan; hwm = frame 1
      sleep 120.milliseconds
      # A burst of >WS_MSG_CAP(200) frames arrives with the secret in frame ~30 — the band a
      # last-200-window rescan would drop (window would be frames ~52..251).
      250.times do |k|
        payload = k == 28 ? "token=#{PROBE_AWS_KEY_ID}" : "frame#{k}"
        store.insert_ws_message(fid, "in", 1, payload.to_slice)
      end
      feed.send(Gori::Store::FlowEvent.new(fid, :updated)) # one rescan must page the whole backlog
      sleep 250.milliseconds
      store.probe_issues.count(&.code.== "secret_in_ws").should eq(1) # the banded secret was caught
      a.stop
    end
  end

  it "scans a WebSocket flow FIRST seen with a large backlog from its oldest frame" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      fid = detail.row.id
      # A >WS_MSG_CAP backlog already exists before the FIRST scan (the live :updated was dropped
      # and catch_up picks it up late); the secret is in an OLD frame the last-window would skip.
      260.times do |k|
        payload = k == 20 ? "token=#{PROBE_AWS_KEY_ID}" : "frame#{k}"
        store.insert_ws_message(fid, "in", 1, payload.to_slice)
      end
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.start
      feed.send(Gori::Store::FlowEvent.new(fid, :updated)) # first scan pages the whole backlog from frame 1
      sleep 250.milliseconds
      store.probe_issues.count(&.code.== "secret_in_ws").should eq(1)
      a.stop
    end
  end

  # The WS high-water mark must never advance over frames no rule READ. With ws_payloads off the
  # rescan still paged the buffer and moved the mark, so re-enabling the built-in could never
  # reach the frames captured while it was off — they were permanently invisible.
  it "detects a WS secret while ws_payloads is enabled (control for the disabled-rule case)" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      fid = detail.row.id
      store.probe_disabled_rules_strict.includes?("ws_payloads").should be_false
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.start
      store.insert_ws_message(fid, "in", 1, "token=#{PROBE_AWS_KEY_ID}".to_slice)
      feed.send(Gori::Store::FlowEvent.new(fid, :updated))
      sleep 200.milliseconds
      a.stop
      store.probe_issues.find(&.code.== "secret_in_ws").should_not be_nil
    end
  end

  it "re-enabling ws_payloads still scans the frames captured while it was off" do
    with_store do |store|
      detail = probe_capture_flow(store,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
        target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      fid = detail.row.id
      # Rule OFF before Analyzer.new — initialize reads the disabled set once.
      set_probe_rule_enabled(store, "ws_payloads", false)
      store.probe_disabled_rules_strict.includes?("ws_payloads").should be_true

      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.start

      # The secret rides a frame captured while the rule was OFF — nothing reads it.
      store.insert_ws_message(fid, "in", 1, "token=#{PROBE_AWS_KEY_ID}".to_slice)
      feed.send(Gori::Store::FlowEvent.new(fid, :updated))
      sleep 200.milliseconds
      store.probe_issues.find(&.code.== "secret_in_ws").should be_nil # rule is off — expected

      # Operator re-enables the built-in; the TUI calls reload_rule_config.
      set_probe_rule_enabled(store, "ws_payloads", true)
      a.reload_rule_config
      # Recovery is driven by the NEXT rescan_ws, not by reload_rule_config itself. No NEW
      # ws_message: the secret exists only in the frame written while the rule was off.
      feed.send(Gori::Store::FlowEvent.new(fid, :updated))
      sleep 200.milliseconds
      a.stop

      store.probe_issues.find(&.code.== "secret_in_ws").should_not be_nil
    end
  end

  it "bumps store.probe_generation on persist and honors session suppress after hard delete" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: x\r\n\r\n",
        target: "/", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      g0 = store.probe_generation

      a.scan_detail(detail)
      store.probe_generation.should be > g0
      before = store.count_probe_issues
      before.should be > 0

      # Simulate UI hard-delete + suppress of one issue (suppress first, like the TUI)
      issue = store.probe_issues.first
      a.suppress(issue.code, issue.host)
      store.delete_probe_issue(issue.id)
      store.count_probe_issues.should eq(before - 1)

      # Fresh flow on the same host: suppressed code must not resurrect
      d2 = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: x\r\n\r\n",
        target: "/b", body: "<p>hi</p>")
      a.scan_detail(d2)
      store.probe_issues.count { |i| i.code == issue.code && i.host == issue.host }.should eq(0)
    end
  end

  # The Fuzzer hands over every row one drain took. A commit each held the TUI's thread.
  it "records a batch of details as scan_detail would, in one commit" do
    resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: nginx\r\nSet-Cookie: sid=k7Qx2Rv9\r\n\r\n"
    found = [] of Array({String, String, Int32 | Int64, Array(String), String?, Int64?})
    [false, true].each do |batched|
      with_store do |store|
        details = %w[/a /b /c].map { |t| probe_capture_flow(store, resp, target: t, body: "<p>hi</p>") }
        a = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
          Channel(Gori::Store::FlowEvent).new(8), Gori::Probe::Mode::Passive, true)
        a.suppress("tech_server", details.first.row.host)
        g0 = store.probe_generation
        batched ? a.scan_details(details) : details.each { |d| a.scan_detail(d) }
        (store.probe_generation - g0).should eq(batched ? 1 : 3)
        found << store.probe_issues.map do |i|
          {i.code, i.host, i.hit_count.as(Int32 | Int64), i.affected, i.evidence, i.sample_flow_id}
        end.sort_by!(&.[0])
      end
    end
    found[0].map(&.[0]).should contain("cookie_no_httponly")
    found[0].map(&.[0]).should_not contain("tech_server")
    found[1].should eq(found[0])
  end

  # Regression: delete used to only mute for the current process. Project leave/re-open
  # built a new Analyzer (empty @suppressed) and Active backfill re-inserted the row.
  it "hard-delete survives a new Analyzer (project re-open) via durable suppressions" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: nginx\r\n\r\n",
        target: "/", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      feed = Channel(Gori::Store::FlowEvent).new(8)
      a = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
      a.scan_detail(detail)
      issue = store.probe_issues.find(&.code.==("tech_server")).not_nil!
      code, host = issue.code, issue.host

      # TUI delete path: memory suppress + store delete (store also writes probe_suppressions)
      a.suppress(code, host)
      store.delete_probe_issue(issue.id)
      store.probe_suppressions.includes?({code, host}).should be_true
      store.count_probe_issues.should eq(store.probe_issues.size)

      # Simulate leave_project → open again: brand-new Analyzer loads durable suppressions
      feed2 = Channel(Gori::Store::FlowEvent).new(8)
      b = Gori::Probe::Analyzer.new(store, scope, feed2, Gori::Probe::Mode::Passive, true)
      b.start # load_suppressions
      d2 = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: nginx\r\n\r\n",
        target: "/again", body: "<p>hi</p>")
      b.scan_detail(d2)
      store.probe_issues.count { |i| i.code == code && i.host == host }.should eq(0)

      # Store-level gate alone (no analyzer suppress) also blocks direct upsert
      det = Gori::Probe::Detection.new(code, "tech", host, "https://#{host}/", "Server: nginx",
        Gori::Store::Severity::Info, "nginx", d2.row.id)
      store.upsert_probe_issue(det)
      store.probe_issues.count { |i| i.code == code && i.host == host }.should eq(0)

      b.stop
    end
  end

  it "clear_probe_issues drops durable suppressions so a full rescan can re-find" do
    with_store do |store|
      d = Gori::Probe::Detection.new("reflected_param", "active", "xss.test", "https://xss.test/",
        "Reflected parameter", Gori::Store::Severity::Medium, "q", 1_i64)
      store.upsert_probe_issue(d)
      id = store.probe_issues.first.id
      store.delete_probe_issue(id)
      store.probe_suppressions.includes?({"reflected_param", "xss.test"}).should be_true

      store.clear_probe_issues
      store.probe_suppressions.includes?({"reflected_param", "xss.test"}).should be_false
      store.upsert_probe_issue(d)
      store.count_probe_issues.should eq(1)
    end
  end
end

describe Gori::Probe::Mode do
  it "persists per-project and defaults to Passive" do
    with_store do |store|
      store.probe_mode.should eq(Gori::Probe::Mode::Passive) # default when unset
      store.set_probe_mode(Gori::Probe::Mode::Active)
      store.probe_mode.should eq(Gori::Probe::Mode::Active)
    end
  end

  it "round-trips its label and cycles" do
    Gori::Probe::Mode.from_setting("off").should eq(Gori::Probe::Mode::Off)
    Gori::Probe::Mode.from_setting(nil).should eq(Gori::Probe::Mode::Passive)
    Gori::Probe::Mode.from_setting("aggressive").should eq(Gori::Probe::Mode::Aggressive)
    Gori::Probe::Mode::Off.cycle.should eq(Gori::Probe::Mode::Passive)
    # OFF → PASSIVE → ACTIVE → AGGRESSIVE → OFF
    Gori::Probe::Mode::Active.cycle.should eq(Gori::Probe::Mode::Aggressive)
    Gori::Probe::Mode::Aggressive.cycle.should eq(Gori::Probe::Mode::Off)
  end

  it "persists and reloads Aggressive" do
    with_store do |store|
      store.set_probe_mode(Gori::Probe::Mode::Aggressive)
      store.probe_mode.should eq(Gori::Probe::Mode::Aggressive)
    end
  end

  it "probes_actively? covers Active and Aggressive only" do
    Gori::Probe::Mode::Off.probes_actively?.should be_false
    Gori::Probe::Mode::Passive.probes_actively?.should be_false
    Gori::Probe::Mode::Active.probes_actively?.should be_true
    Gori::Probe::Mode::Aggressive.probes_actively?.should be_true
  end
end

describe "Gori::Probe::Filter (incomplete terms)" do
  it "treats a mid-typed negated field term as a no-op (does not blank the list)" do
    issues = [make_issue("missing_csp"), make_issue("missing_hsts")]
    Gori::Probe::Filter.parse("-host:").apply(issues).size.should eq(2)
    Gori::Probe::Filter.parse("host:").apply(issues).size.should eq(2)
    # a complete negated term still filters
    Gori::Probe::Filter.parse("-code:csp").apply(issues).map(&.code).should eq(["missing_hsts"])
  end

  it "reports whether the query explicitly constrains status (drives the open-only lens)" do
    Gori::Probe::Filter.parse("host:api").has_status_term?.should be_false
    Gori::Probe::Filter.parse("").has_status_term?.should be_false
    Gori::Probe::Filter.parse("status:fp host:api").has_status_term?.should be_true
    Gori::Probe::Filter.parse("-st:open").has_status_term?.should be_true
  end
end

describe Gori::Probe do
  describe ".group" do
    it "folds detections exactly like Store#upsert_probe_issue (severity/hit_count/affected/evidence)" do
      with_store do |store|
        det = ->(code : String, host : String, url : String, s : Gori::Store::Severity, ev : String?) do
          Gori::Probe::Detection.new(code, "headers", host, url, "t", s, ev)
        end
        low = Gori::Store::Severity::Low
        medium = Gori::Store::Severity::Medium
        dets = [
          det.call("missing_csp", "a.test", "https://a.test/1", low, nil),
          det.call("missing_csp", "a.test", "https://a.test/2", medium, "x"), # severity rises, url accumulates
          det.call("missing_csp", "a.test", "https://a.test/1", low, "y"),    # dup url (no add); evidence already set
          det.call("missing_hsts", "b.test", "https://b.test/1", low, nil),
        ]
        dets.each { |d| store.upsert_probe_issue(d) }
        stored = store.probe_issues.to_h { |i| {"#{i.code}@#{i.host}", i} }
        grouped = Gori::Probe.group(dets).to_h { |g| {"#{g.code}@#{g.host}", g} }

        grouped.size.should eq(stored.size)
        grouped.each do |key, g|
          s = stored[key]
          g.severity.should eq(s.severity)
          g.hit_count.to_i64.should eq(s.hit_count)
          g.affected.sort.should eq(s.affected.sort)
          g.evidence.should eq(s.evidence) # first non-nil wins (COALESCE)
          g.title.should eq(s.title)       # title tracks the same (highest-severity) observation
        end

        csp = grouped["missing_csp@a.test"]
        csp.severity.should eq(medium)                                   # max seen
        csp.hit_count.should eq(3)                                       # every observation
        csp.affected.should eq(["https://a.test/1", "https://a.test/2"]) # de-duplicated
        csp.evidence.should eq("x")                                      # first non-nil, not "y"
      end
    end

    it "sorts by severity desc and caps the affected list at PROBE_AFFECTED_CAP (hit_count still climbs)" do
      cap = Gori::Store::PROBE_AFFECTED_CAP
      dets = [] of Gori::Probe::Detection
      (cap + 10).times do |i|
        dets << Gori::Probe::Detection.new("missing_csp", "headers", "a.test",
          "https://a.test/#{i}", "t", Gori::Store::Severity::Low)
      end
      dets << Gori::Probe::Detection.new("secret_in_body", "infoleak", "a.test",
        "https://a.test/x", "t", Gori::Store::Severity::High)
      groups = Gori::Probe.group(dets)
      groups.first.code.should eq("secret_in_body") # High sorts above Low
      csp = groups.find!(&.code.==("missing_csp"))
      csp.hit_count.should eq(cap + 10) # every observation counted
      csp.affected.size.should eq(cap)  # but the URL list is capped
    end

    it "accumulates distinct secret/error types for one (code, host) group (not first-wins)" do
      dets = [
        Gori::Probe::Detection.new("secret_in_body", "infoleak", "a.test", "https://a.test/1", "t", Gori::Store::Severity::High, "AWS access key id"),
        Gori::Probe::Detection.new("secret_in_body", "infoleak", "a.test", "https://a.test/2", "t", Gori::Store::Severity::High, "GitHub token"),
        Gori::Probe::Detection.new("secret_in_body", "infoleak", "a.test", "https://a.test/1", "t", Gori::Store::Severity::High, "AWS access key id"),
      ]
      g = Gori::Probe.group(dets).find!(&.code.==("secret_in_body"))
      g.evidence.not_nil!.should contain("AWS access key id")
      g.evidence.not_nil!.should contain("GitHub token") # was masked by COALESCE-first-wins
      g.hit_count.should eq(3)
      # a non-type-labeled code still keeps the first sample (evidence is a one-off value)
      ip = [
        Gori::Probe::Detection.new("private_ip_leak", "infoleak", "b.test", "https://b.test/", "t", Gori::Store::Severity::Low, "10.0.0.1"),
        Gori::Probe::Detection.new("private_ip_leak", "infoleak", "b.test", "https://b.test/", "t", Gori::Store::Severity::Low, "192.168.0.1"),
      ]
      Gori::Probe.group(ip).find!(&.code.==("private_ip_leak")).evidence.should eq("10.0.0.1")
    end

    it "adopts the higher-severity title on escalation, staying consistent with the store" do
      with_store do |store|
        low = Gori::Probe::Detection.new("reflected_param", "active", "ex.test", "https://ex.test/api",
          "Reflected parameter (non-HTML context)", Gori::Store::Severity::Low, "q")
        high = Gori::Probe::Detection.new("reflected_param", "active", "ex.test", "https://ex.test/page",
          "Reflected parameter", Gori::Store::Severity::Medium, "name")
        dets = [low, high] # non-HTML first, then HTML escalates
        g = Gori::Probe.group(dets).find!(&.code.== "reflected_param")
        g.severity.should eq(Gori::Store::Severity::Medium)
        g.title.should eq("Reflected parameter") # not frozen at "(non-HTML context)"
        # and the headless group matches what the store persists for the same detections
        dets.each { |d| store.upsert_probe_issue(d) }
        stored = store.probe_issues.find!(&.code.== "reflected_param")
        g.title.should eq(stored.title)
        g.severity.should eq(stored.severity)
      end
    end

    it "tags the same code on different hosts as separate groups" do
      dets = [
        Gori::Probe::Detection.new("missing_hsts", "headers", "a.test", "https://a.test/", "t", Gori::Store::Severity::Low),
        Gori::Probe::Detection.new("missing_hsts", "headers", "b.test", "https://b.test/", "t", Gori::Store::Severity::Low),
      ]
      Gori::Probe.group(dets).map(&.host).sort!.should eq(["a.test", "b.test"])
    end
  end
end

describe Gori::Probe, "WebSocket + Repeater sources" do
  it "fingerprints a WebSocket upgrade and includes the path in evidence" do
    with_store do |store|
      req_headers = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZQ==\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat\r\n"
      head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      detail = probe_capture_flow(store, head, target: "/ws/chat", status: 101, content_type: nil,
        req_headers: req_headers)
      codes = probe_codes_of(Gori::Probe::Passive.analyze(detail))
      codes.should contain("tech_websocket")
      det = Gori::Probe::Passive.analyze(detail).find!(&.code.==("tech_websocket"))
      det.evidence.not_nil!.should contain("WebSocket")
      det.evidence.not_nil!.should contain("/ws/chat")
      det.evidence.not_nil!.should contain("chat")
      store.upsert_probe_issue(det)
      store.probe_tech_summary.should contain("WebSocket")
    end
  end

  it "flags secrets in captured WebSocket text messages (type only, never the value)" do
    with_store do |store|
      head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      detail = probe_capture_flow(store, head, target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      secret = PROBE_AWS_KEY_ID
      msgs = [
        Gori::Store::WsMessage.new(1_i64, detail.row.id, nil, 1_i64, "in", 1, "token=#{secret}".to_slice),
      ]
      dets = Gori::Probe::Passive.analyze(detail, msgs)
      hit = dets.find { |d| d.code == "secret_in_ws" }.not_nil!
      hit.evidence.should eq("AWS access key id")
      hit.evidence.not_nil!.should_not contain(secret)
    end
  end

  # Binary frames used to be skipped, and a spec asserted that without recording why. protobuf /
  # msgpack / CBOR over WebSocket is the mainstream encoding for realtime APIs and a token rides
  # in such a frame as an ordinary ASCII string field, so skipping them was a plain false negative
  # on the transport this rule exists for. No deframing is involved: the patterns are ASCII vendor
  # prefixes, and the projection maps every non-printable byte to a space.
  it "flags a secret embedded in a BINARY WebSocket frame" do
    with_store do |store|
      head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      detail = probe_capture_flow(store, head, target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      secret = PROBE_AWS_KEY_ID
      # A protobuf-ish frame: field tags and lengths around an ASCII string field.
      payload = Bytes.new(secret.bytesize + 6)
      payload[0] = 0x0a_u8; payload[1] = secret.bytesize.to_u8
      secret.to_slice.copy_to(payload.to_unsafe + 2, secret.bytesize)
      payload[secret.bytesize + 2] = 0x10_u8
      payload[secret.bytesize + 3] = 0xff_u8 # invalid UTF-8, so the text path would have mangled it
      payload[secret.bytesize + 4] = 0x00_u8
      payload[secret.bytesize + 5] = 0x80_u8
      bin = [Gori::Store::WsMessage.new(2_i64, detail.row.id, nil, 1_i64, "in", 2, payload)]
      hit = Gori::Probe::Passive.analyze(detail, bin).find { |d| d.code == "secret_in_ws" }.not_nil!
      hit.evidence.should eq("AWS access key id")
      hit.evidence.not_nil!.should_not contain(secret)
    end
  end

  it "does not scan control frames or gori's own advisory rows" do
    with_store do |store|
      head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      detail = probe_capture_flow(store, head, target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      secret = PROBE_AWS_KEY_ID
      # opcode 8 = close: a control frame carries no application payload.
      close = [Gori::Store::WsMessage.new(3_i64, detail.row.id, nil, 1_i64, "in", 8, secret.to_slice)]
      Gori::Probe::Passive.analyze(detail, close).map(&.code).should_not contain("secret_in_ws")
    end
  end

  it "finds nothing in a binary frame that carries no credential shape" do
    with_store do |store|
      head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
      detail = probe_capture_flow(store, head, target: "/ws", status: 101, content_type: nil,
        req_headers: "Upgrade: websocket\r\nConnection: Upgrade\r\n")
      noise = Bytes.new(4096) { |i| ((i * 37) % 256).to_u8 }
      Gori::Probe::Passive.analyze(detail, [
        Gori::Store::WsMessage.new(4_i64, detail.row.id, nil, 1_i64, "in", 2, noise),
      ]).map(&.code).should_not contain("secret_in_ws")
    end
  end

  it "builds a FlowDetail from a RepeaterRecord and passive-scans it" do
    with_store do |store|
      req = "GET /api HTTP/1.1\r\nHost: repeater.test\r\n\r\n"
      resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: nginx/1.25\r\n\r\n"
      id = store.insert_repeater("https://repeater.test", req.to_slice, false, true, nil, 0)
      store.update_repeater_response(id, resp.to_slice, "<html/>".to_slice, nil, 12_i64, request_sha256: nil)
      store.get_repeater(id).should_not be_nil
      # get_repeater may not load response blobs — use full repeaters list
      rec = store.repeaters.find!(&.id.== id)
      detail = Gori::Probe.detail_from_repeater(rec).not_nil!
      detail.row.host.should eq("repeater.test")
      detail.row.method.should eq("GET")
      detail.row.status.should eq(200)
      dets = Gori::Probe::Passive.analyze(detail).map do |d|
        Gori::Probe.with_source(d, repeater_id: id)
      end
      dets.map(&.code).should contain("tech_server")
      dets.map(&.code).should contain("missing_csp")
      dets.each { |d| store.upsert_probe_issue(d) }
      issue = store.probe_issues.find!(&.code.==("tech_server"))
      issue.sample_repeater_id.should eq(id)
      issue.sample_flow_id.should be_nil
    end
  end

  # A send has no time of capture, and its answer may have no `Date`.
  it "weighs the dates of a Repeater answer against the clock" do
    with_store do |store|
      resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nSet-Cookie: sid=deleted; expires=Thu, 01-Jan-1970 00:00:01 GMT\r\n\r\n"
      id = store.insert_repeater("https://repeater.test", "GET /logout HTTP/1.1\r\nHost: repeater.test\r\n\r\n".to_slice, false, true, nil, 0)
      store.update_repeater_response(id, resp.to_slice, "bye".to_slice, nil, 12_i64, request_sha256: nil)
      detail = Gori::Probe.detail_from_repeater(store.repeaters.find!(&.id.== id)).not_nil!
      Gori::Probe::Passive.analyze(detail).map(&.code).should_not contain("cookie_no_secure")
    end
  end

  it "parses request headers from an LF-joined Repeater request (normalizes the head to CRLF)" do
    with_store do |store|
      # The Repeater editor serializes request text with BARE-LF line endings; without CRLF
      # normalization Http1.parse_headers returns an empty list and every request-side rule
      # (CORS Origin, Basic auth, request tech) silently misses.
      req = "POST /login HTTP/1.1\nHost: acme.test\nAuthorization: Basic dXNlcjpwYXNz\n" \
            "Origin: https://evil.example\n"
      resp = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://evil.example\r\n" \
             "Access-Control-Allow-Credentials: true\r\n\r\n"
      id = store.insert_repeater("http://acme.test", req.to_slice, false, false, nil, 0)
      store.update_repeater_response(id, resp.to_slice, "{}".to_slice, nil, 5_i64, request_sha256: nil)
      rec = store.repeaters.find!(&.id.== id)
      detail = Gori::Probe.detail_from_repeater(rec).not_nil!
      detail.row.method.should eq("POST")
      codes = Gori::Probe::Passive.analyze(detail).map(&.code)
      codes.should contain("insecure_basic_auth")   # Authorization header now visible over http
      codes.should contain("cors_reflected_origin") # Origin header now visible
    end
  end

  it "skips Repeater tabs with no response head" do
    with_store do |store|
      id = store.insert_repeater("https://empty.test", "GET / HTTP/1.1\r\nHost: empty.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      rec = store.repeaters_meta.find!(&.id.== id)
      Gori::Probe.detail_from_repeater(rec).should be_nil
    end
  end
end

describe "Gori::Probe.tech_summary" do
  it "does not raise on invalid-UTF-8 evidence (a hostile Server header byte)" do
    # tech_summary runs on the TUI render fiber (project_view / probe_view); a value-tech
    # evidence with a raw 0x80-0xFF byte would make the PCRE split raise and crash the whole
    # TUI. The `.scrub` keeps the first token instead. Byte 0x80 → U+FFFD, dropped by the split.
    rows = [{"tech_server", String.new(Bytes[0x6e, 0x67, 0x69, 0x6e, 0x78, 0x80])}] of {String, String?}
    out = Gori::Probe.tech_summary(rows)
    out.size.should eq(1)
    out[0].starts_with?("nginx").should be_true
    out[0].valid_encoding?.should be_true
  end
end

# Probe::Triage is the ONE promotion/dismiss implementation the TUI, `gori run probe`, and the
# MCP probe_* tools all call — so a finding triaged from any surface lands in the same state.
describe "Gori::Probe::Triage" do
  it "promotes once, marking the source Confirmed so a repeat cannot duplicate" do
    with_store do |store|
      store.upsert_probe_issue(Gori::Probe::Detection.new(
        code: "secret_in_url", category: "infoleak", host: "acme.test", title: "token in URL",
        severity: Gori::Store::Severity::High, url: "https://acme.test/x", evidence: "tok"))
      issue = store.probe_issues.first

      res = Gori::Probe::Triage.promote(store, issue)
      res.promoted?.should be_true
      created = store.get_issue(res.issue_id.not_nil!).not_nil!
      created.title.should eq(issue.title)
      created.severity.should eq(Gori::Store::Severity::High)
      store.get_probe_issue(issue.id).not_nil!.status.confirmed?.should be_true

      # Re-read (the in-memory `issue` still holds the pre-promotion status). A second call
      # reports AlreadyPromoted — distinct from Failed, which means nothing was written and
      # a retry IS correct.
      again = store.get_probe_issue(issue.id).not_nil!
      second = Gori::Probe::Triage.promote(store, again)
      second.promoted?.should be_false
      second.outcome.already_promoted?.should be_true
      second.issue_id.should eq(res.issue_id) # so a retry can name the Issue it already made
      store.issues.size.should eq(1)
    end
  end

  it "dismisses only an OPEN finding and re-opens anything else" do
    with_store do |store|
      store.upsert_probe_issue(Gori::Probe::Detection.new(
        code: "secret_in_url", category: "infoleak", host: "acme.test", title: "t",
        severity: Gori::Store::Severity::High, url: "https://acme.test/x"))
      issue = store.probe_issues.first

      Gori::Probe::Triage.toggle_dismiss(store, issue).false_positive?.should be_true
      Gori::Probe::Triage.toggle_dismiss(store, store.get_probe_issue(issue.id).not_nil!).open?.should be_true

      # A Confirmed (promoted) finding re-opens rather than being dismissed — the asymmetry
      # the TUI's `c` has always had, now shared.
      store.update_probe_issue_status(issue.id, Gori::Store::Status::Confirmed)
      Gori::Probe::Triage.toggle_dismiss(store, store.get_probe_issue(issue.id).not_nil!).open?.should be_true
    end
  end
end

describe "Gori::Probe.cwe" do
  # A CWE key that no rule emits is dead metadata nobody would ever notice — a typo'd code
  # ("secret_in_urls") maps forever and shows up nowhere. REMEDIATION is the de-facto registry
  # of emitted codes, so every CWE key must appear there.
  it "maps only codes that findings actually carry" do
    stray = Gori::Probe::CWE.keys.reject { |c| Gori::Probe::REMEDIATION.has_key?(c) }
    stray.should be_empty
  end

  # The most severe finding a scan can file, `sqli_boolean_based`, shipped with neither. Read off
  # the sources, so a new rule's literal code is covered; `REMEDIATION` is what the check above
  # calls the registry, and nothing held a rule to being in it.
  it "documents every code a rule emits by name" do
    root = Path[__DIR__].join("../../src/gori/probe").to_posix
    codes = Dir.glob("#{root}/**/*.cr").flat_map { |f| File.read(f).scan(/Detection\.new\(\s*"([a-z0-9_]+)"/).map(&.[1]) }.uniq!
    codes.size.should be > 50
    codes.reject { |c| Gori::Probe::REMEDIATION.has_key?(c) }.should be_empty
  end

  # The inverse: a documented code with no CWE must be one of the deliberate exclusions, so a
  # newly added rule cannot quietly ship unclassified. Update this list ONLY with the reason.
  it "leaves exactly the deliberately unmapped codes without a CWE" do
    unmapped = Gori::Probe::REMEDIATION.keys.reject { |c| Gori::Probe::CWE.has_key?(c) }
    # jwt_in_body/jwt_in_ws are Info notes on where tokens flow — handing the client its own
    # token is the design, not a weakness (see Passive::Secrets.jwt). cookie_broad_domain is an
    # Info hardening note (a Domain scoped to a parent domain) that no CWE fits cleanly — 1275 is
    # SameSite, 565/732/668 all overreach — so it stays unmapped rather than borrowing a wrong id.
    # ws_cross_site_cookie describes an accepted handshake. Cross-site access may be intentional.
    # cache_poisoning (#2276) has no CWE of its own: CAPEC-141 spreads web cache poisoning over
    # several input-trust weaknesses, and picking one would misname the finding.
    # google_api_key_in_*: the key is issued to be public (see Passive::Secrets.google_api_key).
    unmapped.sort.should eq(["cache_poisoning", "cookie_broad_domain", "google_api_key_in_body", "google_api_key_in_ws", "jwt_in_body", "jwt_in_ws", "ws_cross_site_cookie"])
  end

  it "renders the canonical CWE-<id> identifier and name" do
    Gori::Probe.cwe_id("dom_xss").should eq("CWE-79")
    Gori::Probe.cwe_name("cookie_no_httponly").should eq("Sensitive Cookie Without 'HttpOnly' Flag")
    Gori::Probe.cwe_id("tech_server").should be_nil
    Gori::Probe.cwe_id("custom_p_1").should be_nil
  end

  it "writes UTF-8 for a finding whose URL, evidence or host is not" do
    raw = String.new(Bytes[0x61, 0xff, 0xfe])
    d = Gori::Probe::Detection.new("dom_xss", "client", raw, "https://acme.test/#{raw}", raw, Gori::Store::Severity::Medium, raw)
    JSON.build { |j| Gori::Probe.group_json(j, Gori::Probe.group([d]).first) }.valid_encoding?.should be_true
    with_store do |store|
      store.upsert_probe_issue(d)
      JSON.build { |j| Gori::Probe.issue_json(j, store.probe_issues.first) }.valid_encoding?.should be_true
    end
  end

  it "emits cwe fields in the shared JSON shape, and omits them when unmapped" do
    mapped = Gori::Probe::Detection.new("dom_xss", "client", "acme.test", "https://acme.test/",
      "t", Gori::Store::Severity::Medium)
    json = JSON.build { |j| Gori::Probe.group_json(j, Gori::Probe.group([mapped]).first) }
    JSON.parse(json)["cwe"].as_s.should eq("CWE-79")
    JSON.parse(json)["cwe_name"].as_s.should contain("Cross-site Scripting")

    tech = Gori::Probe::Detection.new("tech_server", "tech", "acme.test", "https://acme.test/",
      "t", Gori::Store::Severity::Info)
    parsed = JSON.parse(JSON.build { |j| Gori::Probe.group_json(j, Gori::Probe.group([tech]).first) })
    parsed.as_h.has_key?("cwe").should be_false
    parsed.as_h.has_key?("cwe_name").should be_false
  end
end

# The worker's send seam, driven directly (it runs on a spawned fiber in production) — the
# reopen idiom `host_overrides_wiring_spec.cr` uses.
module Gori::Probe
  class Analyzer
    def spec_enqueue_active(detail : Gori::Store::FlowDetail) : Bool
      maybe_enqueue_active(detail)
    end

    def spec_passive_event(id : Int64) : Nil
      process_passive_event(Store::FlowEvent.new(id, :updated))
    end

    def spec_settled?(row : Gori::Store::FlowRow) : Bool
      settled?(row)
    end

    def spec_active_retry : Array(Int64)
      @active_retry.keys
    end

    def spec_active_seen?(key : String) : Bool
      @active_seen.includes?(key)
    end

    def spec_active_queued?(key : String) : Bool
      @active_queued_keys.includes?(key)
    end

    # The queued task's plan sent nothing, so its keys are no longer claimed.
    def spec_release_unplanned : Bool
      return false if @active_jobs.size.zero?
      host, task = @active_jobs.take.not_nil!
      release_active_task(task, Set(String).new)
      @active_jobs.release(host)
      true
    end

    def spec_retry_active : Nil
      retry_active
    end

    def spec_fill_active_queue(detail : Gori::Store::FlowDetail, count : Int32) : Int32
      opts = Gori::Probe::Active::Options::DEFAULT
      site = Active::Breaker.site(detail.row)
      (0...count).count { @active_jobs.push(active_host(site), ActiveTask.new(detail.row.id, opts, [] of String, site)) }
    end

    def spec_worker_task(rule : Active::Rule, plan : Active::Plan, detail : Store::FlowDetail) : Int32?
      line = @spec_line ||= Line.new
      sender = worker_sender(detail, line)
      execute_active(rule, plan, detail, sender, @breaker.turn("o", detail, sender), Active::Answers.new)
    end

    def spec_release_worker_sender : Nil
      @spec_line.try &.close
    end

    def spec_sweep_oob : Nil
      sweep_oob
    end
  end
end

private class FixedMinter < Gori::Probe::OutOfBand::Minter
  def mint : {String, String, Int64}?
    {"oobrace1234.oast.example", "oobrace1234", 7_i64}
  end
end

# An origin that runs `on_request` while the probe's send is still waiting for its answer —
# the window a target that fetches the planted URL at once, then answers slowly, opens.
private class SlowFetchOrigin
  def initialize(@on_request : Proc(Nil))
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = @server.accept?
        serve(conn)
      end
    rescue
    end
  end

  def port : Int32
    @server.local_address.port
  end

  def close : Nil
    @server.close rescue nil
  end

  private def serve(conn : TCPSocket) : Nil
    spawn do
      while conn.gets("\r\n", chomp: true)
        while (line = conn.gets("\r\n", chomp: true)) && !line.empty?
        end
        @on_request.call
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok"
        conn.flush
      end
    rescue
    ensure
      conn.close rescue nil
    end
  end
end

describe "Probe::Analyzer out-of-band sweep" do
  # The probe row is written after the send returns; a sweep during the send read the callback,
  # found no pending probe, and moved the watermark past it for good.
  it "matches a callback that was swept before its probe row existed" do
    with_store do |store|
      a = nil.as(Gori::Probe::Analyzer?)
      origin = SlowFetchOrigin.new(-> do
        store.insert_oast_callback(7_i64, "uid-race", "http", "GET", "10.1.2.3",
          "oobrace1234.oast.example", "GET / HTTP/1.1\r\nHost: oobrace1234.oast.example\r\n\r\n".to_slice, nil, 2_000_i64)
        a.try &.spec_sweep_oob
        nil
      end)
      begin
        target = "/fetch?url=https://good.example/x"
        head = "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\n\r\n"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: origin.port,
          method: "GET", target: target, http_version: "HTTP/1.1", head: head.to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 2\r\n\r\n".to_slice,
          body: "ok".to_slice, duration_us: 1_i64))
        detail = store.get_flow(id).not_nil!
        a = analyzer = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
          Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, false)
        rule = Gori::Probe::Active::SsrfOast.new
        plan = rule.plan(detail, Gori::Probe::Active::Options.new(oob: FixedMinter.new)).not_nil!
        begin
          analyzer.spec_worker_task(rule, plan, detail)
        ensure
          analyzer.spec_release_worker_sender
        end
        analyzer.spec_sweep_oob
        store.probe_oast_pending.should be_empty
        store.probe_issues.map(&.code).should contain("ssrf_oast")
        analyzer.stop
      ensure
        origin.close
      end
    end
  end
end

# A keep-alive origin that counts the connections it accepted and the requests it answered.
private class KeepAliveOrigin
  getter accepted = 0
  getter requests = 0

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = @server.accept?
        @accepted += 1
        serve(conn)
      end
    rescue
      # closed under the accept loop — teardown
    end
  end

  def port : Int32
    @server.local_address.port
  end

  def close : Nil
    @server.close rescue nil
  end

  private def serve(conn : TCPSocket) : Nil
    spawn do
      while conn.gets("\r\n", chomp: true)
        while (line = conn.gets("\r\n", chomp: true)) && !line.empty?
        end
        @requests += 1
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok"
        conn.flush
      end
    rescue
    ensure
      conn.close rescue nil
    end
  end
end

describe "Probe::Analyzer active worker sender" do
  # Each queued task is ONE rule against one flow, and a flow's rules are queued back to back.
  # A sender per task paid a fresh TCP (+TLS) handshake for every one of them.
  it "reuses one keep-alive connection across consecutive tasks to the same origin" do
    origin = KeepAliveOrigin.new
    begin
      with_store do |store|
        head = "GET /s?q=hi HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\n\r\n"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: origin.port,
          method: "GET", target: "/s?q=hi", http_version: "HTTP/1.1", head: head.to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n".to_slice,
          body: "ok".to_slice, duration_us: 1_i64))
        detail = store.get_flow(id).not_nil!
        a = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
          Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, false)
        plans = Gori::Probe::Active::RULES.compact_map do |rule|
          next if Gori::Probe.rule_disabled?(rule.info.id, Set(String).new)
          plan = rule.plan(detail, Gori::Probe::Active::Options::DEFAULT)
          plan && {rule, plan}
        end
        plans.size.should be >= 2
        begin
          plans.each { |(rule, plan)| a.spec_worker_task(rule, plan, detail) }
        ensure
          a.spec_release_worker_sender
        end
        origin.requests.should be >= plans.size
        origin.accepted.should eq(1)
      end
    ensure
      origin.close
    end
  end
end

describe "Probe::Analyzer active queue admission" do
  it "coalesces each flow and retains overflow for a later retry" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      analyzer = Gori::Probe::Analyzer.new(store, scope,
        Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, true)

      first = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/active-first?q=hi", body: "<p>ok</p>")
      second = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n",
        target: "/active-second?q=hi", body: "<p>ok</p>")
      analyzer.spec_enqueue_active(first).should be_true
      filled = analyzer.spec_fill_active_queue(first, Gori::Probe::Analyzer::ACTIVE_QUEUE - 1)

      # A flow occupies one queue slot even though it may expand into many active rules on the
      # worker. The overflowing distinct surface is not silently lost when the bounded queue is full.
      (filled + 1).should eq(Gori::Probe::Analyzer::ACTIVE_QUEUE)
      analyzer.spec_active_retry.should be_empty
      analyzer.spec_enqueue_active(second).should be_false
      analyzer.spec_active_retry.should contain(second.row.id)
      analyzer.spec_enqueue_active(first).should be_false
      analyzer.stop
    end
  end

  # The catch-up sweep reaches every captured flow once. It loads heads and bodies only for the
  # ones the live path did not finish.
  it "settles a delivered flow from its row, and nothing that still has work" do
    with_store do |store|
      html = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      page = probe_capture_flow(store, html, target: "/a", body: "x")
      missed = probe_capture_flow(store, html, target: "/b", body: "x")
      socket = probe_capture_flow(store, "HTTP/1.1 101 Switching Protocols\r\n\r\n", target: "/ws", status: 101)
      outside = probe_capture_flow(store, html, host: "other.test", body: "x")

      passive = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Passive, true)
      [page, socket].each { |d| passive.spec_passive_event(d.row.id) }
      passive.spec_settled?(page.row).should be_true
      passive.spec_settled?(missed.row).should be_false
      passive.spec_settled?(socket.row).should be_false # frames may have arrived since
      passive.stop

      active = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Passive, true)
      [page, outside].each { |d| active.spec_passive_event(d.row.id) }
      active.set_mode(Gori::Probe::Mode::Active)
      active.spec_settled?(page.row).should be_false # analyzed before active probing was on
      active.spec_settled?(outside.row).should be_true
      active.spec_enqueue_active(page).should be_true
      active.spec_settled?(page.row).should be_true
      active.stop
    end
  end

  # The cap drops from the front: an old key that traffic still hits must not be the first to go.
  it "keeps a surface that is still visited at the recent end of the probed keys" do
    with_store do |store|
      Gori::Probe::Active::RULES.each do |rule|
        set_probe_rule_enabled(store, rule.info.id, false) unless rule.info.id == "reflected_param"
      end
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, true)
      busy, idle = {"/busy?q=1", "/idle?q=1"}.map { |t| probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t, body: "x") }
      keys = {busy, idle}.map { |d| Gori::Probe::Active::ReflectedParam.new.dedup_key(d).not_nil! }
      keys.each { |k| a.@active_seen << k }
      a.spec_enqueue_active(busy).should be_false
      a.@active_seen.to_a.should eq([keys[1], keys[0]])
      a.stop
    end
  end

  # sourcemap_active claims a directory before it reads the reference. A data: map
  # plans nothing and releases the key; a sibling captured while that task was queued
  # never snapshotted the key, so the retry has to admit it.
  it "retries a script whose directory key was released without a plan" do
    with_store do |store|
      Gori::Probe::Active::RULES.each do |rule|
        set_probe_rule_enabled(store, rule.info.id, false) unless rule.info.id == "sourcemap_active"
      end
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      analyzer = Gori::Probe::Analyzer.new(store, scope,
        Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, true)
      inline = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        target: "/static/js/a.js", content_type: "application/javascript",
        body: "var a=1;\n//# sourceMappingURL=data:application/json;base64,eyJ2ZXJzaW9uIjozfQ==")
      good = probe_capture_flow(store,
        "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        target: "/static/js/c.js", content_type: "application/javascript",
        body: "var c=1;\n//# sourceMappingURL=c.js.map")
      rule = Gori::Probe::Active::SourcemapActive.new
      key = rule.dedup_key(inline).not_nil!
      key.should eq(rule.dedup_key(good))
      rule.plan(inline).should be_nil
      rule.plan(good).should_not be_nil

      analyzer.spec_enqueue_active(inline).should be_true
      analyzer.spec_enqueue_active(good).should be_false
      analyzer.spec_active_retry.should contain(good.row.id)
      analyzer.spec_release_unplanned.should be_true
      analyzer.spec_active_seen?(key).should be_false
      analyzer.spec_retry_active
      analyzer.spec_active_queued?(key).should be_true
      analyzer.spec_active_seen?(key).should be_true
      analyzer.stop
    end
  end
end

# A PEER (MCP, `gori run probe`, a second TUI) edits what the live analyzer read at open. The
# peer tick (`apply_stored_config`) has to bring it across, or a rule disabled elsewhere keeps
# firing here and a cleared suppression keeps muting.
describe "Gori::Probe::Analyzer#apply_stored_config" do
  it "adopts a built-in a peer disabled and a custom rule a peer deleted" do
    with_store do |store|
      rid = store.insert_probe_custom_rule("marker", "d", "response", "body", "string", "hello",
        Gori::Store::Severity::Low)
      scope = Gori::Scope.load(store)
      a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(8),
        Gori::Probe::Mode::Active, true)
      a.@custom.size.should eq(1)

      set_probe_rule_enabled(store, "sqli_boolean_based", false)
      store.delete_probe_custom_rule(rid)
      a.@disabled.includes?("sqli_boolean_based").should be_false

      a.apply_stored_config
      a.@disabled.includes?("sqli_boolean_based").should be_true
      a.@custom.should be_empty
    end
  end

  it "stops muting a (code, host) once a peer cleared every suppression" do
    with_store do |store|
      resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nServer: nginx\r\n\r\n"
      detail = probe_capture_flow(store, resp, target: "/", body: "<p>hi</p>")
      scope = Gori::Scope.load(store)
      a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(8),
        Gori::Probe::Mode::Passive, true)
      a.scan_detail(detail)
      issue = store.probe_issues.find(&.code.==("tech_server")).not_nil!
      a.suppress(issue.code, issue.host)
      store.delete_probe_issue(issue.id)

      store.clear_probe_issues.should be_true # the peer's `probe_delete all`
      a.apply_stored_config
      a.scan_detail(probe_capture_flow(store, resp, target: "/again", body: "<p>hi</p>"))
      store.probe_issues.count(&.code.==("tech_server")).should eq(1)
    end
  end

  it "follows an OAST session a peer registered after open" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      a = Gori::Probe::Analyzer.new(store, scope, Channel(Gori::Store::FlowEvent).new(8),
        Gori::Probe::Mode::Passive, true)
      a.@oob.should be_nil
      sid = store.insert_oast_session(nil, "interactsh", "https://oast.pro", "corr", "s", nil, nil)
      store.touch_oast_session(sid) # the peer's register stamps it live
      a.apply_stored_config
      a.@oob.as(Gori::Probe::OutOfBand::StoreMinter).session_id.should eq(sid)
    end
  end
end

describe "Probe::Analyzer second-order reflection" do
  it "records the canaries a sent probe carried and reports the response that renders one" do
    with_store do |store|
      origin = SlowFetchOrigin.new(-> { nil })
      begin
        flow = ->(target : String, body : String) do
          id = store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: origin.port,
            method: "GET", target: target, http_version: "HTTP/1.1",
            head: "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\n\r\n".to_slice,
            source: Gori::FlowSource::Kind::Proxy))
          store.update_response(Gori::Store::CapturedResponse.new(
            flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
            body: body.to_slice, duration_us: 1_i64))
          store.get_flow(id).not_nil!
        end
        source = flow.call("/profile?name=alice", "saved")
        analyzer = Gori::Probe::Analyzer.new(store, Gori::Scope.load(store),
          Channel(Gori::Store::FlowEvent).new(1), Gori::Probe::Mode::Active, false)
        rule = Gori::Probe::Active::ReflectedParam.new
        plan = rule.plan(source).not_nil!
        begin
          analyzer.spec_worker_task(rule, plan, source)
        ensure
          analyzer.spec_release_worker_sender
        end
        token = plan.params[0].canary
        store.probe_planted([token]).map(&.flow_id).should eq([source.row.id])

        rendered = flow.call("/admin/users", "<td>#{token}</td>")
        analyzer.scan_detail(rendered)
        issue = store.probe_issues.find!(&.code.==("second_order_reflection"))
        issue.sample_flow_id.should eq(rendered.row.id)
        issue.evidence.should eq("query name planted by reflected_param (127.0.0.1 flow ##{source.row.id})")
        analyzer.stop
      ensure
        origin.close
      end
    end
  end
end
