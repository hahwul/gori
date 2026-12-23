require "../spec_helper"
require "../../scripts/seed_demo/activity"
require "../../scripts/seed_demo/tools"

# Exercise the feed without running the registry script that replaces "demo".
private def seed_activity(store)
  store.insert_event("config", "env", "info", "project env vars saved", actor: "cli")
  ids = {:cors => 15_i64, :login => 11_i64, :cart => 12_i64, :checkout => 13_i64, :shipped => 14_i64,
         :miner_headers => 21_i64, :seq_code => 22_i64, :fuzz_users => 23_i64}
  DemoActivity.new(store, 100_000_000_i64).seed(ids, ["issue #2: frozen evidence #3"], 10, 3)
end

describe DemoActivity do
  it "populates every Activity filter and orders both feed cursors by the session clock" do
    with_store do |store|
      count = seed_activity(store)
      rows = store.events_after(0_i64, 500)
      rows.size.should eq(count)
      rows.map(&.source).to_set.should eq(Gori::Store::EVENT_SOURCES.to_set)
      rows.map(&.level).to_set.should eq(Gori::Store::EVENT_LEVELS.to_set)
      rows.map(&.actor).should contain(nil)
      rows.compact_map(&.actor).to_set.should eq(Gori::FlowSource::Surface.values.map(&.token).to_set)
      times = rows.map(&.created_at)
      times.each_cons_pair { |earlier, later| earlier.should be < later }
      times.first.should eq(100_000_000_i64)
      times.last.should be < 100_000_000_i64 + 180_i64 * 60_000_000
      store.events_recent(500).rows.should eq(rows.reverse)
    end
  end

  it "links the handoff, delivery and reply and keeps agent actions attributable" do
    with_store do |store|
      seed_activity(store)
      rows = store.events_after(0_i64, 500)
      message = rows.compact_map { |row| Gori::AgentMessage.from_row(row) }.first
      message.flow_ids.should eq([13_i64, 14_i64])
      delivery = rows.compact_map { |row| Gori::AgentDelivery.from_row(row) }.first
      delivery.message_id.should eq(message.id)
      message.for?(delivery.pid).should be_true
      reply = rows.compact_map { |row| Gori::AgentReply.from_row(row) }.find(&.in_reply_to).not_nil!
      reply.in_reply_to.should eq(message.id)
      reply.pid.should eq(delivery.pid)
      store.events_recent(50, query: "A-1042").rows.map(&.id).should contain(reply.id)
      actions = rows.select { |row| row.kind == "agent_action" }
      actions.map(&.payload).should contain("create_note")
      actions.all? { |row| row.actor == "mcp" && row.actor_label == delivery.target_label }.should be_true
    end
  end

  it "routes warnings to History and jobs to the supplied sessions" do
    with_store do |store|
      seed_activity(store)
      warnings = store.events_recent(10, source: "bindings", levels: ["warn"]).rows
      warnings.map { |row| Gori::Tui::ActivityView.activity_target(row).not_nil!.flow_id }.should eq([15_i64, 12_i64])
      jobs = store.events_after(0_i64, 500).select { |row| row.kind == "job_done" }
      targets = jobs.map { |row| Gori::Tui::ActivityView.activity_target(row).not_nil! }
      targets.map { |t| {t.tab, t.session_id} }.should eq([
        {:miner, 21_i64}, {:sequencer, 22_i64}, {:target, nil}, {:fuzzer, 23_i64},
      ])
      jobs.last.message.should contain("10 sent, 3 matched")
    end
  end
end

private def demo_flow(store, host : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_000_000_i64, scheme: "https", host: host,
    port: 443, method: "GET", target: "/", http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice,
    body: nil, source: :proxy))
end

describe DemoTools do
  it "leaves a finished checkout run whose unpaid order is filed with a retest" do
    with_store do |store|
      tools = DemoTools.new(store, "demo.jwt")
      scenario = tools.steps(0, 1_000_000_000_i64)
      grid = Gori::Steps::Grid.load(store, scenario, ["anonymous"])
      grid.plan.passes.size.should eq(4)
      run = store.steps_runs(scenario.id).first
      cells = store.steps_cells(run.id)
      store.recent_flows(100).count(&.source.try(&.steps?)).should eq(run.requests)
      cells.compact_map(&.flow_id).size.should eq(run.requests)

      issue = store.get_issue(tools.file_unpaid_order(scenario)).not_nil!
      issue.severity.high?.should be_true
      store.retest_steps(issue.id).should_not be_empty
    end
  end

  it "records one retest run that could not log in and one that still fails" do
    with_store do |store|
      issue = store.insert_issue("IDOR", Gori::Store::Severity::High, nil, nil)
      sessions = {"auth.demo.test/oauth/token", "api.demo.test/v1/users/2"}.map do |url|
        host, _, path = url.partition('/')
        store.insert_repeater("https://#{host}", "POST /#{path} HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 3\r\n\r\na=1".to_slice, false, true, nil, 0)
      end
      store.add_retest_step(issue, :setup, :repeater, sessions[0], "status:200")
      store.add_retest_step(issue, :variant, :repeater, sessions[1], "json-absent:email")
      DemoTools.new(store, "demo.jwt").retest_runs(issue, 1_000_000_000_i64, 2_000_000_000_i64)
      store.retest_runs(issue).map(&.verdict.to_s).should eq(["Fail", "Inconclusive"])
      sent = store.recent_flows(10).map { |row| store.get_flow(row.id).not_nil! }
      sent.map { |d| String.new(d.request_head) + String.new(d.request_body || Bytes.empty) }.sort!
        .should eq(sessions.to_a.map { |id| String.new(store.get_repeater_full(id).not_nil!.request) }.sort!)
    end
  end

  it "points every DOM row at a line its script has, and shows each kind of origin check" do
    with_store do |store|
      DemoTools.new(store, "demo.jwt").dom(1_000_000_i64, 2_000_000_i64).should eq(9)
      listeners = store.dom_events(Gori::Dom::Kind::Listener)
      listeners.map(&.name).to_set.should eq(Set{"none seen", "origin !==", "origin.indexOf()"})
      sinks = store.dom_events(Gori::Dom::Kind::Sink)
      {sinks => /\A(\.innerHTML|\.src|box\.i|setTimeout)/, listeners => /\Afunction \(e\)/}.each do |rows, code|
        rows.each do |row|
          next unless script = DemoTools::SCRIPTS.find { |name, _| row.location.includes?("/#{name}:") }
          line, column = row.location.split(':').last(2).map(&.to_i)
          script[1].lines[line - 1][(column - 1)..].should match(code)
        end
      end
    end
  end

  it "confirms one smuggling finding, leaves the other a lead, and joins the stored marker" do
    with_store do |store|
      tools = DemoTools.new(store, "demo.jwt")
      tools.smuggling(demo_flow(store, DemoTools::LEGACY), demo_flow(store, DemoTools::API))
      found = store.probe_issues.to_h { |i| {i.code, i} }
      found["request_smuggling_clte"].proof_flow_id.should_not be_nil
      found["request_smuggling_cl0"].proof_flow_id.should be_nil

      tools.stored_marker(3_000_000_i64)
      planted = Gori::Probe::Planted.lookup(store)
      page = store.get_flow(store.recent_flows(1).first.id).not_nil!
      Gori::Probe::Passive.analyze(page, planted: planted).map(&.code).should contain("second_order_reflection")
    end
  end

  it "writes a gRPC schema the store can hand back" do
    with_store do |store|
      DemoTools.new(store, "demo.jwt").grpc_schema(1_000_000_i64)
      store.grpc_reflections.map(&.target).should eq(["https://api.demo.test:443"])
    end
  end
end
