require "../spec_helper"
require "http/server"
require "../support/mcp_harness"

# Preferences › AI › MCP permissions: coarse switches over groups of `gori mcp` tools
# (`Settings::MCP_PERMISSIONS`), declared per tool as `@[Tool(permission:)]`. A switched-off
# group leaves `tools/list` and is refused with TOOL_DISABLED; reading is never switched.

# The writers that are deliberately NOT behind a switch, and why. A new writer without a
# `permission:` fails the sweep below until it is classified or named here.
private UNSWITCHED_WRITERS = {
  # The operator's own channel: "Tell the agent…" and its answer are gori's feature, not an
  # agent capability the operator is fencing.
  "operator_messages" => "operator channel",
  "reply_to_operator" => "operator channel",
  "ask_operator"      => "operator channel",
  # A READ tool whose one argument writes a file: `output_path` is refused per call under
  # `write` (`Tools#call_denied_permission`), and the inline document is never switched off.
  "export_openapi" => "per-call write (output_path)",
  # A READ tool whose `send: true` dials: refused per call under `send`, the read never is.
  "graphql_schema" => "per-call send (send)",
}

private def denied_tools(store, *keys : String) : Gori::MCP::Tools
  Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false,
    denied_permissions: keys.to_set)
end

private def listed(tools : Gori::MCP::Tools) : Set(String)
  JSON.parse(JSON.build { |j| tools.list(j) }).as_a.map(&.["name"].as_s).to_set
end

private def instructions_of(store, denied : Set(String), asked = Set(String).new) : String
  input = IO::Memory.new(
    %({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}) + "\n")
  output = IO::Memory.new
  Gori::MCP::Server.new(store, allow_actions: true, verify_upstream: false,
    denied_permissions: denied, asked_permissions: asked, input: input, output: output).run
  line = output.to_s.each_line.reject(&.strip.empty?).map { |l| JSON.parse(l) }.find { |l| l["id"]? == 1 }
  line.not_nil!["result"]["instructions"].as_s
end

describe "MCP tool permissions" do
  it "keeps the Settings key literal the registry macro reads in step with the groups" do
    Gori::Settings::MCP_PERMISSIONS.map(&.key).should eq(Gori::Settings::MCP_PERMISSION_KEYS)
  end

  it "puts every writer behind a switch, apart from the named exceptions" do
    Gori::MCP::Tools::TOOL_NAMES.each do |name|
      next if Gori::MCP::Tools::READ_ONLY_TOOLS.includes?(name)
      next if UNSWITCHED_WRITERS.has_key?(name)
      Gori::MCP::Tools::TOOL_PERMISSIONS.has_key?(name).should be_true,
        "#{name} writes or sends but has no @[Tool] permission:"
    end
    UNSWITCHED_WRITERS.each_key do |name|
      Gori::MCP::Tools::TOOL_PERMISSIONS.has_key?(name).should be_false
    end
  end

  # A switched-off group must not leave a served tool whose workflow names one of its tools:
  # `fuzz_start` without `fuzz_stop` is the broken shape `--tools` refuses at start-up.
  it "never splits a declared workflow across two groups" do
    Gori::MCP::Tools::TOOL_DEPENDENCIES.each do |name, deps|
      mine = Gori::MCP::Tools::TOOL_PERMISSIONS[name]?
      deps.each do |dep|
        theirs = Gori::MCP::Tools::TOOL_PERMISSIONS[dep]?
        (theirs.nil? || theirs == mine).should be_true,
          "#{name} (#{mine || "unswitched"}) requires #{dep} (#{theirs})"
      end
    end
  end

  it "serves the whole catalogue when nothing is switched off" do
    with_store do |store|
      listed(tools_for(store)).size.should eq(Gori::MCP::Tools::TOOL_NAMES.size)
    end
  end

  it "leaves a switched-off group out of tools/list and keeps everything else" do
    with_store do |store|
      names = listed(denied_tools(store, "send"))
      names.should_not contain("send_request")
      names.should_not contain("fuzz_start")
      names.should_not contain("fuzz_status")
      names.should_not contain("oast_poll")
      names.should contain("list_history")
      names.should contain("create_note")
      names.should contain("intercept_forward")
      names.should contain("probe_scan")
      names.size.should eq(Gori::MCP::Tools.served_names(nil, true, Set{"send"}).size)
    end
  end

  it "refuses a switched-off tool with TOOL_DISABLED and runs nothing" do
    with_store do |store|
      tools = denied_tools(store, "write")
      r = tools.call("create_note", JSON.parse(%({"title":"t","body":"b"})))
      r.is_error.should be_true
      r.error_code.should eq("TOOL_DISABLED")
      r.text.should contain("Edit project data")
      JSON.parse(tools.call("list_notes", JSON.parse("{}")).text).to_s.should_not contain(%("t"))
      store.events_after(0_i64, 50).none? { |e| e.kind == "agent_action" }.should be_true
    end
  end

  it "records one compact Activity event per denied tool/group pair" do
    with_store do |store|
      tools = denied_tools(store, "write")
      2.times do |i|
        result = tools.call("create_note", JSON.parse({"title" => "private-#{i}", "body" => "private-body-#{i}"}.to_json))
        result.error_code.should eq("TOOL_DISABLED")
      end
      tools.call("delete_note", JSON.parse("{}")).error_code.should eq("TOOL_DISABLED")

      events = store.events_after(0_i64, 50).select { |e| e.kind == Gori::MCP::Tools::PERMISSION_DENIAL_EVENT_KIND }
      events.size.should eq(2)
      events.map(&.payload).should contain("create_note")
      events.map(&.payload).should contain("delete_note")
      events.each do |event|
        event.source.should eq("agent")
        event.level.should eq("warn")
        event.message.should_not contain("private-")
        event.message.should_not contain("private-body")
      end
    end
  end

  it "does not write permission-denial events in globally read-only mode" do
    with_store do |store|
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false,
        denied_permissions: Set{"write"})
      tools.call("create_note", JSON.parse(%({"title":"private"}))).error_code.should eq("TOOL_DISABLED")
      store.events_after(0_i64, 50).none? { |e| e.kind == Gori::MCP::Tools::PERMISSION_DENIAL_EVENT_KIND }.should be_true
    end
  end

  it "switches off the projects group, including the unbound binders" do
    with_store do |store|
      tools = denied_tools(store, "projects")
      tools.serves?("switch_project").should be_false
      tools.call("switch_project", JSON.parse(%({"name":"x"}))).error_code.should eq("TOOL_DISABLED")
      tools.serves?("list_projects").should be_true
    end
  end

  it "refuses only the active mode of probe_scan when Send traffic is off" do
    with_store do |store|
      tools = denied_tools(store, "send")
      active = tools.call("probe_scan", JSON.parse(%({"active":true})))
      active.error_code.should eq("TOOL_DISABLED")
      active.text.should contain("Send traffic")
      tools.call("probe_scan", JSON.parse("{}")).is_error.should be_false
    end
  end

  it "refuses only the send mode of graphql_schema when Send traffic is off" do
    with_store do |store|
      tools = denied_tools(store, "send")
      tools.serves?("graphql_schema").should be_true
      sent = tools.call("graphql_schema", JSON.parse(%({"flow_id":1,"send":true})))
      sent.error_code.should eq("TOOL_DISABLED")
      # The read reaches the handler (and finds no flow), the permission does not stop it.
      tools.call("graphql_schema", JSON.parse(%({"flow_id":1}))).error_code.should eq("NOT_FOUND")
    end
  end

  # A passive scan records what it finds, so it is a project write.
  it "switches probe_scan off with Edit project data" do
    with_store do |store|
      denied_tools(store, "write").call("probe_scan", JSON.parse("{}")).error_code.should eq("TOOL_DISABLED")
    end
  end

  # It reads captured JS and stores what it finds; it dials nothing. It sat under Send traffic,
  # so "Edit project data" off did not stop its writes and "Send traffic" off hid it.
  it "switches scan_js_endpoints with Edit project data, not Send traffic" do
    with_store do |store|
      denied_tools(store, "write").call("scan_js_endpoints", JSON.parse("{}")).error_code.should eq("TOOL_DISABLED")
      denied_tools(store, "send").call("scan_js_endpoints", JSON.parse("{}")).is_error.should be_false
    end
  end

  # Scope and the sandbox are the fence around what an agent may reach, so they have their own
  # switch: an operator can let an agent record issues without letting it move the fence.
  it "switches the scope and sandbox writers with Change scope & sandbox, not Edit project data" do
    with_store do |store|
      tools = denied_tools(store, "scope")
      %w[add_scope_rule update_scope_rule delete_scope_rule set_scope_enabled set_sandbox].each do |name|
        tools.serves?(name).should be_false
      end
      tools.serves?("list_scope").should be_true
      tools.serves?("create_note").should be_true
      r = tools.call("set_sandbox", JSON.parse(%({"enabled":true})))
      r.error_code.should eq("TOOL_DISABLED")
      r.text.should contain("Change scope & sandbox")
      tools.call("add_scope_rule", JSON.parse(%({"pattern":"example.com"}))).error_code.should eq("TOOL_DISABLED")
      scope = Gori::Scope.load(store)
      scope.sandbox?.should be_false
      scope.rules.should be_empty

      # Sandbox's own refusal names the operator, not a tool the agent cannot call.
      scope.enable_sandbox.should be_true
      filter = Gori::MCP::ToolFilter.parse("*,-set_sandbox", Gori::MCP::Tools::TOOL_NAMES,
        Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
      blocked = Gori::MCP::Tools.new(store, true, false, tool_filter: filter)
        .call("send_request", JSON.parse(%({"url":"http://out.test/","allow_unscoped":true})))
      blocked.error_code.should eq("SCOPE_BLOCKED")
      blocked.text.should contain("ask the operator to turn Sandbox off")
      scope.disable_sandbox.should be_true

      writes_off = denied_tools(store, "write")
      writes_off.call("add_scope_rule", JSON.parse(%({"pattern":"example.com"}))).is_error.should be_false
      writes_off.call("set_sandbox", JSON.parse(%({"enabled":true}))).is_error.should be_false
      Gori::Scope.load(store).sandbox?.should be_true
    end
  end

  # A hint naming add_scope_rule on a server that does not serve it sends the agent at a
  # TOOL_DISABLED; it names the operator instead.
  it "points the scope hints at the operator when the scope writers are switched off" do
    with_store do |store|
      id = mcp_seed_flow(store, "ex.test", "GET", "/", 200)
      notes = ->(t : Gori::MCP::Tools) {
        [
          JSON.parse(t.call("list_scope", JSON.parse("{}")).text)["active_send_gate_note"].as_s,
          JSON.parse(t.call("ql_explain", JSON.parse(%({"query":"scope:in"}))).text)["warnings"].as_a.join(" "),
          JSON.parse(t.call("list_history", JSON.parse(%({"in_scope":true,"ids":[#{id}]}))).text)["filtered_out_note"].as_s,
        ]
      }
      notes.call(tools_for(store)).each(&.should(contain("add_scope_rule")))
      notes.call(denied_tools(store, "scope")).each do |off|
        off.should_not contain("add_scope_rule")
        off.should contain("ask the operator")
      end
    end
  end

  # SCOPE_BLOCKED's own remedy is two scope writes. With them switched off, "add an include"
  # is the operator's to do, and "delete the EXCLUDE rule" is the only fix at all.
  it "names the operator in a SCOPE_BLOCKED remedy when the scope writers are switched off" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "in.test").should be_true
      scope.add("exclude", "host", "ex.in.test").should be_true
      off = denied_tools(store, "scope")

      out = off.call("send_request", JSON.parse(%({"url":"http://out.test/"})))
      out.error_code.should eq("SCOPE_BLOCKED")
      out.text.should contain("ask the operator to add a scope include rule")
      out.text.should_not contain("allow_unscoped")
      tools_for(store).call("send_request", JSON.parse(%({"url":"http://out.test/"})))
        .text.should contain("add a scope include rule or pass allow_unscoped:true")

      excluded = off.call("send_request", JSON.parse(%({"url":"http://ex.in.test/"})))
      excluded.error_code.should eq("SCOPE_BLOCKED")
      excluded.text.should contain("ask the operator to delete or narrow the scope EXCLUDE rule")

      # minimize's refusal takes the same remedy, and reports the decision it was given
      # rather than calling every configured-scope miss "unscoped".
      id = store.insert_repeater("http://out.test/", "GET / HTTP/1.1\r\nHost: out.test\r\n\r\n".to_slice,
        false, true, nil, 1)
      mini = off.call("minimize_repeater", JSON.parse(%({"id":#{id}})))
      mini.error_code.should eq("SCOPE_BLOCKED")
      mini.text.should contain("ask the operator to add a scope include rule")
      mini.details.not_nil!["scope_decision"].as_s.should eq("out_of_scope")

      flow = mcp_seed_flow(store, "out.test", "GET", "/", 200)
      authz = off.call("authorize_start", JSON.parse(
        %({"flow_ids":[#{flow}],"identities":[{"name":"anon","set":[{"name":"X-Id","value":"1"}]}]})))
      authz.error_code.should eq("SCOPE_BLOCKED")
      authz.text.should contain("ask the operator to add a scope include rule")

      # A refusal a core engine phrases (here a session-slot refresh) reads the same
      # spelling off the Outbound the server built for it.
      rid = store.insert_repeater("http://out.test/", "GET / HTTP/1.1\r\nHost: out.test\r\n\r\n".to_slice,
        false, true, nil, 1)
      tools_for(store).call("create_session_slot", JSON.parse(%({"name":"s","refresh":[#{rid}]}))).is_error.should be_false
      refresh = JSON.parse(off.call("refresh_session_slot", JSON.parse(%({"name":"s"}))).text).to_json
      refresh.should contain("ask the operator to add a scope include rule")
      refresh.should_not contain("allow_unscoped")

      # …and so does a retest step, which the retest engine refuses on the run's behalf.
      iid = store.insert_issue("idor", Gori::Store::Severity::High, "out.test", nil)
      tools_for(store).call("add_retest_step", JSON.parse(
        %({"issue_id":#{iid},"repeater_id":#{rid},"assertion":"status:403"}))).is_error.should be_false
      off.call("run_retest", JSON.parse(%({"issue_id":#{iid}})))
        .text.should match(/— ask the operator to add a scope include rule/)
    end
  end

  # The waiver lifts the scope allowlist for one call. With the group off it is the fence the
  # agent may not move, so it leaves every schema and a call that sets it is refused; `ask`
  # keeps it and holds it to the operator's approval (spec/mcp/tools/approval_spec.cr).
  it "does not serve allow_unscoped while Change scope & sandbox is off" do
    with_store do |store|
      Gori::Scope.load(store).add("include", "host", "in.test").should be_true
      schemas = ->(t : Gori::MCP::Tools) {
        JSON.parse(JSON.build { |j| t.list(j) }).as_a.select(&.dig?("inputSchema", "properties", "allow_unscoped")).map(&.["name"].as_s)
      }
      schemas.call(tools_for(store)).should contain("send_request")
      off = denied_tools(store, "scope")
      schemas.call(off).should be_empty

      waived = off.call("send_request", JSON.parse(%({"url":"http://out.test/","allow_unscoped":true})))
      waived.error_code.should eq("TOOL_DISABLED")
      waived.text.should contain("Change scope & sandbox")
      off.call("probe_scan", JSON.parse(%({"active":true,"allow_unscoped":"true"}))).error_code.should eq("TOOL_DISABLED")
      # A false asks for what this server does anyway, and is dropped, not called unknown.
      off.call("send_request", JSON.parse(%({"url":"http://out.test/","allow_unscoped":false})))
        .error_code.should eq("SCOPE_BLOCKED")
      # A tool that never took the argument still says so.
      off.call("list_scope", JSON.parse(%({"allow_unscoped":true}))).error_code.should eq("INVALID_ARGUMENT")
      # Nothing the agent reads first offers a waiver this server does not serve.
      instructions_of(store, Set{"scope"}).should_not contain("allow_unscoped")
      instructions_of(store, Set(String).new).should contain("unless you pass allow_unscoped:true")
      off.call("list_scope", JSON.parse("{}")).text.should_not contain("allow_unscoped")
      off.call("probe_scan", JSON.parse(%({"active":true}))).text.should_not contain("allow_unscoped")

      denied_tools(store, "write").call("send_request", JSON.parse(%({"url":"http://out.test/"})))
        .text.should contain("add a scope include rule or pass allow_unscoped:true")
    end
  end

  # A host override decides the address an in-scope name is dialled at, so its writers are held
  # to `scope` as well as `write`: with either off they are not served.
  it "holds the host override writers to Change scope & sandbox as well as Edit project data" do
    with_store do |store|
      writers = %w[add_host_override update_host_override delete_host_override]
      add = JSON.parse(%({"host":"in.test","ip":"127.0.0.1:9"}))
      %w[scope write].each do |group|
        off = denied_tools(store, group)
        writers.each { |name| off.serves?(name).should be_false }
        off.serves?("list_host_overrides").should be_true
        r = off.call("add_host_override", add)
        r.error_code.should eq("TOOL_DISABLED")
        r.text.should contain(Gori::Settings.mcp_permission(group).not_nil!.title)
      end
      Gori::HostOverrides.load(store).entries.should be_empty

      ask = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, asked_permissions: Set{"scope"})
      pending = ask.call("add_host_override", add)
      pending.error_code.should eq("APPROVAL_PENDING")
      pending.details.not_nil!["key"].as_s.should eq("scope")
      Gori::HostOverrides.load(store).entries.should be_empty

      tools_for(store).call("add_host_override", add).is_error.should be_false
    end
  end

  # An OAST endpoint the agent names is a host it chose: outside the scope it is the waiver,
  # so it is refused with the group off, as `allow_unscoped` is, and nothing is polled.
  it "refuses an out-of-scope OAST endpoint the agent names while Change scope & sandbox is off" do
    hits = [] of String
    server = HTTP::Server.new do |ctx|
      hits << ctx.request.resource
      ctx.response.print("[]")
    end
    port = server.bind_unused_port("127.0.0.1").port
    spawn { server.listen }
    sleep 10.milliseconds
    begin
      with_store do |store|
        Gori::Scope.load(store).add("include", "host", "in.test").should be_true
        url = "http://127.0.0.1:#{port}/api/users"
        start = JSON.parse(%({"provider":"custom-http","server":"#{url}"}))
        off = denied_tools(store, "scope")
        refused = off.call("oast_start", start)
        refused.error_code.should eq("SCOPE_BLOCKED")
        refused.field.should eq("server")
        refused.text.should_not contain("allow_unscoped")
        off.call("create_oast_provider", JSON.parse(%({"name":"mine","kind":"custom-http","host":"#{url}"})))
          .error_code.should eq("SCOPE_BLOCKED")
        store.oast_providers.should be_empty
        hits.should be_empty

        # Control: with the group on, the same endpoint registers and is polled.
        on = tools_for(store)
        started = on.call("oast_start", start)
        started.is_error.should be_false
        on.call("oast_poll", JSON.parse(%({"session_id":#{JSON.parse(started.text)["session_id"].to_json}})))
        hits.should eq(["/api/users"])
      end
    ensure
      server.close
    end
  end

  # "Edit project data" covers every repeater write, the two a send tool makes through an
  # argument included.
  it "holds a send tool's repeater write to Edit project data" do
    with_store do |store|
      Gori::Scope.load(store).add("include", "host", "127.0.0.1").should be_true
      request = "GET /x?a=1 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n"
      made = tools_for(store).call("create_repeater", JSON.parse({"target" => "http://127.0.0.1:9", "request" => request}.to_json))
      id = JSON.parse(made.text)["id"].as_i64
      off = denied_tools(store, "write")
      saved = off.call("send_request", JSON.parse(%({"url":"http://127.0.0.1:9/x","save_as_repeater":true})))
      saved.error_code.should eq("TOOL_DISABLED")
      saved.text.should contain("Edit project data")
      off.call("minimize_repeater", JSON.parse(%({"repeater_id":#{id},"apply":true}))).error_code.should eq("TOOL_DISABLED")
      store.repeaters.size.should eq(1)
      # The same tools without the writing argument are still Send traffic's.
      off.call("send_request", JSON.parse(%({"url":"http://127.0.0.1:9/x"}))).error_code.should_not eq("TOOL_DISABLED")
    end
  end

  # #1694: allow_unscoped:true takes a hand-authored send past an exclude while the Sandbox
  # is off, so send_request's remedy names it; a sweep's (mine_start) does not.
  it "names allow_unscoped:true for an excluded send only while the Sandbox is off" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "in.test").should be_true
      scope.add("exclude", "host", "ex.in.test").should be_true
      t = tools_for(store)
      sent = t.call("send_request", JSON.parse(%({"url":"http://ex.in.test/"})))
      sent.error_code.should eq("SCOPE_BLOCKED")
      sent.text.should match(/EXCLUDE rule that matches it \(#\d+ host "ex\.in\.test"; an include rule cannot override an exclude\), or pass allow_unscoped:true/)
      mined = t.call("mine_start", JSON.parse({"url"      => "http://ex.in.test/",
                                               "template" => "GET / HTTP/1.1\r\nHost: ex.in.test\r\n\r\n"}.to_json))
      mined.error_code.should eq("SCOPE_BLOCKED")
      mined.text.should_not contain("allow_unscoped")
      scope.enable_sandbox.should be_true
      boxed = t.call("send_request", JSON.parse(%({"url":"http://ex.in.test/"})))
      boxed.error_code.should eq("SCOPE_BLOCKED")
      boxed.text.should_not contain("allow_unscoped")
    end
  end

  # Each fix is the agent's when the one tool it needs is served: `--tools` can hand it
  # add_scope_rule without delete_scope_rule, and the include advice must stay its own.
  it "judges each SCOPE_BLOCKED fix by the tool that makes it" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "in.test").should be_true
      scope.add("exclude", "host", "ex.in.test").should be_true
      filter = Gori::MCP::ToolFilter.parse("send_request,add_scope_rule", Gori::MCP::Tools::TOOL_NAMES,
        Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
      adds_only = Gori::MCP::Tools.new(store, true, false, tool_filter: filter)

      adds_only.call("send_request", JSON.parse(%({"url":"http://out.test/"})))
        .text.should contain("add a scope include rule or pass allow_unscoped:true")
      adds_only.call("send_request", JSON.parse(%({"url":"http://ex.in.test/"})))
        .text.should contain("ask the operator to delete or narrow the scope EXCLUDE rule")

      filter = Gori::MCP::ToolFilter.parse("send_request,delete_scope_rule", Gori::MCP::Tools::TOOL_NAMES,
        Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
      deletes_only = Gori::MCP::Tools.new(store, true, false, tool_filter: filter)
      deletes_only.call("send_request", JSON.parse(%({"url":"http://out.test/"})))
        .text.should contain("ask the operator to add a scope include rule")
      text = deletes_only.call("send_request", JSON.parse(%({"url":"http://ex.in.test/"}))).text
      text.should contain("delete or narrow the scope EXCLUDE rule")
      text.should_not contain("ask the operator")
    end
  end

  it "names the operator in export_openapi's in_scope refusal when the scope writers are switched off" do
    with_store do |store|
      text = denied_tools(store, "scope").call("export_openapi", JSON.parse(%({"in_scope":true}))).text
      text.should contain("ask the operator to add a scope rule")
      tools_for(store).call("export_openapi", JSON.parse(%({"in_scope":true}))).text.should contain("add_scope_rule")
    end
  end

  # Raising the scan mode arms the capture pipeline's automatic active probes: a send by proxy.
  it "refuses raising the probe mode to an active one when Send traffic is off, not lowering it" do
    with_store do |store|
      tools = denied_tools(store, "send")
      %w[active aggressive].each do |mode|
        r = tools.call("set_probe_mode", JSON.parse(%({"mode":"#{mode}"})))
        r.error_code.should eq("TOOL_DISABLED")
        r.text.should contain("Send traffic")
      end
      store.probe_mode.probes_actively?.should be_false
      tools.call("set_probe_mode", JSON.parse(%({"mode":"off"}))).is_error.should be_false
    end
  end

  # "Run local commands" withholds no tool: the tools that can run a command also do work that
  # runs nothing, so it refuses the ARGUMENT that would, on top of the tool's own group.
  describe "Run local commands (exec)" do
    it "lists every tool and says why the command-running calls are refused" do
      with_store do |store|
        listed(denied_tools(store, "exec")).size.should eq(Gori::MCP::Tools::TOOL_NAMES.size)
        text = instructions_of(store, Set{"exec"})
        text.should contain("switched off Run local commands")
        text.should_not contain("those tools are not served")
      end
    end

    it "refuses a pipe rule and records the denial, and leaves other rules alone" do
      with_store do |store|
        tools = denied_tools(store, "exec")
        r = tools.call("create_rule", JSON.parse(%({"pattern":"a","op":"pipe","replacement":"/bin/cat"})))
        r.error_code.should eq("TOOL_DISABLED")
        r.text.should contain("Run local commands")
        r.text.should contain("it runs a local command")
        tools.call("create_rule", JSON.parse(%({"pattern":"a","replacement":"b"}))).is_error.should be_false
        Gori::Rules.merged(store).none?(&.op.pipe?).should be_true
        store.events_after(0_i64, 50).count { |e| e.kind == Gori::MCP::Tools::PERMISSION_DENIAL_EVENT_KIND }.should eq(1)
      end
    end

    it "refuses editing or enabling a pipe rule an operator wrote, but lets it be switched off" do
      with_store do |store|
        id = JSON.parse(tools_for(store).call("create_rule",
          JSON.parse(%({"pattern":"a","op":"pipe","replacement":"/bin/cat","enabled":false}))).text)["id"].as_i64
        replace_id = JSON.parse(tools_for(store).call("create_rule", JSON.parse(%({"pattern":"a"}))).text)["id"].as_i64
        tools = denied_tools(store, "exec")
        tools.call("update_rule", JSON.parse(%({"id":#{id},"replacement":"/bin/sh"}))).error_code.should eq("TOOL_DISABLED")
        tools.call("update_rule", JSON.parse(%({"id":#{replace_id},"op":"pipe","replacement":"/bin/cat"})))
          .error_code.should eq("TOOL_DISABLED")
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{id},"enabled":true}))).error_code.should eq("TOOL_DISABLED")
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{id},"enabled":false}))).is_error.should be_false
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{replace_id},"enabled":true}))).is_error.should be_false
        rule = Gori::Rules.merged(store).find! { |r| r.id == id }
        rule.replacement.should eq("/bin/cat")
        rule.enabled?.should be_false
      end
    end

    # Every page whose requests reach the proxy can read what such a stub answers with.
    it "refuses a stub that serves a file or a directory: create, edit and enable" do
      with_store do |store|
        dir = File.tempname("gori-stub-perm")
        Dir.mkdir_p(dir)
        file = File.join(dir, "body.txt")
        File.write(file, "x")
        stub = {"pattern" => "GET /x", "op" => "short_circuit"}
        id = JSON.parse(tools_for(store).call("create_rule",
          JSON.parse(stub.merge({"replacement" => "200 OK\r\n\r\n", "body_file" => file, "enabled" => false}).to_json)).text)["id"].as_i64
        inline = JSON.parse(tools_for(store).call("create_rule",
          JSON.parse(stub.merge({"replacement" => "200 OK\r\n\r\nhi"}).to_json)).text)["id"].as_i64
        tools = denied_tools(store, "exec")
        [{"body_file" => file, "replacement" => "200 OK\r\n\r\n"}, {"dir" => dir}].each do |answer|
          r = tools.call("create_rule", JSON.parse(stub.merge(answer).to_json))
          r.error_code.should eq("TOOL_DISABLED")
          r.text.should contain("it serves local files")
        end
        tools.call("update_rule", JSON.parse({"id" => inline, "dir" => dir, "replacement" => ""}.to_json)).error_code.should eq("TOOL_DISABLED")
        tools.call("update_rule", JSON.parse({"id" => id, "pattern" => "GET /"}.to_json)).error_code.should eq("TOOL_DISABLED")
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{id},"enabled":true}))).error_code.should eq("TOOL_DISABLED")
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{id},"enabled":false}))).is_error.should be_false
        tools.call("create_rule", JSON.parse(stub.merge({"replacement" => "200 OK\r\n\r\nhi"}).to_json)).is_error.should be_false
        tools.call("set_rule_enabled", JSON.parse(%({"id":#{inline},"enabled":true}))).is_error.should be_false
        Gori::Rules.merged(store).count { |rule| rule.respond.dir? || rule.respond.file? }.should eq(1)
      ensure
        FileUtils.rm_rf(dir) if dir
      end
    end

    it "refuses an exec probe rule: create, edit and enable" do
      with_store do |store|
        tools = denied_tools(store, "exec")
        tools.call("create_probe_rule", JSON.parse(%({"title":"t","pattern":"/bin/cat","match_kind":"exec"})))
          .error_code.should eq("TOOL_DISABLED")
        tools.call("create_probe_rule", JSON.parse(%({"title":"t","pattern":"AAA"}))).is_error.should be_false
        row = store.insert_probe_custom_rule("x", "", "response", "body", "exec", "/bin/cat", Gori::Store::Severity::Info)
        store.set_probe_custom_rule_enabled(row, false).should be_true
        tools.call("update_probe_rule", JSON.parse(%({"id":"custom_p_#{row}","title":"y"}))).error_code.should eq("TOOL_DISABLED")
        tools.call("set_probe_rule_enabled", JSON.parse(%({"id":"custom_p_#{row}","enabled":true})))
          .error_code.should eq("TOOL_DISABLED")
        store.probe_custom_rules.find! { |r| r.id == row }.enabled?.should be_false
      end
    end

    it "refuses a mine hook and a fuzz chain that runs a command, before the command runs" do
      posix_only!("a #!/bin/sh hook script")
      with_store do |store|
        dir = File.tempname("gori-exec-perm")
        Dir.mkdir_p(dir)
        hook = File.join(dir, "h.sh")
        tally = File.join(dir, "tally")
        File.write(hook, "#!/bin/sh\necho ran >> '#{tally}'\ncat\n")
        File.chmod(hook, 0o755)
        begin
          tools = denied_tools(store, "exec")
          template = "GET /?q=§P¦exec:#{hook}§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
          fuzz = tools.call("fuzz_start", JSON.parse({"url" => "http://127.0.0.1:9/", "template" => template,
                                                      "payloads" => [{"list" => ["x"]}], "allow_unscoped" => true}.to_json))
          fuzz.error_code.should eq("TOOL_DISABLED")
          mine = tools.call("mine_start", JSON.parse({"url" => "http://127.0.0.1:9/",
                                                      "template" => "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", "hook" => hook, "allow_unscoped" => true}.to_json))
          mine.error_code.should eq("TOOL_DISABLED")
          File.exists?(tally).should be_false
        ensure
          FileUtils.rm_rf(dir)
        end
      end
    end
  end

  it "points an unbound server at the switch that removed its binders" do
    tools = Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false,
      denied_permissions: Set{"projects"})
    tools.no_binder_recovery.should contain("Manage projects")
    tools.no_binder_recovery.should_not contain("--tools")
    Gori::MCP::Tools.new(nil, allow_actions: true, verify_upstream: false)
      .no_binder_recovery.should eq(Gori::MCP::Tools::NO_BINDER_RECOVERY)
  end

  it "keeps its own copy of the denied set" do
    with_store do |store|
      denied = Set{"send"}
      tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false,
        denied_permissions: denied)
      denied.add("write")
      tools.serves?("create_note").should be_true
    end
  end

  it "does not promise a switched-off tool back after a restart without --read-only" do
    with_store do |store|
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false,
        denied_permissions: Set{"send"})
      tools.advertises?("send_request").should be_false
      tools.advertises?("create_note").should be_true
    end
  end

  it "tells the agent which groups the operator switched off, and names none of their tools" do
    with_store do |store|
      text = instructions_of(store, Set{"send", "intercept"})
      text.should contain("switched off Send traffic, Intercept control")
      text.should_not match(/\bsend_request\b/)
      instructions_of(store, Set(String).new).should_not contain("switched off")
    end
  end
end

# #1585: a group set to ask is served, refused per call with APPROVAL_PENDING
# (spec/mcp/tools/approval_spec.cr), and named in the handshake so the agent knows to retry.
describe "MCP tool permissions — ask" do
  it "keeps an asked group in tools/list and says so in instructions" do
    with_store do |store|
      tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, asked_permissions: Set{"send"})
      listed(tools).size.should eq(Gori::MCP::Tools::TOOL_NAMES.size)
      text = instructions_of(store, Set(String).new, Set{"send", "scope"})
      text.should contain("set Send traffic, Change scope & sandbox to ask")
      text.should contain("(and allow_unscoped:true)")
      text.should contain("retry the same call after the operator answers")
    end
  end

  it "lets a denial win over an ask for the same group" do
    with_store do |store|
      tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false,
        denied_permissions: Set{"send"}, asked_permissions: Set{"send"})
      tools.serves?("send_request").should be_false
      tools.asked_groups.should be_empty
    end
  end
end
