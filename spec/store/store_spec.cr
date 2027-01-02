require "../support/store"
require "../../src/gori/cvss"

private def with_store(events : Channel(Gori::Store::FlowEvent)? = nil, &)
  path = File.tempname("gori-test", ".db")
  store = Gori::Store.open(path, events)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def with_masking_env(*pairs : {String, String}, &)
  saved_vars = Gori::Settings.env_vars
  saved_project = Gori::Settings.project_env_vars
  saved_prefix = Gori::Settings.env_prefix
  Gori::Settings.env_vars = pairs.to_a
  Gori::Settings.project_env_vars = [] of {String, String}
  Gori::Settings.env_prefix = "$"
  yield
ensure
  Gori::Settings.env_vars = saved_vars || [] of {String, String}
  Gori::Settings.project_env_vars = saved_project || [] of {String, String}
  Gori::Settings.env_prefix = saved_prefix || "$"
end

private def sample_request(method = "GET", host = "acme.test", target = "/", body : String? = nil)
  Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64,
    scheme: "http",
    host: host,
    port: 80,
    method: method,
    target: target,
    http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice,
    body: body.try(&.to_slice),
    source: Gori::FlowSource::Kind::Proxy)
end

describe Gori::Store do
  it "applies the v1 migration (user_version = 1)" do
    with_store do |store|
      # count works => schema exists
      store.count.should eq(0)
    end
  end

  it "inserts a Pending flow and lists it newest-first with nil status" do
    with_store do |store|
      id1 = store.insert_flow(sample_request(target: "/first"))
      id2 = store.insert_flow(sample_request(target: "/second"))
      id2.should be > id1

      rows = store.recent_flows(10)
      rows.size.should eq(2)
      rows[0].id.should eq(id2) # newest first
      rows[0].target.should eq("/second")
      rows[0].status.should be_nil
      rows[0].state.should eq(Gori::Store::FlowState::Pending)
    end
  end

  it "appends events and tails them with a forward id cursor (list_events backing)" do
    with_store do |store|
      a = store.insert_event("miner", "job_done", "success", "found 3", goto_tab: "miner", goto_session_id: 7_i64)
      b = store.insert_event("agent", "agent_action", "info", "send_request ok", payload: "send_request")
      c = store.insert_event("fuzzer", "job_done", "error", "boom")
      a.should be > 0
      (b > a && c > b).should be_true # monotonic ids

      all = store.events_after(0, 100)
      all.map(&.id).should eq([a, b, c]) # oldest-first
      all.map(&.source).should eq(["miner", "agent", "fuzzer"])
      all[0].goto_session_id.should eq(7_i64)
      all[1].payload.should eq("send_request")

      store.events_after(a, 100).map(&.id).should eq([b, c]) # strictly after the cursor
      store.events_after(c, 100).should be_empty             # nothing past the newest
    end
  end

  it "never reuses an event id after the newest row is deleted (AUTOINCREMENT)" do
    with_store do |store|
      x = store.insert_event("probe", "issue_found", "success", "one")
      store.@db.exec("DELETE FROM events WHERE id = ?", x)
      y = store.insert_event("probe", "issue_found", "success", "two")
      y.should be > x # a since_id watermark can never silently skip a new row
    end
  end

  it "mirrors held intercept items and round-trips the command queue (#123 bridge)" do
    with_store do |store|
      tok = "sess-abc"
      raw = "GET /a HTTP/1.1\r\nHost: x.test\r\n\r\n".to_slice
      store.publish_intercept_held(tok, [Gori::Store::HeldRow.new(tok, 1_i64, "request", "GET", "x.test", 80, "http", "/a", raw, 1_000_i64, nil, false)])
      held = store.intercept_held(tok)
      held.size.should eq(1)
      held[0].item_id.should eq(1)
      held[0].host.should eq("x.test")
      held[0].raw.should eq(raw)
      store.intercept_held("other-token").should be_empty

      # A fresh session (different token) wipes the prior session's mirror on publish.
      store.publish_intercept_held("sess-two", [Gori::Store::HeldRow.new("sess-two", 1_i64, "request", "GET", "y.test", 80, "http", "/b", raw, 2_000_i64, nil, false)])
      store.intercept_held(tok).should be_empty
      store.intercept_held("sess-two").size.should eq(1)

      # Command queue: enqueue -> forward-cursor drain -> ack -> status.
      cid = store.enqueue_intercept_command("sess-two", "forward", item_id: 1_i64)
      cid.should be > 0
      store.latest_intercept_command_id.should eq(cid)
      cmds = store.intercept_commands_after(0_i64, 10)
      cmds.size.should eq(1)
      cmds[0].verb.should eq("forward")
      cmds[0].item_id.should eq(1)
      cmds[0].session_token.should eq("sess-two")
      store.intercept_commands_after(cid, 10).should be_empty # forward cursor: nothing past it
      store.command_status(cid).not_nil![0].should eq("pending")
      store.ack_intercept_command(cid, "forwarded", "GET y.test/b")
      st = store.command_status(cid).not_nil!
      st[0].should eq("forwarded")
      st[1].should eq("GET y.test/b")

      # Empty publish clears the mirror; clear_intercept_state! wipes both tables.
      store.publish_intercept_held("sess-two", [] of Gori::Store::HeldRow)
      store.intercept_held("sess-two").should be_empty
      store.clear_intercept_state!
      store.intercept_commands_after(0_i64, 10).should be_empty
    end
  end

  # R4. `Interceptor::Item` has known why an edit cannot be applied since R3-F1, and the
  # bridge dropped it — so `gori run intercept get`/`list` and MCP `intercept_get` described a
  # CRLF-carrying HTTP/2 message as ordinarily editable, and the operator (or the agent)
  # learned otherwise only from the ack of an edit that was never applied.
  it "carries the edit refusal and the head-only hold across the intercept bridge" do
    with_store do |store|
      tok = "sess-refuse"
      raw = "GET /a HTTP/2\r\nHost: x.test\r\n\r\n".to_slice
      reason = "gori will not apply an edit: the value of \"x-evil\" carries a CR or LF"
      store.publish_intercept_held(tok, [
        Gori::Store::HeldRow.new(tok, 1_i64, "request", "GET", "x.test", 443, "https", "/a",
          raw, 1_000_i64, nil, false, 0_i64, reason, true),
        # head_only alone, with no refusal — an editable h2 hold, which still cannot take a BODY.
        Gori::Store::HeldRow.new(tok, 2_i64, "request", "GET", "x.test", 443, "https", "/b",
          raw, 1_000_i64, nil, false, 0_i64, nil, true),
        # h1: head+body held and forwarded byte-exact, so neither flag is set.
        Gori::Store::HeldRow.new(tok, 3_i64, "request", "GET", "x.test", 80, "http", "/c",
          raw, 1_000_i64, nil, false),
      ])
      held = store.intercept_held(tok)
      held.map(&.edit_refusal).should eq([reason, nil, nil])
      held.map(&.head_only?).should eq([true, true, false])
      held[0].edit_refusal.should eq(reason)
      # head_only is a CAVEAT, not a refusal: it holds for every h2 message and a head edit
      # still applies, so it must never read as "this message cannot be edited".
      held[1].edit_refusal.should be_nil
      held[1].head_only_note.not_nil!.should contain("HEAD only")
      held[2].head_only_note.should be_nil
    end
  end

  it "republishes a hold whose client has left, without touching the rest of the row" do
    with_store do |store|
      row = ->(gone : Bool) {
        Gori::Store::HeldRow.new("s", 1_i64, "request", "GET", "x.test", 80, "http", "/a",
          "GET /a HTTP/1.1\r\n\r\n".to_slice, 1_000_i64, client_gone: gone)
      }
      store.publish_intercept_held("s", [row.call(false)])
      store.intercept_held("s")[0].client_gone?.should be_false
      store.touch_intercept_held("s", [1_i64], 5_000_i64)
      store.publish_intercept_held("s", [row.call(true)])
      held = store.intercept_held("s")[0]
      held.client_gone?.should be_true
      held.viewed_ms.should eq(5_000_i64)
      String.new(held.raw).should eq("GET /a HTTP/1.1\r\n\r\n")
    end
  end

  # `edited` is the operator's UNSAVED edit on a hold — one of the two columns a republish has to be
  # able to change, because it flips long after the row was first mirrored. Under the old
  # `INSERT OR IGNORE` it was frozen at whatever the first publish said, which for every hold
  # was `false`; the publish side hardcoded it false as well, so `intercept_list` answered
  # `edited: false` for every item that has ever been held.
  it "updates the operator-edit flag on a republish without rewriting the held bytes" do
    with_store do |store|
      tok = "sess-edit"
      raw = "POST /a HTTP/1.1\r\nHost: x.test\r\n\r\n".to_slice
      row = ->(edited : Bool) {
        Gori::Store::HeldRow.new(tok, 1_i64, "request", "POST", "x.test", 80, "http", "/a",
          raw, 1_000_i64, nil, edited)
      }
      store.publish_intercept_held(tok, [row.call(false)])
      store.intercept_held(tok)[0].edited.should be_false

      store.publish_intercept_held(tok, [row.call(true)]) # the human started typing
      held = store.intercept_held(tok)
      held.size.should eq(1)
      held[0].edited.should be_true
      held[0].raw.should eq(raw) # the immutable bytes are untouched by the flag's update

      store.publish_intercept_held(tok, [row.call(false)]) # …and closed the editor again
      store.intercept_held(tok)[0].edited.should be_false
    end
  end

  # The upsert's `WHERE` is what keeps "the raw BLOB is written exactly once" true: without it
  # SQLite takes the DO UPDATE branch for every already-present row on every republish —
  # reading the record, blob included, and rewriting it — and typing a catch condition
  # republishes on every keystroke.
  it "leaves an unchanged held row alone across republishes" do
    with_store do |store|
      tok = "sess-noop"
      raw = "POST /a HTTP/1.1\r\nHost: x.test\r\n\r\n".to_slice
      rows = [Gori::Store::HeldRow.new(tok, 1_i64, "request", "POST", "x.test", 80, "http",
        "/a", raw, 1_000_i64, nil, false)]
      store.publish_intercept_held(tok, rows)
      before = store.data_version
      3.times { store.publish_intercept_held(tok, rows) }
      store.data_version.should eq(before) # no row rewritten, so nothing committed
      store.intercept_held(tok)[0].raw.should eq(raw)
    end
  end

  # R4. The two producers that had nowhere to put a flow-level statement (a Match&Replace rule
  # that could not run, a server-pushed request) write here. `error` is the neighbouring shape;
  # this one does not mean the flow failed.
  it "persists a flow advisory and lets the response side add to it without erasing it" do
    with_store do |store|
      req = Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "a.test", port: 443, method: "GET",
        target: "/x", http_version: "HTTP/2", head: "GET /x HTTP/2\r\n\r\n".to_slice,
        advisory: "request-side line", source: Gori::FlowSource::Kind::Proxy)
      id = store.insert_flow(req)
      store.flow_row(id).not_nil!.advisory.should eq("request-side line")

      # The h2 assembler re-sends the FULL accumulated set on the response, because this write
      # replaces the column. Both lines must survive, and `advisories` must split them.
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice,
        advisory: "request-side line\nresponse-side line"))
      row = store.flow_row(id).not_nil!
      row.advisories.should eq(["request-side line", "response-side line"])
      store.get_flow(id).not_nil!.row.advisories.size.should eq(2)

      # A response that carries NO advisory must leave the stored one alone (COALESCE) —
      # every ordinary flow takes this path, and a bare `advisory = ?` would blank the column.
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/2 200\r\n\r\n".to_slice))
      store.flow_row(id).not_nil!.advisories.size.should eq(2)
    end
  end

  # The complement: an ordinary flow stores NULL, and every advisory reader answers empty.
  it "leaves an ordinary flow's advisory null" do
    with_store do |store|
      id = store.insert_flow(sample_request)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      row = store.flow_row(id).not_nil!
      row.advisory.should be_nil
      row.advisories.should be_empty
    end
  end

  it "never reuses an intercept_commands id after a delete (AUTOINCREMENT watermark safety)" do
    with_store do |store|
      a = store.enqueue_intercept_command("t", "forward", item_id: 1_i64)
      store.@db.exec("DELETE FROM intercept_commands WHERE id = ?", a)
      b = store.enqueue_intercept_command("t", "drop", item_id: 2_i64)
      b.should be > a # the TUI drain watermark can never silently skip a command
    end
  end

  it "abandon_pending! marks every Pending flow Error and leaves Complete rows alone" do
    with_store do |store|
      pending1 = store.insert_flow(sample_request(target: "/hang"))
      pending2 = store.insert_flow(sample_request(target: "/stuck"))
      done = store.insert_flow(sample_request(target: "/ok"))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: done, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))

      store.abandon_pending!("proxy stopped before response").should eq(2)

      store.get_flow(pending1).not_nil!.row.state.should eq(Gori::Store::FlowState::Error)
      store.get_flow(pending1).not_nil!.error.should eq("proxy stopped before response")
      store.get_flow(pending2).not_nil!.row.state.should eq(Gori::Store::FlowState::Error)
      store.get_flow(done).not_nil!.row.state.should eq(Gori::Store::FlowState::Complete)
    end
  end

  it "round-trips raw request/response BLOBs byte-exact through get_flow (P7)" do
    with_store do |store|
      req = sample_request(method: "POST", target: "/api")
      id = store.insert_flow(req)

      resp_head = "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\n\r\n".to_slice
      resp_body = %({"ok":true}).to_slice
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 201, head: resp_head, body: resp_body,
        reason: "Created", content_type: "application/json", duration_us: 4200_i64))

      detail = store.get_flow(id).not_nil!
      detail.request_head.should eq(req.head)
      detail.response_head.should eq(resp_head)
      detail.response_body.should eq(resp_body)
      detail.row.status.should eq(201)
      detail.row.state.should eq(Gori::Store::FlowState::Complete)
      detail.request_body_truncated?.should be_false
      detail.response_body_truncated?.should be_false
    end
  end

  it "delete_flow removes one flow and its captured WS/index/link dependents" do
    with_store do |store|
      keep = store.insert_flow(sample_request(target: "/keep"))
      gone = store.insert_flow(sample_request(target: "/gone"))
      store.insert_ws_message(gone, "client", 1, "hi".to_slice)
      issue_id = store.insert_issue("t", Gori::Store::Severity::Info, nil, nil)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue_id,
        Gori::Store::LinkRefKind::Flow, gone)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue_id,
        Gori::Store::LinkRefKind::Flow, keep)

      store.delete_flow(gone)

      store.get_flow(gone).should be_nil
      store.get_flow(keep).should_not be_nil
      store.count.should eq(1)
      store.count_ws_messages(gone).should eq(0)
      store.list_links(Gori::Store::LinkOwnerKind::Issue, issue_id)
        .map(&.ref_id).should eq([keep])
    end
  end

  it "clear_flows wipes every History flow while sparing repeater-owned WS rows" do
    with_store do |store|
      a = store.insert_flow(sample_request(target: "/a"))
      b = store.insert_flow(sample_request(target: "/b"))
      store.insert_ws_message(a, "client", 1, "cap".to_slice)
      # WebSocket-Repeater output: sentinel flow_id=0, keyed by repeater_id.
      store.insert_ws_message(0_i64, "client", 1, "rep".to_slice, repeater_id: 9_i64)
      issue_id = store.insert_issue("t", Gori::Store::Severity::Info, nil, nil)
      store.add_link(Gori::Store::LinkOwnerKind::Issue, issue_id,
        Gori::Store::LinkRefKind::Flow, a)

      store.clear_flows

      store.count.should eq(0)
      store.get_flow(a).should be_nil
      store.get_flow(b).should be_nil
      store.count_ws_messages(a).should eq(0)
      # Repeater-owned WS row survives (not keyed by a History flow).
      store.@db.scalar("SELECT COUNT(*) FROM ws_messages WHERE repeater_id = 9").as(Int64).should eq(1)
      store.list_links(Gori::Store::LinkOwnerKind::Issue, issue_id).should be_empty
    end
  end

  it "records a truncated body flag while keeping the TRUE wire size" do
    with_store do |store|
      stored = Bytes.new(8) { |i| (65 + i).to_u8 } # the capped 8-byte capture
      req = Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "POST", target: "/up", http_version: "HTTP/1.1",
        head: "POST /up HTTP/1.1\r\n\r\n".to_slice, body: stored,
        body_truncated: true, body_size: 5_000_000_i64, source: Gori::FlowSource::Kind::Proxy)
      id = store.insert_flow(req)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        body: stored, body_truncated: true, body_size: 9_000_000_i64))

      detail = store.get_flow(id).not_nil!
      detail.request_body_truncated?.should be_true
      detail.response_body_truncated?.should be_true
      detail.request_wire_body_size.should eq(5_000_000_i64)
      detail.response_wire_body_size.should eq(9_000_000_i64)
      detail.request_body.should eq(stored) # only the capped bytes are stored
      # the list size column reflects the TRUE wire size, not the truncated BLOB
      detail.row.size.should eq(("POST /up HTTP/1.1\r\n\r\n".bytesize + 5_000_000) +
                                ("HTTP/1.1 200 OK\r\n\r\n".bytesize + 9_000_000))
    end
  end

  it "publishes :inserted then :updated events after commit" do
    events = Channel(Gori::Store::FlowEvent).new(16)
    with_store(events) do |store|
      id = store.insert_flow(sample_request)
      inserted = events.receive
      inserted.kind.should eq(:inserted)
      inserted.id.should eq(id)

      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      updated = events.receive
      updated.kind.should eq(:updated)
      updated.id.should eq(id)
    end
  end

  it "publishes tunnel completion after the captured WebSocket transcript" do
    events = Channel(Gori::Store::FlowEvent).new(16)
    with_store(events) do |store|
      id = store.insert_flow(sample_request)
      events.receive.kind.should eq(:inserted)
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 101,
        head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice))
      events.receive.kind.should eq(:updated)
      store.insert_ws_message(id, "out", 1, "payload".to_slice)
      events.receive.kind.should eq(:updated)

      store.notify_tunnel_complete(id)
      completed = events.receive
      completed.id.should eq(id)
      completed.kind.should eq(:tunnel_completed)
    end
  end

  it "prunes the oldest flows (and their ws messages) once retention is exceeded" do
    path = File.tempname("gori-ret", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 5, prune_interval: 10)
    begin
      ids = [] of Int64
      ids << store.insert_flow(sample_request(target: "/1"))
      store.insert_ws_message(ids[0], "out", 1, "x".to_slice) # belongs to a soon-pruned flow
      (2..12).each { |i| ids << store.insert_flow(sample_request(target: "/#{i}")) }
      # the prune fired after the 10th insert (cutoff = 10 - 5): kept ids 6-10,
      # then ids 11-12 were inserted → ~7 rows; the oldest are gone.
      store.count.should eq(7_i64)
      store.flow_row(ids[0]).should be_nil      # flow 1 pruned
      store.ws_messages(ids[0]).should be_empty # cascade removed its ws message
      store.flow_row(ids[11]).should_not be_nil # flow 12 kept
      store.write_failures.should eq(0)
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "retention prune spares saved WebSocket-Repeater messages (flow_id=0 sentinel, keyed by repeater_id)" do
    path = File.tempname("gori-wsret", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 5, prune_interval: 10)
    begin
      rid = store.insert_repeater("wss://acme.test/ws", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, false, nil, 0)
      store.update_repeater_ws_messages(rid,
        ["client frame 1", "client frame 2"].map { |t| Gori::Store::WsOutMessage.text(t) })
      # Churn flows well past retention so prune fires (cutoff = max_id - 5 > 0). The bug:
      # DELETE ... WHERE flow_id <= cutoff also matched the repeater rows (flow_id = 0), wiping them.
      12.times { |i| store.insert_flow(sample_request(target: "/#{i}")) }
      store.flush
      store.ws_messages_for_repeater(rid).size.should eq(2) # repeater traffic survives flow retention
      store.write_failures.should eq(0)
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "stores a zero-length WebSocket frame without aborting the write batch (empty payload → X'', not NULL)" do
    with_store do |store|
      fid = store.insert_flow(sample_request(target: "/ws"))
      # A valid empty WS text frame (RFC 6455): payload BLOB NOT NULL used to bind SQL
      # NULL from an empty slice, aborting the whole transaction and losing the
      # co-batched non-empty frame too. Both must survive with write_failures == 0.
      store.insert_ws_message(fid, "out", 1, Bytes.empty)
      store.insert_ws_message(fid, "in", 1, "hello".to_slice)
      store.flush
      msgs = store.ws_messages(fid)
      msgs.size.should eq(2)
      msgs[0].payload.empty?.should be_true
      msgs[1].payload.should eq("hello".to_slice)
      store.write_failures.should eq(0)
    end
  end

  it "update_repeater_ws_messages stores an empty frame text without aborting the batch" do
    with_store do |store|
      rid = store.insert_repeater("wss://acme.test/ws", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, false, nil, 0)
      store.update_repeater_ws_messages(rid, ["", "frame"].map { |t| Gori::Store::WsOutMessage.text(t) })
      store.flush
      store.ws_messages_for_repeater(rid).size.should eq(2)
      store.write_failures.should eq(0)
    end
  end

  it "repeater_frames_stamp moves on every rewrite, even one that gets the same row ids back" do
    with_store do |store|
      rid = store.insert_repeater("wss://acme.test/ws", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, false, nil, 0)
      store.repeater_frames_stamp(rid).should be_nil
      stamps = {"a", "b"}.map do |text|
        store.update_repeater_ws_messages(rid, [Gori::Store::WsOutMessage.text(text)]).should be_true
        store.repeater_frames_stamp(rid).not_nil!
      end
      stamps[0].should_not eq(stamps[1])
      store.repeater_frames_stamp(rid).should eq(stamps[1]) # a read alone never moves it
    end
  end

  it "update_repeater_ws_messages persists the author's verbatim payload, not a $KEY mask (provenance)" do
    # A store row is a claim that those EXACT bytes are the author's. A WS payload whose
    # bytes happen to match a session binding's VALUE must be persisted verbatim — masking
    # it to `$TOKEN` at the write seam would put `$TOKEN` on the wire from every later send
    # (TUI evidence path, `gori run`, MCP), which is not what the author wrote. Binding
    # expansion is a SEND-time transform, not a store-write one — same seam and same reason
    # as `insert_repeater` (which stores the request bytes verbatim) and `insert_ws_one`
    # (which stores a captured frame verbatim).
    with_masking_env({"TOKEN", "SECRETVAL"}) do
      with_store do |store|
        rid = store.insert_repeater("wss://acme.test/ws", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, false, nil, 0)
        store.update_repeater_ws_messages(rid, [Gori::Store::WsOutMessage.text("hello SECRETVAL")])
        store.flush
        stored = store.ws_messages_for_repeater(rid)
        stored.size.should eq(1)
        String.new(stored[0].payload).should eq("hello SECRETVAL") # NOT "hello $TOKEN"
      end
    end
  end

  it "update_repeater_ws_messages keeps a literal $KEY the author typed (no store-time expansion)" do
    # The complement: a literal `$TOKEN` the author actually typed must survive verbatim in
    # the store (it expands only at SEND time, or stays literal under --verbatim). This
    # proves the write seam neither masks nor expands — it just records the author's bytes.
    with_masking_env({"TOKEN", "SECRETVAL"}) do
      with_store do |store|
        rid = store.insert_repeater("wss://acme.test/ws", "GET /ws HTTP/1.1\r\n\r\n".to_slice, false, false, nil, 0)
        store.update_repeater_ws_messages(rid, [Gori::Store::WsOutMessage.text("hello $TOKEN")])
        store.flush
        stored = store.ws_messages_for_repeater(rid)
        stored.size.should eq(1)
        String.new(stored[0].payload).should eq("hello $TOKEN") # stays literal; expands only at send
      end
    end
  end

  it "insert_issue returns the issue's own id, not the entity_links row id, when linked to a flow" do
    with_store do |store|
      fid = store.insert_flow(sample_request(target: "/f"))
      # An unlinked issue first (issues id 1, no entity_links row), so the linked
      # issue's id (2) diverges from its link row's id (1) — exposing the old bug
      # that returned last_insert_rowid AFTER the entity_links insert.
      store.insert_issue("no-link", Gori::Store::Severity::Low, "acme.test", nil)
      linked_id = store.insert_issue("linked", Gori::Store::Severity::High, "acme.test", fid)
      linked_id.should eq(2)
      store.issues.find { |f| f.id == linked_id }.not_nil!.title.should eq("linked")
    end
  end

  it "delete_issues removes every id and its links in ONE committed write" do
    with_store do |store|
      fid = store.insert_flow(sample_request(target: "/f"))
      a = store.insert_issue("a", Gori::Store::Severity::High, "acme.test", fid)
      b = store.insert_issue("b", Gori::Store::Severity::Low, "acme.test", fid)
      keep = store.insert_issue("keep", Gori::Store::Severity::Info, nil, nil)

      store.delete_issues([a, b]).should be_true
      store.issues.map(&.id).should eq([keep])
      # The per-issue cascade is the singular's, so the link rows go with them.
      store.list_links(Gori::Store::LinkOwnerKind::Issue, a).should be_empty
      store.list_links(Gori::Store::LinkOwnerKind::Issue, b).should be_empty
      store.write_failures.should eq(0)
      # An empty batch is a no-op success, not a write.
      store.delete_issues([] of Int64).should be_true
    end
  end

  it "update_issues writes one field across N issues and leaves the rest untouched" do
    with_store do |store|
      a = store.insert_issue("a", Gori::Store::Severity::High, nil, nil)
      b = store.insert_issue("b", Gori::Store::Severity::Low, nil, nil)
      other = store.insert_issue("other", Gori::Store::Severity::Critical, nil, nil)

      store.update_issues([a, b], status: Gori::Store::Status::FalsePositive).should be_true
      store.get_issue(a).not_nil!.status.should eq(Gori::Store::Status::FalsePositive)
      store.get_issue(b).not_nil!.status.should eq(Gori::Store::Status::FalsePositive)
      # severity is NOT in the UPDATE, so each keeps its own.
      store.get_issue(a).not_nil!.severity.should eq(Gori::Store::Severity::High)
      store.get_issue(b).not_nil!.severity.should eq(Gori::Store::Severity::Low)
      store.get_issue(other).not_nil!.status.should eq(Gori::Store::Status::Open)

      # A stale id in the set is simply not matched — the live ones still commit.
      store.delete_issues([b]).should be_true
      store.update_issues([a, b], severity: Gori::Store::Severity::Info).should be_true
      store.get_issue(a).not_nil!.severity.should eq(Gori::Store::Severity::Info)
      store.write_failures.should eq(0)
    end
  end

  # Two operators filing the same finding must not leave two different byte strings in the
  # column: every export prints it verbatim and anything downstream keyed on it would see two
  # values for one vector. The store canonicalises at the WRITE, which is the one point no
  # surface can go around — the three that validate one are three places to forget.
  it "stores a cvss in its canonical form, whatever spelling it arrived in" do
    with_store do |store|
      canonical = "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"
      lower = store.insert_issue("a", Gori::Store::Severity::Critical, nil, nil,
        cvss: "cvss:3.1/av:n/ac:l/pr:n/ui:n/s:u/c:h/i:h/a:h")
      store.get_issue(lower).not_nil!.cvss.should eq(canonical)

      # Metric order too — the same assessment written in a different order is one string.
      shuffled = store.insert_issue("b", Gori::Store::Severity::Critical, nil, nil,
        cvss: "CVSS:3.1/C:H/I:H/A:H/AV:N/AC:L/PR:N/UI:N/S:U")
      store.get_issue(shuffled).not_nil!.cvss.should eq(canonical)

      # Temporal metrics ride along — canonicalising must not quietly reduce a vector to base.
      temporal = store.insert_issue("c", Gori::Store::Severity::Critical, nil, nil,
        cvss: "#{canonical}/E:F/RL:O/RC:C")
      store.get_issue(temporal).not_nil!.cvss.should eq("#{canonical}/E:F/RL:O/RC:C")

      # A bare score is already canonical, and whitespace is trimmed rather than stored.
      score = store.insert_issue("d", Gori::Store::Severity::High, nil, nil, cvss: "  8.8 ")
      store.get_issue(score).not_nil!.cvss.should eq("8.8")

      # A value that scores as nothing is kept VERBATIM: the surfaces refuse to write new
      # ones, so anything unscorable arriving here is legacy or imported, and NULLing it
      # would lose data this write was never asked to judge.
      legacy = store.insert_issue("e", Gori::Store::Severity::Low, nil, nil, cvss: "CVSS:9.9/AV:N")
      store.get_issue(legacy).not_nil!.cvss.should eq("CVSS:9.9/AV:N")

      # …and the same rules on update.
      store.update_issue(legacy, cvss: "cvss:3.1/av:n/ac:l/pr:n/ui:n/s:u/c:h/i:h/a:h").should be_true
      store.get_issue(legacy).not_nil!.cvss.should eq(canonical)
    end
  end

  it "persists and updates cvss on issues" do
    with_store do |store|
      id = store.insert_issue("SQLi", Gori::Store::Severity::Critical, "acme.test", nil,
        cvss: "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")
      issue = store.get_issue(id).not_nil!
      issue.cvss.should eq("CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H")
      issue.cvss_score.should eq(9.8)
      issue.cvss_vector?.should be_true

      # Update cvss to score string
      store.update_issue(id, cvss: "7.5").should be_true
      updated = store.get_issue(id).not_nil!
      updated.cvss.should eq("7.5")
      updated.cvss_score.should eq(7.5)

      updated.cvss_vector?.should be_false # a bare score is not a vector

      # Clear cvss
      store.update_issue(id, clear_cvss: true).should be_true
      cleared = store.get_issue(id).not_nil!
      cleared.cvss.should be_nil
      cleared.cvss_score.should be_nil
    end
  end

  # A set larger than ID_CHUNK is bound across several statements, because SQLite caps bound
  # parameters (999 on a build older than 3.32) and ⇧T marks as many issues as the filter
  # shows. What this pins is that chunking is COMPLETE — an off-by-one in the slicing would
  # silently leave the tail of a large re-triage un-updated, which reads as a partial write
  # nobody reported. (The limit itself can't be provoked on a modern SQLite, so the spec
  # exercises the chunk boundary rather than the failure.)
  it "update_issues spans chunks, updating every id in one committed write" do
    with_store do |store|
      n = Gori::Store::ID_CHUNK + 5
      ids = Array.new(n) { |i| store.insert_issue("i#{i}", Gori::Store::Severity::Low, nil, nil) }
      untouched = store.insert_issue("untouched", Gori::Store::Severity::Low, nil, nil)

      store.update_issues(ids, severity: Gori::Store::Severity::Critical).should be_true
      # Every id, not just the first chunk — check both boundaries and the seam.
      [0, Gori::Store::ID_CHUNK - 1, Gori::Store::ID_CHUNK, n - 1].each do |i|
        store.get_issue(ids[i]).not_nil!.severity.should eq(Gori::Store::Severity::Critical)
      end
      store.get_issue(untouched).not_nil!.severity.should eq(Gori::Store::Severity::Low)
      store.write_failures.should eq(0)
    end
  end

  it "migrate! serializes concurrent openers: a second opener sees the migrated version" do
    path = File.tempname("gori-migrace", ".db")
    db1 = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    db2 = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    begin
      Gori::Store::Schema.migrate!(db1)
      # The second opener re-reads user_version UNDER the write lock and finds nothing
      # to do — rather than racing the same CREATE/ALTER and crashing on "table exists".
      Gori::Store::Schema.migrate!(db2)
      db2.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION)
    ensure
      db1.close
      db2.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "V2 migration recovers a pre-existing repeaters.request value that the OLD read path truncated at an embedded NUL" do
    # Recreates exactly what a pre-fix (V1-only) gori install left on disk: the V1
    # CREATE TABLE only (no V2 UPDATE), with a `request` row inserted the OLD way — a bound
    # Crystal String. sqlite3_bind_text takes an explicit byte count (not NUL-terminated),
    # so the write already stored the full bytes; the bug was purely in the OLD read path
    # (sqlite3_column_text + a NUL-terminated String.new), which the untyped Bytes read
    # below does NOT use — this proves the migration recovers what was already on disk for
    # any existing user, not just what a fresh insert produces going forward.
    path = File.tempname("gori-repeater-migrate", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    begin
      Gori::Store::Schema::V1.each { |sql| db.exec(sql) }
      db.exec("PRAGMA user_version = 1")

      with_nul = "GET /x HTTP/1.1\r\nHost: h\r\n\r\n".to_slice + Bytes[0_u8] + "BINARYTAIL".to_slice
      normal = "GET /y HTTP/1.1\r\n\r\n"
      ts = 1_i64
      db.exec("INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, position) VALUES (?,?,?,?,?,?,?)",
        ts, ts, "https://a.test", String.new(with_nul), 0, 1, 0)
      db.exec("INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, position) VALUES (?,?,?,?,?,?,?)",
        ts, ts, "https://b.test", normal, 0, 1, 1)

      # Pre-migration: a TEXT read now carries the embedded NUL too (`store/sqlite_text.cr`
      # bounds `sqlite3_column_text` by its byte length); the shard's own read stopped at it.
      db.query_one("SELECT request FROM repeaters WHERE target = 'https://a.test'", as: String)
        .should eq(String.new(with_nul))

      Gori::Store::Schema.migrate!(db)
      # Migrates all the way to the current schema (the V2 UPDATE this test targets runs en route).
      db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)

      recovered = db.query_one("SELECT request FROM repeaters WHERE target = 'https://a.test'", as: Bytes)
      recovered.should eq(with_nul) # full byte-for-byte recovery, embedded NUL and all

      unaffected = db.query_one("SELECT request FROM repeaters WHERE target = 'https://b.test'", as: Bytes)
      String.new(unaffected).should eq(normal) # a normal (no-NUL) row is untouched
    ensure
      db.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "retention prune keeps an in-flight h2 connection's frame log but reaps orphaned ones" do
    path = File.tempname("gori-h2ret", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    Gori::Store::Schema.migrate!(db)
    store = Gori::Store.new(db, nil, retention_flows: 5, prune_interval: 10)
    begin
      # IN-FLIGHT: a RECENT frame, no flow references it yet (flow not projected).
      db.exec("INSERT INTO h2_connections (id, created_at, host, port, alpn) VALUES (1, 1, 'h', 443, 'h2')")
      db.exec("INSERT INTO h2_frames (conn_id, created_at, direction, stream_id, type, flags, length, payload) VALUES (1, 999999, 'in', 1, 0, 0, 3, ?)", "abc".to_slice)
      # ORPHANED: old frames, no flow, no recent activity.
      db.exec("INSERT INTO h2_connections (id, created_at, host, port, alpn) VALUES (2, 1, 'h', 443, 'h2')")
      db.exec("INSERT INTO h2_frames (conn_id, created_at, direction, stream_id, type, flags, length, payload) VALUES (2, 1, 'in', 1, 0, 0, 3, ?)", "old".to_slice)

      12.times { |i| store.insert_flow(sample_request(target: "/#{i}")) } # trigger prune

      store.count_h2_frames(1_i64).should eq(1) # in-flight: survives (was silently deleted → dangling FK)
      store.count_h2_frames(2_i64).should eq(0) # orphaned: reaped
      db.scalar("SELECT COUNT(*) FROM h2_connections WHERE id = 1").as(Int64).should eq(1)
      db.scalar("SELECT COUNT(*) FROM h2_connections WHERE id = 2").as(Int64).should eq(0)
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "bounds sitemap_entries by the limit so a huge history can't materialize unbounded" do
    with_store do |store|
      5.times { |i| store.insert_flow(sample_request(host: "h#{i}.test", target: "/p#{i}")) }
      store.sitemap_entries(limit: 2).size.should eq(2)
      store.sitemap_entries.size.should eq(5) # default limit is generous
    end
  end

  it "pages older rows via the before_id cursor" do
    with_store do |store|
      ids = (1..5).map { |i| store.insert_flow(sample_request(target: "/#{i}")) }
      page1 = store.recent_flows(2)
      page1.map(&.id).should eq([ids[4], ids[3]])
      page2 = store.recent_flows(2, before_id: page1.last.id)
      page2.map(&.id).should eq([ids[2], ids[1]])
    end
  end

  it "distinct_hosts returns prefix-filtered hosts for QL Tab-complete" do
    with_store do |store|
      %w(api.example.com app.example.com cdn.other.com).each do |h|
        store.insert_flow(sample_request(host: h, target: "/"))
      end
      store.distinct_hosts(limit: 10).sort.should eq(
        ["api.example.com", "app.example.com", "cdn.other.com"])
      store.distinct_hosts(prefix: "api", limit: 10).should eq(["api.example.com"])
      store.distinct_hosts(prefix: "ap", limit: 10).sort.should eq(
        ["api.example.com", "app.example.com"])
      store.distinct_hosts(prefix: "API", limit: 10).should eq(["api.example.com"]) # case-insensitive
      store.distinct_hosts(prefix: "nope", limit: 10).should be_empty
      store.distinct_hosts(prefix: "a", limit: 1).size.should eq(1) # hard cap
    end
  end

  it "recent_flows / search return metadata-only rows (no body BLOBs on the list path)" do
    with_store do |store|
      big = Bytes.new(200_000) { |i| ((i % 26) + 65).to_u8 }
      id = store.insert_flow(sample_request(method: "POST", target: "/big"))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\r\n".to_slice,
        body: big, content_type: "application/octet-stream"))

      rows = store.recent_flows(10)
      rows.size.should eq(1)
      rows.first.id.should eq(id)
      # FlowRow has no body fields — list model is projections only (compile-time shape).
      rows.first.responds_to?(:request_body).should be_false
      rows.first.responds_to?(:response_body).should be_false
      rows.first.size.should be > 200_000 # true wire size still on the row

      filtered = store.search(Gori::QL.parse("status:200"), 10)
      filtered.size.should eq(1)
      filtered.first.responds_to?(:response_body).should be_false
    end
  end

  it "get_flow body_max caps BLOB reads for list-preview (full get_flow still whole)" do
    with_store do |store|
      body = Bytes.new(100_000) { |i| ((i % 26) + 97).to_u8 }
      id = store.insert_flow(sample_request(method: "POST", target: "/cap"))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice,
        body: body, content_type: "text/plain"))

      full = store.get_flow(id).not_nil!
      full.response_body.not_nil!.size.should eq(100_000)

      cap = 64 * 1024 + 1
      prev = store.get_flow(id, body_max: cap).not_nil!
      prev.response_body.not_nil!.size.should eq(cap)
      prev.response_body.not_nil!.should eq(body[0, cap])
      # heads and metadata remain complete
      prev.response_head.not_nil!.should eq(full.response_head)
      prev.row.id.should eq(id)
      prev.row.status.should eq(200)
    end
  end

  it "list path stays page-limited under multi-thousand rows" do
    with_store do |store|
      2_500.times { |i| store.insert_flow(sample_request(target: "/p/#{i}")) }
      page = store.recent_flows(1000)
      page.size.should eq(1000)
      # cursor into older pages — still bounded
      older = store.recent_flows(1000, before_id: page.last.id)
      older.size.should eq(1000)
      older.first.id.should be < page.last.id
      store.recent_flows(1000, before_id: older.last.id).size.should eq(500)
    end
  end
  # `flows.id` is a plain INTEGER PRIMARY KEY — the rowid, which SQLite REUSES. Delete the
  # newest flow (or clear the project) and the next capture is handed the same id, so a
  # cross-reference deliberately left dangling does not resolve to "gone": it re-points at
  # whatever traffic arrives next. Measured on a live project before the fix: a probe finding
  # promoted to an Issue cited a flow captured AFTER the clear, and `get_repeater_context`
  # reported a session as seeded from an unrelated request. On a tool whose product is
  # evidence, silently wrong evidence is the worst outcome available.
  describe "flow cross-references when a flow goes away" do
    it "detaches an issue rather than letting it re-bind to the reused id" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "victim.test", port: 80,
          method: "GET", target: "/victim", http_version: "HTTP/1.1",
          head: "GET /victim HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        issue = store.insert_issue("evidence on the victim flow",
          Gori::Store::Severity::High, "victim.test", id)

        store.delete_flow(id)
        reissue_rowids(store) # the pre-V39 allocator: the guard is what this example proves
        reused = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "http", host: "unrelated.test", port: 80,
          method: "GET", target: "/UNRELATED-ADMIN-PANEL", http_version: "HTTP/1.1",
          head: "GET /UNRELATED-ADMIN-PANEL HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))

        reused.should eq(id) # the id really is handed out again — that is the whole problem
        store.issues.find { |i| i.id == issue }.not_nil!.flow_id.should be_nil
      end
    end

    it "detaches every flow cross-reference on a whole-project clear" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "victim.test", port: 80,
          method: "GET", target: "/victim", http_version: "HTTP/1.1",
          head: "GET /victim HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        issue = store.insert_issue("cleared", Gori::Store::Severity::Low, "victim.test", id)
        store.@db.exec(
          "INSERT INTO probe_issues (code, category, host, title, severity, sample_flow_id, " \
          "first_seen, last_seen) VALUES ('c', 'cat', 'victim.test', 't', 0, ?, 1, 1)", id)

        store.clear_flows.should be_true

        store.issues.find { |i| i.id == issue }.not_nil!.flow_id.should be_nil
        store.@db.query_one("SELECT count(*) FROM probe_issues WHERE sample_flow_id IS NOT NULL",
          as: Int64).should eq(0)
      end
    end
  end
end

describe "Gori::Store::Schema V7 (WebSocket frame shape)" do
  it "adds the shape columns to a pre-V7 db and defaults every existing row to today's meaning" do
    # A V6 db built from the migration list itself, populated the way an existing user's is,
    # then migrated. The point is not that CREATE TABLE works — it is that a row written
    # before V7 reads back as exactly what gori assumed about it (FIN=1, RSV=0, one frame,
    # masking unknown, no declared length), so no stored message changes meaning and no
    # replay changes bytes.
    path = File.tempname("gori-ws-v7", ".db")
    db = DB.open("sqlite3:#{path}?journal_mode=wal&busy_timeout=5000")
    begin
      Gori::Store::Schema::MIGRATIONS[0, 6].each_with_index do |stmts, i|
        stmts.each { |sql| db.exec(sql) }
        db.exec("PRAGMA user_version = #{i + 1}")
      end
      db.scalar("PRAGMA user_version").as(Int64).should eq(6_i64)
      ts = 1_i64
      db.exec("INSERT INTO ws_messages (flow_id, created_at, direction, opcode, payload) VALUES (?,?,?,?,?)",
        7_i64, ts, "out", 1, "old-row".to_slice)
      db.exec("INSERT INTO repeaters (created_at, updated_at, target, request, http2, auto_content_length, position) VALUES (?,?,?,?,?,?,?)",
        ts, ts, "ws://a.test", "GET /ws HTTP/1.1\r\n\r\n".to_slice, 0, 1, 0)

      Gori::Store::Schema.migrate!(db)
      db.scalar("PRAGMA user_version").as(Int64).should eq(Gori::Store::Schema::VERSION.to_i64)

      fin, rsv, masked, key, frames, declared = db.query_one(
        "SELECT fin, rsv, masked, mask_key, frames, declared_len FROM ws_messages WHERE flow_id = 7",
        as: {Int64, Int64, Int64?, Bytes?, Int64, Int64?})
      fin.should eq(1_i64) # every message gori captured complete
      rsv.should eq(0_i64) # no extension bits recorded before V7
      masked.should be_nil # NOT "unmasked": a pre-V7 row genuinely does not know
      key.should be_nil
      frames.should eq(1_i64)
      declared.should be_nil # send-only, and nothing authored one yet
      db.query_one("SELECT ws_keep_key FROM repeaters WHERE target = 'ws://a.test'", as: Int64)
        .should eq(0_i64) # regeneration stays the behaviour of every existing session
    ensure
      db.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  it "round-trips a captured control frame, code and reason included" do
    path = File.tempname("gori-ws-ctl", ".db")
    store = Gori::Store.open(path)
    begin
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
        method: "GET", target: "/ws", http_version: "HTTP/1.1",
        head: "GET /ws HTTP/1.1\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.insert_ws_message(id, "in", 8, Bytes[0x03, 0xEA] + "bye-reason".to_slice,
        shape: Gori::Store::WsShape.new(masked: false))
      msg = store.ws_messages(id)[0]
      msg.control?.should be_true
      msg.close_code.should eq(1002)
      String.new(msg.close_reason.not_nil!).should eq("bye-reason")
      msg.shape.masked.should be_false
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

describe "Gori::Store#index_pending!" do
  # The drain hands off to the writer fiber batch after batch without ever emptying the run
  # queue, so a fiber parked on the event loop (an MCP reader waiting on stdin, a `sleep 0`)
  # never ran until the whole backlog was indexed.
  it "lets a fiber parked on the event loop run between batches" do
    path = File.tempname("gori-test", ".db")
    store = Gori::Store.open(path, background_index: false)
    begin
      (Gori::Store::INDEX_BATCH * 20).times { |i| store.insert_flow(sample_request(method: "POST", target: "/#{i}", body: "indexed body #{i}")) }
      ticks = 0
      done = false
      spawn do
        until done
          Fiber.yield
          ticks += 1
        end
      rescue
      end
      Fiber.yield
      store.index_pending!.should eq(Gori::Store::INDEX_BATCH * 20)
      done = true
      ticks.should be >= 10
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end

describe "Gori::Store writer loop" do
  # Capturing fibers and the writer wake each other through the reply channels, so under a
  # sustained burst the run queue never emptied and the event loop (a new connection's accept,
  # a timer) was not polled until the burst ended.
  it "lets a fiber parked on the event loop run during a sustained write burst" do
    path = File.tempname("gori-test", ".db")
    store = Gori::Store.open(path, background_index: false)
    begin
      stop = false
      writers = Channel(Nil).new
      4.times do
        spawn do
          deadline = Time.instant + 2.seconds
          until stop || Time.instant > deadline
            store.insert_flow(sample_request)
          end
          writers.send(nil)
        end
      end
      started = Time.instant # no Fiber.yield first: that is a park on the event loop too
      sleep 1.millisecond
      waited = Time.instant - started
      stop = true
      4.times { writers.receive }
      waited.should be < 1.second
    ensure
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end
end
