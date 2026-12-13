require "../../spec_helper"
require "../../support/mcp_harness"

describe "MCP list_issues query guidance" do
  it "shows how to combine a title and status without matching the host" do
    with_store do |store|
      open_id = store.insert_issue("poster proof", Gori::Store::Severity::Info, nil, nil)
      store.insert_issue("banner", Gori::Store::Severity::Info, "poster.invalid", nil)
      done = store.insert_issue("poster draft", Gori::Store::Severity::Info, nil, nil)
      store.update_issue(done, status: Gori::Store::Status::Resolved)
      tools = tools_for(store, allow_actions: false)
      catalogue = JSON.parse(JSON.build { |j| tools.list(j) }).as_a
      schema = catalogue.find! { |t| t["name"] == "list_issues" }["inputSchema"]["properties"]
      example = "title:poster status:open"
      schema["query"]["description"].as_s.should contain(example)
      {"status" => "open", "title" => "poster"}.each do |key, value|
        bad = tools.call("list_issues", JSON.parse({key => value}.to_json))
        {bad.error_code, bad.field}.should eq({"INVALID_ARGUMENT", key})
        bad.text.should contain(%({"query":"#{example}"}))
      end
      page = mcp_ok_json(tools, "list_issues", {query: example}.to_json)
      page["issues"].as_a.map(&.["id"].as_i64).should eq([open_id])
    end
  end

  it "keeps other refusals unchanged and never echoes the supplied filter values" do
    with_store do |store|
      tools = tools_for(store)
      bad = tools.call("list_issues", JSON.parse(%({"status":"private-value","query":"poster","limit":2})))
      bad.text.should contain(%({"query":"status:open"}))
      bad.text.should_not contain("private-value")
      bad.text.should contain("Accepted:")
      {"get_issue" => "status", "list_issues" => "typo"}.each do |tool, key|
        other = tools.call(tool, JSON.parse({key => "open"}.to_json))
        {other.error_code, other.field}.should eq({"INVALID_ARGUMENT", key})
        other.text.should_not contain("status:open")
      end
    end
  end
end
