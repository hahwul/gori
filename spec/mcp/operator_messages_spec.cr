require "../spec_helper"
require "../support/mcp_harness"

private class ReceiptCheckingOutput < IO::Memory
  def initialize(@before_flush : Proc(Nil))
    super()
  end

  def flush : Nil
    @before_flush.call
  end
end

describe "MCP operator_messages (#1090)" do
  poll = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"operator_messages"}})
  tool = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"project_info"}})
  {"single" => poll, "batched" => "[#{poll},#{tool}]"}.each do |kind, frame|
    it "leaves the message pending when the #{kind} poll reply fails to flush" do
      with_store do |store|
        reader = tools_for(store)
        output = ReceiptCheckingOutput.new(-> { raise IO::Error.new("broken pipe") })
        server = Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
          input: IO::Memory.new(frame + "\n"), output: output)
        id = store.post_agent_message("retry this poll", "all", nil)

        server.run

        output.to_s.should contain("retry this poll")
        store.agent_deliveries_after(id, 10).rows.should be_empty
        JSON.parse(reader.call("operator_messages", JSON.parse("{}")).text)["messages"][0]["id"].as_i64.should eq(id)
      end
    end
  end

  it "keeps a polled message claimed through the batch flush and records it once" do
    with_store do |store|
      message_id = 0_i64
      checked = false
      output = ReceiptCheckingOutput.new(-> {
        store.agent_deliveries_after(message_id, 10).rows.should be_empty
        checked = true
        nil
      })
      server = Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
        input: IO::Memory.new("[#{poll},#{tool}]\n"), output: output)
      message_id = store.post_agent_message("one delivery", "all", nil)

      server.run

      checked.should be_true
      results = JSON.parse(output.to_s).as_a
      results.map(&.["result"].["content"].as_a.size).should eq([1, 1])
      results[0]["result"]["structuredContent"]["messages"][0]["id"].as_i64.should eq(message_id)
      receipts = store.agent_deliveries_after(message_id, 10).rows
      receipts.map(&.message_id).should eq([message_id])
      receipts.map(&.via).should eq([Gori::AgentDelivery::VIA_PICKED_UP])
    end
  end

  it "returns successive pages from two polls in the same batch" do
    with_store do |store|
      calls = [1, 2].map do |id|
        %({"jsonrpc":"2.0","id":#{id},"method":"tools/call","params":{"name":"operator_messages","arguments":{"limit":1}}})
      end
      output = IO::Memory.new
      server = Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
        input: IO::Memory.new("[#{calls.join(',')}]\n"), output: output)
      ids = ["first page", "next page"].map { |body| store.post_agent_message(body, "all", nil) }

      server.run

      pages = JSON.parse(output.to_s).as_a.map(&.["result"].["structuredContent"])
      pages.map(&.["messages"][0]["id"].as_i64).should eq(ids)
      pages.map(&.["next_cursor"].as_i64).should eq(ids)
      store.agent_deliveries_after(ids.first, 10).rows.map(&.message_id).should eq(ids)
    end
  end

  it "returns what the operator said, marks it picked up, and cursors forward" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}")) # first call takes the floor = feed end (empty)
      m1 = store.post_agent_message("first", "all", "history", [1_i64])
      store.post_agent_message("not mine", "pid:123456789", nil)
      m2 = store.post_agent_message("second", "pid:#{Process.pid}", "issues")
      r = t.call("operator_messages", JSON.parse("{}"))
      r.is_error.should be_false
      j = JSON.parse(r.text)
      j["messages"].as_a.map(&.["text"]).should eq(["first", "second"])
      j["messages"][0]["from_tab"].should eq("history")
      j["messages"][0]["flow_ids"].as_a.map(&.as_i64).should eq([1_i64])
      j["messages"][1]["target"].should eq("pid:#{Process.pid}")
      j["messages"][0]["created_at_iso"].as_s.should contain("T")
      j["next_cursor"].as_i64.should eq(m2)
      j["marked_delivered"].should be_true
      # marked: a second call returns nothing new and keeps its place
      again = JSON.parse(t.call("operator_messages", JSON.parse("{}")).text)
      again["messages"].as_a.should be_empty
      again["next_cursor"].as_i64.should eq(m2)
      ds = store.agent_deliveries_after(0, 10).rows
      ds.map(&.message_id).should eq([m1, m2])
      ds.all? { |d| d.via == "picked_up" && d.ok && d.pid == Process.pid.to_i64 }.should be_true
      # unless asked for the delivered ones too
      inc = JSON.parse(t.call("operator_messages", JSON.parse(%({"include_delivered":true}))).text)
      inc["messages"].as_a.size.should eq(2)
      # and the cursor keeps its place on an empty page
      JSON.parse(t.call("operator_messages", JSON.parse(%({"since":#{m2}}))).text)["next_cursor"].as_i64.should eq(m2)
    end
  end

  # `--read-only` has no writer: what this call handed over is kept in the process instead, or
  # the next tool result carried it a second time.
  it "on a read-only store, is not handed over again by the next tool result" do
    dir = File.tempname("gori-ro")
    Dir.mkdir_p(dir)
    db = File.join(dir, "p.db")
    rw = Gori::Store.open(db)
    ro = Gori::Store.open(db, read_only: true, background_index: false)
    begin
      t = tools_for(ro)
      t.call("operator_messages", JSON.parse("{}"))
      m = rw.post_agent_message("once", "all", nil)
      j = JSON.parse(t.call("operator_messages", JSON.parse("{}")).text)
      j["messages"].as_a.map(&.["id"].as_i64).should eq([m])
      j["marked_delivered"].should be_false
      t.pending_operator_note("list_history").should be_nil
    ensure
      ro.close
      rw.close
      FileUtils.rm_rf(dir)
    end
  end

  it "never replays what was said before this session bound the project" do
    with_store do |store|
      store.post_agent_message("yesterday", "all", nil)
      t = tools_for(store)
      j = JSON.parse(t.call("operator_messages", JSON.parse(%({"since":0}))).text)
      j["messages"].as_a.should be_empty
      store.post_agent_message("today", "all", nil)
      JSON.parse(t.call("operator_messages", JSON.parse(%({"since":0}))).text)["messages"].as_a.map(&.["text"]).should eq(["today"])
    end
  end

  it "still hands a broadcast to this session when another session got it live" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      m = store.post_agent_message("everyone", "all", nil)
      store.record_agent_delivery(m, "socket", "claude-code pid 1", true, pid: 1)
      j = JSON.parse(t.call("operator_messages", JSON.parse("{}")).text)
      j["messages"].as_a.map(&.["text"]).should eq(["everyone"])
    end
  end

  it "advances past a full page of messages for other sessions" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      floor = store.last_event_id
      60.times { store.post_agent_message("noise", "pid:123456789", nil) }
      mine = store.post_agent_message("mine", "pid:#{Process.pid}", nil)
      # With an explicit `since` the page is the page: empty, but it says more is waiting.
      j = JSON.parse(t.call("operator_messages", JSON.parse(%({"since":#{floor},"limit":50}))).text)
      j["messages"].as_a.should be_empty
      j["has_more"].as_bool.should be_true
      cur = j["next_cursor"].as_i64
      cur.should be < mine
      j2 = JSON.parse(t.call("operator_messages", JSON.parse(%({"since":#{cur},"limit":50}))).text)
      j2["messages"].as_a.map(&.["text"]).should eq(["mine"])
      j2["has_more"].as_bool.should be_false
    end
  end

  it "reads a bare call on past full pages that hold nothing new" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      60.times { store.post_agent_message("noise", "pid:123456789", nil) }
      store.post_agent_message("mine", "pid:#{Process.pid}", nil)
      # The "call it at the start of a turn" shape: no cursor. It used to return [] for good.
      j = JSON.parse(t.call("operator_messages", JSON.parse(%({"limit":50}))).text)
      j["messages"].as_a.map(&.["text"]).should eq(["mine"])
      j2 = JSON.parse(t.call("operator_messages", JSON.parse(%({"limit":1}))).text)
      j2["messages"].as_a.should be_empty
    end
  end

  it "restarts a cursor handed out past this feed's end" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      store.post_agent_message("here", "all", nil)
      j = JSON.parse(t.call("operator_messages", JSON.parse(%({"since":#{store.last_event_id + 1000}}))).text)
      j["messages"].as_a.map(&.["text"]).should eq(["here"])
      j["cursor_reset"].as_bool.should be_true
    end
  end

  it "omits a message a live route already carried to THIS session" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      m = store.post_agent_message("pushed already", "all", nil)
      store.record_agent_delivery(m, "socket", "claude-code pid #{Process.pid}", true, pid: Process.pid.to_i64)
      j = JSON.parse(t.call("operator_messages", JSON.parse("{}")).text)
      j["messages"].as_a.should be_empty
      j["next_cursor"].as_i64.should eq(m)
    end
  end

  it "is listed with its schema" do
    with_store do |store|
      lines = mcp_drive(store,
        %({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}),
        %({"jsonrpc":"2.0","method":"notifications/initialized"}),
        %({"jsonrpc":"2.0","id":2,"method":"tools/list"}))
      tools = lines.find { |l| l["id"]? == 2 }.not_nil!["result"]["tools"].as_a
      op = tools.find { |t| t["name"] == "operator_messages" }.not_nil!
      op["inputSchema"]["properties"].as_h.keys.sort!.should eq(%w[include_delivered limit since wait_ms])
    end
  end

  # The cursor the agent is told to come back with obeys the same rule the courier's and the
  # tool-result carry's do: it may not step past a row another route in this process is still
  # handing over. That claim is temporary — a `codex queue` that is refused deposits a `poll`
  # row, which retires nothing — so a `next_cursor` above it would send this agent back for a
  # page starting after the one message it is still owed, and the tool's own schema tells it to
  # pass that cursor.
  it "will not cursor past a message another route is still handing over" do
    with_store do |store|
      t = tools_for(store)
      t.call("operator_messages", JSON.parse("{}"))
      held = store.post_agent_message("mid hand-off", "all", nil)
      later = store.post_agent_message("said after", "all", nil)
      t.claim_message(held).should be_true

      j = JSON.parse(t.call("operator_messages", JSON.parse("{}")).text)
      j["messages"].as_a.map(&.["text"]).should eq(["said after"])
      j["next_cursor"].as_i64.should eq(held - 1)

      # The hand-off failed and left a poll deposit, which carries nothing. Coming back with
      # the cursor it was given, the agent still finds the line.
      store.record_agent_delivery(held, Gori::AgentDelivery::VIA_POLL, "x", true, pid: Process.pid.to_i64)
      t.release_message(held)
      back = JSON.parse(t.call("operator_messages",
        JSON.parse(%({"since":#{j["next_cursor"]}}))).text)
      back["messages"].as_a.map(&.["id"].as_i64).should contain(held)
      later.should be > held
    end
  end
end
