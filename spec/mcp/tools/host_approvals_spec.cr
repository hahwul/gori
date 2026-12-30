require "../../spec_helper"

private def hosted(store, **opts)
  tools = Gori::MCP::Tools.new(store, **{allow_actions: true, verify_upstream: true,
                                         project_id: "project-a", asked_permissions: Set{"write"}}.merge(opts))
  tools.enable_host_reviews
  tools
end

private def review(tools)
  JSON.parse(tools.host_review(%({"op":"list"})))
end

private def decision(snapshot, choice = "once", index = 0)
  row = snapshot["pending"][index]
  {op: "decide", session: snapshot["session"], project: snapshot["project"],
   id: row["id"], token: row["token"], decision: choice}
end

private def decide(tools, request)
  JSON.parse(tools.host_review(request.to_json))
end

private def rule_args(pattern = "private-pattern")
  JSON.parse({pattern: pattern, replacement: "secret-replacement"}.to_json)
end

describe "Trusted host approvals" do
  it "issues separate redacted cards to two sessions on the same project" do
    with_store do |store|
      a, b = hosted(store), hosted(store)
      held = a.call("create_rule", rule_args)
      held.error_code.should eq("APPROVAL_PENDING")
      b.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      a.call("ask_operator", JSON.parse(%({"question":"Allow create_rule?","choices":["Allow once","Deny"]})))
      first, second = review(a), review(b)
      first["session"].should_not eq(second["session"])
      first["project"].should eq("project-a")
      first["pending"].as_a.size.should eq(1)
      card = first["pending"][0]
      card["tool"].should eq("create_rule")
      card["scope"].should eq("project_rules")
      card["groups"].as_a.map(&.as_s).should eq(["write"])
      card["id"].should eq(held.details.not_nil!["approval_id"])
      card["expires_at"].should eq(held.details.not_nil!["expires_at_iso"])
      first.to_json.should_not contain("private-pattern")
      first.to_json.should_not contain("secret-replacement")
      held.inspect.should_not contain(card["token"].as_s)
      request = decision(first, "project_rules")
      decide(b, request)["error"].should eq("stale")
      decide(a, request.merge(session: second["session"]))["error"].should eq("stale")
      decide(a, request.merge(project: "another"))["error"].should eq("stale")
      decide(a, request.merge(token: second["pending"][0]["token"]))["error"].should eq("stale")
      decide(a, request.merge(id: second["pending"][0]["id"]))["error"].should eq("stale")
      decide(a, request)["ok"].as_bool.should be_true
      decide(a, request)["error"].should eq("stale")
      store.match_rules.should be_empty
      a.call("create_rule", rule_args).is_error.should be_false
      a.call("create_rule", rule_args("another")).is_error.should be_false
      b.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      review(a)["resolved"][0]["decision"].should eq("project_rules")
      review(b)["resolved"].as_a.should be_empty
      store.match_rules.size.should eq(2)
    end
  end

  it "leaves notes, extract rules, global changes and additional permissions gated" do
    with_store do |store|
      tools = hosted(store, asked_permissions: Set{"write", "exec"})
      tools.call("create_rule", rule_args)
      decide(tools, decision(review(tools), "project_rules"))["ok"].as_bool.should be_true
      tools.call("create_rule", rule_args).is_error.should be_false
      tools.call("create_note", JSON.parse(%({"text":"private"}))).error_code.should eq("APPROVAL_PENDING")
      tools.call("delete_extract_rule", JSON.parse(%({"id":1}))).error_code.should eq("APPROVAL_PENDING")
      tools.call("delete_rule", JSON.parse(%({"scope":"GLOBAL","id":1}))).error_code.should eq("APPROVAL_PENDING")
      tools.call("set_rule_enabled", JSON.parse(%({"scope":"global","id":1,"enabled":false}))).error_code.should eq("APPROVAL_PENDING")
      tools.call("create_rule", JSON.parse(%({"pattern":"x","op":"pipe","replacement":"private-command"}))).error_code.should eq("APPROVAL_PENDING")
      snapshot = review(tools)
      cards = snapshot["pending"].as_a
      cards[2]["scope"].should eq("global")
      cards[3]["scope"].should eq("global_rule_override")
      cards.last["groups"][0].should eq("exec")
      snapshot.to_json.should_not contain("private")
      cards.each_with_index do |card, i|
        card["choices"].as_a.map(&.as_s).sort!.should eq(%w[deny once])
        decide(tools, decision(snapshot, "project_rules", i))["error"].should eq("invalid")
      end
      store.match_rules.size.should eq(1)
      tools.forget_approvals
      decide(tools, decision(snapshot))["error"].should eq("stale")
      review(tools)["resolved"].as_a.should be_empty
      tools.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
    end
  end

  it "consumes one exact retry and reports a TUI denial even after the retry" do
    with_store do |store|
      tools = hosted(store)
      tools.call("create_rule", rule_args)
      decide(tools, decision(review(tools)))["ok"].as_bool.should be_true
      tools.call("create_rule", rule_args("changed")).error_code.should eq("APPROVAL_PENDING")
      tools.call("create_rule", rule_args).is_error.should be_false
      tools.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      request = decision(review(tools))
      question = store.open_agent_questions(0_i64, 0_i64).first
      store.close_agent_question(question, "answered", "Deny", "operator", "tui").should be > 0
      decide(tools, request)["error"].should eq("stale")
      tools.call("create_rule", rule_args("changed")).error_code.should eq("TOOL_DISABLED")
      review(tools)["resolved"].as_a.last["decision"].should eq("deny")
      store.match_rules.size.should eq(1)
    end
  end

  it "rejects host decisions outside the policy and never treats agent input as approval" do
    with_store do |store|
      read_only = Gori::MCP::Tools.new(store, allow_actions: false, verify_upstream: true, asked_permissions: Set{"write"})
      read_only.enable_host_reviews
      filter = Gori::MCP::ToolFilter.parse("list_notes", Gori::MCP::Tools::TOOL_NAMES, Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
      [read_only, hosted(store, disabled_features: Set{"rewriter"}), hosted(store, denied_permissions: Set{"write"}),
       hosted(store, tool_filter: filter)].each do |restricted|
        restricted.call("create_rule", rule_args).is_error.should be_true
        review(restricted)["pending"].as_a.should be_empty
      end
      tools = hosted(store, denied_permissions: Set{"exec"})
      tools.call("create_rule", rule_args)
      request = decision(review(tools), "project_rules")
      tools.call("host_review", JSON.parse(request.to_json)).error_code.should eq("UNKNOWN_TOOL")
      tools.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      decide(tools, request)["ok"].as_bool.should be_true
      tools.call("create_rule", JSON.parse(%({"pattern":"x","op":"pipe","replacement":"secret"}))).error_code.should eq("TOOL_DISABLED")
      store.match_rules.should be_empty
    end
  end
end

class Gori::MCP::Tools
  # Advance just this card's two in-memory deadlines without sleeping or
  # changing the clock under the store writer.
  def expire_review_for_spec(id : Int64) : Nil
    @approvals[id] = @approvals[id].copy_with(expires_at: 0_i64)
    key = {question_key, id}
    @asked_questions[key] = @asked_questions[key].copy_with(expires_at: 0_i64)
  end
end

describe "Approval deadlines" do
  it "retires a cleared card and issues a fresh one on retry" do
    with_store do |store|
      tools = hosted(store)
      tools.call("create_rule", rule_args)
      request = decision(review(tools))
      store.clear_events.should be_true
      decide(tools, request)["error"].should eq("stale")
      review(tools)["pending"].as_a.should be_empty
      tools.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      review(tools)["pending"][0]["id"].should_not eq(request[:id])
      store.match_rules.should be_empty
    end
  end

  it "rejects an expired card before the courier runs and asks again without writing" do
    with_store do |store|
      tools = hosted(store)
      tools.call("create_rule", rule_args)
      snapshot = review(tools)
      request = decision(snapshot, "project_rules")
      tools.expire_review_for_spec(request[:id].as_i64)
      decide(tools, request)["error"].should eq("stale")
      review(tools)["resolved"][0]["decision"].should eq("expired")
      tools.call("create_rule", rule_args).error_code.should eq("APPROVAL_PENDING")
      review(tools)["pending"][0]["id"].should_not eq(request[:id])
      store.match_rules.should be_empty
    end
  end

  it "keeps an earlier unanswered rule edit pending after a different card grants the session" do
    with_store do |store|
      tools = hosted(store)
      tools.call("create_rule", rule_args("first"))
      tools.call("create_rule", rule_args("second"))
      snapshot = review(tools)
      decide(tools, decision(snapshot, "project_rules", 1))["ok"].as_bool.should be_true
      tools.call("create_rule", rule_args("first")).error_code.should eq("APPROVAL_PENDING")
      decide(tools, decision(snapshot, "deny"))["ok"].as_bool.should be_true
      tools.call("create_rule", rule_args("first")).error_code.should eq("TOOL_DISABLED")
      store.match_rules.should be_empty
    end
  end
end
