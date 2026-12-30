require "../spec_helper"

# #1389: an unknown option dumped the command's whole usage after the flag, and an unknown
# `gori run` subcommand printed the ~80-line help to STDOUT — into the pipe a script was
# reading. Both are now one refusal naming the typo, the nearest real name, and `--help`.
private def refusal_for(args : Array(String), with_unknown_args : Bool) : String
  message = ""
  parser = OptionParser.new do |p|
    p.on("--format=FMT", "Output") { }
    p.on("--project=NAME", "Project") { }
    p.on("-k", "--insecure-upstream", "TLS") { }
    p.unknown_args { |_, _| } if with_unknown_args
    p.invalid_option { |f| message = Gori::CLI.unknown_option_message("gori run demo", f, p) }
  end
  parser.parse(args)
  message
end

describe "unknown options and subcommands (#1389)" do
  # OptionParser takes everything up to the LAST `=` as the flag's name, so `--x=A=B` registers
  # `--x=A` and the real `--x` is refused as unknown. Spell such a value after a space.
  it "registers no flag whose value spells a second =" do
    root = Path[__DIR__].join("../../src/gori/cli").to_posix
    found = Dir.glob("#{root}/**/*.cr").flat_map { |path| File.read(path).scan(/"--[a-z-]+=[^" ]*=[^" ]*"/).map(&.[0]) }
    found.should be_empty
  end

  it "lets run route parser failures without losing the diagnostic" do
    parser = Gori::CLI.option_parser("gori run history", "gori run history: ",
      on_error: ->(message : String) { raise ArgumentError.new(message) }) do |p|
      p.on("--limit=N", "Maximum number of flows") { }
    end
    expect_raises(ArgumentError, "gori run history: missing value for --limit") do
      parser.parse(["--limit"])
    end
    error = expect_raises(ArgumentError, /gori run history: unknown option: --lmit/) do
      parser.parse(["--lmit", "3"])
    end
    error.message.not_nil!.should contain("did you mean --limit?")
  end

  it "names the nearest flag and --help, not the usage — with or without an unknown_args handler" do
    [true, false].each do |with_unknown_args|
      msg = refusal_for(["--fomat", "json"], with_unknown_args)
      msg.should eq("gori run demo: unknown option: --fomat — did you mean --format?\n" \
                    "Run 'gori run demo --help' for its options.")
      msg.should_not contain("Output") # the usage is not appended any more
    end
  end

  it "suggests nothing for a flag nowhere near one, or for a short flag" do
    refusal_for(["--zzzzzz"], false).should_not contain("did you mean")
    Gori::CLI.nearest_flag("-x", ["-k", "--insecure-upstream"]).should be_nil
    Gori::CLI.nearest_flag("--projct=a", ["--project"]).should eq("--project")
  end

  it "reads the habits other tools leave: one dash, a flag's first half, a filter field" do
    message = ""
    parse = ->(args : Array(String), query : String) {
      OptionParser.new do |p|
        p.on("--mc=SPEC", "Match status") { }
        p.on("--sort=FIELD", "Sort") { }
        p.on("--request-file=FILE", "Raw request") { }
        p.on("--request-stdin", "Raw request") { }
        p.on("-qX", query, "Filter") { }
        p.invalid_option { |f| message = Gori::CLI.unknown_option_message("gori run demo", f, p) }
      end.parse(args)
      message.lines.first
    }
    parse.call(["-mc", "200"], "--query=QL").should end_with("— did you mean --mc?")
    parse.call(["--request", "x"], "--query=QL").should end_with("— did you mean --request-file or --request-stdin?")
    parse.call(["--status", "200"], "--query=QL").should end_with("— filter with -q 'status:…'")
    parse.call(["--host=a.test"], "--query=QL").should end_with("— filter with -q 'host:a.test'")
    # A command whose -q is not QL is not told to write QL.
    parse.call(["--status", "200"], "--query=TEXT").should_not contain("filter with")
  end

  it "says the order when an override's IP and host are swapped" do
    hint = Gori::CLI::Run.override_order_hint("127.0.0.1", "a.test", flag: nil)
    hint.should eq(" — the order is IP HOST: `add 127.0.0.1 a.test`")
    Gori::CLI::Run.override_order_hint("127.0.0.1", "a.test", flag: "127.0.0.1").should be_nil
    Gori::CLI::Run.override_order_hint("b.test", "a.test", flag: nil).should be_nil
  end

  it "reads an id as gori prints it" do
    Gori::CLI::Run.id_value("#58").should eq(58)
    Gori::CLI::Run.id_value("58").should eq(58)
    {"##58", "#", "x", ""}.each { |v| Gori::CLI::Run.id_value(v).should be_nil }
  end

  it "keeps command paths in declaration order and stops at the first placeholder" do
    paths = Gori::CLI::Run::SUBCOMMANDS.flat_map do |name, _|
      words = name.split.take_while(&.matches?(/\A[a-z][a-z-]*\z/))
      [words.first, words.join(' ')]
    end
    Gori::CLI::Run::COMMAND_PATHS.should eq(paths.uniq)
  end

  it "preserves every help row including the space after an overlong name" do
    rows = Gori::CLI::Run::SUBCOMMANDS.map do |name, desc|
      "  #{name.ljust(Gori::CLI::Run::SUBCMD_COL_W - 1)} #{desc}"
    end
    Gori::CLI::Run::HELP_ROWS.should eq(rows.join('\n'))
  end

  it "suggests the nearest subcommand" do
    msg = Gori::CLI::Run.unknown_verb_message("gori run", "histroy", ["history", "fuzz", "mine"])
    msg.should start_with("gori run: unknown subcommand 'histroy' — did you mean 'history'?")
    Gori::CLI::Run.nearest_name("zzz", ["history"]).should be_nil
    Gori::CLI::Run::SUBCOMMAND_NAMES.should contain("history")
  end

  # The class gate. A handler that interpolates the parser (`#{p}`) is the old whole-usage
  # dump; one that skips the helper loses the suggestion. New commands copy their neighbours.
  it "routes every invalid_option handler through CLI.unknown_option_message" do
    root = File.join(__DIR__, "..", "..", "src", "gori")
    stray = [] of String
    glob_files(root, "**", "*.cr").sort.each do |path|
      File.read_lines(path).each_with_index do |line, i|
        next if line.lstrip.starts_with?('#')
        next unless line.includes?(".invalid_option")
        stray << "#{path.sub(root, "src/gori")}:#{i + 1}" unless line.includes?("unknown_option_message(")
      end
    end
    stray.should eq([] of String)
  end
end

# An agent that knows gori's MCP tool names guesses them as `gori run` subcommands
# (`gori run list_history`) and got a bare refusal: the near-typo suggestion only reaches edit
# distance 2. The refusal now names the CLI spelling of the MCP name, and only ever a command
# `gori run -h` lists.
describe "an MCP tool name as a gori run subcommand" do
  it "names the CLI command for the MCP names agents reach for" do
    {
      "list_history" => "history", "get_flow" => "show", "send_request" => "send",
      "export_openapi" => "sitemap export", "list_params" => "sitemap params",
      "race_requests" => "repeater race", "timing_requests" => "repeater timing",
      "run_retest" => "retest run", "create_repeater" => "repeater create",
      "list_issues" => "issues", "get_issue" => "issues show", "probe_scan" => "probe",
      "probe_issues" => "probe issues", "fuzz_start" => "fuzz", "list_sitemap" => "sitemap",
      "switch_project" => "project switch", "import_project" => "project import",
      "list_session_slots" => "session", "create_rule" => "rewriter",
      "create_color_rule" => "colormarker", "add_scope_rule" => "project scope",
      "list_host_overrides" => "project host-override", "cache_deception_check" => "cache-deception",
      "cache_poisoning_check" => "cache-poisoning",
      "graphql_schema" => "graphql schema", "list_probe_rules" => "probe rules",
      "get_repeater_context" => "repeater show",
    }.each do |tool, path|
      {tool, tool.tr("_", "-"), tool.upcase}.each do |word|
        Gori::CLI::Run.cli_spelling(word).should eq(path), failure_message: "#{word} → #{path}"
      end
    end
  end

  it "suggests only a listed command for every MCP tool, and nothing for one with no CLI side" do
    Gori::MCP::Tools::TOOL_NAMES.each do |tool|
      next unless path = Gori::CLI::Run.cli_spelling(tool)
      Gori::CLI::Run::COMMAND_PATHS.should contain(path)
      Gori::CLI::Run::SUBCOMMAND_NAMES.should contain(path.split.first)
    end
    Gori::CLI::Run::MCP_TOOL_PATHS.each_value { |path| Gori::CLI::Run::COMMAND_PATHS.should contain(path) }
    Gori::CLI::Run::MCP_NOUNS.each_value { |path| Gori::CLI::Run::COMMAND_PATHS.should contain(path) }
    %w[list_events ql_reference list_jobs get_current_context].each do |tool|
      Gori::CLI::Run.cli_spelling(tool).should be_nil
    end
  end

  it "says it in the one-line refusal, after the near-typo suggestion" do
    msg = Gori::CLI::Run.unknown_verb_message("gori run", "list-history", Gori::CLI::Run::SUBCOMMAND_NAMES)
    msg.should eq("gori run: unknown subcommand 'list-history' — the CLI spells that 'gori run history'\n" \
                  "Run 'gori run --help' for the list.")
    Gori::CLI::Run.unknown_verb_message("gori run repeater", "list_repeaters", %w[list show])
      .should start_with("gori run repeater: unknown subcommand 'list_repeaters' — the CLI spells that 'gori run repeater list'")
    # A subcommand's unknown verb is answered only with that subcommand's own verbs: `repeater
    # send-ws` is not the top-level `gori run send`.
    Gori::CLI::Run.unknown_verb_message("gori run repeater", "send-ws", %w[list show])
      .should eq("gori run repeater: unknown subcommand 'send-ws'\nRun 'gori run repeater --help' for the list.")
    Gori::CLI::Run.cli_spelling("send_request", "repeater").should be_nil
    # A bare word is a typo or another command's verb, never an MCP name.
    Gori::CLI::Run.cli_spelling("show").should be_nil
    Gori::CLI::Run.cli_spelling("--list_history").should be_nil
  end
end
