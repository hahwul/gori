require "../spec_helper"
require "../support/mcp_harness"

# An UNBOUND server whose catalogue was narrowed by `--tools` (#1136, #1142).
#
# Two different mistakes used to arrive as the same sentence. `Tools#call` ran the project
# gate before it had decided what the NAME was, so on an unbound server a typo and a tool
# the filter had removed both came back "no project bound; call list_projects,
# create_project, or switch_project first" — sending the agent to bind a project so it could
# retry a call that was never going to exist. And that recovery named three tools whatever
# the server was serving, two of which then answered `-32602 unknown tool`.
#
# So: classify the name first (it belongs to the transport, which turns UNKNOWN_TOOL into
# -32602), and name only the binders `tools/list` actually carries.
private def unbound_tools(spec : String?, allow_actions = true, &)
  root = File.tempname("gori-unbound-filter")
  Dir.mkdir_p(root)
  prev = ENV["GORI_HOME"]?
  ENV["GORI_HOME"] = root
  filter = spec.try do |s|
    f = Gori::MCP::ToolFilter.parse(s, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES)
    fail "expected a filter, got: #{f}" unless f.is_a?(Gori::MCP::ToolFilter)
    f
  end
  begin
    yield Gori::MCP::Tools.new(nil, allow_actions: allow_actions, verify_upstream: false,
      selection_source: "unbound", tool_filter: filter)
  ensure
    prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(root)
  end
end

# `instructions` is assembled by the Server, which builds its own Tools — so this reaches it
# the way a client does: one `server/discover`, answered in both eras and needing no handshake.
private def unbound_instructions(spec : String) : String
  filter = Gori::MCP::ToolFilter.parse(spec, Gori::MCP::Tools::TOOL_NAMES,
    Gori::MCP::Tools::TOOL_DEPENDENCIES)
  fail "expected a filter, got: #{filter}" unless filter.is_a?(Gori::MCP::ToolFilter)
  input = IO::Memory.new(%({"jsonrpc":"2.0","id":1,"method":"server/discover"}\n))
  output = IO::Memory.new
  Gori::MCP::Server.new(nil, allow_actions: true, verify_upstream: false,
    selection_source: "unbound", tool_filter: filter, input: input, output: output).run
  JSON.parse(output.to_s.each_line.reject(&.strip.empty?).first)["result"]["instructions"].as_s
end

# Walk native paths directly so Windows separators aren't interpreted as glob escapes.
private def project_file_snapshot(root : String, files = {} of String => String) : Hash(String, String)
  Dir.each_child(root) do |name|
    path = File.join(root, name)
    next if File.symlink?(path)
    if File.directory?(path)
      project_file_snapshot(path, files)
    elsif File.file?(path)
      # `-shm` is SQLite's WAL lock table, not project data: a reader rewrites it on open.
      next if name.ends_with?("-shm")
      files[path] = Digest::SHA256.hexdigest(File.read(path))
    end
  end
  files
end

describe "MCP unbound server with a filtered catalogue" do
  it "names invalid project search fields without returning a wider listing" do
    unbound_tools("list_projects", allow_actions: false) do |tools|
      Gori::ProjectRegistry.new(Gori::Paths.projects_dir).create("Private")
      {
        %({"offset":1.25,"limit":false}) => "offset",
        %({"offset":"0","limit":false})  => "limit",
        %({"query":{}})                  => "query",
      }.each do |args, field|
        result = tools.call("list_projects", JSON.parse(args))
        result.error_code.should eq("INVALID_ARGUMENT")
        result.field.should eq(field)
        result.text.should_not contain("Private")
      end
      mcp_ok_json(tools, "list_projects", %({"offset":0,"limit":1,"query":"absent"}))["returned"].as_i.should eq(0)
      tools.current_store.should be_nil
    end
  end

  it "keeps read-only project searches unbound and preserves project files" do
    unbound_tools("list_projects,project_info,create_project,switch_project", allow_actions: false) do |tools|
      root = Gori::Paths.projects_dir
      registry = Gori::ProjectRegistry.new(root)
      registry.create("한글 프로젝트", "Original", ["local"])
      registry.create("Dawn")
      registry.create("Daisy")
      before = project_file_snapshot(root)
      before.should_not be_empty
      match = mcp_ok_json(tools, "list_projects", %({"query":"한글"}))
      match["projects"].as_a.map(&.["name"].as_s).should eq(["한글 프로젝트"])
      missing = mcp_ok_json(tools, "list_projects", %({"query":"absent"}))
      missing["total"].as_i.should eq(0)
      missing["total_projects"].as_i.should eq(3)
      past = mcp_ok_json(tools, "list_projects", %({"offset":3}))
      past["returned"].as_i.should eq(0)
      past["total"].as_i.should eq(3)
      past["has_more"].as_bool.should be_false
      mcp_ok_json(tools, "project_info", "{}")["bound"].as_bool.should be_false
      project_file_snapshot(root).should eq(before)
    end
  end

  it "never treats an unbound lookup as consent to write a project" do
    {"project_info,create_project", "project_info,list_projects,create_project,switch_project"}.each do |filter|
      unbound_instructions(filter).should contain("Use create_project only for an explicitly requested write")
      unbound_tools(filter, allow_actions: false) do |tools|
        info = mcp_ok_json(tools, "project_info", "{}")
        info["bound"].as_bool.should be_false
        info["note"].as_s.downcase.should contain("use create_project only for an explicitly requested write")
        info["note"].as_s.should_not contain("call create_project")
      end
    end
  end

  it "keeps an unknown name and a filtered-out tool as UNKNOWN_TOOL, not NO_PROJECT" do
    unbound_tools("list_projects") do |tools|
      typo = tools.call("not_a_tool", JSON.parse("{}"))
      typo.is_error.should be_true
      typo.error_code.should eq("UNKNOWN_TOOL")

      # A REAL tool the filter removed. It needs a project too, which is exactly why the
      # old order hid it: the gate answered before the filter was consulted.
      hidden = tools.call("get_flow", JSON.parse(%({"id":1})))
      hidden.is_error.should be_true
      hidden.error_code.should eq("UNKNOWN_TOOL")
      hidden.text.should contain("--tools=")
    end
  end

  it "still answers NO_PROJECT for a SERVED tool that needs a project" do
    unbound_tools("list_*,switch_project") do |tools|
      r = tools.call("list_history", JSON.parse("{}"))
      r.is_error.should be_true
      r.error_code.should eq("NO_PROJECT")
      # …and the recovery names only what this server serves.
      r.text.should contain("list_projects, switch_project")
      r.text.should_not contain("create_project")
    end
  end

  it "names all three binders when the catalogue is whole" do
    unbound_tools(nil) do |tools|
      r = tools.call("list_history", JSON.parse("{}"))
      r.error_code.should eq("NO_PROJECT")
      %w[list_projects create_project switch_project].each { |n| r.text.should contain(n) }
    end
  end

  # `list_projects` LISTS; it binds nothing. A server that serves it alone can hand the agent
  # a page of projects and then refuse every one of them, which is the retry loop this pair of
  # issues exists to stop — arrived at from the other side. So the picker, not the lister,
  # decides whether a recovery exists.
  it "does not offer list_projects as a recovery when no picker is served" do
    unbound_tools("list_*") do |tools|
      tools.unbindable?.should be_true
      r = tools.call("list_history", JSON.parse("{}"))
      r.error_code.should eq("NO_PROJECT")
      r.text.should contain("no project-selection tool")
      r.text.should_not contain("call list_projects")
    end
  end

  it "says the recovery is the OPERATOR's when no binder is advertised at all" do
    unbound_tools("list_history,project_info") do |tools|
      r = tools.call("list_history", JSON.parse("{}"))
      r.error_code.should eq("NO_PROJECT")
      r.text.should contain("no project-selection tool")
      r.text.should contain("--project")

      # project_info is the tool an agent orients itself with, so it must not disagree.
      info = JSON.parse(tools.call("project_info", JSON.parse("{}")).text)
      info["bound"].as_bool.should be_false
      info["note"].as_s.should contain("no project-selection tool")
    end
  end

  # …and neither may `instructions`, which is the FIRST text the model reads. It used to drop
  # the recovery sentence whole here, so the model learned "no project is bound" and had to
  # discover one refusal at a time that nothing it could call would change that.
  it "says the same thing in the server instructions" do
    unbound_tools("list_history,project_info") do |tools|
      tools.unbindable?.should be_true
      text = unbound_instructions("list_history,project_info")
      text.should contain("No project is bound yet.")
      text.should contain("no project-selection tool")
    end
  end

  it "keeps the recovery clause in the tool DESCRIPTIONS honest too" do
    # `list_projects` and `project_info` are the two tools whose description tells an agent
    # how to leave the unbound state. They read the same sentence the error does, so a
    # server that has kept one binder cannot advertise three.
    unbound_tools("list_projects,project_info,switch_project") do |tools|
      described = JSON.parse(JSON.build { |j| tools.list(j) }).as_a
        .to_h { |t| {t["name"].as_s, t["description"].as_s} }
      recovery = "call list_projects, switch_project before traffic tools"
      described["list_projects"].should contain(recovery)
      described["project_info"].should contain("(bound:false), #{recovery}")
      described["switch_project"].should_not contain("create_project")
    end
  end

  it "keeps project descriptions and receipts usable when follow-up tools are filtered out" do
    unbound_tools("list_projects,switch_project", allow_actions: false) do |tools|
      description = "가" * 2_001
      Gori::ProjectRegistry.new(Gori::Paths.projects_dir).create("Sample", description)
      described = JSON.parse(JSON.build { |j| tools.list(j) }).as_a
        .to_h { |tool| {tool["name"].as_s, tool["description"].as_s} }
      described["switch_project"].should_not contain("project_info")

      previous_layer = Gori::Env.layer
      begin
        receipt = mcp_ok_json(tools, "switch_project", %({"project":"Sample"}))
        receipt["note"].as_s.should_not contain("project_info")
        receipt["description"].as_s.should eq(description[0, 2_000])
        receipt["description_truncated"].as_bool.should be_true
        receipt["description_next_call"]?.should be_nil
        receipt["description_note"].as_s.should contain("operator")

        unbound = mcp_ok_json(tools, "switch_project", %({"unbind":true}))
        unbound["note"].as_s.should_not contain("project_info")
        unbound["note"].as_s.should_not contain("delete_project")
      ensure
        tools.call("switch_project", JSON.parse(%({"unbind":true}))) if tools.current_store
        Gori::Env.layer = previous_layer
      end
    end

    unbound_tools("list_projects,create_project") do |tools|
      described = JSON.parse(JSON.build { |j| tools.list(j) }).as_a
        .to_h { |tool| {tool["name"].as_s, tool["description"].as_s} }
      described["list_projects"].should_not contain("before switch_project")
      described["create_project"].should_not contain("call switch_project")
    end
  end
end
