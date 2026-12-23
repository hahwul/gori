require "../spec_helper"

# A `§v¦exec:…§` marker in a stored Repeater request runs its command when the operator sends the
# tab. An agent may write requests but not arm commands, so `create_repeater` / `update_repeater`
# ask the `exec` gate, as `create_fuzzer` does of a template.
private EXEC_REQUEST  = "GET /?a=§v¦exec:/usr/bin/true§ HTTP/1.1\r\nHost: h\r\n\r\n"
private PLAIN_REQUEST = "GET /?a=v HTTP/1.1\r\nHost: h\r\n\r\n"

private def repeater_args(request : String) : JSON::Any
  JSON.parse({"target" => "http://127.0.0.1:9", "request" => request}.to_json)
end

describe "MCP Repeater exec chains" do
  it "refuses to create one under exec off or ask, and stores nothing" do
    with_store do |store|
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      off.call("create_repeater", repeater_args(EXEC_REQUEST)).error_code.should eq("TOOL_DISABLED")
      ask = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, asked_permissions: Set{"exec"})
      ask.call("create_repeater", repeater_args(EXEC_REQUEST)).error_code.should eq("APPROVAL_PENDING")
      store.repeaters_mcp.should be_empty
      # The gate is about the command: a plain request and an allowed exec are both written.
      off.call("create_repeater", repeater_args(PLAIN_REQUEST)).is_error.should be_false
      tools_for(store).call("create_repeater", repeater_args(EXEC_REQUEST)).is_error.should be_false
      store.repeaters_mcp.size.should eq(2)
    end
  end

  it "refuses to write one into an existing session, but lets a rename through" do
    with_store do |store|
      plain = tools_for(store).call("create_repeater", repeater_args(PLAIN_REQUEST))
      plain_id = JSON.parse(plain.text)["id"].as_i64
      armed = tools_for(store).call("create_repeater", repeater_args(EXEC_REQUEST))
      armed_id = JSON.parse(armed.text)["id"].as_i64
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      off.call("update_repeater", JSON.parse({"id" => plain_id, "request" => EXEC_REQUEST}.to_json))
        .error_code.should eq("TOOL_DISABLED")
      String.new(store.get_repeater(plain_id).not_nil!.request).should eq(PLAIN_REQUEST)
      off.call("update_repeater", JSON.parse({"id" => armed_id, "name" => "renamed"}.to_json)).is_error.should be_false
    end
  end

  it "refuses, per flow, to seed a session whose captured request holds one" do
    with_store do |store|
      seed = ->(path : String) do
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
          method: "GET", target: path, http_version: "HTTP/1.1",
          head: "GET #{path} HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Import))
      end
      armed = seed.call("/?a=§v¦exec:/usr/bin/true§")
      plain = seed.call("/plain")
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      r = off.call("create_repeaters", JSON.parse({"flow_ids" => [armed, plain]}.to_json))
      r.is_error.should be_false
      reply = JSON.parse(r.text)
      reply["created"].as_a.map(&.["flow_id"].as_i64).should eq([plain])
      reply["failed"].as_a.map(&.["flow_id"].as_i64).should eq([armed])
      reply["failed"][0]["reason"].as_s.should contain("runs a local command")
      store.repeaters_mcp.size.should eq(1)
      # Allowed, the capture is seeded as it is.
      JSON.parse(tools_for(store).call("create_repeaters", JSON.parse({"flow_ids" => [armed]}.to_json)).text)["created_count"].should eq(1)
    end
  end

  # The other two doors that store a Repeater session.
  it "refuses one through send_request{save_as_repeater} before sending, and through create_steps{flow_ids}" do
    with_store do |store|
      hits = 0
      server = TCPServer.new("127.0.0.1", 0)
      spawn do
        while conn = server.accept?
          hits += 1
          conn.close
        end
      rescue IO::Error
      end
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      raw = EXEC_REQUEST.sub("Host: h", "Host: 127.0.0.1:#{server.local_address.port}")
      args = {"url" => "http://127.0.0.1:#{server.local_address.port}", "raw" => raw,
              "allow_unscoped" => true, "record_history" => false}
      off.call("send_request", JSON.parse(args.merge({"save_as_repeater" => true}).to_json)).error_code.should eq("TOOL_DISABLED")
      hits.should eq(0)
      # Not saved, the bytes are the agent's own request and go out as they are.
      off.call("send_request", JSON.parse(args.to_json))
      hits.should eq(1)

      flow = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "GET", target: "/?a=§v¦exec:/usr/bin/true§", http_version: "HTTP/1.1",
        head: "GET /?a=§v¦exec:/usr/bin/true§ HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice,
        body: nil, source: Gori::FlowSource::Kind::Import))
      off.call("create_steps", JSON.parse({"name" => "s", "flow_ids" => [flow]}.to_json)).error_code.should eq("TOOL_DISABLED")
      store.repeaters_mcp.should be_empty
      tools_for(store).call("create_steps", JSON.parse({"name" => "s", "flow_ids" => [flow]}.to_json)).is_error.should be_false
    ensure
      server.try(&.close)
    end
  end

  # What is stored, not what was typed, is what a later send reads: a field list is projected to
  # text, and with a session slot active the row holds the wire.
  it "refuses a chain that send_request{save_as_repeater} would store from a field or a slot header" do
    with_store_env do |store|
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      base = {"url" => "http://127.0.0.1:1", "allow_unscoped" => true, "save_as_repeater" => true}
      fields = [[":method", "GET"], [":scheme", "http"], [":authority", "127.0.0.1:1"], [":path", "/"], ["x-a", "§v¦exec:/usr/bin/true§"]]
      off.call("send_request", JSON.parse(base.merge({"h2_fields" => fields}).to_json)).error_code.should eq("TOOL_DISABLED")

      off.call("create_session_slot", JSON.parse(%({"name":"a","set_headers":["X-A: §v¦exec:/usr/bin/true§"]}))).is_error.should be_false
      off.call("set_active_session_slot", JSON.parse(%({"name":"a"}))).is_error.should be_false
      raw = "GET / HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n"
      off.call("send_request", JSON.parse(base.merge({"raw" => raw}).to_json)).error_code.should eq("TOOL_DISABLED")
      store.repeaters_mcp.should be_empty
      store.count.should eq(0)
      # Not saved, nothing is stored for a later send to run.
      off.call("send_request", JSON.parse(base.merge({"raw" => raw, "save_as_repeater" => false}).to_json)).error_code.should_not eq("TOOL_DISABLED")
    end
  end

  it "leaves nothing of a refused save for the next send to report" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
        slot = {"name" => "a", "set_headers" => ["X-A: §v¦exec:/usr/bin/true§", "X-B: $BIND.TOK"]}
        off.call("create_session_slot", JSON.parse(slot.to_json)).is_error.should be_false
        off.call("set_active_session_slot", JSON.parse(%({"name":"a"}))).is_error.should be_false
        args = {"url" => "http://127.0.0.1:1", "allow_unscoped" => true, "raw" => "GET / HTTP/1.1\r\nHost: h\r\n\r\n"}
        off.call("send_request", JSON.parse(args.merge({"save_as_repeater" => true}).to_json)).error_code.should eq("TOOL_DISABLED")
        off.call("set_active_session_slot", JSON.parse(%({"name":""}))).is_error.should be_false
        off.call("send_request", JSON.parse(args.to_json)).text.should_not contain("$BIND.TOK")
      end
    end
  end

  it "reads each request of a %%% group on its own" do
    with_store do |store|
      off = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, denied_permissions: Set{"exec"})
      group = "GET /?a=§ HTTP/1.1\r\nHost: h\r\n\r\n%%%\r\n#{EXEC_REQUEST}"
      off.call("create_repeater", repeater_args(group)).error_code.should eq("TOOL_DISABLED")
      store.repeaters_mcp.should be_empty
    end
  end
end
