require "../../spec_helper"
require "../../support/mcp_harness"

# Keep optional fields discoverable too. A required-only check would miss a
# description, nullable identifier or pagination warning added by one branch.
private def check_local_output(schema : JSON::Any, result : JSON::Any) : Nil
  schema["type"].should eq("object")
  properties = schema["properties"].as_h
  schema["required"].as_a.each { |key| result.as_h.has_key?(key.as_s).should be_true }
  result.as_h.each do |key, value|
    properties.has_key?(key).should be_true
    types = properties[key]["type"]
    types.as_a.should contain("null") if value.raw.nil?
  end
end

private def local_outputs(tools) : Hash(String, JSON::Any)
  JSON.parse(JSON.build { |j| tools.list(j) }).as_a.to_h { |t| {t["name"].as_s, t["outputSchema"]? || JSON::Any.new(nil)} }
end

describe "MCP project and note output schemas" do
  it "covers project selection, no selection, and a selection failure" do
    with_store do |store|
      tools = tools_for(store)
      schemas = local_outputs(tools)
      store.set_setting(Gori::Project::DESCRIPTION_KEY, "일정")
      [tools, Gori::MCP::Tools.new(nil, false, false),
       Gori::MCP::Tools.new(nil, true, false, bind_error: "missing")].each do |server|
        check_local_output(schemas["project_info"], mcp_ok_json(server, "project_info", "{}"))
        page = mcp_ok_json(server, "list_projects", %({"query":"no-match-ux-test","offset":-1}))
        check_local_output(schemas["list_projects"], page)
      end
      row = schemas["list_projects"].dig("properties", "projects", "items")
      %w[id workspace flows issues].each do |key|
        row.dig("properties", key, "type").as_a.should contain("null")
      end
    end
  end

  it "returns an ID and a message for each note write and hides the writers in read-only mode" do
    with_store do |store|
      tools = tools_for(store)
      schemas = local_outputs(tools)
      readonly = local_outputs(tools_for(store, allow_actions: false))
      %w[create_note update_note append_note delete_note].each do |name|
        args = case name
               when "create_note" then %({"text":"new"})
               when "delete_note" then %({"id":1})
               else                    %({"id":1,"text":"change"})
               end
        result = mcp_ok_json(tools, name, args)
        check_local_output(schemas[name], result)
        schemas[name]["required"].as_a.map(&.as_s).sort!.should eq(%w[id message])
        result["id"].should eq(1)
        result["message"].as_s.should_not be_empty
        readonly.has_key?(name).should be_false
      end
    end
  end
end
