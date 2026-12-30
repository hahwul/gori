require "../../spec_helper"
require "../../support/mcp_harness"
require "file_utils"
require "http/server"

# #1585: a Preferences group in `ask` stays served, and each call in it comes back
# APPROVAL_PENDING until the operator answers the approval card in the TUI; the agent's retry
# of the same call reads the answer. Nothing here waits on the operator.

private def ask_tools(store, *keys : String) : Gori::MCP::Tools
  Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, asked_permissions: keys.to_set)
end

private def call(tools, name : String, args : String) : Gori::MCP::Tools::Result
  tools.call(name, JSON.parse(args))
end

private def approval_id(r : Gori::MCP::Tools::Result) : Int64
  r.error_code.should eq("APPROVAL_PENDING")
  r.retryable.should be_true
  r.details.not_nil!["approval_id"].as_i64
end

# The operator's answer, as the TUI writes it.
private def answer(store, id : Int64, choice : String?) : Nil
  q = store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).find(&.id.==(id)).not_nil!
  outcome = choice ? Gori::AgentQuestion::OUTCOME_ANSWERED : Gori::AgentQuestion::OUTCOME_DISMISSED
  store.close_agent_question(q, outcome, choice, "operator", "tui").should be > 0
end

private def noted?(tools, text : String) : Bool
  call(tools, "list_notes", "{}").text.includes?(text)
end

private def with_origin(&)
  server = HTTP::Server.new(&.response.print("ok"))
  port = server.bind_unused_port("127.0.0.1").port
  spawn { server.listen }
  sleep 10.milliseconds
  begin
    yield port
  ensure
    server.close
  end
end

describe "MCP approvals (ask)" do
  it "keeps an asked group listed and holds the call without running it" do
    with_store do |store|
      tools = ask_tools(store, "write")
      tools.serves?("create_note").should be_true
      r = call(tools, "create_note", %({"text":"held"}))
      approval_id(r)
      r.details.not_nil!["key"].as_s.should eq("write")
      noted?(tools, "held").should be_false
      q = store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).first
      q.approval.should be_true
      q.question.should eq("Allow create_note?")
      q.choices.should eq([Gori::MCP::Tools::APPROVAL_ONCE, Gori::MCP::Tools::APPROVAL_ALWAYS, Gori::MCP::Tools::APPROVAL_DENY])
    end
  end

  # A store opened without a path (as here) cannot have a TUI marker looked up for it.
  it "says whether a gori TUI is open to show the card" do
    with_store do |store|
      r = call(ask_tools(store, "write"), "create_note", %({"text":"held"}))
      r.details.not_nil!["tui"]["unknown"].as_bool.should be_true
      r.text.should contain("cannot tell whether a gori TUI is open")
    end
    dir = File.tempname("gori-approval-reach")
    Dir.mkdir_p(dir)
    db = File.join(dir, "p.db")
    store = Gori::Store.open(db)
    tools = Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false,
      asked_permissions: Set{"write"}, db_path: db)
    begin
      r = call(tools, "create_note", %({"text":"held"}))
      r.details.not_nil!["tui"]["windows"].as_i.should eq(0)
      r.text.should contain("No gori TUI is open on this project")
      window = Gori::AgentPresence.announce(db, client: "gori tui", client_version: "1",
        read_only: false, selection_source: nil, kind: Gori::AgentPresence::KIND_TUI).not_nil!
      begin
        # The same card, asked for again: the reach is read each time.
        r = call(tools, "create_note", %({"text":"held"}))
        r.details.not_nil!["tui"]["windows"].as_i.should eq(1)
        r.text.should_not contain("gori TUI is open")
      ensure
        window.close
      end
    ensure
      tools.release_presence
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "marks the operator's answer as an approval's, and reads it so in operator_messages" do
    with_store do |store|
      tools = ask_tools(store, "write")
      id = approval_id(call(tools, "create_note", %({"text":"held"})))
      answer(store, id, Gori::MCP::Tools::APPROVAL_ONCE)
      store.agent_question_answers([id])[id].approval.should be_true
      row = JSON.parse(call(tools, "operator_messages", "{}").text)["messages"].as_a.find!(&.["in_reply_to"]?)
      row["text"].as_s.should eq(Gori::MCP::Tools::APPROVAL_ONCE)
      row["note"].as_s.should contain("Retry that same call now")
    end
  end

  it "returns the same approval while it is open, whatever the key order" do
    with_store do |store|
      tools = ask_tools(store, "write")
      a = approval_id(call(tools, "create_issue", %({"title":"t","notes":"x"})))
      approval_id(call(tools, "create_issue", %({"notes":"x","title":"t"}))).should eq(a)
      approval_id(call(tools, "create_issue", %({"title":"t","notes":"y"}))).should_not eq(a)
    end
  end

  it "runs one identical retry after \"Allow once\", then asks again" do
    with_store do |store|
      tools = ask_tools(store, "write")
      id = approval_id(call(tools, "create_note", %({"text":"once"})))
      answer(store, id, Gori::MCP::Tools::APPROVAL_ONCE)
      approval_id(call(tools, "create_note", %({"text":"other"}))) # a different call is not covered
      call(tools, "create_note", %({"text":"once"})).is_error.should be_false
      noted?(tools, "once").should be_true
      approval_id(call(tools, "create_note", %({"text":"once"}))).should_not eq(id)
    end
  end

  it "keeps the group open after \"Always (this server)\"" do
    with_store do |store|
      tools = ask_tools(store, "write")
      answer(store, approval_id(call(tools, "create_note", %({"text":"a"}))), Gori::MCP::Tools::APPROVAL_ALWAYS)
      call(tools, "create_note", %({"text":"a"})).is_error.should be_false
      call(tools, "create_note", %({"text":"b"})).is_error.should be_false
      # Memory only: a new server asks again.
      approval_id(call(ask_tools(store, "write"), "create_note", %({"text":"c"})))
    end
  end

  it "refuses the retry after \"Deny\" or a dismissal" do
    with_store do |store|
      tools = ask_tools(store, "write")
      answer(store, approval_id(call(tools, "create_note", %({"text":"zz-denied"}))), Gori::MCP::Tools::APPROVAL_DENY)
      call(tools, "create_note", %({"text":"zz-denied"})).error_code.should eq("TOOL_DISABLED")
      answer(store, approval_id(call(tools, "create_note", %({"text":"x"}))), nil)
      call(tools, "create_note", %({"text":"x"})).error_code.should eq("TOOL_DISABLED")
      noted?(tools, "zz-denied").should be_false
    end
  end

  it "grants nothing for an ask_operator card labelled like an approval" do
    with_store do |store|
      tools = ask_tools(store, "write")
      held = approval_id(call(tools, "create_note", %({"text":"forged"})))
      asked = JSON.parse(call(tools, "ask_operator",
        %({"question":"Allow create_note?","choices":["Allow once","Always (this server)","Deny"]})).text)["id"].as_i64
      asked.should_not eq(held)
      answer(store, asked, Gori::MCP::Tools::APPROVAL_ALWAYS)
      approval_id(call(tools, "create_note", %({"text":"forged"}))).should eq(held)
      noted?(tools, "forged").should be_false
    end
  end

  # `write` is asked before dispatch and `exec` inside the handler; the "once" for the first
  # card is kept for the retry that the second card holds, so the two answers add up.
  it "asks for write and then exec on one pipe rule, and runs it once both are allowed" do
    with_store do |store|
      tools = ask_tools(store, "write", "exec")
      args = %({"pattern":"a","op":"pipe","replacement":"/bin/cat"})
      first = call(tools, "create_rule", args)
      first.details.not_nil!["key"].as_s.should eq("write")
      answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_ONCE)
      second = call(tools, "create_rule", args)
      second.details.not_nil!["key"].as_s.should eq("exec")
      answer(store, approval_id(second), Gori::MCP::Tools::APPROVAL_ONCE)
      call(tools, "create_rule", args).is_error.should be_false
      # A replace rule runs nothing: only `write` asks.
      call(tools, "create_rule", %({"pattern":"a","replacement":"b"})).details.not_nil!["key"].as_s.should eq("write")
    end
  end

  it "asks before a fuzz chain runs a command, and the command waits for the answer" do
    posix_only!("a #!/bin/sh hook script")
    with_store do |store|
      dir = File.tempname("gori-exec-ask")
      Dir.mkdir_p(dir)
      hook = File.join(dir, "h.sh")
      tally = File.join(dir, "tally")
      File.write(hook, "#!/bin/sh\necho ran >> '#{tally}'\ncat\n")
      File.chmod(hook, 0o755)
      begin
        template = "GET /?q=§P¦exec:#{hook}§ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        args = {"url" => "http://127.0.0.1:9/", "template" => template,
                "payloads" => [{"list" => ["x"]}], "allow_unscoped" => true}.to_json
        r = call(ask_tools(store, "exec"), "fuzz_start", args)
        approval_id(r)
        r.details.not_nil!["key"].as_s.should eq("exec")
        File.exists?(tally).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  it "names every command of a bulk seeding on one card, and makes no session before the answer" do
    with_store do |store|
      flows = {"/?a=§a¦exec:/bin/echo one§", "/?b=§b¦exec:/bin/echo two§", "/plain"}.map do |path|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "api.test", port: 443, method: "GET", target: path,
          http_version: "HTTP/1.1", head: "GET #{path} HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Import))
      end
      tools = ask_tools(store, "exec")
      args = {"flow_ids" => flows.to_a}.to_json
      id = approval_id(call(tools, "create_repeaters", args))
      store.repeaters_mcp.should be_empty
      card = store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).first
      card.detail.not_nil!.should contain("exec:/bin/echo one ; exec:/bin/echo two")
      answer(store, id, Gori::MCP::Tools::APPROVAL_ONCE)
      JSON.parse(call(tools, "create_repeaters", args).text)["created_count"].should eq(3)
      store.repeaters_mcp.size.should eq(3)
    end
  end

  it "refuses a bulk seeding whose commands one card cannot show, before asking" do
    with_store do |store|
      flows = (1..12).map do |i|
        path = "/?a=§a¦exec:/bin/echo #{i} #{"x" * 60}§"
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "api.test", port: 443, method: "GET", target: path,
          http_version: "HTTP/1.1", head: "GET #{path} HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice,
          body: nil, source: Gori::FlowSource::Kind::Import))
      end
      tools = ask_tools(store, "exec")
      {"create_repeaters" => {"flow_ids" => flows}.to_json,
       "create_steps"     => {"flow_ids" => flows, "name" => "s"}.to_json}.each do |tool, args|
        r = call(tools, tool, args)
        r.error_code.should eq("INVALID_ARGUMENT")
        r.text.should contain("bring 12 commands")
      end
      store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).should be_empty
      store.repeaters_mcp.should be_empty

      # One command that is too long on its own says how much of it the card shows.
      long = "GET /?a=§a¦exec:/bin/echo #{"y" * 900}§ HTTP/1.1\r\nHost: api.test\r\n\r\n"
      approval_id(call(tools, "create_repeater", {"target" => "https://api.test", "request" => long}.to_json))
      store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).first.detail.not_nil!.should contain("(cut, 915 characters in all)")
    end
  end

  it "asks about exec only when the probe rule being enabled is an exec rule" do
    with_store do |store|
      tools = ask_tools(store, "exec")
      plain = store.insert_probe_custom_rule("p", "", "response", "body", "string", "AAA", Gori::Store::Severity::Info)
      store.set_probe_custom_rule_enabled(plain, false).should be_true
      call(tools, "set_probe_rule_enabled", %({"id":"custom_p_#{plain}","enabled":true})).is_error.should be_false
      store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).should be_empty
      exec = store.insert_probe_custom_rule("x", "", "response", "body", "exec", "/bin/cat", Gori::Store::Severity::Info)
      store.set_probe_custom_rule_enabled(exec, false).should be_true
      approval_id(call(tools, "set_probe_rule_enabled", %({"id":"custom_p_#{exec}","enabled":true})))
    end
  end

  it "never asks for a poller or a stop" do
    with_store do |store|
      tools = ask_tools(store, "send")
      call(tools, "list_jobs", "{}").error_code.should be_nil
      call(tools, "stop_job", %({"job_id":"nope"})).error_code.should_not eq("APPROVAL_PENDING")
    end
  end

  it "is TOOL_DISABLED when there is no writable project for the card" do
    with_store do |store|
      tools = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: false, asked_permissions: Set{"write"})
      call(tools, "create_note", %({"text":"x"})).error_code.should eq("TOOL_DISABLED")
    end
  end

  it "asks per host for a send, and a host grant survives a new server" do
    with_origin do |port|
      with_store do |store|
        url = %({"url":"http://127.0.0.1:#{port}/","allow_unscoped":true})
        tools = ask_tools(store, "send")
        r = call(tools, "send_request", url)
        id = approval_id(r)
        r.details.not_nil!["host"].as_s.should eq("127.0.0.1")
        r.details.not_nil!["port"].as_i.should eq(port)
        store.count.should eq(0)
        q = store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).first
        q.choices.should eq([Gori::MCP::Tools::APPROVAL_ONCE, Gori::MCP::Tools::APPROVAL_HOST,
                             Gori::MCP::Tools::APPROVAL_HOST_PORT, Gori::MCP::Tools::APPROVAL_DENY])
        answer(store, id, Gori::MCP::Tools::APPROVAL_HOST_PORT)
        call(tools, "send_request", url).is_error.should be_false
        store.mcp_host_grants.should eq(["127.0.0.1:#{port}"])
        # A restarted server reads the grant from the project; another port still asks.
        call(ask_tools(store, "send"), "send_request", url).is_error.should be_false
        approval_id(call(ask_tools(store, "send"), "send_request",
          %({"url":"http://127.0.0.1:#{port + 1}/","allow_unscoped":true})))
      end
    end
  end

  # The same arguments can dial another host next time: "Allow once" covers the host:port on
  # the card, not the call's digest.
  it "keeps an \"Allow once\" to the host it was given for" do
    with_origin do |port|
      with_store do |store|
        tools = ask_tools(store, "send")
        call(tools, "set_env_var", %({"key":"T","value":"127.0.0.1:#{port}"})).is_error.should be_false
        args = %({"url":"http://$T/","allow_unscoped":true})
        answer(store, approval_id(call(tools, "send_request", args)), Gori::MCP::Tools::APPROVAL_ONCE)
        call(tools, "set_env_var", %({"key":"T","value":"127.0.0.1:#{port + 1}"})).is_error.should be_false
        r = call(tools, "send_request", args)
        approval_id(r)
        r.details.not_nil!["port"].as_i.should eq(port + 1)
      end
    end
  end

  # An approval names a host; a host override repoints the name, so what was granted for it
  # is asked again (#1585): an "Allow once" waiting for its retry, and a card still open.
  it "asks again for a host a host override repointed" do
    with_origin do |port|
      with_store do |store|
        url = %({"url":"http://127.0.0.1:#{port}/","allow_unscoped":true})
        tools = ask_tools(store, "send")
        answer(store, approval_id(call(tools, "send_request", url)), Gori::MCP::Tools::APPROVAL_ONCE)
        call(tools, "add_host_override", %({"host":"127.0.0.1","ip":"127.0.0.1"})).is_error.should be_false
        open_card = approval_id(call(tools, "send_request", url))
        call(tools, "update_host_override", %({"id":#{store.host_overrides.first[0]},"host":"127.0.0.1","ip":"127.0.0.2"})).is_error.should be_false
        answer(store, open_card, Gori::MCP::Tools::APPROVAL_HOST)
        approval_id(call(tools, "send_request", url))
        store.mcp_host_grants.should be_empty
      end
    end
  end

  it "drops the answers waiting for a retry when the server binds another project" do
    with_store do |store|
      tools = ask_tools(store, "write")
      answer(store, approval_id(call(tools, "create_note", %({"text":"moved"}))), Gori::MCP::Tools::APPROVAL_ONCE)
      name = "approval-#{Random.rand(1_000_000)}"
      call(tools, "create_project", %({"name":"#{name}"})).is_error.should be_false
      call(tools, "switch_project", %({"project":"#{name}"})).is_error.should be_false
      approval_id(call(tools, "create_note", %({"text":"moved"})))
    end
  end

  it "holds an allow_unscoped waiver under scope: ask until the host is granted" do
    with_origin do |port|
      with_store do |store|
        url = %({"url":"http://127.0.0.1:#{port}/","allow_unscoped":true})
        tools = ask_tools(store, "scope")
        r = call(tools, "send_request", url)
        r.details.not_nil!["key"].as_s.should eq("scope")
        answer(store, approval_id(r), Gori::MCP::Tools::APPROVAL_HOST)
        call(tools, "send_request", url).is_error.should be_false
        # Recorded as an answer to the waiver, which is the only question the card asked.
        store.mcp_host_grants(Gori::Store::MCP_WAIVER_GRANTS_KEY).should eq(["127.0.0.1"])
        store.mcp_host_grants.should be_empty
        # Without the waiver the allowlist still refuses: a grant is not an include rule.
        call(tools, "send_request", %({"url":"http://127.0.0.1:#{port}/"})).error_code.should eq("SCOPE_BLOCKED")
      end
    end
  end

  it "still lets the sandbox stop a granted host" do
    with_store do |store|
      store.add_mcp_host_grant("127.0.0.1").should be_true
      store.add_mcp_host_grant("127.0.0.1", Gori::Store::MCP_WAIVER_GRANTS_KEY).should be_true
      store.add_scope_rule("include", "host", "in.test")
      Gori::Scope.load(store).enable_sandbox
      r = call(ask_tools(store, "send", "scope"), "send_request", %({"url":"http://127.0.0.1:9/","allow_unscoped":true}))
      r.error_code.should eq("SCOPE_BLOCKED")
      r.details.not_nil!["scope_decision"].as_s.should eq("sandbox")
    end
  end
end

# What the gate left open around the cards: answers that outlived the question they were given
# for, and a card that did not say what it was asking.
describe "MCP approvals and the scope fence" do
  it "says on a fence writer's card what the call would change" do
    with_store do |store|
      tools = ask_tools(store, "scope")
      detail = ->(r : Gori::MCP::Tools::Result) {
        id = approval_id(r)
        store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).find(&.id.==(id)).not_nil!.detail.not_nil!
      }
      detail.call(call(tools, "set_sandbox", %({"enabled":false}))).should contain(%(set_sandbox with {"enabled":false}))
      detail.call(call(tools, "set_sandbox", %({"enabled":true}))).should contain(%(set_sandbox with {"enabled":true}))
      detail.call(call(tools, "add_scope_rule", %({"pattern":".*","match_type":"regex"})))
        .should contain(%({"match_type":"regex","pattern":".*"}))
      detail.call(call(tools, "add_host_override", %({"host":"in.test","ip":"127.0.0.1:9"})))
        .should contain(%({"host":"in.test","ip":"127.0.0.1:9"}))
      # An undeclared key sorts first and is not the call: it cannot push the argument that
      # decides off the card, and neither can a long declared one.
      pad = "A" * 600
      padded = detail.call(call(tools, "set_sandbox", %({"_":"#{pad}","enabled":false})))
      padded.should contain(%(set_sandbox with {"enabled":false}))
      padded.should_not contain("AAAA")
      long = detail.call(call(tools, "add_scope_rule", %({"kind":"include","match_type":"regex","pattern":"#{pad}"})))
      long.should contain(%("kind":"include","match_type":"regex","pattern":"AAAA))
      long.should contain("…")
      # A waived call that asks per call says where it goes.
      detail.call(call(tools, "discover_start", %({"url":"http://out.test/","allow_unscoped":true,"headers":["X-Key: s3cret"]})))
        .should contain(%(discover_start with {"url":"http://out.test/"}))
      # Any other group's card carries no arguments: they can hold a secret.
      detail.call(call(ask_tools(store, "write"), "create_note", %({"text":"s3cret"}))).should_not contain("s3cret")
    end
  end

  it "keeps the end of a long host on the question line" do
    with_store do |store|
      host = "in-scope.example.com.#{(["a" * 60] * 3).join(".")}.evil.test"
      id = approval_id(call(ask_tools(store, "send"), "send_request", %({"url":"http://#{host}/","allow_unscoped":true})))
      q = store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).find(&.id.==(id)).not_nil!
      q.question.should contain("evil.test:80?")
      q.question.size.should be < 200
      q.detail.not_nil!.should contain(host)
    end
  end

  it "does not let a host grant given on a Send traffic card answer a waiver" do
    with_origin do |port|
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "127.0.0.1").should be_true
        scope.add("exclude", "string", "/admin").should be_true
        tools = ask_tools(store, "send", "scope")
        ok = %({"url":"http://127.0.0.1:#{port}/ok"})
        first = call(tools, "send_request", ok)
        first.details.not_nil!["key"].as_s.should eq("send")
        answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_HOST)
        call(tools, "send_request", ok).is_error.should be_false

        waived = %({"url":"http://127.0.0.1:#{port}/admin","allow_unscoped":true})
        held = call(tools, "send_request", waived)
        held.details.not_nil!["key"].as_s.should eq("scope,send")
        # A grant given on the card that asked for the waiver answers the next one.
        answer(store, approval_id(held), Gori::MCP::Tools::APPROVAL_HOST)
        call(tools, "send_request", waived).is_error.should be_false
        call(tools, "send_request", %({"url":"http://127.0.0.1:#{port}/admin/2","allow_unscoped":true})).is_error.should be_false
      end
    end
  end

  it "does not let an Allow once given on a Send traffic card answer a waiver" do
    with_origin do |port|
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "127.0.0.1").should be_true
        tools = ask_tools(store, "send", "scope")
        waived = %({"url":"http://127.0.0.1:#{port}/admin","allow_unscoped":true})
        first = call(tools, "send_request", waived)
        first.details.not_nil!["key"].as_s.should eq("send")
        # The path leaves the scope while the card is open: the answer was to "send", no more.
        scope.add("exclude", "string", "/admin").should be_true
        answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_ONCE)
        held = call(tools, "send_request", waived)
        held.details.not_nil!["key"].as_s.should eq("scope,send")
        answer(store, approval_id(held), Gori::MCP::Tools::APPROVAL_ONCE)
        call(tools, "send_request", waived).is_error.should be_false
      end
    end
  end

  it "asks again after a rebind, an Always (this server) answer included" do
    with_store do |store|
      tools = ask_tools(store, "write")
      answer(store, approval_id(call(tools, "create_note", %({"text":"a"}))), Gori::MCP::Tools::APPROVAL_ALWAYS)
      call(tools, "create_note", %({"text":"a"})).is_error.should be_false
      call(tools, "create_note", %({"text":"b"})).is_error.should be_false
      tools.forget_approvals
      call(tools, "create_note", %({"text":"c"})).error_code.should eq("APPROVAL_PENDING")
    end
  end

  it "asks for the write a send tool makes, beside the host it asks for" do
    with_origin do |port|
      with_store do |store|
        Gori::Scope.load(store).add("include", "host", "127.0.0.1").should be_true
        save = %({"url":"http://127.0.0.1:#{port}/x","save_as_repeater":true})
        held = call(ask_tools(store, "write"), "send_request", save)
        held.details.not_nil!["key"].as_s.should eq("write")
        call(ask_tools(store, "write", "send"), "send_request", save).details.not_nil!["key"].as_s.should eq("write")
        store.repeaters.should be_empty
      end
    end
  end

  it "holds an OAST endpoint the agent names outside the scope to the waiver's card" do
    with_origin do |port|
      with_store do |store|
        Gori::Scope.load(store).add("include", "host", "in.test").should be_true
        tools = ask_tools(store, "scope")
        start = %({"provider":"custom-http","server":"http://127.0.0.1:#{port}/api/users"})
        held = call(tools, "oast_start", start)
        held.details.not_nil!["key"].as_s.should eq("scope")
        held.details.not_nil!["host"].as_s.should eq("127.0.0.1")
        answer(store, approval_id(held), Gori::MCP::Tools::APPROVAL_ONCE)
        call(tools, "oast_start", start).is_error.should be_false
      end
    end
  end
end

# `send_request with {"flow_id":25}` read the same for a GET and a DELETE.
describe "MCP approval card for a send" do
  detail = ->(store : Gori::Store, r : Gori::MCP::Tools::Result) {
    id = approval_id(r)
    store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).find(&.id.==(id)).not_nil!.detail.not_nil!
  }
  flow = ->(store : Gori::Store) {
    store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: 9, method: "DELETE", target: "/orders/1001",
      http_version: "HTTP/1.1", head: "DELETE /orders/1001 HTTP/1.1\r\nHost: 127.0.0.1:9\r\nCookie: sid=LIVE\r\n\r\n".to_slice,
      body: nil, source: Gori::FlowSource::Kind::Proxy))
  }

  it "names the method and path, and what the call changes, without a secret" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = ask_tools(store, "send")
      id = flow.call(store)
      plain = detail.call(store, call(tools, "send_request", %({"flow_id":#{id}})))
      plain.should start_with("Request: DELETE /orders/1001 (flow ##{id})\n\n")
      plain.should_not contain("This call sets")
      plain.should_not contain("LIVE")
      edited = detail.call(store, call(tools, "send_request",
        %({"flow_id":#{id},"method":"PUT","path":"/orders/2","headers":{"Authorization":"Bearer s3cret"},) +
        %("remove_headers":["Cookie"],"body":"hello"})))
      edited.should contain("Request: PUT /orders/2 (flow ##{id})")
      edited.should contain("This call sets: headers Authorization · drops Cookie · body 5 bytes")
      edited.should_not contain("s3cret")
      detail.call(store, call(tools, "send_request", %({"flow_id":#{id},"body":""})))
        .should contain("This call sets: body 0 bytes")
      own = detail.call(store, call(tools, "send_request", %({"url":"http://127.0.0.1:9/a?b=1","method":"PATCH"})))
      own.should start_with("Request: PATCH /a?b=1\n")
      raw = detail.call(store, call(tools, "send_request",
        %({"url":"http://127.0.0.1:9/","raw":"TRACE /x HTTP/1.1\\r\\nHost: h\\r\\nCookie: s3cret\\r\\n\\r\\n"})))
      raw.should contain("Request: TRACE /x (")
      raw.should_not contain("s3cret")
      fields = detail.call(store, call(tools, "send_request",
        %({"url":"http://127.0.0.1:9/shown","h2_fields":[[":method","DELETE"],[":path","/real"],[":scheme","http"],[":authority","h"]]})))
      fields.should start_with("Request: DELETE /real\n")
    end
  end

  it "shows the method that goes out, and what a call does besides its own request" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = ask_tools(store, "send")
      id = flow.call(store)
      swapped = detail.call(store, call(tools, "send_request", %({"flow_id":#{id},"change_method":true})))
      swapped.should contain("Request: DELETE → GET /orders/1001 (flow ##{id})")
      form = %({"url":"http://127.0.0.1:9/a","method":"POST","body":"a=1","body_as":"json",) +
             %("headers":{"Content-Type":"application/x-www-form-urlencoded"}})
      detail.call(store, call(tools, "send_request", form))
        .should contain("Request: POST /a\nThis call sets: headers Content-Type · body 3 bytes · body as json\n")
      swapped = detail.call(store, call(tools, "send_request", %({"url":"http://127.0.0.1:9/transfer?to=1","change_method":true})))
      swapped.should start_with("Request: GET → POST /transfer?to=1")
      many = detail.call(store, call(tools, "authorize_start", %({"flow_ids":[#{id}],"query":"path:/admin","unsafe_methods":true})))
      many.should contain("Request: DELETE /orders/1001 (flow ##{id})\nRequest: every flow matching path:/admin\n")
      many.should contain("unsafe methods allowed")
      detail.call(store, call(tools, "grpc_reflect", %({"url":"http://127.0.0.1:9"})))
        .should start_with("Request: gRPC server reflection\n")
      # `discover_start` reads its arguments after the card is written.
      card = detail.call(store, call(tools, "discover_start",
        %({"url":"http://127.0.0.1:9/","headers":["X-A: s3cret","Bearer s3cret"]})))
      card.should contain("headers X-A, (not a header line)")
      card.lines.first(2).join.should_not contain("s3cret")
    end
  end

  # An agent chooses these bytes, so they may not start a line that reads as gori's.
  it "keeps a value on its own line, both ends of a long one showing" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = ask_tools(store, "send")
      path = "/#{"a" * 300}/delete-all"
      card = detail.call(store, call(tools, "send_request", {"url" => "http://127.0.0.1:9#{path}"}.to_json))
      card.lines.first.should end_with("/delete-all")
      card.lines.first.should contain("…")
      h2 = detail.call(store, call(tools, "send_request", {"url" => "http://127.0.0.1:9/", "h2_fields" => [
        [":method", "GET"], [":path", "/a\nRequest: GET /harmless"], [":scheme", "http"], [":authority", "h"],
      ]}.to_json))
      h2.lines.first.should eq("Request: GET /a·Request: GET /harmless")
    end
  end

  # The answer was about the request on the card.
  it "asks again when the saved request was rewritten under an open approval" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools = ask_tools(store, "send")
      rid = store.insert_repeater("http://127.0.0.1:9", "GET /read HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, true, nil, 0)
      first = call(tools, "send_request", %({"repeater_id":#{rid}}))
      detail.call(store, first).should contain("Request: GET /read (repeater ##{rid})")
      answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_ONCE)
      call(ask_tools(store, "scope"), "update_repeater", %({"id":#{rid},"method":"DELETE"})).is_error.should be_false
      again = call(tools, "send_request", %({"repeater_id":#{rid}}))
      detail.call(store, again).should contain("Request: DELETE /read (repeater ##{rid})")
    end
  end

  # The card shows the operator where the request really goes; the agent reads the same event.
  it "keeps an env value on the card out of list_events" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        tools, writer = ask_tools(store, "send"), ask_tools(store, "scope")
        store.add_scope_rule("include", "host", "s3cr3t-tenant.h.test")
        mcp_ok_json(writer, "set_env_var", %({"key":"TENANT","value":"s3cr3t-tenant"}))
        step = store.insert_repeater("https://$ENV.TENANT.h.test", "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, true, nil, 0)
        issue = mcp_ok_json(writer, "create_issue", %({"title":"t"}))["id"].as_i64
        mcp_ok_json(writer, "add_retest_step", %({"issue_id":#{issue},"repeater_id":#{step},"role":"variant","assertion":"status:200"}))
        asked = call(tools, "run_retest", %({"issue_id":#{issue}}))
        detail.call(store, asked).should contain("https://s3cr3t-tenant.h.test")
        events = call(tools, "list_events", "{}").text
        events.should contain("$ENV.TENANT.h.test")
        events.should_not contain("s3cr3t-tenant")

        # A value that also spells a JSON literal leaves the card readable as JSON.
        mcp_ok_json(writer, "set_env_var", %({"key":"FLAG","value":"true"}))
        cards = JSON.parse(call(tools, "list_events", "{}").text)["events"].as_a.select(&.["kind"].as_s.==("agent_question"))
        cards.should_not be_empty
        cards.each { |card| JSON.parse(card["payload"].as_s)["approval"].as_bool.should be_true }
      end
    end
  end

  it "asks again when an env var a stored WebSocket message names was changed" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        tools, writer = ask_tools(store, "send"), ask_tools(store, "scope")
        head = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
               "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        id = store.insert_repeater("http://127.0.0.1:9", head.to_slice, false, true, nil, 0)
        store.update_repeater_ws_messages(id, [Gori::Store::WsOutMessage.new(1, "$ENV.CMD".to_slice)])
        store.add_scope_rule("include", "host", "127.0.0.1")
        mcp_ok_json(writer, "set_env_var", %({"key":"CMD","value":"list"}))
        first = call(tools, "send_websocket", %({"repeater_id":#{id}}))
        mcp_ok_json(writer, "set_env_var", %({"key":"CMD","value":"delete"}))
        approval_id(call(tools, "send_websocket", %({"repeater_id":#{id}}))).should_not eq(approval_id(first))
      end
    end
  end

  # The agent can set the variable the stored target is spelled with.
  it "asks again when an env var the stored request names was changed under an open approval" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      with_store_env do |store|
        store.add_scope_rule("include", "host", "127.0.0.1")
        tools, writer = ask_tools(store, "send"), ask_tools(store, "scope")
        mcp_ok_json(writer, "set_env_var", %({"key":"BASE","value":"http://127.0.0.1:9"}))
        step = store.insert_repeater("$ENV.BASE", "POST /login HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, true, nil, 0)
        issue = mcp_ok_json(writer, "create_issue", %({"title":"t"}))["id"].as_i64
        mcp_ok_json(writer, "add_retest_step", %({"issue_id":#{issue},"repeater_id":#{step},"role":"variant","assertion":"status:200"}))
        first = call(tools, "run_retest", %({"issue_id":#{issue}}))
        detail.call(store, first).should contain("Request: POST /login (retest step, repeater ##{step}, http://127.0.0.1:9)")
        answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_ONCE)
        mcp_ok_json(writer, "set_env_var", %({"key":"BASE","value":"http://localhost:9"}))
        again = call(tools, "run_retest", %({"issue_id":#{issue}}))
        approval_id(again).should_not eq(approval_id(first))
        detail.call(store, again).should contain("repeater ##{step}, http://localhost:9)")
      end
    end
  end

  it "asks again when a WebSocket session's frames, or a retest step's session, were rewritten" do
    with_store do |store|
      store.add_scope_rule("include", "host", "127.0.0.1")
      tools, writer = ask_tools(store, "send"), ask_tools(store, "scope")
      ws = "GET /ws HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
           "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      rid = mcp_ok_json(writer, "create_repeater",
        {"target" => "http://127.0.0.1:9", "request" => ws, "ws_out_messages" => [%({"op":"read"})]}.to_json)["id"].as_i64
      first = call(tools, "send_websocket", %({"repeater_id":#{rid}}))
      detail.call(store, first).should contain("Request: GET /ws (repeater ##{rid}, 1 WebSocket message)")
      approval_id(call(tools, "send_websocket", %({"repeater_id":#{rid}}))).should eq(approval_id(first))
      answer(store, approval_id(first), Gori::MCP::Tools::APPROVAL_ONCE)
      mcp_ok_json(writer, "update_repeater", {"id" => rid, "ws_out_messages" => [%({"op":"delete_all"})]}.to_json)
      approval_id(call(tools, "send_websocket", %({"repeater_id":#{rid}}))).should_not eq(approval_id(first))

      step = store.insert_repeater("http://127.0.0.1:9", "GET /check HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, true, nil, 1)
      issue = mcp_ok_json(writer, "create_issue", %({"title":"t"}))["id"].as_i64
      mcp_ok_json(writer, "add_retest_step", %({"issue_id":#{issue},"repeater_id":#{step},"role":"variant","assertion":"status:200"}))
      run = call(tools, "run_retest", %({"issue_id":#{issue}}))
      detail.call(store, run).should contain("Request: GET /check (retest step, repeater ##{step}, http://127.0.0.1:9)")
      mcp_ok_json(writer, "update_repeater", %({"id":#{step},"sni":"other.internal"}))
      approval_id(call(tools, "run_retest", %({"issue_id":#{issue}}))).should_not eq(approval_id(run))

      # A macro step may be named by its tab.
      mcp_ok_json(writer, "update_repeater", %({"id":#{step},"name":"login"}))
      mined = %({"flow_id":#{flow.call(store)},"macro_steps":["login"]})
      macro_card = call(tools, "mine_start", mined)
      detail.call(store, macro_card).should contain("\nRequest: GET /check (macro step, repeater ##{step}, http://127.0.0.1:9)\n")
      mcp_ok_json(writer, "update_repeater", %({"id":#{step},"path":"/logout"}))
      approval_id(call(tools, "mine_start", mined)).should_not eq(approval_id(macro_card))
    end
  end
end

# A card that named only the tool was a yes to any host, any flag and any row.
describe "MCP approval card for a call asked about per call" do
  detail = ->(store : Gori::Store, r : Gori::MCP::Tools::Result) {
    id = approval_id(r)
    store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).find(&.id.==(id)).not_nil!.detail.not_nil!
  }
  flow = ->(store : Gori::Store, scheme : String, host : String, port : Int32) {
    store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: 1_i64, scheme: scheme, host: host, port: port, method: "POST", target: "/transfer?to=1",
      http_version: "HTTP/1.1", head: "POST /transfer?to=1 HTTP/1.1\r\nHost: #{host}\r\nCookie: sid=LIVE\r\n\r\n".to_slice,
      body: nil, source: Gori::FlowSource::Kind::Proxy))
  }

  it "names every origin a replay reaches, and what else the call was given" do
    with_store do |store|
      tools = ask_tools(store, "scope")
      ids = [flow.call(store, "http", "bank.test", 80), flow.call(store, "https", "bank.test", 8443), flow.call(store, "http", "bank.test", 80)]
      card = detail.call(store, call(tools, "authorize_start", {
        "flow_ids" => ids, "unsafe_methods" => true, "allow_unscoped" => true,
        "identities" => [{"name" => "admin", "set" => [{"name" => "Cookie", "value" => "s3cret"}]}, {"name" => "anon", "remove" => ["Cookie"]}],
      }.to_json))
      card.should start_with("Goes to: http://bank.test, https://bank.test:8443\nRequest: POST /transfer?to=1 (flow ##{ids[0]})\n")
      card.should contain("\nThis call sets: identities admin, anon · unsafe methods allowed · scope check waived\n")
      card.should_not contain("s3cret")

      # A host behind the requests the card does not list still shows, or is counted.
      far = (1..4).map { |i| flow.call(store, "http", "h#{i}.test", 80) }
      card = detail.call(store, call(tools, "authorize_start", {"flow_ids" => far, "allow_unscoped" => true}.to_json))
      card.should start_with("Goes to: http://h1.test, http://h2.test, http://h3.test +1 more\n")

      detail.call(store, call(tools, "discover_start", %({"url":"http://out.test:81/admin/?t=s3cret","allow_unscoped":true,"insecure":true,"max_requests":9})))
        .should start_with("Goes to: http://out.test:81\nRequest: GET /admin/?t=s3cret\nThis call sets: TLS not verified · scope check waived · max_requests 9\n")
    end
  end

  it "says what an active scan, an introspection and a raised probe mode send" do
    with_store do |store|
      id = flow.call(store, "https", "api.test", 443)
      waived = ask_tools(store, "scope")
      scan = detail.call(store, call(waived, "probe_scan", %({"active":true,"aggressive":true,"insecure":true,"allow_unscoped":true})))
      scan.should start_with("Request: active checks on every captured flow and every Repeater tab, in scope or not\n" \
                             "This call sets: aggressive checks · TLS not verified · scope check waived\n")
      narrow = detail.call(store, call(waived, "probe_scan", %({"active":true,"allow_unscoped":true,"query":"host:shop.test"})))
      narrow.should start_with("Request: active checks on every flow matching host:shop.test and every Repeater tab, in scope or not\n")

      sends = ask_tools(store, "send")
      detail.call(store, call(sends, "graphql_schema", %({"flow_id":#{id},"send":true})))
        .should start_with("Goes to: https://api.test\nRequest: GraphQL introspection as POST /transfer?to=1 (flow ##{id})\n")
      # A GET binding is rewritten into a POST, so the captured line is not what goes out.
      got = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "api.test", port: 443,
        method: "GET", target: "/graphql?query=%7Ba%7D&tenant=7", http_version: "HTTP/1.1",
        head: "GET /graphql?query=%7Ba%7D&tenant=7 HTTP/1.1\r\nHost: api.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      detail.call(store, call(sends, "graphql_schema", %({"flow_id":#{got},"send":true})))
        .should start_with("Goes to: https://api.test\nRequest: GraphQL introspection as POST /graphql?tenant=7 (flow ##{got})\n")
      detail.call(store, call(sends, "set_probe_mode", %({"mode":"aggressive"})))
        .should start_with("Request: active checks on in-scope traffic, as it is captured\nThis call sets: mode aggressive\n")
      # Lowered, it sends nothing: only the write asks.
      detail.call(store, call(ask_tools(store, "write"), "set_probe_mode", %({"mode":"off"})))
        .should start_with("This call sets: mode off\n")
    end
  end

  it "says what goes into an open socket or a held message, never the bytes" do
    with_store do |store|
      store.add_scope_rule("include", "host", "ws.test")
      head = "GET /ws HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      ws = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "ws.test", port: 80, method: "GET", target: "/ws",
        http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      tools = ask_tools(store, "send", "intercept")
      card = detail.call(store, call(tools, "ws_inject", %({"flow_id":#{ws},"direction":"in","payload":"s3cret"})))
      card.should start_with("Request: a text WebSocket frame (6 bytes, server → client) into GET /ws (flow ##{ws})\n")
      card.should_not contain("s3cret")
      detail.call(store, call(tools, "ws_session_send", %({"job_id":"ws_1","messages":["s3cret"]})))
        .should start_with("This call sets: 1 WebSocket message · job_id ws_1\n")
      edit = detail.call(store, call(tools, "intercept_forward_edit", %({"item_id":9,"raw":"POST /s3cret HTTP/1.1"})))
      edit.should start_with("This call sets: item_id 9 · raw 21 chars\n")
      edit.should_not contain("s3cret")
      detail.call(store, call(tools, "intercept_drop", %({"item_id":9}))).should start_with("This call sets: item_id 9\n")
      detail.call(store, call(tools, "intercept_set_filter", %({"query":""}))).should start_with(%(This call sets: query ""\n))
    end
  end

  it "names a write's arguments, and measures what may hold a secret" do
    with_store do |store|
      tools = ask_tools(store, "write", "projects")
      {
        {"create_rule", {"target" => "response", "part" => "body", "pattern" => "s3cret", "replacement" => "s3cret!", "enabled" => false}} => "This call sets: enabled false · target response · part body · pattern 6 chars · replacement 7 chars\n",
        {"set_env_var", {"key" => "API", "value" => "s3cret"}} => "This call sets: key API · value 6 chars\n",
        {"set_env_var", {"key" => "PIN", "value" => 48213}} => "This call sets: key PIN · value set\n",
        {"clear_history", {"confirm" => true}} => "This call sets: confirm true\n",
        {"export_project", {"path" => "/tmp/s.gori", "overwrite" => true}} => "This call sets: path /tmp/s.gori · overwrite true\n",
        {"create_repeater", {"target" => "https://u:s3cret@h.test/?k=s3cret", "request" => "x"}} => "This call sets: target https://h.test · request 1 char\n",
        {"create_session_slot", {"name" => "admin", "set_headers" => [{"name" => "Cookie", "value" => "s3cret"}]}} => "This call sets: name admin · set_headers 1 item\n",
      }.each do |(name, args), line|
        card = detail.call(store, call(tools, name, args.to_json))
        card.should start_with(line)
        card.should_not contain("s3cret")
        card.should_not contain("48213")
      end
      # A long or forged value stays on its own line, and a long list is counted.
      card = detail.call(store, call(tools, "create_project", {"name" => "a\nGoes to: http://ok.test" + "x" * 300}.to_json))
      card.lines.first.should start_with("This call sets: name a·Goes to: http://ok.test")
      card.lines.first.size.should be < 160
      detail.call(store, call(tools, "delete_repeaters", {"ids" => (1..9).to_a, "confirm" => true}.to_json))
        .should start_with("This call sets: ids 1, 2, 3, 4, 5, 6 +3 more · confirm true\n")
    end
  end
end

describe "Project rule consent from the TUI" do
  it "keeps other writes and global rules separate" do
    with_store do |store|
      tools = ask_tools(store, "write")
      id = approval_id(call(tools, "create_rule", %({"pattern":"x","replacement":"y"})))
      choices = store.open_agent_questions(0_i64, 0_i64).first.choices
      choices.should contain(Gori::MCP::Tools::APPROVAL_RULES)
      choices.should_not contain(Gori::MCP::Tools::APPROVAL_ALWAYS)
      answer(store, id, Gori::MCP::Tools::APPROVAL_RULES)
      call(tools, "create_rule", %({"pattern":"x","replacement":"y"})).is_error.should be_false
      note = approval_id(call(tools, "create_note", %({"text":"hello"})))
      answer(store, note, Gori::MCP::Tools::APPROVAL_ALWAYS)
      approval_id(call(tools, "delete_rule", %({"scope":"global","id":1})))
      store.open_agent_questions(0_i64, 0_i64).first.choices.should eq(["Allow once", "Deny"])
    end
  end
end
