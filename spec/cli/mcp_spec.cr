require "../spec_helper"

# `gori mcp`'s own words about its catalogue: the `--tools` help and the start-up line (#1137).
# Both used to carry numbers — "~43k tokens" in the help, "all 179 tools" on a 62-tool
# read-only server — and both were wrong by the time anyone checked. The help now states no
# size at all, and the start-up line measures the listing it is about to serve.

private def banner(spec : String?, read_only = false) : String
  filter = spec.try do |sp|
    Gori::MCP::ToolFilter.parse(sp, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
  end
  server = Gori::MCP::Server.new(allow_actions: !read_only, verify_upstream: true, tool_filter: filter)
  advertised = Gori::MCP::Tools.served_names(filter, !read_only)
  Gori::CLI.mcp_catalogue_banner(filter, read_only, advertised, server.catalogue_bytes)
end

private def kb_of(spec : String?, allow_actions = true) : Int32
  filter = spec.try do |sp|
    Gori::MCP::ToolFilter.parse(sp, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
  end
  Gori::MCP::Tools.catalogue_kb(Gori::MCP::Tools.catalogue_json(filter, allow_actions).bytesize)
end

describe "gori mcp catalogue wording" do
  total = Gori::MCP::Tools::TOOL_NAMES.size

  describe "--tools help" do
    help = Gori::CLI.mcp_tools_help

    it "names every profile beside its summary" do
      Gori::MCP::ToolFilter::PROFILES.each do |profile|
        # At least two spaces between name and summary: a fixed-width `ljust` pads only a
        # SHORTER value, so a long name used to run straight into its text.
        help.should match(/@#{profile.name} {2,}#{Regex.escape(profile.summary)}/)
      end
    end

    it "states no size, since a compiled-in number is the one that drifts" do
      help.should_not match(/\d\s*(KB|tokens|k\b)/)
    end

    it "states the install default and how to install every tool" do
      help.should contain("--install-* entry defaults to @recon")
      help.should contain(%(--tools="*" installs every tool))
    end

    it "explains required companions and conflicting exclusions" do
      help.should contain("Required companions are included automatically")
      help.should contain("conflicting explicit exclusions are refused")
    end
  end

  describe "the start-up line" do
    it "weighs the whole catalogue and points at the profiles" do
      line = banner(nil)
      line.should contain("advertising all #{total} tools (tools/list ~#{kb_of(nil)} KB)")
      line.should contain(Gori::MCP::ToolFilter.profile_names)
    end

    # The gate is part of the count AND the weight: a read-only server is a smaller catalogue.
    it "counts and weighs what --read-only actually serves" do
      served = Gori::MCP::Tools.served_names(nil, allow_actions: false).size
      banner(nil, read_only: true).should contain(
        "advertising #{served} of #{total} tools (--read-only) (tools/list ~#{kb_of(nil, false)} KB)")
    end

    it "weighs a profile" do
      served = Gori::MCP::ToolFilter::MINIMAL.size
      banner("@minimal").should contain(
        "--tools=@minimal advertises #{served} of #{total} tools (tools/list ~#{kb_of("@minimal")} KB)")
    end

    # A one-tool spec is a few hundred bytes, which rounds to zero KB: the line whose job is
    # the cost said there was none.
    it "says bytes, not ~0 KB, for a catalogue under half a KB" do
      line = banner("list_custom_colors")
      line.should_not contain("~0 KB")
      line.should match(/tools\/list \d+ bytes/)
    end
  end
end

module Gori::CLI
  class McpArgumentErrorForSpec < Exception
  end

  def self.mcp_args_for_spec(args : Array(String)) : Nil
    run_mcp(args, on_arg_error: ->(message : String) { raise McpArgumentErrorForSpec.new(message) })
  end
end

{% if flag?(:unix) %}
  module Gori::CLI
    def self.approval_stream_for_spec?(fd : Int32) : Bool
      mcp_approval_stream?(fd)
    end
  end

  describe "gori mcp --approval-fd" do
    it "requires a stream pair so host disconnects produce EOF" do
      UNIXSocket.pair do |socket, _|
        Gori::CLI.approval_stream_for_spec?(socket.fd).should be_true
      end
      UNIXSocket.pair(Socket::Type::DGRAM) do |socket, _|
        Gori::CLI.approval_stream_for_spec?(socket.fd).should be_false
      end
    end
  end
{% end %}

describe "gori mcp arguments" do
  it "refuses stray positional arguments before and after the separator" do
    [%w[project-name --no-project], %w[--no-project -- project-name]].each do |args|
      expect_raises(Gori::CLI::McpArgumentErrorForSpec, %(takes no arguments (got "project-name"))) do
        Gori::CLI.mcp_args_for_spec(args)
      end
    end
  end

  it "refuses empty option values before running the server" do
    %w[--db --project --workspace --tools --since --approval-fd].each do |flag|
      expect_raises(Gori::CLI::McpArgumentErrorForSpec, "#{flag} needs a non-empty value") do
        Gori::CLI.mcp_args_for_spec([flag, "", "unexpected-positional"])
      end
    end
  end

  it "refuses blank selectors and an empty filter even when pinning adds exclusions" do
    %w[--db --project --workspace].each do |flag|
      expect_raises(Gori::CLI::McpArgumentErrorForSpec, "#{flag} needs a non-empty value") do
        Gori::CLI.mcp_args_for_spec(["#{flag}=  ", "--pin-project", "unexpected-positional"])
      end
    end
    expect_raises(Gori::CLI::McpArgumentErrorForSpec, "no tool patterns") do
      Gori::CLI.mcp_args_for_spec(["--tools=, ,", "--pin-project", "unexpected-positional"])
    end
  end

  it "does not consume a following option as a missing value" do
    %w[--db --project --workspace --tools --since --approval-fd].each do |flag|
      %w[--read-only --pin-project --install-codex --tools=@notes --].each do |other|
        expect_raises(Gori::CLI::McpArgumentErrorForSpec, "missing value for #{flag}") do
          Gori::CLI.mcp_args_for_spec([flag, other, "unexpected-positional"])
        end
      end
    end
  end

  it "keeps explicit flag-like names and separate subtraction patterns" do
    expect_raises(Gori::CLI::McpArgumentErrorForSpec, "takes no arguments") do
      Gori::CLI.mcp_args_for_spec(%w[--project=--read-only --tools -delete_note unexpected-positional])
    end
  end

  it "refuses repeated project selectors in either option form" do
    %w[--db --project --workspace].each do |flag|
      expect_raises(Gori::CLI::McpArgumentErrorForSpec, "#{flag} may only be specified once") do
        Gori::CLI.mcp_args_for_spec(["#{flag}=first", flag, "second", "unexpected-positional"])
      end
    end
  end
end

describe "gori mcp --workspace" do
  it "runs beside --pin-project and the tool flags, which select nothing" do
    Gori::CLI.mcp_workspace_conflict("/w", nil, nil, false, false).should be_nil
    Gori::CLI.mcp_workspace_conflict(nil, "/x.db", "p", true, true).should be_nil
    Gori::CLI.mcp_workspace_conflict("", "/x.db", nil, false, false).should be_nil
  end

  it "refuses every other selector, naming each one given" do
    Gori::CLI.mcp_workspace_conflict("/w", "/x.db", nil, false, false)
      .should eq("gori mcp: --workspace cannot be combined with --db")
    Gori::CLI.mcp_workspace_conflict("/w", "/x.db", "p", true, true)
      .should eq("gori mcp: --workspace cannot be combined with --db/--project/--use-active-project/--no-project")
  end
end

describe "gori mcp --pin-project" do
  it "withholds only real tools, so the pin never aborts as a misspelled --tools term (#1508)" do
    Gori::CLI::MCP_PIN_EXCLUDES.each { |t| Gori::MCP::Tools::TOOL_NAMES.should contain(t) }
  end
end

# The installers write `--tools=@recon` when none is passed (2026-11-20), so no flag an install
# accepts may turn that default into a refusal the operator never asked for.
describe "gori mcp install default (@recon)" do
  spec = Gori::MCP::Install::DEFAULT_TOOLS

  it "serves read tools under --read-only, so the empty-catalogue refusal never fires" do
    filter = Gori::MCP::ToolFilter.parse(spec, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES).as(Gori::MCP::ToolFilter)
    Gori::MCP::Tools.served_names(filter, allow_actions: false).should_not be_empty
    # Every Preferences group off still leaves the read tools, which belong to none.
    all_groups = Gori::Settings::MCP_PERMISSIONS.map(&.key).to_set
    Gori::MCP::Tools.served_names(filter, false, all_groups).should_not be_empty
  end

  it "keeps a project picker, so a --no-project start can still bind" do
    Gori::MCP::Tools::PROJECT_PICKERS.all? { |t| Gori::MCP::ToolFilter::RECON.includes?(t) }.should be_true
  end

  it "composes with --pin-project's subtractions without a companion conflict" do
    pinned = "#{spec},#{Gori::CLI::MCP_PIN_EXCLUDES.join(',') { |t| "-#{t}" }}"
    Gori::MCP::ToolFilter.parse(pinned, Gori::MCP::Tools::TOOL_NAMES,
      Gori::MCP::Tools::TOOL_DEPENDENCIES).should be_a(Gori::MCP::ToolFilter)
  end
end

describe "gori mcp installed command display" do
  it "quotes shell globs and paths with spaces without changing argv" do
    Gori::CLI.mcp_install_display_arg("--tools=*").should eq(%("--tools=*"))
    Gori::CLI.mcp_install_display_arg("--db=/tmp/my project.db").should eq(%("--db=/tmp/my project.db"))
    Gori::CLI.mcp_install_display_arg("--read-only").should eq("--read-only")
  end
end

describe "gori mcp installation results" do
  it "only reports an installed command when at least one target succeeded" do
    args = Gori::MCP::Install.build_args
    failed = Gori::MCP::Install::Outcome.new("pi", nil, "invalid config", args)
    installed = Gori::MCP::Install::Outcome.new("codex", "config.toml", nil, args)
    output = IO::Memory.new
    error = IO::Memory.new
    Gori::CLI.report_mcp_install([failed], "gori", nil, false, output, error).should be_false
    output.to_s.should be_empty
    error.to_s.should contain("pi: invalid config")

    missing = File.tempname("missing", ".db")
    Gori::CLI.report_mcp_install([failed, installed], "gori", missing, true, output, error).should be_false
    output.to_s.scan("Command: ").size.should eq(1)
    output.to_s.should contain("Tools: the @recon profile")
    error.to_s.should contain("--pin-project prevents the installed server from starting")
    error.to_s.should_not contain("starts unbound")
  end
end
