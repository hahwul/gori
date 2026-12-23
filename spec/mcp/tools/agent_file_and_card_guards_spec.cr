require "../../spec_helper"
require "../../support/mcp_harness"
require "file_utils"
require "http/server"

# What captured text can steer an agent into (#1585's threat): writing a start-up file, reading
# gori's own files out through a payload, or an answer the operator gave to something else.

private def ask_guard_tools(store, *keys : String) : Gori::MCP::Tools
  Gori::MCP::Tools.new(store, allow_actions: true, verify_upstream: false, asked_permissions: keys.to_set)
end

private def guard_call(tools, name : String, args) : Gori::MCP::Tools::Result
  tools.call(name, JSON.parse(args.to_json))
end

private def card(store) : Gori::AgentQuestion
  store.open_agent_questions(0_i64, Time.utc.to_unix_ms * 1000).last
end

private def card_detail(store) : String
  card(store).detail || ""
end

describe "MCP agent guards" do
  it "writes an OpenAPI export only to a visible .json/.yaml/.yml file" do
    with_store do |store|
      mcp_seed_flow(store, "/users")
      dir = File.tempname("gori-oas-name")
      Dir.mkdir_p(dir)
      begin
        tools = tools_for(store)
        [".zshenv", "run.sh", "Makefile", ".hidden.yaml"].each do |name|
          path = File.join(dir, name)
          r = guard_call(tools, "export_openapi", {output_path: path, format: "yaml"})
          r.field.should eq("output_path")
          File.exists?(path).should be_false
        end
        guard_call(tools, "export_openapi", {output_path: File.join(dir, "API.YAML")}).is_error.should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
