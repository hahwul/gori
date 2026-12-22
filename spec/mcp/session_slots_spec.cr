require "../spec_helper"
require "json"
require "../support/sigv4_origin"

# The MCP half of the session-slot surfaces (PR #10): the list CRUD, and `set_active_session_slot`
# — the one tool that changes what every OTHER tool's sends go out as.
#
# Driven through a real `Gori::MCP::Tools` rather than the JSON-RPC server, the same harness
# spec/mcp/wiring_spec.cr uses. Helpers are file-local (Crystal's top-level `private def` is
# file-scoped).

private alias Slot = Gori::SessionSlot

private def call_raw(tools, name, args : String) : {String, Bool}
  r = tools.call(name, JSON.parse(args))
  {r.text, r.is_error}
end

private def call_json(tools, name, args : String) : JSON::Any
  text, err = call_raw(tools, name, args)
  fail "tool #{name} errored: #{text}" if err
  JSON.parse(text)
end

describe "MCP session slots" do
  # #1689: a slot header resolves BIND and GEN only; a write naming an `$ENV` var says so.
  it "warns on a slot write whose header names an $ENV var, and only then" do
    with_store do |store|
      with_env_syntax(Gori::Env::Syntax::Namespaced) do
        t = tools_for(store)
        created = call_json(t, "create_session_slot", %({"name":"envy","set_headers":["X-Tok: $ENV.TOKEN"]}))
        created["warning"].as_s.should contain("$ENV.TOKEN goes out LITERALLY")
        plain = call_json(t, "create_session_slot", %({"name":"plain","set_headers":["X-Gen: $GEN.UUID"]}))
        plain["warning"]?.should be_nil
        updated = call_json(t, "update_session_slot", %({"name":"plain","set_headers":["X-E: $ENV.OTHER"]}))
        updated["warning"].as_s.should contain("$ENV.OTHER")
        call_json(t, "list_session_slots", "{}").to_json.should_not contain("goes out LITERALLY")
      end
    end
  end

  it "creates, lists, updates and deletes, and persists to the project" do
    with_store do |store|
      t = tools_for(store)
      created = call_json(t, "create_session_slot",
        %({"name":"admin","set_headers":[{"name":"Cookie","value":"session=SUPERSECRET"}],"rules":["SESSION"]}))
      created["name"].as_s.should eq("admin")
      # The first slot inherits the baseline — a set judged against nothing is a run with no
      # verdict, and the engine owns that rule for all three surfaces.
      created["baseline"].as_bool.should be_true
      created["set_headers"][0]["value"].as_s.should eq("[REDACTED]")

      call_json(t, "create_session_slot", %({"name":"anonymous","remove_headers":["Cookie","Authorization"]}))
      listed = call_json(t, "list_session_slots", "{}")
      listed["active"].raw.should be_nil
      listed["slots"].as_a.map(&.["name"].as_s).should eq(["admin", "anonymous"])
      listed["slots"][1]["summary"].as_s.should contain("drops Cookie")

      # It reached the settings row the TUI and `gori run session` read.
      Gori::SessionSlots.load(store).slots.map(&.name).should eq(["admin", "anonymous"])

      call_json(t, "update_session_slot", %({"name":"anonymous","new_name":"anon","baseline":true}))
      after = Gori::SessionSlots.load(store).slots
      after.map(&.name).should eq(["admin", "anon"])
      after.select(&.baseline?).map(&.name).should eq(["anon"])
      # An update must not reorder: the list order is the order an authorize run replays in.
      after.first.name.should eq("admin")

      call_json(t, "delete_session_slot", %({"name":"anon"}))
      Gori::SessionSlots.load(store).slots.map(&.name).should eq(["admin"])
    end
  end

  # The baseline moves as a side effect of create/update/delete (`with_one_baseline`); the
  # reply says so, and stays quiet when it did not move (a rename is not a move).
  it "says when a write moved the Authorize baseline, and only then" do
    with_store do |store|
      t = tools_for(store)
      first = call_json(t, "create_session_slot", %({"name":"admin"}))
      first["baseline_slot"].as_s.should eq("admin")
      first["baseline_note"].as_s.should contain(%(baseline is now "admin"))
      call_json(t, "create_session_slot", %({"name":"user"}))["baseline_note"]?.should be_nil
      call_json(t, "update_session_slot", %({"name":"admin","new_name":"root"}))["baseline_note"]?.should be_nil
      took = call_json(t, "update_session_slot", %({"name":"user","baseline":true}))
      took["baseline_slot"].as_s.should eq("user")
      took["baseline_note"].as_s.should contain(%((was "root")))
      gone = call_json(t, "delete_session_slot", %({"name":"user"}))
      gone["baseline_slot"].as_s.should eq("root")
      call_json(t, "delete_session_slot", %({"name":"root"}))["baseline_note"].as_s
        .should contain("no slot holds the Authorize baseline")
    end
  end

  it "shows header values only under include_sensitive" do
    with_store do |store|
      t = tools_for(store)
      call_json(t, "create_session_slot", %({"name":"admin","set_headers":["Cookie: session=SUPERSECRET"]}))
      plain = call_json(t, "list_session_slots", "{}")
      plain.to_json.should_not contain("SUPERSECRET")
      shown = call_json(t, "list_session_slots", %({"include_sensitive":true}))
      shown["slots"][0]["set_headers"][0]["value"].as_s.should eq("session=SUPERSECRET")
    end
  end

  it "keeps a field the caller did not send" do
    with_store do |store|
      t = tools_for(store)
      call_json(t, "create_session_slot",
        %({"name":"admin","set_headers":["Cookie: a=1"],"remove_headers":["X-Debug"],"rules":["SESSION"]}))
      # Rotate ONE cookie. An agent that never read `rules` must not blank them.
      call_json(t, "update_session_slot", %({"name":"admin","set_headers":["Cookie: a=2"]}))
      slot = Gori::SessionSlots.load(store).find("admin").not_nil!
      slot.set_headers.should eq([{"Cookie", "a=2"}])
      slot.remove_headers.should eq(["X-Debug"])
      slot.rules.should eq(["SESSION"])
      # An explicit empty array IS a clear.
      call_json(t, "update_session_slot", %({"name":"admin","rules":[]}))
      Gori::SessionSlots.load(store).find("admin").not_nil!.rules.should be_empty
    end
  end

  # #2298: the same line of env var NAMES on every surface.
  it "creates, keeps, lists, refuses and clears a signer" do
    with_store do |store|
      with_aws_env do
        # The tools re-read the project's table from its store before each call.
        Gori::Env.save_project(store, Gori::Settings.project_env_vars).should be_true
        t = tools_for(store)
        line = "aws-sigv4 access=AWS_KEY secret=AWS_SECRET region=us-east-1"
        created = call_json(t, "create_session_slot", %({"name":"aws","signer":"#{line}"}))
        created["signer"].as_s.should eq(line)
        created["passthrough"].as_bool.should be_false
        created["warning"]?.should be_nil
        # Absent and blank both keep it.
        call_json(t, "update_session_slot", %({"name":"aws","remove_headers":["Cookie"]}))["signer"].as_s.should eq(line)
        call_json(t, "update_session_slot", %({"name":"aws","signer":""}))["signer"].as_s.should eq(line)
        call_json(t, "list_session_slots", "{}")["slots"][0]["signer"].as_s.should eq(line)

        bad = t.call("update_session_slot", JSON.parse(%({"name":"aws","signer":"aws-sigv4 access=A secret=pasted/SECRET+value"})))
        {bad.error_code, bad.text.includes?("pasted")}.should eq({"INVALID_ARGUMENT", false})
        unset = call_json(t, "update_session_slot", %({"name":"aws","signer":"aws-sigv4 access=AWS_KEY secret=NOPE"}))
        unset["warning"].as_s.should contain("$NOPE, which is not set")
        call_json(t, "update_session_slot", %({"name":"aws","signer":"off"}))["signer"].raw.should be_nil
        call_json(t, "create_session_slot", %({"name":"plain"}))["signer"].raw.should be_nil
      end
    end
  end

  it "signs send_request, reports the signature it sent, and codes a refusal as the signer's" do
    origin = SigV4Origin.new
    begin
      with_aws_env([{"AWS_TOKEN", "SESSIONTOKENVALUE"}]) do
        with_store_env do |store|
          Gori::Env.save_project(store, Gori::Settings.project_env_vars).should be_true
          Gori::Env.layer = Gori::Bindings.load(store, Gori::SessionSlots.load(store))
          t = tools_for(store)
          call_json(t, "create_session_slot", %({"name":"aws","signer":"aws-sigv4 access=AWS_KEY secret=AWS_SECRET token=AWS_TOKEN region=us-east-1 service=execute-api"}))
          call_json(t, "set_active_session_slot", %({"name":"aws"}))["overlay"].as_s.should start_with("signs aws-sigv4")
          raw = "GET /x HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
          args = {"raw" => raw, "url" => "http://127.0.0.1:#{origin.port}/x", "allow_unscoped" => true, "record_history" => true}.to_json
          text, failed = call_raw(t, "send_request", args)
          failed.should be_false
          origin.verdicts.should eq(["ok AKIDEXAMPLE us-east-1 execute-api"])
          text.should_not contain("SESSIONTOKENVALUE")
          text.should_not contain(SigV4Origin::KEYS["AKIDEXAMPLE"])
          flow = store.get_flow(JSON.parse(text)["recorded_flow_id"].as_i64).not_nil!
          flow.request_head.should eq(origin.seen[0].head)
          shown, _ = call_raw(t, "get_flow", %({"id":#{flow.row.id}}))
          shown.should contain("X-Amz-Date")
          shown.should_not contain("SESSIONTOKENVALUE")
          shown.should_not contain("Signature=")

          call_json(t, "update_session_slot", %({"name":"aws","signer":"aws-sigv4 access=AWS_KEY secret=NOPE"}))
          refused = t.call("send_request", JSON.parse(args))
          refused.error_code.should eq("SIGNER_REFUSED")
          refused.text.should contain("$NOPE is not set")
          refused.text.should_not contain("andbox")
          origin.connections.should eq(1)
        end
      end
    ensure
      origin.close
    end
  end

  it "refuses a duplicate name deterministically, not as a retryable busy" do
    with_store do |store|
      t = tools_for(store)
      call_json(t, "create_session_slot", %({"name":"admin"}))
      text, err = call_raw(t, "create_session_slot", %({"name":"admin"}))
      err.should be_true
      text.should contain("already exists")
      # An agent that trusts `retryable` would loop forever on a PROJECT_BUSY here (#414).
      text.should_not contain("PROJECT_BUSY")
      # An exact duplicate does not get the case-folding sentence ("reads 'admin' and 'admin'").
      text.should_not contain("case-insensitively")
      text, _ = call_raw(t, "create_session_slot", %({"name":"Admin"}))
      text.should contain("'Admin' (new) and 'admin' (existing)")
    end
  end

  it "warns when 'rules' names no extract rule in the project" do
    with_store do |store|
      store.insert_extract_rule("SESSION", "", Gori::ExtractKind::Cookie, "sid")
      t = tools_for(store)
      created = call_json(t, "create_session_slot", %({"name":"admin","rules":["SESSION","SESSOIN"]}))
      created["warning"].as_s.should contain(%("SESSOIN" is not an extract rule))
      created["warning"].as_s.should_not contain(%("SESSION"))
      call_json(t, "create_session_slot", %({"name":"user","rules":["SESSION"]}))["warning"]?.should be_nil
    end
  end

  it "warns when renaming or deleting an extract rule strands a slot's claim on its name" do
    with_store do |store|
      id = store.insert_extract_rule("SESSION", "", Gori::ExtractKind::Cookie, "sid")
      t = tools_for(store)
      call_json(t, "create_session_slot", %({"name":"admin","rules":["SESSION"]}))
      call_json(t, "update_extract_rule", %({"id":#{id},"selector":"sid2"}))["warning"].raw.should be_nil
      renamed = call_json(t, "update_extract_rule", %({"id":#{id},"name":"SID"}))
      renamed["warning"].as_s.should contain(%(session slot (admin) still claim "SESSION"))
      call_json(t, "delete_extract_rule", %({"id":#{id}}))["warning"].raw.should be_nil # no slot claims "SID"
    end
  end

  it "refuses a set_headers entry that would forge a header boundary" do
    with_store do |store|
      t = tools_for(store)
      text, err = call_raw(t, "create_session_slot",
        %({"name":"evil","set_headers":["Cookie: a\\r\\nX-Admin: true"]}))
      err.should be_true
      text.should contain("CR or LF")
      # Refused, not partially applied.
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  # The other object an agent reaches for is the name->value MAP, and folding it into an
  # empty `": "` pair meant the refusal quoted back an entry the caller never wrote — it
  # could not find `": "` anywhere in its own call. Name the shape instead.
  it "refuses an object entry that is a map, naming the shape it does take" do
    with_store do |store|
      t = tools_for(store)
      text, err = call_raw(t, "create_session_slot",
        %({"name":"mapped","set_headers":[{"Cookie":"a=1"}]}))
      err.should be_true
      text.should contain(%({"Cookie":"a=1"}))
      text.should contain(%("name"))
      Gori::SessionSlots.load(store).slots.should be_empty

      # An EMPTY name folds to the same `": value"`, so it is the same refusal, not a header
      # with no name — `.strip` alone left this one going through.
      empty, err2 = call_raw(t, "create_session_slot",
        %({"name":"blank","set_headers":[{"name":"  ","value":"a=1"}]}))
      err2.should be_true
      empty.should contain("names no header")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  # A missing or null value used to become "", so the slot quietly sent an empty credential.
  it "refuses an object entry with no value, and stores a scalar value as its text" do
    with_store do |store|
      t = tools_for(store)
      [%({"name":"Cookie"}), %({"name":"Cookie","value":null})].each do |entry|
        text, err = call_raw(t, "create_session_slot", %({"name":"t1","set_headers":[#{entry}]}))
        err.should be_true
        text.should contain("no string value")
      end
      Gori::SessionSlots.load(store).slots.should be_empty
      call_json(t, "create_session_slot", %({"name":"t1","set_headers":[{"name":"X-Tenant-Id","value":42}]}))
      Gori::SessionSlots.load(store).slots[0].set_headers.should eq([{"X-Tenant-Id", "42"}])
    end
  end

  it "reports a missing slot as NOT_FOUND rather than creating one" do
    with_store do |store|
      t = tools_for(store)
      _, err = call_raw(t, "update_session_slot", %({"name":"ghost"}))
      err.should be_true
      _, err2 = call_raw(t, "delete_session_slot", %({"name":"ghost"}))
      err2.should be_true
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end
end

describe "MCP set_active_session_slot" do
  it "selects the send context, and the overlay follows on Env.overlay_slot" do
    with_store do |store|
      previous = Gori::Env.layer
      begin
        t = tools_for(store)
        call_json(t, "create_session_slot", %({"name":"admin","set_headers":["X-Who: admin"]}))
        wire = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
        # Nothing active: the same slice back, byte for byte.
        Gori::Env.overlay_slot(wire).to_unsafe.should eq(wire.to_unsafe)

        res = call_json(t, "set_active_session_slot", %({"name":"admin"}))
        res["active"].as_s.should eq("admin")
        res["note"].as_s.should contain("never")
        call_json(t, "list_session_slots", "{}")["active"].as_s.should eq("admin")
        # THE point of the tool: the next send's bytes change.
        String.new(Gori::Env.overlay_slot(wire)).should contain("X-Who: admin")

        # null deactivates, back to as-captured.
        call_json(t, "set_active_session_slot", %({"name":null}))["active"].raw.should be_nil
        Gori::Env.overlay_slot(wire).to_unsafe.should eq(wire.to_unsafe)
      ensure
        Gori::Env.layer = previous
      end
    end
  end

  # `gori run` prints `slot: sending as NAME`; an action reply names the same thing.
  it "names the active slot on an action reply, and nothing with none active" do
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = server.accept?
        Gori::Proxy::Codec::Http1.read_head(conn) rescue nil
        conn << "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" rescue nil
        conn.close rescue nil
      end
    end
    send = %({"url":"http://127.0.0.1:#{server.local_address.port}/","allow_unscoped":true,"record_history":false})
    with_store do |store|
      previous = Gori::Env.layer
      begin
        t = tools_for(store)
        call_json(t, "send_request", send)["session_slot"]?.should be_nil
        call_json(t, "create_session_slot", %({"name":"admin","set_headers":["X-Who: admin"]}))
        call_json(t, "set_active_session_slot", %({"name":"admin"}))
        call_json(t, "send_request", send)["session_slot"].as_s.should eq("admin")
        # A field-native send takes no overlay, so it must not claim the identity.
        fields = %({"url":"http://127.0.0.1:#{server.local_address.port}/","allow_unscoped":true,"record_history":false,) +
                 %("http2":true,"h2_fields":[[":method","GET"],[":path","/"],[":scheme","http"],[":authority","x"]]})
        reply = JSON.parse(t.call("send_request", JSON.parse(fields)).text)
        reply["scope_decision"]?.should_not be_nil # the send reply itself, not an early refusal
        reply["session_slot"]?.should be_nil
      ensure
        Gori::Env.layer = previous
        server.close
      end
    end
  end

  it "refuses an unknown name instead of silently keeping the previous identity" do
    with_store do |store|
      previous = Gori::Env.layer
      begin
        t = tools_for(store)
        call_json(t, "create_session_slot", %({"name":"admin","set_headers":["X-Who: admin"]}))
        call_json(t, "set_active_session_slot", %({"name":"admin"}))
        text, err = call_raw(t, "set_active_session_slot", %({"name":"adm1n"}))
        err.should be_true
        text.should contain("admin") # names what IS there
        call_json(t, "list_session_slots", "{}")["active"].as_s.should eq("admin")
      ensure
        Gori::Env.layer = previous
      end
    end
  end

  it "deactivates when the active slot is deleted, and says so" do
    with_store do |store|
      previous = Gori::Env.layer
      begin
        t = tools_for(store)
        call_json(t, "create_session_slot", %({"name":"admin","set_headers":["X-Who: admin"]}))
        call_json(t, "set_active_session_slot", %({"name":"admin"}))
        call_json(t, "delete_session_slot", %({"name":"admin"}))["active"].raw.should be_nil
        wire = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
        Gori::Env.overlay_slot(wire).to_unsafe.should eq(wire.to_unsafe)
      ensure
        Gori::Env.layer = previous
      end
    end
  end

  it "is declared in tools/list and gated behind allow_actions" do
    with_store do |store|
      writes = {"create_session_slot", "update_session_slot", "delete_session_slot", "set_active_session_slot"}
      listed = JSON.parse(JSON.build { |j| tools_for(store).list(j) }).as_a.map(&.["name"].as_s)
      listed.should contain("list_session_slots")
      writes.each { |n| listed.should contain(n) }

      ro = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false)
      ro_listed = JSON.parse(JSON.build { |j| ro.list(j) }).as_a.map(&.["name"].as_s)
      ro_listed.should contain("list_session_slots")
      writes.each { |n| ro_listed.should_not contain(n) }
    end
  end

  it "records every slot write in the agent action feed" do
    # A slot write changes what later sends carry — an overlay applied to bytes the human
    # never saw — so it belongs in the audit set beside the other in-project side effects.
    {"create_session_slot", "update_session_slot", "delete_session_slot",
     "set_active_session_slot"}.each do |name|
      Gori::MCP::Tools::AGENT_ACTION_TOOLS.should contain(name)
    end
  end
end

# `create_session_slot{flow_id}` — the MCP half of "turn a captured login into a slot". The
# reading is `Gori::SessionFromFlow` (pinned in spec/session_from_flow_spec.cr); what is pinned
# here is that this surface calls it, exposes the same refusal codes, and refuses the one
# ambiguous call shape.
private def seed_login_flow(store, resp_head : String, resp_body : String? = nil,
                            req_head : String = "POST /login HTTP/1.1\r\nHost: h.test\r\n\r\n") : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
    method: "POST", target: "/login", http_version: "HTTP/1.1",
    head: req_head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: resp_head.to_slice, body: resp_body.try(&.to_slice),
    content_type: "application/json"))
  id
end

describe "MCP create_session_slot from a captured flow" do
  it "builds the overlay from the login response and names its sources" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store,
        "HTTP/1.1 200 OK\r\nSet-Cookie: sessionid=SUPERSECRET; Path=/; HttpOnly\r\n\r\n",
        %({"access_token":"TOK"}))
      created = call_json(t, "create_session_slot", %({"name":"admin","flow_id":#{id}}))
      created["name"].as_s.should eq("admin")
      created["set_headers"].as_a.map(&.["name"].as_s).should eq(["Cookie", "Authorization"])
      # Redacted like every other reply on this surface — a slot's whole job is carrying a
      # credential and this text can flow through a hosted LLM.
      created["set_headers"][0]["value"].as_s.should eq("[REDACTED]")
      created["sources"].as_a.size.should eq(2)
      created["sources"].as_a.join(" ").should_not contain("SUPERSECRET")

      # It reached the same settings row every other surface reads, with real values.
      slot = Gori::SessionSlots.load(store).find("admin").not_nil!
      slot.set_headers.to_h["Cookie"].should eq("sessionid=SUPERSECRET")
      slot.set_headers.to_h["Authorization"].should eq("Bearer TOK")
      slot.rules.should be_empty
    end
  end

  it "refuses a flow that is not a login, deterministically and by name" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 200 OK\r\n\r\n", "<html>hi</html>")
      r = t.call("create_session_slot", JSON.parse(%({"name":"admin","flow_id":#{id}})))
      r.is_error.should be_true
      r.error_code.should eq(Gori::SessionFromFlow::NO_CREDENTIAL)
      # Un-retryable: the same flow refuses the same way next time, and an agent that trusts
      # `retryable` would loop on it (the #414 shape).
      r.retryable.should be_false
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "reports an unknown flow as NOT_FOUND" do
    with_store do |store|
      r = tools_for(store).call("create_session_slot", JSON.parse(%({"name":"admin","flow_id":9999})))
      r.is_error.should be_true
      r.error_code.should eq("NOT_FOUND")
    end
  end

  # An agent that sent both had ONE of them in mind; picking either silently is how it sends a
  # credential it did not choose.
  it "refuses flow_id and set_headers together rather than merging them" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 200 OK\r\nSet-Cookie: sessionid=abc\r\n\r\n")
      r = t.call("create_session_slot",
        JSON.parse(%({"name":"admin","flow_id":#{id},"set_headers":["Cookie: mine=1"]})))
      r.is_error.should be_true
      r.field.should eq("set_headers")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  # The integer contract every other MCP argument follows (#724): a value the client SUPPLIED
  # but gori cannot read is refused BY NAME, never fallen back from.
  it "refuses an unreadable flow_id instead of ignoring it" do
    with_store do |store|
      r = tools_for(store).call("create_session_slot", JSON.parse(%({"name":"admin","flow_id":"latest"})))
      r.is_error.should be_true
      r.text.should contain("flow_id")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "declares flow_id in tools/list, with the literal-overlay caveat" do
    with_store do |store|
      listed = JSON.parse(JSON.build { |j| tools_for(store).list(j) }).as_a
      tool = listed.find { |x| x["name"].as_s == "create_session_slot" }.not_nil!
      tool["inputSchema"]["properties"]["flow_id"]?.should_not be_nil
      desc = tool["description"].as_s
      desc.should contain("LITERAL")
      desc.should contain("ROTATES")
      desc.should contain("create_extract_rule")
    end
  end
end

describe "MCP create_session_slot from a captured request" do
  it "copies Authorization, Cookie, and a custom header without echoing values" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 204 No Content\r\n\r\n",
        req_head: "GET /me HTTP/1.1\r\nHost: h.test\r\n" \
                  "Authorization: Bearer REQUESTSECRET\r\nCookie: sid=COOKIESECRET\r\n" \
                  "X-CSRF-Token: CSRFSECRET\r\n\r\n")
      created = call_json(t, "create_session_slot", %({"name":"admin","from_request_flow_id":#{id},"copy_headers":["Authorization","Cookie","X-CSRF-Token"]}))
      created["set_headers"].as_a.map(&.["name"].as_s).should eq([
        "Authorization", "Cookie", "X-CSRF-Token",
      ])
      created["set_headers"].as_a.each(&.["value"].as_s.should(eq("[REDACTED]")))
      created.to_json.should_not contain("REQUESTSECRET")
      created.to_json.should_not contain("COOKIESECRET")
      created.to_json.should_not contain("CSRFSECRET")
      created["sources"].to_json.should_not contain("REQUESTSECRET")

      slot = Gori::SessionSlots.load(store).find("admin").not_nil!
      slot.set_headers.to_h.should eq({
        "Authorization" => "Bearer REQUESTSECRET",
        "Cookie"        => "sid=COOKIESECRET",
        "X-CSRF-Token"  => "CSRFSECRET",
      })
    end
  end

  it "reports an unknown request flow as NOT_FOUND" do
    with_store do |store|
      r = tools_for(store).call("create_session_slot",
        JSON.parse(%({"name":"admin","from_request_flow_id":9999,"copy_headers":["Authorization"]})))
      r.is_error.should be_true
      r.error_code.should eq("NOT_FOUND")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "reports a missing requested header with the refusal code and copy_headers field" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 204 No Content\r\n\r\n",
        req_head: "GET /me HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer REQUESTSECRET\r\n\r\n")
      r = t.call("create_session_slot", JSON.parse(%({"name":"admin","from_request_flow_id":#{id},"copy_headers":["Cookie"]})))
      r.is_error.should be_true
      r.error_code.should eq(Gori::SessionFromFlow::MISSING_HEADER)
      r.field.should eq("copy_headers")
      r.text.should contain("Cookie")
      r.text.should_not contain("REQUESTSECRET")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "refuses a mixed valid and blank selector atomically" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 204 No Content\r\n\r\n",
        req_head: "GET /me HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer REQUESTSECRET\r\n\r\n")
      r = t.call("create_session_slot", JSON.parse(%({"name":"admin","from_request_flow_id":#{id},"copy_headers":["Authorization"," "]})))
      r.is_error.should be_true
      r.error_code.should eq(Gori::SessionFromFlow::INVALID_HEADER_NAME)
      r.field.should eq("copy_headers")
      r.text.should_not contain("REQUESTSECRET")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "requires from_request_flow_id and copy_headers as a pair" do
    with_store do |store|
      t = tools_for(store)
      missing_copy = t.call("create_session_slot",
        JSON.parse(%({"name":"admin","from_request_flow_id":1})))
      missing_copy.is_error.should be_true
      missing_copy.error_code.should eq("INVALID_ARGUMENT")
      missing_copy.field.should eq("copy_headers")

      missing_flow = t.call("create_session_slot",
        JSON.parse(%({"name":"admin","copy_headers":["Authorization"]})))
      missing_flow.is_error.should be_true
      missing_flow.error_code.should eq("INVALID_ARGUMENT")
      missing_flow.field.should eq("from_request_flow_id")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "rejects every request-source and existing-source combination" do
    with_store do |store|
      t = tools_for(store)
      id = seed_login_flow(store, "HTTP/1.1 204 No Content\r\n\r\n",
        req_head: "GET /me HTTP/1.1\r\nHost: h.test\r\nAuthorization: Bearer REQUESTSECRET\r\n\r\n")
      cases = [
        {JSON.parse(%({"name":"a","from_request_flow_id":#{id},"copy_headers":["Authorization"],"flow_id":#{id}})), "from_request_flow_id"},
        {JSON.parse(%({"name":"b","from_request_flow_id":#{id},"copy_headers":["Authorization"],"set_headers":["X-Mode: manual"]})), "set_headers"},
        {JSON.parse(%({"name":"c","copy_headers":["Authorization"],"flow_id":#{id}})), "copy_headers"},
        {JSON.parse(%({"name":"d","copy_headers":["Authorization"],"set_headers":["X-Mode: manual"]})), "copy_headers"},
      ]
      cases.each do |args, field|
        r = t.call("create_session_slot", args)
        r.is_error.should be_true
        r.error_code.should eq("INVALID_ARGUMENT")
        r.field.should eq(field)
      end
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "refuses an unreadable from_request_flow_id by that field" do
    with_store do |store|
      r = tools_for(store).call("create_session_slot",
        JSON.parse(%({"name":"admin","from_request_flow_id":"latest","copy_headers":["Authorization"]})))
      r.is_error.should be_true
      r.error_code.should eq("INVALID_ARGUMENT")
      r.field.should eq("from_request_flow_id")
      r.text.should contain("integer")
      Gori::SessionSlots.load(store).slots.should be_empty
    end
  end

  it "declares the request-source pair and its safety caveats in tools/list" do
    with_store do |store|
      listed = JSON.parse(JSON.build { |j| tools_for(store).list(j) }).as_a
      tool = listed.find { |x| x["name"].as_s == "create_session_slot" }.not_nil!
      props = tool["inputSchema"]["properties"]
      props["from_request_flow_id"]?.should_not be_nil
      props["from_request_flow_id"]["type"].as_s.should eq("integer")
      props["copy_headers"]?.should_not be_nil
      desc = tool["description"].as_s
      desc.should contain("LITERAL")
      desc.should contain("auto-reauthenticate")
      desc.should contain("project-wide")
      desc.should contain("blast radius")
      desc.should contain("create_extract_rule")
    end
  end
end

# A login origin for the refresh tool: every request gets a fresh `Set-Cookie: sid=T<n>`.
private def start_refresh_origin : {TCPServer, Int32}
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  n = 0
  spawn do
    while conn = server.accept?
      begin
        conn.read_timeout = 5.seconds
        next unless Gori::Proxy::Codec::Http1.read_head(conn)
        n += 1
        conn << "HTTP/1.1 200 OK\r\nSet-Cookie: sid=SECRET#{n}; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.flush
      rescue
      ensure
        conn.close rescue nil
      end
    end
  end
  {server, port}
end

describe "MCP session slot refresh (#1233)" do
  it "takes refresh steps on create/update, and refuses an id that names nothing" do
    with_store_env do |store|
      t = tools_for(store)
      id = store.insert_repeater("http://127.0.0.1:1", "GET /login HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      created = call_json(t, "create_session_slot",
        %({"name":"admin","rules":["SESSION"],"refresh":[#{id}],"refresh_before":"off"}))
      created["refresh"].as_a.map(&.as_i64).should eq([id])
      created["refresh_before"].as_s.should eq("off")
      Gori::SessionSlots.load(store).find("admin").not_nil!.refresh.should eq([id])
      # The operator arms it (TUI / `gori run session`).
      registry = Gori::SessionSlots.load(store)
      armed = registry.find("admin").not_nil!
      registry.update("admin", armed.copy_with(refresh_before: Slot::RefreshBefore.parse?("jwt-exp").not_nil!)).should be_true

      text, is_err = call_raw(t, "update_session_slot", %({"name":"admin","refresh":[#{id + 99}]}))
      is_err.should be_true
      text.should contain("no Repeater session ##{id + 99}")
      text, is_err = call_raw(t, "update_session_slot", %({"name":"admin","refresh_before":"often"}))
      is_err.should be_true
      text.should contain("not a policy")

      # An update that names neither keeps both — the partial-update contract of this tool.
      call_json(t, "update_session_slot", %({"name":"admin","baseline":true}))
      kept = Gori::SessionSlots.load(store).find("admin").not_nil!
      kept.refresh.should eq([id])
      kept.refresh_before.kind.jwt_exp?.should be_true
    end
  end

  # #1233 waives Layer 1 for an AUTOMATIC refresh because the operator chose the steps and the
  # policy. An agent may write steps and run them by hand, but never arm them, and a step it
  # changes under an armed policy turns that policy off.
  it "never lets an agent arm automatic refresh, and disarms it when the agent changes the steps" do
    with_store_env do |store|
      t = tools_for(store)
      id = store.insert_repeater("http://127.0.0.1:1", "GET /login HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 0)
      other = store.insert_repeater("http://127.0.0.1:1", "GET /csrf HTTP/1.1\r\n\r\n".to_slice, false, true, nil, 1)
      %w[jwt-exp ttl=10m].each do |policy|
        text, is_err = call_raw(t, "create_session_slot", %({"name":"a","refresh":[#{id}],"refresh_before":"#{policy}"}))
        is_err.should be_true
        text.should contain("only be \"off\" from MCP")
      end
      Gori::SessionSlots.load(store).find("a").should be_nil
      call_json(t, "create_session_slot", %({"name":"a","refresh":[#{id}]}))
      text, is_err = call_raw(t, "update_session_slot", %({"name":"a","refresh_before":"jwt-exp"}))
      is_err.should be_true
      text.should contain("only be \"off\" from MCP")

      arm = -> {
        registry = Gori::SessionSlots.load(store)
        slot = registry.find("a").not_nil!
        registry.update("a", slot.copy_with(refresh_before: Slot::RefreshBefore.parse?("ttl=10m").not_nil!)).should be_true
      }
      arm.call
      # The same list keeps the operator's policy…
      call_json(t, "update_session_slot", %({"name":"a","refresh":[#{id}]}))["refresh_before"].as_s.should eq("ttl=10m")
      # …a different one turns it off, and says so.
      changed = call_json(t, "update_session_slot", %({"name":"a","refresh":[#{other}, #{id}]}))
      changed["refresh_before"].as_s.should eq("off")
      changed["auto_refresh_disarmed"].as_a.map(&.as_s).should eq(["a"])
      Gori::SessionSlots.load(store).find("a").not_nil!.refresh_before.off?.should be_true

      # Rewriting a step's request is the same hole; renaming it is not.
      arm.call
      call_json(t, "update_repeater", %({"id":#{id},"name":"login"}))["auto_refresh_disarmed"]?.should be_nil
      Gori::SessionSlots.load(store).find("a").not_nil!.refresh_before.off?.should be_false
      edited = call_json(t, "update_repeater", %({"id":#{id},"target":"http://127.0.0.1:2"}))
      edited["auto_refresh_disarmed"].as_a.map(&.as_s).should eq(["a"])
      Gori::SessionSlots.load(store).find("a").not_nil!.refresh_before.off?.should be_true
    end
  end

  it "disarms automatic refresh when minimize_repeater applies a smaller request" do
    with_store_env do |store|
      server = TCPServer.new("127.0.0.1", 0)
      spawn do
        while conn = server.accept?
          begin
            conn.read_timeout = 5.seconds
            next unless Gori::Proxy::Codec::Http1.read_head(conn)
            conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            conn.flush
          rescue
          ensure
            conn.close rescue nil
          end
        end
      end
      begin
        port = server.local_address.port
        t = tools_for(store)
        id = store.insert_repeater("http://127.0.0.1:#{port}",
          "GET /login HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: theme=dark\r\n\r\n".to_slice, false, true, nil, 0)
        call_json(t, "create_session_slot", %({"name":"a","refresh":[#{id}]}))
        registry = Gori::SessionSlots.load(store)
        armed = registry.find("a").not_nil!.copy_with(refresh_before: Slot::RefreshBefore.parse?("ttl=10m").not_nil!)
        registry.update("a", armed).should be_true

        result = call_json(t, "minimize_repeater", %({"repeater_id":#{id},"apply":true,"allow_unscoped":true}))
        result["applied"].as_bool.should be_true
        result["auto_refresh_disarmed"].as_a.map(&.as_s).should eq(["a"])
        Gori::SessionSlots.load(store).find("a").not_nil!.refresh_before.off?.should be_true
      ensure
        server.close
      end
    end
  end

  it "runs the steps, reports binding names and never a value, and lists the outcome" do
    with_store_env do |store|
      prev_hook = Gori::SessionRefresh.hook
      server, port = start_refresh_origin
      begin
        id = store.insert_repeater("http://127.0.0.1:#{port}", "POST /login HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n".to_slice,
          false, true, nil, 0)
        t = tools_for(store)
        call_json(t, "create_extract_rule", %({"name":"SESSION","kind":"cookie","selector":"sid"}))
        call_json(t, "create_session_slot", %({"name":"admin","rules":["SESSION"],"refresh":[#{id}]}))

        # Strict by default: an unconfigured project refuses the step unless the caller waives it.
        refused = call_json(t, "refresh_session_slot", %({"name":"admin"}))
        refused["ok"].as_bool.should be_false
        refused["reason"].as_s.should contain("out of the project scope")

        text, _ = call_raw(t, "refresh_session_slot", %({"name":"admin","allow_unscoped":true}))
        text.should_not contain("SECRET")
        reply = JSON.parse(text)
        reply["ok"].as_bool.should be_true
        reply["rebound"].as_a.map(&.as_s).should eq(["SESSION"])

        listed = call_raw(t, "list_session_slots", "{}")[0]
        listed.should_not contain("SECRET")
        JSON.parse(listed)["slots"][0]["last_refresh"]["ok"].as_bool.should be_true
      ensure
        server.close
        Gori::SessionRefresh.hook = prev_hook
      end
    end
  end

  it "refuses a slot with no steps as a deterministic argument error" do
    with_store_env do |store|
      t = tools_for(store)
      call_json(t, "create_session_slot", %({"name":"plain"}))
      text, is_err = call_raw(t, "refresh_session_slot", %({"name":"plain"}))
      is_err.should be_true
      text.should contain("has no refresh steps")
    end
  end

  # `gori mcp --insecure-upstream` reaches a self-signed lab target with `send_request`; the
  # login steps that keep its slot alive must reach it the same way, or every automatic refresh
  # fails TLS and switches itself off after `FAILURE_LIMIT`.
  it "verifies a refresh step's upstream TLS exactly as the server's sends do" do
    with_store_env do |store|
      prev_hook = Gori::SessionRefresh.hook
      begin
        {false, true}.each do |verify|
          tools_for(store, verify_upstream: verify)
          Gori::SessionRefresh.hook.as(Gori::SessionRefresh::Runner).verify?.should eq(verify)
        end
      ensure
        Gori::SessionRefresh.hook = prev_hook
      end
    end
  end
end
