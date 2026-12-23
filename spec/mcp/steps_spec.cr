require "../spec_helper"
require "../support/mcp_harness"
require "../support/checkout_origin"

# src/gori/mcp/tools/steps.cr
describe "MCP steps tools" do
  it "varies a flow, runs it and files what differed" do
    with_checkout do |origin, store, scenario, _|
      tools = tools_for(store)
      made = mcp_ok_json(tools, "update_steps", %({"id":#{scenario},"add_variants":["skip:4",{"name":"three","changes":["repeat:3:3"]}]}))
      made["variants"].as_a.map(&.["name"].as_s).should eq(["no pay", "three"])
      made["run_sends"].as_s.should contain("21 requests")

      refused = tools.call("run_steps", JSON.parse(%({"id":#{scenario},"allow_unscoped":true})))
      {refused.is_error, refused.error_code}.should eq({true, "CONFIRM_REQUIRED"})
      refused.text.should contain("21 requests: the normal run twice, then 2 variants")
      origin.seen.should be_empty

      ran = mcp_ok_json(tools, "run_steps", %({"id":#{scenario},"allow_unscoped":true,"confirm":true}))
      origin.seen.size.should eq(21)
      {ran["complete"], ran["saved"]}.should eq({true, true})
      unpaid = ran["variants"][0]
      last = unpaid["results"].as_a.last
      {last["step"], last["differs"]}.should eq({5, true})
      last["changes"].as_a.map(&.["at"].as_s).should eq(["paid"])
      ran["steps"][4]["not_compared"].as_a.map(&.as_s).should eq(["order"])

      read = mcp_ok_json(tools, "get_steps", %({"id":#{scenario}}))
      read["runs"].as_a.size.should eq(1)
      read["variants"].should eq(ran["variants"])

      filed = mcp_ok_json(tools, "create_steps_issue", %({"id":#{scenario},"variant_id":#{unpaid["variant_id"]},"step":5,"severity":"high"}))
      {filed["retest_steps"], filed["expects"]}.should eq({4, "status:4xx"})
      store.get_issue(filed["issue_id"].as_i64).try(&.severity).should eq(Gori::Store::Severity::High)
    end
  end

  it "sends only the variants named, and none when a target is out of scope" do
    with_checkout do |origin, store, scenario, steps|
      ids = store.add_steps_variants(scenario, [{"", [Gori::Steps::Edit.skip(steps["pay"])]}, {"", [Gori::Steps::Edit.skip(steps["cart"])]}])
      tools = tools_for(store)
      denied = tools.call("run_steps", JSON.parse(%({"id":#{scenario},"confirm":true})))
      denied.is_error.should be_true
      JSON.parse(denied.text)["complete"].should be_false
      origin.seen.should be_empty
      mcp_ok_json(tools, "run_steps", %({"id":#{scenario},"confirm":true,"allow_unscoped":true,"variant_ids":[#{ids[0]}]}))
      origin.seen.size.should eq(14)
      tools.call("run_steps", JSON.parse(%({"id":#{scenario},"variant_ids":[999]}))).error_code.should eq("NOT_FOUND")
    end
  end

  it "makes, edits and deletes a scenario, and refuses what it cannot read" do
    with_checkout do |_, store, _, _|
      tools = tools_for(store)
      ids = store.repeaters_meta.sort_by(&.position).map(&.id)
      made = mcp_ok_json(tools, "create_steps", %({"name":"again","repeater_ids":[#{ids[0]},#{ids[1]},#{ids[1]}],"skip_each":true}))
      made["steps"].as_a.map(&.["name"].as_s).should eq(%w[login cart cart])
      made["variants"].as_a.size.should eq(3)
      id = made["id"]
      moved = mcp_ok_json(tools, "update_steps", %({"id":#{id},"move_step":"3:1","name":"moved"}))
      moved["steps"].as_a.map(&.["name"].as_s).should eq(%w[cart login cart])
      moved["name"].should eq("moved")
      gone = moved["variants"][0]["variant_id"]
      mcp_ok_json(tools, "update_steps", %({"id":#{id},"delete_variant_ids":[#{gone}]}))["variants"].as_a.size.should eq(2)

      { %({"id":#{id},"move_step":"3"}), %({"id":#{id},"add_variants":["skip"]}), %({"id":#{id},"add_variants":[{"name":"x"}]}),
       %({"id":#{id},"remove_step":1,"move_step":"3:1"}), %({"id":#{id}}) }.each do |args|
        tools.call("update_steps", JSON.parse(args)).error_code.should eq("INVALID_ARGUMENT"), args
      end
      tools.call("update_steps", JSON.parse(%({"id":#{id},"remove_step":9}))).error_code.should eq("NOT_FOUND")
      tools.call("create_steps", JSON.parse(%({"name":"none"}))).error_code.should eq("INVALID_ARGUMENT")
      mcp_ok_json(tools, "delete_steps", %({"id":#{id}}))["name"].should eq("moved")
      mcp_ok_json(tools, "list_steps", "{}")["scenarios"].as_a.map(&.["name"].as_s).should eq(["checkout"])
    end
  end

  it "stops with the call" do
    with_checkout do |origin, store, scenario, _|
      cut = tools_for(store).call("run_steps", JSON.parse(%({"id":#{scenario},"confirm":true,"allow_unscoped":true})), cancelled: -> { origin.seen.size >= 2 })
      origin.seen.size.should eq(2)
      JSON.parse(cut.text)["normal_run"]["run"]["note"].as_s.should_not be_empty
    end
  end
end
