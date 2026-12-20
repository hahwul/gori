require "../spec_helper"
require "../../scripts/seed_demo/activity"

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
