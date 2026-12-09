require "../spec_helper"
require "../support/mcp_harness"

# The activity row for an agent write names the object. The tool reply stays the
# document: a title, a filter, or a request body can be long, and the feed is the index.

private def agent_event(store, tool : String) : Gori::Store::EventRow
  row = store.events_after(0_i64, 80).reverse_each.find { |e| e.kind == "agent_action" && e.payload == tool }
  fail "no #{tool} event in the activity feed" unless row
  row
end

describe "MCP agent event notes" do
  it "keeps configured secret values out of activity previews before normalizing titles" do
    with_store_env do |store|
      tools = tools_for(store)
      fixture = "fixture-left\tfixture-right"
      Gori::Env.set_project_var(store, "ACTIVITY_FIXTURE", fixture).should be_true

      issue_id = store.insert_issue("Issue #{fixture}", Gori::Store::Severity::High, nil, nil)
      mcp_ok_json(tools, "delete_issue", {"id" => issue_id}.to_json)
      issue = agent_event(store, "delete_issue").message
      issue.should contain("Issue")
      issue.should_not contain("fixture-left")

      text = "# Note #{fixture}\nUnrelated body"
      created = mcp_ok_json(tools, "create_note", {"text" => text}.to_json)
      id = created["id"].as_i64
      entry = Gori::Notes.load(store).notes.find! { |row| row.id == id }
      entry.text.should eq(text)
      note = agent_event(store, "create_note").message
      note.should contain("note #{entry.id}")
      note.should_not contain("fixture-left")
    end
  end

  it "names an issue, caps a long title, and jumps only to a flow this call set" do
    with_store do |store|
      tools = tools_for(store)
      fid = mcp_seed_flow(store)

      tools.call("create_issue", JSON.parse(%({})))
      tools.call("create_issue", JSON.parse(%({"title":"   "})))
      bare = store.events_after(0_i64, 20).select { |e| e.payload == "create_issue" }.map(&.message)
      bare.should eq([
        "create_issue failed (INVALID_ARGUMENT)",
        "create_issue failed (INVALID_ARGUMENT)",
      ])

      created = mcp_ok_json(tools, "create_issue", {"title" => "line one\nline two", "flow_id" => fid}.to_json)
      id = created["id"].as_i64
      made = agent_event(store, "create_issue")
      made.flow_id.should eq(fid)
      made.message.should contain("issue #{id}")
      made.message.should contain("line one")
      made.message.should contain("line two")
      made.message.should_not contain("\n")

      mcp_ok_json(tools, "update_issue", {"id" => id, "title" => "renamed only"}.to_json)
      renamed = agent_event(store, "update_issue")
      renamed.flow_id.should be_nil
      renamed.message.should contain("renamed only")

      mcp_ok_json(tools, "update_issue", {"id" => id, "flow_id" => fid}.to_json)
      relinked = agent_event(store, "update_issue")
      relinked.flow_id.should eq(fid)

      mcp_ok_json(tools, "delete_issue", {"id" => id}.to_json)
      gone = agent_event(store, "delete_issue")
      gone.flow_id.should be_nil
      gone.message.should contain("issue #{id}")
      gone.message.should contain("renamed only")

      missing = tools.call("delete_issue", JSON.parse(%({"id":999})))
      missing.error_code.should eq("NOT_FOUND")
      agent_event(store, "delete_issue").message.should contain("issue 999")

      long = ("A" * 180) + "TAILMARKER"
      capped = mcp_ok_json(tools, "create_issue", {"title" => long}.to_json)
      note = agent_event(store, "create_issue").message.split(": ", 2)[1]
      (note.size <= 160).should be_true
      note.should contain("issue #{capped["id"]}")
      note.should_not contain("TAILMARKER")

      mcp_ok_json(tools, "create_issue", {"title" => "uni\u{2028}sep\u{2029}end"}.to_json)
      uni = agent_event(store, "create_issue").message
      uni.should contain("uni sep end")
      uni.should_not contain("\u{2028}")
      uni.should_not contain("\u{2029}")
    end
  end

  it "names a note by its first line and leaves a missing id unnamed" do
    with_store do |store|
      tools = tools_for(store)

      empty = tools.call("create_note", JSON.parse(%({"text":""})))
      empty.text.should eq("'text' is empty — a note needs a body")
      empty.error_code.should eq("INVALID_ARGUMENT")
      agent_event(store, "create_note").message.should eq("create_note failed (INVALID_ARGUMENT)")

      mcp_ok_json(tools, "create_note", {"text" => "Visible title\nBODYMARKER stays in the note"}.to_json)
      made = agent_event(store, "create_note")
      made.message.should contain("Visible title")
      made.message.should_not contain("BODYMARKER")

      mcp_ok_json(tools, "create_note", {"text" => "Visible\rBODYMARKER"}.to_json)
      cr = agent_event(store, "create_note")
      cr.message.should contain("Visible")
      cr.message.should_not contain("BODYMARKER")

      mcp_ok_json(tools, "create_note", {"text" => "Visible\u{2028}BODYMARKER"}.to_json)
      sep = agent_event(store, "create_note")
      sep.message.should contain("Visible")
      sep.message.should_not contain("BODYMARKER")

      ["\u{0085}", "\v", "\f"].each do |brk|
        mcp_ok_json(tools, "create_note", {"text" => "Visible#{brk}BODYMARKER"}.to_json)
        ev = agent_event(store, "create_note")
        ev.message.should contain("Visible")
        ev.message.should_not contain("BODYMARKER")
      end

      missing = tools.call("delete_note", JSON.parse(%({"id":999})))
      missing.error_code.should eq("NOT_FOUND")
      agent_event(store, "delete_note").message.should contain("note 999")
    end
  end

  it "names repeater sessions and jumps only for a single seeded flow" do
    with_store do |store|
      tools = tools_for(store)
      request = "GET / HTTP/1.1\r\nHost: api.test\r\n\r\n"
      made = mcp_ok_json(tools, "create_repeater", {"target" => "https://api.test", "request" => request}.to_json)
      id = made["id"].as_i64
      ev = agent_event(store, "create_repeater")
      ev.flow_id.should be_nil
      ev.message.should contain("repeater #{id}")
      ev.message.should contain("api.test")

      fid = mcp_seed_flow(store)
      seeded = mcp_ok_json(tools, "create_repeater", {"flow_id" => fid}.to_json)
      seeded_ev = agent_event(store, "create_repeater")
      seeded_ev.flow_id.should eq(fid)
      seeded_ev.message.should contain("repeater #{seeded["id"]}")

      mcp_ok_json(tools, "update_repeater", {"id" => seeded["id"], "name" => "renamed"}.to_json)
      updated = agent_event(store, "update_repeater")
      updated.flow_id.should be_nil
      updated.message.should contain("repeater #{seeded["id"]}")
      updated.message.should contain("renamed")

      stuck = tools.call("move_repeater", JSON.parse({"id" => id, "direction" => "sideways"}.to_json))
      stuck.is_error.should be_true
      agent_event(store, "move_repeater").message.should contain("repeater #{id}")

      one = mcp_seed_flow(store, "/only")
      mcp_ok_json(tools, "create_repeaters", {"flow_ids" => [one]}.to_json)
      single = agent_event(store, "create_repeaters")
      single.flow_id.should eq(one)
      single.message.should contain("created 1 repeater")

      two = mcp_seed_flow(store, "/two")
      mcp_ok_json(tools, "create_repeaters", {"flow_ids" => [one, two]}.to_json)
      bulk = agent_event(store, "create_repeaters")
      bulk.flow_id.should be_nil
      bulk.message.should contain("created 2 repeaters")

      refused = tools.call("delete_repeaters", JSON.parse({"ids" => [id]}.to_json))
      refused.error_code.should eq("CONFIRM_REQUIRED")
      refused_ev = agent_event(store, "delete_repeaters")
      refused_ev.flow_id.should be_nil
      refused_ev.message.should contain(id.to_s)
      refused_ev.message.should contain("not deleted")

      # Clearing a repeater's name persists `""`, which is truthy in Crystal; deleting it
      # must still fall back to its target rather than logging a bare id.
      mcp_ok_json(tools, "update_repeater", {"id" => seeded["id"], "name" => ""}.to_json)
      mcp_ok_json(tools, "delete_repeater", {"id" => seeded["id"]}.to_json)
      deleted = agent_event(store, "delete_repeater")
      deleted.message.should contain("repeater #{seeded["id"]}")
      deleted.message.should contain("acme.test")
    end
  end

  it "names frozen evidence and opens the flow it copied" do
    with_store do |store|
      tools = tools_for(store)
      fid = mcp_seed_flow(store, "acme.test", "GET", "/a", 200)
      iid = store.insert_issue("SQLi", Gori::Store::Severity::High, "acme.test", nil)

      frozen = mcp_ok_json(tools, "freeze_evidence", {"issue_id" => iid, "ref_kind" => "flow", "ref_id" => fid}.to_json)
      eid = frozen["evidence"]["id"].as_i64
      ev = agent_event(store, "freeze_evidence")
      ev.flow_id.should eq(fid)
      ev.message.should contain("evidence #{eid}")
      ev.message.should contain("issue #{iid}")
      ev.message.should_not contain("welcome")

      missing = tools.call("freeze_evidence", JSON.parse(%({"issue_id":999,"ref_kind":"flow","ref_id":1})))
      missing.error_code.should eq("NOT_FOUND")
      agent_event(store, "freeze_evidence").message.should contain("issue 999")
    end
  end

  it "names an intercept item without copying the edited bytes or the filter tail" do
    with_store do |store|
      tools = tools_for(store)

      forward = tools.call("intercept_forward", JSON.parse(%({"item_id":7})))
      forward.is_error.should be_true
      forward.text.should_not contain("item 7")
      agent_event(store, "intercept_forward").message.should contain("item 7")

      raw = "GET / HTTP/1.1\r\nHost: x.test\r\n\r\nRAWMARKER"
      edited = tools.call("intercept_forward_edit", JSON.parse({"item_id" => 7, "raw" => raw}.to_json))
      edited.text.should_not contain("RAWMARKER")
      edit_ev = agent_event(store, "intercept_forward_edit")
      edit_ev.message.should contain("item 7")
      edit_ev.message.should_not contain("RAWMARKER")

      query = "host:example.test " + ("q" * 400) + " TAILMARKER"
      filtered = tools.call("intercept_set_filter", JSON.parse({"query" => query}.to_json))
      filtered.is_error.should be_true
      filter_ev = agent_event(store, "intercept_set_filter")
      filter_ev.message.should contain("host:example.test")
      filter_ev.message.should_not contain("TAILMARKER")

      tools.call("intercept_toggle", JSON.parse(%({"enable":false})))
      agent_event(store, "intercept_toggle").message.should contain("intercept off")

      injected = tools.call("ws_inject", JSON.parse({"flow_id" => 9, "payload" => "PAYLOADMARKER-SHOULD-STAY-OUT"}.to_json))
      injected.text.should_not contain("PAYLOADMARKER")
      ws = agent_event(store, "ws_inject")
      ws.flow_id.should be_nil
      ws.message.should contain("flow 9")
      ws.message.should_not contain("PAYLOADMARKER")
    end
  end

  it "keeps a settled intercept hold's flow jump and survives invalid UTF-8 or blank ack labels" do
    with_store do |store|
      tools = tools_for(store)
      fid = mcp_seed_flow(store, "acme.test", "GET", "/held", 200)
      token = "sess-live"
      store.set_intercept_bridge({
        "capturing" => true, "enabled" => true, "direction" => "both", "filter" => "",
        "session_token" => token, "heartbeat_ms" => Time.utc.to_unix_ms,
      }.to_json)

      seed_held = ->(item_id : Int64, flow_id : Int64?) do
        store.publish_intercept_held(token, [
          Gori::Store::HeldRow.new(token, item_id, "response", "GET", "acme.test", 443, "https",
            "200 OK", "HTTP/1.1 200 OK\r\n\r\n".to_slice, 0_i64, flow_id),
        ])
      end

      ack_next = ->(after_id : Int64, status : String, detail : String, clear_held : Bool) do
        spawn do
          120.times do
            if row = store.intercept_commands_after(after_id, 10).first?
              # Mirror `Tui::Runner`: removing the settled hold from `intercept_held` happens
              # in the same tick as the ack, before `send_intercept_command` observes it.
              store.publish_intercept_held(token, [] of Gori::Store::HeldRow) if clear_held
              store.ack_intercept_command(row.id, status, detail)
              break
            end
            sleep 5.milliseconds
          end
        end
      end

      # 1. Forwarded hold keeps its History flow jump even after `intercept_held` is cleared.
      seed_held.call(11_i64, fid)
      ack_next.call(0_i64, "forwarded", "GET acme.test/held -> 200 OK", true)
      res = tools.call("intercept_forward", JSON.parse(%({"item_id":11})))
      res.is_error.should be_false
      ev = agent_event(store, "intercept_forward")
      ev.flow_id.should eq(fid)
      ev.message.should contain("item 11 forwarded: GET acme.test/held -> 200 OK")

      # 2. Invalid UTF-8 bytes in the ack detail (P7) do not raise PCRE2 ArgumentError and
      #    still log the audit event and History jump.
      last_cmd = store.intercept_commands_after(0_i64, 10).last.id
      seed_held.call(12_i64, fid)
      bad_detail = String.new(Bytes[0x50, 0x55, 0x54, 0x20, 0x2f, 0xff, 0x0d, 0x0a, 0x53, 0x45, 0x43, 0x52, 0x45, 0x54])
      ack_next.call(last_cmd, "edited", bad_detail, true)
      edit_res = tools.call("intercept_forward_edit",
        JSON.parse({"item_id" => 12, "raw" => "HTTP/1.1 200 OK\r\n\r\n"}.to_json))
      edit_res.is_error.should be_false
      edit_ev = agent_event(store, "intercept_forward_edit")
      edit_ev.flow_id.should eq(fid)
      edit_ev.message.should contain("item 12 edited: PUT /")
      edit_ev.message.should_not contain("SECRET")

      # 3. Whitespace-only first line before a break leaves no dangling colon.
      last_cmd = store.intercept_commands_after(0_i64, 10).last.id
      seed_held.call(13_i64, fid)
      ack_next.call(last_cmd, "dropped", "   \r\nCookie: secret", true)
      drop_res = tools.call("intercept_drop", JSON.parse(%({"item_id":13})))
      drop_res.is_error.should be_false
      drop_ev = agent_event(store, "intercept_drop")
      drop_ev.flow_id.should eq(fid)
      drop_ev.message.should eq("intercept_drop ok: item 13 dropped")

      # 4. A stale or no_such_item ack does not attach a flow jump.
      last_cmd = store.intercept_commands_after(0_i64, 10).last.id
      seed_held.call(14_i64, fid)
      ack_next.call(last_cmd, "stale", "previous capture session", false)
      stale_res = tools.call("intercept_forward", JSON.parse(%({"item_id":14})))
      stale_res.error_code.should eq("SESSION_CHANGED")
      agent_event(store, "intercept_forward").flow_id.should be_nil
    end
  end
end
