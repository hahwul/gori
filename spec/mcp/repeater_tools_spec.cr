require "../spec_helper"
require "../support/mcp_harness"

describe Gori::MCP::Server do
  describe "create_repeater and update_repeater" do
    it "creates a new repeater from raw payload and returns context fields" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"target":"https://api.test","request":"GET /x HTTP/1.1\\r\\nHost: api.test\\r\\n\\r\\n","name":"My Repeater Tab"}}})
        resp = mcp_drive(store, call)[0]
        resp["result"]["isError"]?.should_not be_true
        payload = mcp_tool_payload(resp)
        payload["id"].as_i64.should_not eq(0)
        payload["name"].as_s.should eq("My Repeater Tab")
        payload["target"].as_s.should eq("https://api.test")
        payload["summary"].as_s.should eq("GET /x")
        payload["position"].as_i64.should eq(0)

        # Let's test update_repeater
        id = payload["id"].as_i64
        upd_call = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"update_repeater","arguments":{"id":#{id},"target":"https://updated.test","name":"Updated Name"}}})
        resp2 = mcp_drive(store, upd_call)[0]
        resp2["result"]["isError"]?.should_not be_true
        payload2 = mcp_tool_payload(resp2)
        payload2["id"].as_i64.should eq(id)
        payload2["name"].as_s.should eq("Updated Name")
        payload2["target"].as_s.should eq("https://updated.test")
        payload2["summary"].as_s.should eq("GET /x")
      end
    end

    # `position` is a 0-based tab index: stored as a raw sort key it tied with the tab already
    # there, and a negative or past-the-end one was stored verbatim.
    it "lands an explicit position at that tab index, clamped to the strip" do
      with_store do |store|
        create = ->(extra : String) {
          call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"target":"https://api.test","request":"GET /x HTTP/1.1\\r\\nHost: api.test\\r\\n\\r\\n"#{extra}}}})
          mcp_tool_payload(mcp_drive(store, call)[0])
        }
        a = create.call("")["id"].as_i64
        b = create.call("")["id"].as_i64
        first = create.call(%(,"position":0))
        first["tui_index"].as_i64.should eq(1)
        first["position"].as_i64.should eq(0)
        create.call(%(,"position":-5))["tui_index"].as_i64.should eq(1)
        last = create.call(%(,"position":1000))
        last["tui_index"].as_i64.should eq(5)
        last["position"].as_i64.should eq(4)
        store.repeaters_mcp.map(&.id)[2, 2].should eq([a, b])
      end
    end

    it "refuses a target that can never be sent, on create and on update" do
      with_store do |store|
        req = %("request":"GET / HTTP/1.1\\r\\nHost: x\\r\\n\\r\\n")
        bad = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"target":"ftp://x",#{req}}}})
        resp = mcp_drive(store, bad)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain(%(unsupported target scheme "ftp"))
        store.repeaters_mcp.should be_empty

        ok = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_repeater","arguments":{"target":"wss://x",#{req}}}})
        id = mcp_tool_payload(mcp_drive(store, ok)[0])["id"].as_i64
        upd = %({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"update_repeater","arguments":{"id":#{id},"target":"ftp://x"}}})
        mcp_drive(store, upd)[0]["result"]["isError"].as_bool.should be_true
        store.get_repeater(id).not_nil!.target.should eq("wss://x")
      end
    end

    it "creates a new repeater from a flow_id" do
      with_store do |store|
        flow_id = mcp_seed_flow(store, "ex.test", "GET", "/flow-endpoint", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"flow_id":#{flow_id}}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["target"].as_s.should eq("https://ex.test")
        payload["summary"].as_s.should eq("GET /flow-endpoint")
      end
    end

    # A fronted / vhost-routed capture (SNI != Host) keeps its SNI in the saved session, as
    # `send_request{flow_id}` already presents it; a caller's own `target` does not inherit it.
    it "seeds the captured SNI from a flow_id when it differs from the host" do
      with_store do |store|
        flow_id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "origin.test", port: 443,
          method: "GET", target: "/x", http_version: "HTTP/1.1",
          head: "GET /x HTTP/1.1\r\nHost: origin.test\r\n\r\n".to_slice,
          sni: "front.test", source: Gori::FlowSource::Kind::Proxy))
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"flow_id":#{flow_id}}}})
        id = mcp_tool_payload(mcp_drive(store, call)[0])["id"].as_i64
        store.get_repeater(id).not_nil!.sni.should eq("front.test")
        own = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"create_repeater","arguments":{"flow_id":#{flow_id},"target":"https://other.test"}}})
        id = mcp_tool_payload(mcp_drive(store, own)[0])["id"].as_i64
        store.get_repeater(id).not_nil!.sni.should be_nil
      end
    end

    # `sni:""` names nothing — a client filling every declared property sends it. Stored as ""
    # it split race/timing groups from identically-dialling sessions.
    it "reads an empty sni as unset on create" do
      with_store do |store|
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"target":"http://127.0.0.1:9","request":"GET / HTTP/1.1\\r\\nHost: 127.0.0.1:9\\r\\n\\r\\n","sni":""}}})
        id = mcp_tool_payload(mcp_drive(store, call)[0])["id"].as_i64
        store.get_repeater(id).not_nil!.sni.should be_nil
      end
    end

    it "creates a new repeater from a issue_id" do
      with_store do |store|
        flow_id = mcp_seed_flow(store, "ex.test", "POST", "/submit", 200)
        store.insert_issue("Vuln Title", Gori::Store::Severity::High, "ex.test", flow_id)
        store.flush
        issue_id = store.issues.first.id

        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create_repeater","arguments":{"issue_id":#{issue_id}}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["target"].as_s.should eq("https://ex.test")
        payload["summary"].as_s.should eq("POST /submit")
        links = store.list_links(Gori::Store::LinkOwnerKind::Issue, issue_id)
        links.any? { |link| link.ref_kind.repeater? && link.ref_id == payload["id"].as_i64 }.should be_true
      end
    end
  end

  describe "get_repeater_context" do
    it "lists persisted repeater sessions with last response status" do
      with_store do |store|
        store.insert_repeater("https://ex.test", "GET /x HTTP/1.1\nHost: ex.test\n\n".to_slice, false, true, nil, 0)
        id = store.repeaters_meta.last.id
        store.update_repeater_response(id, "HTTP/1.1 400 Bad\r\n\r\n".to_slice, "nope".to_slice, nil, 99_i64, request_sha256: nil)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["sessions"].as_a.size.should eq(1)
        sess = payload["sessions"][0]
        sess["db_id"].as_i64.should eq(id)
        sess["last_status"].as_i64.should eq(400)
        sess["summary"].as_s.should eq("GET /x") # what create_repeater returns for it (#1561)
        sess.as_h.has_key?("request").should be_false
        sess.as_h.has_key?("last_response_head").should be_false
        payload["content_included"].as_bool.should be_false

        with_content = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"id":#{id},"include_content":true}}})
        detailed = mcp_tool_payload(mcp_drive(store, with_content)[0])
        detailed["sessions"].as_a.size.should eq(1)
        detailed["sessions"][0]["request"].as_s.should contain("GET /x")
        detailed["sessions"][0]["last_response_head"].as_s.should contain("400 Bad")
      end
    end

    it "base64-encodes a binary WebSocket frame (keeps the JSON-RPC stream valid UTF-8)" do
      with_store do |store|
        store.insert_repeater("wss://ex.test/ws",
          "GET /ws HTTP/1.1\r\nHost: ex.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".to_slice, false, true, nil, 0)
        id = store.repeaters_meta.last.id
        store.insert_ws_message(0_i64, "out", 1, "ping".to_slice, repeater_id: id)        # text frame
        store.insert_ws_message(0_i64, "in", 2, Bytes[0x00, 0xff, 0x80], repeater_id: id) # binary (invalid UTF-8)
        store.flush
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"include_content":true}}})
        msgs = mcp_tool_payload(mcp_drive(store, call)[0])["sessions"][0]["ws_messages"].as_a
        text = msgs.find { |m| m["opcode"].as_i == 1 }.not_nil!
        text["payload"].as_s.should eq("ping")
        bin = msgs.find { |m| m["opcode"].as_i == 2 }.not_nil!
        bin["binary"].as_bool.should be_true
        bin["payload_base64"].as_s.should eq(Base64.strict_encode(Bytes[0x00, 0xff, 0x80]))
        bin.as_h.has_key?("payload").should be_false # raw bytes never emitted as a string
      end
    end

    it "includes the live TUI repeater snapshot when ui_state carries it" do
      with_store do |store|
        ui = JSON.build do |j|
          j.object do
            j.field "active_tab", "repeater"
            j.field "focus_pane", "body"
            j.field "subtab", 0
            j.field "repeater" do
              j.object do
                j.field "count", 1
                j.field "active_subtab", 0
                j.field "active" do
                  j.object do
                    j.field "subtab", 0
                    j.field "db_id", 7
                    j.field "target", "https://ex.test"
                    j.field "http2", true
                    j.field "request", "GET /gw HTTP/2"
                  end
                end
              end
            end
          end
        end
        store.set_setting(Gori::Store::UI_STATE_KEY, ui)
        metadata = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{}}})
        metadata_payload = mcp_tool_payload(mcp_drive(store, metadata, project_name: "demo", project_slug: "demo")[0])
        metadata_payload.as_h.has_key?("tui_repeater").should be_false
        metadata_payload["tui_repeater_available"].as_bool.should be_true

        call = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"include_content":true}}})
        payload = mcp_tool_payload(mcp_drive(store, call, project_name: "demo", project_slug: "demo")[0])
        payload["tui_on_repeater_tab"].as_bool.should be_true
        payload["tui_repeater"]["active"]["http2"].as_bool.should be_true
        payload["project_slug"].as_s.should eq("demo")
      end
    end

    it "redacts sensitive headers in the nested tui_repeater snapshot unless include_sensitive" do
      with_store do |store|
        req = "GET / HTTP/1.1\r\nHost: ex.test\r\nAuthorization: Bearer s3cr3t\r\nCookie: sid=abc\r\n\r\n"
        ui = JSON.build do |j|
          j.object do
            j.field "active_tab", "repeater"
            j.field "repeater" do
              j.object do
                j.field "count", 1
                j.field "active" do
                  j.object do
                    j.field "http2", false
                    j.field "request", req # NESTED under "active" — the real TUI shape
                  end
                end
              end
            end
          end
        end
        store.set_setting(Gori::Store::UI_STATE_KEY, ui)

        # Default (include_sensitive:false): the nested request's credential values must be redacted.
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"include_content":true}}})
        redacted = mcp_tool_payload(mcp_drive(store, call, project_name: "demo", project_slug: "demo")[0])
        text = redacted["tui_repeater"]["active"]["request"].as_s
        text.should_not contain("s3cr3t")
        text.should_not contain("sid=abc")
        text.should contain("[REDACTED]")
        redacted["sensitive_headers_redacted"].as_bool.should be_true
        redacted["sensitive_headers_note"].as_s.should contain("HEADS only")

        # include_sensitive:true passes the raw request through (matches the sessions[] policy).
        call2 = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_repeater_context","arguments":{"include_content":true,"include_sensitive":true}}})
        raw = mcp_tool_payload(mcp_drive(store, call2, project_name: "demo", project_slug: "demo")[0])
        raw["tui_repeater"]["active"]["request"].as_s.should contain("s3cr3t")
        raw.as_h.has_key?("sensitive_headers_redacted").should be_false
      end
    end
  end

  describe "compare_flows" do
    it "diffs two flows' response bodies line by line" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "line1\nline2\nline3".to_slice)
        b = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "line1\nCHANGED\nline3".to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b}}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["pane"].as_s.should eq("response")
        payload["identical"].as_bool.should be_false
        payload["changed_lines"].as_i.should be > 0
        kinds = payload["diff"].as_a.map(&.["kind"].as_s)
        kinds.should contain("add")
        kinds.should contain("del")
      end
    end

    it "reports identical:true and zero changed_lines for identical flows" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "same".to_slice)
        b = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "same".to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b}}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["identical"].as_bool.should be_true
        payload["changed_lines"].as_i.should eq(0)
      end
    end

    it "diffs the request pane when pane:request" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200)
        b = mcp_seed_flow(store, "a.test", "POST", "/y", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"pane":"request"}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["pane"].as_s.should eq("request")
        payload["identical"].as_bool.should be_false
      end
    end

    it "redacts auth headers in the request-pane diff, reveals them with include_sensitive" do
      with_store do |store|
        a = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "a.test", port: 443,
          method: "GET", target: "/x", http_version: "HTTP/1.1",
          head: "GET /x HTTP/1.1\r\nHost: a.test\r\nAuthorization: Bearer topsecret\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))
        b = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 2_i64, scheme: "https", host: "a.test", port: 443,
          method: "GET", target: "/y", http_version: "HTTP/1.1",
          head: "GET /y HTTP/1.1\r\nHost: a.test\r\nAuthorization: Bearer topsecret\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Proxy))

        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"pane":"request"}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        texts = payload["diff"].as_a.map(&.["text"].as_s)
        texts.any?(&.includes?("Authorization: [REDACTED]")).should be_true
        texts.any?(&.includes?("topsecret")).should be_false

        sensitive_call = %({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"pane":"request","include_sensitive":true}}})
        sensitive_payload = mcp_tool_payload(mcp_drive(store, sensitive_call)[0])
        sensitive_texts = sensitive_payload["diff"].as_a.map(&.["text"].as_s)
        sensitive_texts.any?(&.includes?("Bearer topsecret")).should be_true
      end
    end

    it "changes_only omits unchanged (same) lines from the diff" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "line1\nline2\nline3".to_slice)
        b = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: "line1\nCHANGED\nline3".to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"changes_only":true}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["diff"].as_a.map(&.["kind"].as_s).should_not contain("same")
      end
    end

    # `changes_only` answers "what changed" but erases WHERE: a body of 40 identical lines
    # with one edit comes back as two lines with no position. `context` keeps the change in
    # place and states how much it skipped, so an agent can quote a real region.
    it "context folds unchanged runs into counted markers instead of dropping them" do
      with_store do |store|
        body = ->(mid : String) { (1..40).map { |i| i == 20 ? mid : "line#{i}" }.join("\n") }
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: body.call("BEFORE").to_slice)
        b = mcp_seed_flow(store, "a.test", "GET", "/x", 200, resp_body: body.call("AFTER").to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"context":3}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        rows = payload["diff"].as_a
        folds = rows.select { |r| r["kind"].as_s == "fold" }
        folds.size.should be > 0
        folds.each(&.["hidden"].as_i.should(be > 1))
        texts = rows.compact_map { |r| r["text"]?.try(&.as_s) }
        texts.any?(&.includes?("BEFORE")).should be_true
        texts.any?(&.includes?("line19")).should be_true # context kept
        texts.any?(&.includes?("line5")).should be_false # …and the distance folded away
        rows.size.should be < 40
      end
    end

    it "refuses context together with changes_only rather than silently picking one" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200)
        b = mcp_seed_flow(store, "a.test", "GET", "/y", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b},"context":3,"changes_only":true}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("INVALID_ARGUMENT")
      end
    end

    # The first answer to most comparisons is not in the body: a status flip, a size shift.
    it "reports each side's status/size/time and the A→B delta" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/admin", 403, resp_body: "no".to_slice)
        b = mcp_seed_flow(store, "a.test", "GET", "/admin", 200, resp_body: "yes ok".to_slice)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":#{b}}}})
        payload = mcp_tool_payload(mcp_drive(store, call)[0])
        payload["meta"]["a"]["status"].as_i.should eq(403)
        payload["meta"]["b"]["status"].as_i.should eq(200)
        payload["meta"]["delta"].as_s.should contain("403 → 200")
      end
    end

    it "returns NOT_FOUND for a missing flow id" do
      with_store do |store|
        a = mcp_seed_flow(store, "a.test", "GET", "/x", 200)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"compare_flows","arguments":{"flow_id_a":#{a},"flow_id_b":999999}}})
        resp = mcp_drive(store, call)[0]["result"]
        resp["isError"].as_bool.should be_true
        resp["structuredContent"]["error_code"].as_s.should eq("NOT_FOUND")
      end
    end
  end
end

describe "MCP repeater tags" do
  it "sets and clears tags through update_repeater, and lists them back" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      tools = tools_for(store)

      mcp_ok_json(tools, "update_repeater", %({"id":#{id},"tags":"auth prod"}))
      # repeaters_mcp is the loader every listing surface reads — it must SELECT tags,
      # or a stored tag reads back as nil everywhere but the TUI.
      store.repeaters_mcp.first.tags.should eq("auth prod")

      mcp_ok_json(tools, "update_repeater", %({"id":#{id},"tags":""}))
      store.repeaters_mcp.first.tags.should be_nil
    end
  end
end

describe "MCP repeater name" do
  it "lists an unnamed session's name as create_repeater replied it" do
    with_store do |store|
      tools = tools_for(store)
      created = mcp_ok_json(tools, "create_repeater",
        %({"target":"https://acme.test","request":"GET / HTTP/1.1\\r\\nHost: acme.test\\r\\n\\r\\n","name":""}))
      store.get_repeater(created["id"].as_i64).not_nil!.name.should be_nil
      row = mcp_ok_json(tools, "get_repeater_context", %({"id":#{created["id"]}}))["sessions"].as_a.first
      row["name"].should eq(created["name"])
      row["name"].as_s.should eq("")
    end
  end
end

describe "MCP minimize_repeater" do
  it "refuses a WebSocket session, an unknown id, and a bad scheme" do
    with_store do |store|
      ws = store.insert_repeater("https://acme.test/",
        "GET /ws HTTP/1.1\r\nHost: acme.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".to_slice,
        false, true, nil, 0)
      bad = store.insert_repeater("ftp://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 1)
      tools = tools_for(store)

      tools.call("minimize_repeater", JSON.parse(%({"repeater_id":9999}))).is_error.should be_true
      tools.call("minimize_repeater", JSON.parse(%({"repeater_id":#{ws}}))).is_error.should be_true
      tools.call("minimize_repeater", JSON.parse(%({"repeater_id":#{bad}}))).is_error.should be_true
    end
  end

  it "refuses an out-of-scope target before sending anything" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "other.test")
      tools = tools_for(store)

      r = tools.call("minimize_repeater", JSON.parse(%({"repeater_id":#{id}})))
      r.is_error.should be_true
      r.text.should contain("scope")
      # The decision the gate made, as send_request reports it: a configured scope that does
      # not cover the host is out_of_scope, not "unscoped".
      r.details.not_nil!["scope_decision"].as_s.should eq("out_of_scope")
    end
  end

  it "reports an unconfigured scope's refusal as unscoped" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      r = tools_for(store).call("minimize_repeater", JSON.parse(%({"repeater_id":#{id}})))
      r.error_code.should eq("SCOPE_BLOCKED")
      r.details.not_nil!["scope_decision"].as_s.should eq("unscoped")
    end
  end

  # Every candidate goes through Fuzz::Sender, which honours excludes: the pre-check must too,
  # or the run is refused send by send and reported as an aborted minimize.
  it "refuses an excluded target up front even under allow_unscoped" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "host", "acme.test")
      r = tools_for(store).call("minimize_repeater", JSON.parse(%({"repeater_id":#{id},"allow_unscoped":true})))
      r.error_code.should eq("SCOPE_BLOCKED")
      r.details.not_nil!["scope_decision"].as_s.should eq("exclude")
    end
  end

  it "refuses a sandbox-blocked target even under allow_unscoped" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "other.test")
      scope.enable_sandbox
      tools = tools_for(store)

      # allow_unscoped bypasses the include gate but NEVER the sandbox — same two-layer
      # model the other active tools use.
      r = tools.call("minimize_repeater", JSON.parse(%({"repeater_id":#{id},"allow_unscoped":true})))
      r.is_error.should be_true
      r.text.should contain("sandbox")
    end
  end

  # apply:true on a capture-seeded session writes bytes that no longer equal the flow, so the
  # session became a draft without a word; update_repeater says so, and so must this.
  it "notes that an applied minimize left the session's flow link without its bytes" do
    origin = TCPServer.new("127.0.0.1", 0)
    port = origin.local_address.port
    spawn do
      while conn = origin.accept?
        spawn_with(conn) do |c|
          while Gori::Proxy::Codec::Http1.read_head(c)
            c << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
            c.flush
          end
        rescue
        ensure
          c.close rescue nil
        end
      end
    rescue
    end
    begin
      with_store do |store|
        head = "GET /m?a=1 HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nX-Noise: 1\r\n\r\n"
        fid = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: port,
          method: "GET", target: "/m?a=1", http_version: "HTTP/1.1",
          head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        id = store.insert_repeater("http://127.0.0.1:#{port}", head.to_slice, false, false, fid, 0)
        Gori::Scope.load(store).add("include", "host", "127.0.0.1")
        payload = mcp_ok_json(tools_for(store), "minimize_repeater", %({"repeater_id":#{id},"apply":true}))
        payload["applied"].as_bool.should be_true
        payload["flow_id"].as_i64.should eq(fid)
        payload["derived_from_flow_note"].as_s.should contain("no longer holds that flow's bytes")

        # The session's credential was the one thing this tool printed that every other read masks.
        kept = store.insert_repeater("http://127.0.0.1:#{port}",
          "GET /m HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nCookie: sid=LIVE\r\n\r\n".to_slice, false, false, nil, 0)
        {false => "[REDACTED]", true => "sid=LIVE"}.each do |shown, value|
          run = mcp_ok_json(tools_for(store), "minimize_repeater", %({"repeater_id":#{kept},"include_sensitive":#{shown}}))
          text = run["minimized_request"].as_s
          text.should contain(value) if text.includes?("Cookie")
          text.should_not contain("sid=LIVE") unless shown
        end
      end
    ensure
      origin.close
    end
  end

  it "is refused under --read-only (it sends real requests)" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/", "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        false, true, nil, 0)
      ro = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      ro.call("minimize_repeater", JSON.parse(%({"repeater_id":#{id}}))).is_error.should be_true
    end
  end
end

describe "code-review follow-ups" do
  it "refuses to minimize a repeater whose saved request holds §fuzz§ markers" do
    with_store do |store|
      id = store.insert_repeater("https://acme.test/",
        "GET /a?id=§1§ HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, false, true, nil, 0)
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      tools = tools_for(store)

      # A marked-up template is not a request: minimizing it would send real requests full of
      # literal § bytes, and apply:true would overwrite the user's template with the result.
      r = tools.call("minimize_repeater", JSON.parse(%({"repeater_id":#{id}})))
      r.is_error.should be_true
      r.text.should contain("marker")
      # Untouched.
      String.new(store.get_repeater(id).not_nil!.request).should contain("§1§")
    end
  end

  it "flags a sitemap tag whose path matches no captured endpoint" do
    with_store do |store|
      mcp_seed_flow(store, "/api/users")
      tools = tools_for(store)

      hit = mcp_ok_json(tools, "set_sitemap_tag", %({"host":"acme.test","path":"/api/users","tag":"ok"}))
      hit["matches_endpoint"].as_bool.should be_true
      hit.as_h.has_key?("warning").should be_false

      # Sitemap.add drops a trailing slash, so this tag must share /api/users' node key.
      slash = mcp_ok_json(tools, "set_sitemap_tag", %({"host":"acme.test","path":"/api/users/","tag":"slash"}))
      slash["matches_endpoint"].as_bool.should be_true
      slash.as_h.has_key?("warning").should be_false
    end
  end
end

describe "MCP update_repeater" do
  it "masks a secret in the summary it hands back" do
    with_store do |store|
      Gori::Env.save_project(store, [{"TOKEN", "s3cr3t-value"}])
      tools = tools_for(store)
      created = mcp_ok_json(tools, "create_repeater",
        %({"target":"https://acme.test","request":"GET / HTTP/1.1\\r\\nHost: acme.test\\r\\n\\r\\n"}))

      updated = mcp_ok_json(tools, "update_repeater",
        %({"id":#{created["id"]},"request":"GET /a?token=s3cr3t-value HTTP/1.1\\r\\nHost: acme.test\\r\\n\\r\\n"}))
      updated["summary"].as_s.should_not contain "s3cr3t-value"
      updated["summary"].as_s.should contain "$TOKEN"
    end
  end

  it "masks an env value holding a space before cutting the summary at the target" do
    with_store do |store|
      Gori::Env.save_project(store, [{"COOKIE", "sess=abc123secret; csrf=zz"}])
      created = mcp_ok_json(tools_for(store), "create_repeater",
        %({"target":"https://acme.test","request":"GET /x?c=sess=abc123secret; csrf=zz HTTP/1.1\\r\\nHost: acme.test\\r\\n\\r\\n"}))
      created["summary"].as_s.should eq("GET /x?c=$COOKIE")
    end
  end

  # #1774: create stored `http://$BASE/x` with BASE unset, then update refused the same target
  # once BASE held a placeholder. Both store the template; the send judges the value.
  it "stores a templated target whatever the var holds now, as create does" do
    with_store_env do |store|
      tools = tools_for(store)
      req = %("request":"GET /x HTTP/1.1\\r\\nHost: h\\r\\n\\r\\n")
      created = mcp_ok_json(tools, "create_repeater", %({"target":"http://$BASE/x",#{req}}))

      Gori::Env.save_project(store, [{"BASE", "set me to host:port"}])
      tools = tools_for(store)
      mcp_ok_json(tools, "update_repeater", %({"id":#{created["id"]},"target":"http://$BASE/y"}))
      store.get_repeater(created["id"].as_i64).not_nil!.target.should eq("http://$BASE/y")
      mcp_ok_json(tools, "create_repeater", %({"target":"http://$BASE/x",#{req}}))

      # The value is still checked, at the send.
      sent = tools.call("send_request", JSON.parse(%({"repeater_id":#{created["id"]}})))
      sent.is_error.should be_true
      sent.text.should contain("could not")
    end
  end

  it "caps a long summary at 80 characters with an ellipsis" do
    with_store do |store|
      created = mcp_ok_json(tools_for(store), "create_repeater",
        %({"target":"https://acme.test","request":"GET /#{"a" * 100} HTTP/1.1\\r\\nHost: acme.test\\r\\n\\r\\n"}))
      created["summary"].as_s.size.should eq(80)
      created["summary"].as_s.should end_with("…")
    end
  end

  it "masks a secret in get_repeater_context's session summary" do
    with_store do |store|
      Gori::Env.save_project(store, [{"TOKEN", "s3cr3t-value"}])
      store.insert_repeater("https://acme.test", "GET /a?token=s3cr3t-value HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, false, true, nil, 0)
      sess = mcp_ok_json(tools_for(store), "get_repeater_context", "{}")["sessions"][0]
      sess["summary"].as_s.should eq("GET /a?token=$TOKEN")
    end
  end
end

# #1244 — `create_repeater{curl}`: the importer every surface shares builds the request, and the
# command answers target and http2 unless the caller did.
describe "MCP create_repeater from a curl command" do
  it "stores the request curl describes, with its origin as the target" do
    with_store do |store|
      tools = tools_for(store)
      created = mcp_ok_json(tools, "create_repeater",
        {curl: "curl 'https://api.test:8443/v1/items?x=1' -H 'X-A: 1' -b 'sid=2' -d 'q=1' -k"}.to_json)
      rec = store.repeaters_mcp.find! { |r| r.id == created["id"].as_i64 }
      rec.target.should eq("https://api.test:8443")
      String.new(rec.request).should eq(
        "POST /v1/items?x=1 HTTP/1.1\r\nHost: api.test:8443\r\nX-A: 1\r\nCookie: sid=2\r\n" \
        "Content-Length: 3\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nq=1")
      rec.http2?.should be_false
      created["curl_notes"].as_a.map(&.as_s).join.should contain("-k")
    end
  end

  it "takes http2 from --http2 unless the caller says otherwise, and keeps an explicit target" do
    with_store do |store|
      tools = tools_for(store)
      a = mcp_ok_json(tools, "create_repeater", {curl: "curl --http2 https://api.test/p"}.to_json)
      store.repeaters_mcp.find! { |r| r.id == a["id"].as_i64 }.http2?.should be_true
      b = mcp_ok_json(tools, "create_repeater",
        {curl: "curl --http2 https://api.test/p", http2: false, target: "https://10.0.0.5"}.to_json)
      rec = store.repeaters_mcp.find! { |r| r.id == b["id"].as_i64 }
      rec.http2?.should be_false
      rec.target.should eq("https://10.0.0.5")
    end
  end

  it "refuses curl beside request, and a command it cannot use, creating nothing" do
    with_store do |store|
      tools = tools_for(store)
      r = tools.call("create_repeater", JSON.parse({curl: "curl https://a.test/", request: "GET / HTTP/1.1\r\n\r\n", target: "https://a.test"}.to_json))
      r.is_error.should be_true
      r.text.should contain("not both")
      r = tools.call("create_repeater", JSON.parse({curl: "curl https://a.test/1 https://a.test/2"}.to_json))
      r.is_error.should be_true
      r.text.should contain("2 requests")
      store.repeaters_mcp.should be_empty
    end
  end
end

private EDIT_REQ = "POST /v1/me?a=1 HTTP/1.1\r\nHost: h.test\r\nCookie: sid=LIVE\r\nx-Odd:  kept\r\n" \
                   "Content-Type: text/plain\r\nContent-Length: 2\r\n\r\nhi"

private def stored_request(store, id : Int64) : String
  String.new(store.get_repeater(id).not_nil!.request)
end

# The only edit was the whole request, and an agent wrote back the one it had read: masked.
describe "MCP update_repeater partial edits" do
  it "changes the named parts and leaves every other byte" do
    with_store do |store|
      id = store.insert_repeater("https://h.test", EDIT_REQ.to_slice, false, true, nil, 0)
      mcp_ok_json(tools_for(store), "update_repeater",
        %({"id":#{id},"method":"put","path":"/v1/you?u=$ENV.ID","headers":{"X-New":"1"},"remove_headers":["content-type"],"body":"hello"}))
      stored_request(store, id).should eq("PUT /v1/you?u=$ENV.ID HTTP/1.1\r\nHost: h.test\r\nCookie: sid=LIVE\r\n" \
                                          "x-Odd:  kept\r\nContent-Length: 5\r\nX-New: 1\r\n\r\nhello")
    end
  end

  it "keeps a pinned Content-Length when auto_content_length is off" do
    with_store do |store|
      id = store.insert_repeater("https://h.test", EDIT_REQ.to_slice, false, false, nil, 0)
      mcp_ok_json(tools_for(store), "update_repeater", %({"id":#{id},"body":"hello"}))
      stored_request(store, id).should eq(EDIT_REQ.sub("\r\n\r\nhi", "\r\n\r\nhello"))
    end
  end

  it "ends an unterminated head before the body it is given" do
    with_store do |store|
      {"POST /a HTTP/1.1\r\nHost: h.test", "POST /a HTTP/1.1\r\nHost: h.test\r\n"}.each do |head|
        id = store.insert_repeater("https://h.test", head.to_slice, false, false, nil, 0)
        mcp_ok_json(tools_for(store), "update_repeater", %({"id":#{id},"body":"a=1"}))
        stored_request(store, id).should eq("POST /a HTTP/1.1\r\nHost: h.test\r\n\r\na=1")
      end
      bare = store.insert_repeater("https://h.test", "POST /a HTTP/1.1\nHost: h.test\n\nold".to_slice, false, false, nil, 0)
      mcp_ok_json(tools_for(store), "update_repeater", %({"id":#{bare},"body":"a=1"}))
      stored_request(store, bare).should eq("POST /a HTTP/1.1\nHost: h.test\n\na=1")
    end
  end

  it "refuses an edit it cannot place, and saves nothing" do
    with_store do |store|
      tools = tools_for(store)
      id = store.insert_repeater("https://h.test", EDIT_REQ.to_slice, false, true, nil, 0)
      group = store.insert_repeater("https://h.test", "#{EDIT_REQ}\r\n%%%\r\n#{EDIT_REQ}".to_slice, false, true, nil, 1)
      [
        { %({"id":#{id},"path":"/x","request":"GET / HTTP/1.1\\r\\n\\r\\n"}), "request" },
        { %({"id":#{id},"path":"/a b"}), "path" },
        { %({"id":#{group},"path":"/x"}), "id" },
        { %({"id":#{id},"body":""}), "body" },
      ].each do |args, field|
        r = tools.call("update_repeater", JSON.parse(args))
        r.error_code.should eq("INVALID_ARGUMENT")
        r.text.should contain("Nothing was saved")
        r.details.try(&.["field"]?).try(&.as_s).should eq(field) if r.details
      end
      stored_request(store, id).should eq(EDIT_REQ)
    end
  end
end

describe "MCP repeater writes that carry gori's mask" do
  it "refuses to replace a stored credential with [REDACTED]" do
    with_store do |store|
      tools = tools_for(store)
      id = store.insert_repeater("https://h.test", EDIT_REQ.to_slice, false, true, nil, 0)
      masked = EDIT_REQ.sub("sid=LIVE", "[REDACTED]").sub("/v1/me", "/v1/you")
      r = tools.call("update_repeater", JSON.parse({"id" => id, "request" => masked}.to_json))
      r.error_code.should eq("INVALID_ARGUMENT")
      r.text.should contain("cookie would be saved as the text [REDACTED]")
      stored_request(store, id).should eq(EDIT_REQ)
      # On purpose is still possible: exact bytes are the caller's.
      mcp_ok_json(tools, "update_repeater", {"id" => id, "request_base64" => Base64.strict_encode(masked)}.to_json)["redacted_value_warning"]
        .as_s.should contain("cookie holds the text [REDACTED]")
      stored_request(store, id).should eq(masked)
      # The row holds no real value now, so there is nothing left to protect.
      tools.call("update_repeater", JSON.parse({"id" => id, "request" => masked + "!"}.to_json)).is_error.should be_false
    end
  end

  it "refuses the tagged mask a read now shows" do
    with_store do |store|
      before = Gori::Redact.salt
      Gori::Redact.salt = "spec-salt"
      begin
        tools = tools_for(store)
        id = store.insert_repeater("https://h.test", EDIT_REQ.to_slice, false, true, nil, 0)
        shown = mcp_ok_json(tools, "get_repeater_context", %({"id":#{id},"include_content":true}))["sessions"][0]["request"].as_s
        shown.should match(/Cookie: \[REDACTED:[0-9a-f]{8}\]/)
        r = tools.call("update_repeater", JSON.parse({"id" => id, "request" => shown.sub("/v1/me", "/v1/you")}.to_json))
        r.error_code.should eq("INVALID_ARGUMENT")
        stored_request(store, id).should eq(EDIT_REQ)
      ensure
        Gori::Redact.salt = before
      end
    end
  end

  it "leaves a mask the session already held out of an edit that does not touch it" do
    with_store do |store|
      tools = tools_for(store)
      both = "GET / HTTP/1.1\r\nHost: h\r\nCookie: [REDACTED]\r\nCookie: theme=dark\r\n\r\n"
      id = store.insert_repeater("https://h.test", both.to_slice, false, true, nil, 0)
      mcp_ok_json(tools, "update_repeater", %({"id":#{id},"name":"renamed"}))
      mcp_ok_json(tools, "update_repeater", %({"id":#{id},"path":"/x"}))
      stored_request(store, id).should eq(both.sub("GET / ", "GET /x "))
      # …and the real line is still protected.
      tools.call("update_repeater", JSON.parse({"id" => id, "request" => both.sub("theme=dark", "[REDACTED]")}.to_json))
        .error_code.should eq("INVALID_ARGUMENT")
    end
  end

  it "warns on a new session that carries the mask" do
    with_store do |store|
      made = mcp_ok_json(tools_for(store), "create_repeater",
        {"target" => "https://h.test", "request" => EDIT_REQ.sub("sid=LIVE", "[REDACTED]")}.to_json)
      made["redacted_value_warning"].as_s.should contain("not authenticated by it")
      plain = mcp_ok_json(tools_for(store), "create_repeater", {"target" => "https://h.test", "request" => EDIT_REQ}.to_json)
      plain["redacted_value_warning"]?.should be_nil
    end
  end
end
