require "./spec_helper"
require "file_utils"

# Top-level `gori` dispatch (src/gori/cli.cr). Only the pure argv helpers are exercised
# here — CLI.run itself starts a TUI / server or calls `exit`, so it is not spec-callable.
#
# `global_version_flag?` is private; expose it the way the other CLI specs expose theirs
# (spec/cli/run/links_spec.cr does the same for resolve_link_ends / parse_id).
module Gori::CLI
  def self.extract_config_for_spec(argv : Array(String)) : {Array(String), String?}
    previous = Settings.path_override
    Settings.path_override = nil
    {extract_config_flag(argv), Settings.path_override}
  ensure
    Settings.path_override = previous
  end

  # Mirrors what CLI.run does: split off the top-level subcommand, then ask about the tail. Kept
  # at full-argv granularity so these cases read as real command lines.
  def self.global_version_flag_for_spec(argv : Array(String)) : Bool
    sub, subargs = split_subcommand(argv)
    global_version_flag?(sub, subargs)
  end

  def self.global_help_flag_for_spec(argv : Array(String)) : Bool
    sub, subargs = split_subcommand(argv)
    global_help_flag?(sub, subargs)
  end

  def self.tui_argument_error_for_spec(args : Array(String)) : String?
    parser = OptionParser.new { |p| p.on("--db=PATH", "Open a database") { } }
    tui_argument_error(parser, args)
  end

  def self.tui_path_option_for_spec(option : String, value : String) : String
    tui_path_option(option, value)
  end

  # `gori settings` helpers. Only the PURE ones are reachable: the guards themselves end in
  # `abort`, which calls `exit` and is not catchable, so each of these is the decision the
  # abort is made on rather than the abort itself.
  def self.unknown_settings_verb_for_spec(args : Array(String)) : Bool
    unknown_settings_verb?(args)
  end

  def self.parse_sections_value_for_spec(value : String) : Array(String)
    parse_sections_value(value)
  end

  def self.unknown_sections_for_spec(list : Array(String)) : Array(String)
    unknown_sections(list)
  end

  # What the guards actually decide on. Routed through the PRODUCTION `stray_args` — its
  # `unknown_args` wiring included — so dropping the `after` half again fails these examples;
  # re-implementing the join here would have specced the spec. Only the parser is local, shaped
  # like bare `gori settings`'s, since the guards themselves end in `abort` (not catchable).
  # `edit` comes back too so that case can pin the ENTIRE original failure: nothing left over
  # AND the flag never fired — i.e. "printed the path and exited 0".
  def self.settings_argv_for_spec(args : Array(String)) : {Array(String), Bool}
    edit = false
    parser = OptionParser.new do |p|
      p.on("--edit", "Open the settings file in your editor") { edit = true }
      p.on("-h", "--help", "Show this help") { }
    end
    {stray_args(parser, args), edit}
  end

  # Same call, `import`'s parser — where the leftovers are FILENAMES rather than an error.
  def self.import_files_for_spec(args : Array(String)) : Array(String)
    parser = OptionParser.new do |p|
      p.on("--sections=LIST", "Sections to apply") { }
      p.on("--dry-run", "Print what would be applied") { }
      p.on("-h", "--help", "Show this help") { }
    end
    stray_args(parser, args)
  end

  def self.same_file_for_spec(a : String, b : String) : Bool
    same_file?(a, b)
  end

  # The profile execution report (#842). Both wordings are pure by design — the guards around
  # them end in `abort`, which is not catchable — so what a spec can reach is the sentence
  # itself, which is the part that has to be right.
  def self.command_report_for_spec(found : Array(Settings::CommandEntry), dry : Bool,
                                   allowed : Bool = false) : Array(String)
    command_report(found, dry, allowed)
  end

  def self.exported_commands_note_for_spec(rules : Array(Settings::CommandEntry)) : String
    exported_commands_note(rules)
  end

  def self.printable_for_spec(s : String) : String
    printable(s)
  end
end

describe Gori::CLI, ".local_reference?" do
  it "admits only the direct help and section queries with one complete config option" do
    [%w[run --help], %w[tui -h], %w[mcp --help], %w[settings --help], %w[settings sections]].each do |words|
      [%w[--config profile.json], %w[--config=profile.json]].each do |flag|
        3.times do |i|
          args = words.first(i) + flag + words[i..]
          before = args.dup
          Gori::CLI.local_reference?(args).should be_true
          args.should eq(before)
        end
      end
    end
    [%w[--config x settings --edit], %w[run --config x notes], %w[tui --config --help],
     %w[settings sections --config=], %w[settings sections --config --help],
     %w[--config x mcp --project], %w[tui --help --config=x --config=y],
     %w[tui --config=x -- --help], %w[help --config=x tui], %w[--config=x help run]].each do |args|
      Gori::CLI.local_reference?(args).should be_false
    end
  end

  it "uses local list help for exact topics in either order" do
    [%w[run help], %w[help run]].each do |prefix|
      %w[notes views].each do |topic|
        Gori::CLI.local_reference?(prefix + [topic, "list"]).should be_true
        Gori::CLI.local_reference?(prefix + [topic, "list", "extra"]).should be_false
        Gori::CLI.local_reference?(prefix + [topic, "create"]).should be_false
      end
    end
  end

  it "recognizes complete local help and section listing requests without consuming the arguments" do
    [%w[mcp --help], %w[mcp -h], %w[tui --help], %w[tui -h], %w[settings --help], %w[settings -h],
     %w[help mcp], %w[help tui], %w[help settings], %w[help run], %w[settings sections],
     %w[settings sections --help], %w[settings sections -h], %w[help settings sections],
     %w[help run history], %w[help run notes], %w[help run views],
     %w[run help history], %w[run help notes], %w[run help views]].each do |args|
      original = args.dup
      Gori::CLI.local_reference?(args).should be_true
      args.should eq(original)
    end
  end

  it "leaves extra words, option values, separators and incomplete overrides to the full dispatcher" do
    Gori::CLI.local_reference?([] of String).should be_false
    [%w[help], %w[tui], %w[mcp], %w[settings], %w[settings --edit], %w[settings sections extra],
     %w[settings sections --], %w[settings sections --config], %w[help settings import],
     %w[--config x tui --help extra], %w[tui --db --help], %w[mcp --project --help], %w[mcp -- --help],
     %w[run --version], %w[run help], %w[run help notes create], %w[help run notes delete],
     %w[run notes --help], %w[run notes create], %w[help help tui], %w[--help tui]].each do |args|
      Gori::CLI.local_reference?(args).should be_false
    end
  end
end

module Gori::CLI
  def self.settings_section_list_for_spec(present : Array(String)) : String
    settings_section_list(present)
  end
end

describe "gori settings sections" do
  it "prints the same rows for arbitrary serialization order, repeated and unknown keys" do
    keys = Gori::Settings::SECTION_KEYS
    keys.size.succ.times do |n|
      present = keys.first(n)
      expected = keys.map do |key|
        labels = [] of String
        labels << "holds secrets — excluded unless named" if Gori::Settings::SECRET_SECTIONS.includes?(key)
        labels << "can carry commands" if Gori::Settings::COMMAND_SECTIONS.includes?(key)
        labels << "gated on import (password_env)" if key == "upstream_rules"
        labels << "not set — at its default" unless present.includes?(key)
        labels.empty? ? key : "#{key}  (#{labels.join("; ")})"
      end
      mixed = present.reverse + ["extra"] + present
      [present, mixed].each do |input|
        Gori::CLI.settings_section_list_for_spec(input).should eq(expected.join("\n") + "\n")
      end
    end
  end

  it "keeps label order, punctuation and default markers independent between sections" do
    rows = Gori::CLI.settings_section_list_for_spec(%w[theme editor upstream_rules])
    rows.ends_with?('\n').should be_true
    rows.lines.map(&.split(' ', 2).first).should eq(Gori::Settings::SECTION_KEYS)
    rows.lines.should contain("theme")
    rows.lines.should contain("editor  (can carry commands)")
    rows.lines.should contain("upstream_rules  (gated on import (password_env))")
    rows.lines.should contain("decoder  (holds secrets — excluded unless named; can carry commands; not set — at its default)")
    rows.lines.should contain("network  (not set — at its default)")
  end
end

describe Gori::CLI, ".local_listing?" do
  it "recognizes local listings without consuming any arguments" do
    [%w[run], %w[run --help], %w[run help], %w[run -h], %w[run history --json],
     %w[run ls --db=X --limit 2], %w[run views --project X list --scope global],
     %w[run notes list --db X], %w[run views], %w[run notes --json]].each do |args|
      original = args.dup
      Gori::CLI.local_listing?(args).should be_true
      args.should eq(original)
    end
  end

  it "leaves overrides, mutations and unrelated commands on the full startup path" do
    [%w[run views --db X rm], %w[run notes --project=X update], %w[run ls --db X clear],
     %w[run notes create], %w[run history delete], %w[run history show 1],
     %w[run views --config config.json list], %w[run notes --config=X],
     %w[run help views], %w[run --db X views], %w[mcp], %w[tui], %w[help]].each do |args|
      Gori::CLI.local_listing?(args).should be_false
    end
  end

  it "still gives the parser a private array when no flags need moving" do
    args = %w[run history --format json]
    stripped, _ = Gori::CLI.extract_config_for_spec(args)
    stripped.clear
    Gori::CLI::Run.hoist_target_flags(args).clear
    args.should eq(%w[run history --format json])
  end
end

describe "gori doctor dispatch" do
  it "allows only the two complete requests to skip application startup" do
    Gori::CLI.standalone_info(%w[doctor]).should eq(:doctor)
    Gori::CLI.standalone_info(%w[doctor --report]).should eq(:doctor)
    Gori::CLI.standalone_info(%w[doctor --report --version]).should eq(:version)
    [%w[doctor extra], %w[doctor -- --report], %w[doctor --report extra],
     %w[doctor --config], %w[run doctor], %w[--db doctor]].each do |args|
      Gori::CLI.standalone_info(args).should be_nil
    end
  end

  it "advertises doctor and keeps the one-line version output" do
    stdout_captured { Gori::CLI.print_standalone_info(%w[--help]) }.should contain("doctor")
    stdout_captured { Gori::CLI.print_standalone_info(%w[--version]) }.should eq("gori #{Gori::VERSION}\n")
  end
end

describe "gori — global version flag" do
  it "handles standalone version and help before application startup" do
    %w[-v -V --version].each { |arg| Gori::CLI.standalone_info([arg]).should eq(:version) }
    %w[-h --help help].each { |arg| Gori::CLI.standalone_info([arg]).should eq(:help) }
    [[] of String, %w[--], %w[--config], %w[--config --help], %w[-- --version],
     %w[run --help], %w[help run], %w[tui], %w[--version --help]].each do |args|
      Gori::CLI.standalone_info(args).should be_nil
    end
  end

  it "recognizes a trailing global version without stealing values or nested options" do
    [%w[run --version], %w[mcp --read-only -V], %w[tui -v], %w[--help --version],
     %w[--db path -v], %w[mcp --project demo --version]].each do |args|
      Gori::CLI.standalone_info(args).should eq(:version)
    end
    [%w[run --db -v], %w[mcp --tools --version], %w[tui --port -V],
     %w[--config --version], %w[--config= --version], %w[run --config x -v],
     %w[run project list -v], %w[run -- -V], %w[tui --help]].each do |args|
      Gori::CLI.standalone_info(args).should be_nil
    end
  end

  it "claims a version flag standing alone" do
    Gori::CLI.global_version_flag_for_spec(["-v"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["-V"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["--version"]).should be_true
  end

  it "claims a version flag against a TOP-LEVEL subcommand" do
    # print_main_help promises version/help work "at the top level too", and one non-flag
    # token — the top-level subcommand — is still the top level.
    Gori::CLI.global_version_flag_for_spec(["run", "-v"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["run", "--version"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["mcp", "-V"]).should be_true
    # CLI.run strips `--config PATH` before asking, so the PATH never counts against the
    # one-non-flag-token budget — `gori --config x.json tui -v` arrives here as ["tui", "-v"].
    Gori::CLI.global_version_flag_for_spec(["tui", "-v"]).should be_true
  end

  # The regression this helper exists for: a bare `-v` ANYWHERE in argv used to print the
  # version and return 0 without running the command — a silent no-op with a SUCCESS status.
  it "leaves a NESTED subcommand's own -v alone" do
    # rewriter add / preview document `-vVALUE, --value=VALUE`; this used to create no rule
    # and still exit 0.
    Gori::CLI.global_version_flag_for_spec(
      ["run", "rewriter", "add", "--op", "set_header", "--find", "X", "-v", "boom"]).should be_false
    Gori::CLI.global_version_flag_for_spec(
      ["run", "rewriter", "preview", "-v", "x"]).should be_false
  end

  it "leaves a nested option VALUE that happens to be a version flag alone" do
    # These sent zero requests / encoded nothing, and reported success.
    Gori::CLI.global_version_flag_for_spec(
      ["run", "decoder", "base64-encode", "--input", "-v"]).should be_false
    Gori::CLI.global_version_flag_for_spec(
      ["run", "fuzz", "--payloads", "-v"]).should be_false
    Gori::CLI.global_version_flag_for_spec(
      ["run", "fuzz", "--payloads", "--version"]).should be_false
    Gori::CLI.global_version_flag_for_spec(
      ["run", "history", "--query", "-V"]).should be_false
  end

  it "does not claim a version flag once a nested subcommand has been named" do
    Gori::CLI.global_version_flag_for_spec(["run", "capture", "-v"]).should be_false
    Gori::CLI.global_version_flag_for_spec(["run", "show", "1", "--version"]).should be_false
  end

  # Regression: keying on subargs[0] ALONE was too narrow. A version flag after a top-level
  # subcommand's own flag reached that subcommand's parser and aborted with "unknown option",
  # while `--help` in the same position worked because every parser owns `-h` — and
  # print_main_help plus docs/reference/cli.md both promise version works at the top level.
  it "claims a version flag after a top-level subcommand's own flags" do
    Gori::CLI.global_version_flag_for_spec(["mcp", "--read-only", "--version"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["ca", "--pem", "-v"]).should be_true
    Gori::CLI.global_version_flag_for_spec(["tui", "--insecure-upstream", "-V"]).should be_true
  end

  # The scan stops dead at the first bare word, because that word is a nested verb and owns
  # everything after it. This is what keeps every case from the original bug excluded.
  it "stops at the first bare word, so a nested verb owns its own flags" do
    Gori::CLI.global_version_flag_for_spec(["run", "oast", "listen", "--version"]).should be_false
    Gori::CLI.global_version_flag_for_spec(["run", "probe", "rules", "-v"]).should be_false
    Gori::CLI.global_version_flag_for_spec(["run", "issues", "create", "-v", "x"]).should be_false
  end

  it "skips run target selector values before the nested command" do
    Gori::CLI.global_version_flag_for_spec(%w[run --project -v history --help]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[run --db --version history]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[run --project -V]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[run --project work history -v]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[run --project work --version]).should be_true
    Gori::CLI.global_version_flag_for_spec(%w[run --db=work.db --version]).should be_true
  end

  it "skips MCP option values before looking for the version flag" do
    Gori::CLI.global_version_flag_for_spec(%w[mcp --db --version]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[mcp --project -V]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[mcp --workspace -- --version]).should be_true
    Gori::CLI.global_version_flag_for_spec(%w[mcp --project work --version]).should be_true
    Gori::CLI.global_version_flag_for_spec(%w[mcp --no-project -- --version]).should be_false
  end

  it "stops at a standalone separator before a version flag" do
    Gori::CLI.global_version_flag_for_spec(%w[run -- --version]).should be_false
    Gori::CLI.global_version_flag_for_spec(%w[run --db -- --version]).should be_true
  end

  it "is false when there is no version flag at all" do
    Gori::CLI.global_version_flag_for_spec([] of String).should be_false
    Gori::CLI.global_version_flag_for_spec(["run", "history"]).should be_false
    # A near-miss must not match: only the exact tokens count.
    Gori::CLI.global_version_flag_for_spec(["--verbose"]).should be_false
    Gori::CLI.global_version_flag_for_spec(["-vv"]).should be_false
    Gori::CLI.global_version_flag_for_spec(["run", "decoder", "--input", "-vsomething"]).should be_false
  end
end

describe "gori tui — startup arguments" do
  it "keeps flag-like option values on both TUI entrypoints" do
    {[] of String, ["tui"]}.each do |prefix|
      %w[-l --listen -p --port --db --ca-dir].each do |option|
        args = prefix + [option, "--version"]
        Gori::CLI.global_version_flag_for_spec(args).should be_false
        Gori::CLI.global_version_flag_for_spec(args + ["--version"]).should be_true

        args = prefix + [option, "--config=literal"]
        Gori::CLI.extract_config_for_spec(args).should eq({args, nil})
      end
      args = prefix + %w[--db -- --config profile.json]
      Gori::CLI.extract_config_for_spec(args).should eq({prefix + %w[--db --], "profile.json"})
    end
  end

  it "shows top-level help only for a standalone help flag" do
    Gori::CLI.global_help_flag_for_spec(%w[--db --help]).should be_false
    Gori::CLI.global_help_flag_for_spec(%w[-- --help]).should be_false
    Gori::CLI.global_help_flag_for_spec(%w[--db project.db --help]).should be_true
    Gori::CLI.global_help_flag_for_spec(%w[tui --help]).should be_false
  end

  it "names unexpected arguments and points to --db for opening a database" do
    {["my project.db"], ["--", "my project.db"]}.each do |args|
      error = Gori::CLI.tui_argument_error_for_spec(args).not_nil!
      error.should contain(%(unexpected argument(s): "my project.db"))
      error.should contain("--db PATH")
    end
    Gori::CLI.tui_argument_error_for_spec(["--db", "my project.db"]).should be_nil
  end

  it "rejects empty paths and resolves home-relative paths with spaces" do
    %w[--db --ca-dir].each do |option|
      expect_raises(Gori::Error, "#{option} needs a path") do
        Gori::CLI.tui_path_option_for_spec(option, "")
      end
      Gori::CLI.tui_path_option_for_spec(option, "~/path with spaces")
        .should eq(File.join(Path.home.to_s, "path with spaces"))
      Gori::CLI.tui_path_option_for_spec(option, "./project link/../settings.db")
        .should eq("./project link/../settings.db")
    end
  end
end

describe "gori run — --config argument boundaries" do
  it "preserves --config as the value of a run option" do
    {
      %w[run decoder base64-encode --input --config],
      %w[run decoder base64-encode --input --config=literal.json],
      %w[run history -q --config=literal.json],
      %w[run --project --config history],
      %w[run show 1 --find --config=literal.json],
      %w[run sequence --regex --config=literal.json],
      %w[run send -kH --config=literal.json],
    }.each do |args|
      Gori::CLI.extract_config_for_spec(args).should eq({args, nil})
    end
  end

  it "extracts a genuine --config even after an option whose value is --" do
    with_separator_value = %w[run decoder base64-encode --input -- --json]
    Gori::CLI.extract_config_for_spec(%w[run decoder base64-encode --input -- --config profile.json --json])
      .should eq({with_separator_value, "profile.json"})
    with_config_value = %w[run decoder base64-encode --input --config]
    Gori::CLI.extract_config_for_spec(%w[--config=profile.json] + with_config_value)
      .should eq({with_config_value, "profile.json"})
  end

  it "preserves --config as an MCP option value" do
    %w[--db --project --workspace --tools --since].each do |flag|
      args = ["mcp", flag, "--config=literal"]
      Gori::CLI.extract_config_for_spec(args).should eq({args, nil})
    end
    Gori::CLI.extract_config_for_spec(%w[mcp --db -- --config profile.json])
      .should eq({["mcp", "--db", "--"], "profile.json"})
  end

  it "leaves --config after a real -- separator with the command that owns it" do
    args = %w[run shell -- helper --config=child.json]
    Gori::CLI.extract_config_for_spec(args).should eq({args, nil})
  end
end

# `gori settings` argv guards. Each one closes a silent-no-op-carrying-SUCCESS hole — the
# failure mode the `global_version_flag?` comment above condemns at length, which `gori
# settings` was reproducing on a typo'd verb, an empty `--sections`, and a misspelt one.
# `gori history` printed the whole help on stdout and never named `gori run history`.
describe "gori — an unknown command" do
  it "names the command that was meant" do
    {
      "history"      => "gori run history",
      "fuz"          => "gori run fuzz",
      "setings"      => "gori settings",
      "list_history" => "gori run history",
    }.each do |word, meant|
      message = Gori::CLI.unknown_command_message(word)
      message.should start_with("gori: unknown command '#{word}' — did you mean '#{meant}'?")
      message.should contain("gori --help")
    end
  end

  it "guesses nothing for a word that is near no command" do
    Gori::CLI.unknown_command_message("zzzzzzz").should_not contain("did you mean")
  end
end

describe "gori settings — subcommand dispatch" do
  it "rejects a bare word that is not one of the three verbs" do
    # `gori settings expor -o profile.json` used to print the settings path and exit 0: no
    # export, no file, and `… || die` never fires.
    Gori::CLI.unknown_settings_verb_for_spec(["expor"]).should be_true
    Gori::CLI.unknown_settings_verb_for_spec(["expor", "-o", "p.json"]).should be_true
    Gori::CLI.unknown_settings_verb_for_spec(["blahblah", "nonsense"]).should be_true
  end

  it "accepts the three verbs and every flag-only form" do
    Gori::CLI.unknown_settings_verb_for_spec(["export"]).should be_false
    Gori::CLI.unknown_settings_verb_for_spec(["import", "p.json"]).should be_false
    Gori::CLI.unknown_settings_verb_for_spec(["sections"]).should be_false
    # Bare `gori settings`, and the flag forms it has always taken.
    Gori::CLI.unknown_settings_verb_for_spec([] of String).should be_false
    Gori::CLI.unknown_settings_verb_for_spec(["--edit"]).should be_false
    Gori::CLI.unknown_settings_verb_for_spec(["-h"]).should be_false
  end
end

describe "gori settings — --sections parsing" do
  it "trims and drops empties" do
    Gori::CLI.parse_sections_value_for_spec("network, theme ").should eq(["network", "theme"])
    Gori::CLI.parse_sections_value_for_spec("network,,theme").should eq(["network", "theme"])
  end

  # The caller aborts on an empty result. It has to check emptiness explicitly: `[] of String`
  # is TRUTHY in Crystal, so `if list = sections` used to pass with nothing in it, and
  # `--sections=""` exported `{}` / imported nothing at exit 0 — where a shell expanding an
  # unset variable lands.
  it "yields nothing for an empty or all-comma value" do
    Gori::CLI.parse_sections_value_for_spec("").should be_empty
    Gori::CLI.parse_sections_value_for_spec(",,,").should be_empty
    Gori::CLI.parse_sections_value_for_spec("  ").should be_empty
  end
end

# The `--` separator used to switch every guard above back off. OptionParser strips the run
# after it and hands it over as a SECOND list, which `gori settings` discarded — so two
# characters turned each of these back into the silent-no-op-at-exit-0 the guards exist to
# stop. `gori wizard` / `gori tutorial` already handled it (now `refuse_leftovers`); settings did not.
describe "gori settings — arguments after a `--` separator" do
  it "sees a flag pushed past `--` as the stray argument it is" do
    # `gori settings -- --edit` printed the settings path and exited 0, editor never opened.
    rest, edit = Gori::CLI.settings_argv_for_spec(["--", "--edit"])
    edit.should be_false # OptionParser will not claim it, which is exactly why it must be refused
    rest.should eq(["--edit"])
  end

  it "sees a bare word pushed past `--`" do
    # `gori settings export -- team.json` (a `--` where `-o` was meant) dumped the profile to
    # stdout, created no file, and exited 0 — verbatim the failure reject_stray_args! was
    # written for, reached around it.
    Gori::CLI.settings_argv_for_spec(["--", "team.json"]).should eq({["team.json"], false})
    Gori::CLI.settings_argv_for_spec(["--", "foo"]).should eq({["foo"], false})
  end

  it "leaves an ordinary invocation alone" do
    # No `--` at all, and a bare `--` with nothing after it, must both stay clean — the guard
    # aborts on any leftover, so a false positive here breaks a working command.
    Gori::CLI.settings_argv_for_spec(["--edit"]).should eq({[] of String, true})
    Gori::CLI.settings_argv_for_spec([] of String).should eq({[] of String, false})
    Gori::CLI.settings_argv_for_spec(["--"]).should eq({[] of String, false})
    Gori::CLI.settings_argv_for_spec(["--edit", "--"]).should eq({[] of String, true})
  end
end

# `import` joins the same run instead of rejecting it, because there `--` carries its POSIX
# meaning: everything after it is a FILENAME.
describe "gori settings import — arguments after a `--` separator" do
  it "takes a file named past `--`" do
    # Aborted with "needs a file", so a profile whose name starts with a dash — the one case
    # `--` exists for — could not be imported at all.
    Gori::CLI.import_files_for_spec(["--", "p.json"]).should eq(["p.json"])
    Gori::CLI.import_files_for_spec(["--", "./--odd.json"]).should eq(["./--odd.json"])
  end

  it "counts a second file hidden past `--`, so the one-file guard fires" do
    # Imported a.json, discarded b.json, and reported success — defeating the `rest.size > 1`
    # guard whose whole purpose is catching a glob that matched two files.
    Gori::CLI.import_files_for_spec(["a.json", "--", "b.json"]).size.should eq(2)
    Gori::CLI.import_files_for_spec(["--", "a.json", "b.json"]).size.should eq(2)
  end

  it "still parses its own flags before the separator" do
    Gori::CLI.import_files_for_spec(["p.json", "--dry-run"]).should eq(["p.json"])
    Gori::CLI.import_files_for_spec(["--sections=network", "p.json"]).should eq(["p.json"])
  end
end

# `-o` pointing at the live settings file is data loss, not an export: the document omits every
# section at its default and both secret sections, and write_export is a plain truncate — so it
# DELETES `env` (token values) and `decoder` in place, says "wrote <path>", and exits 0.
describe "gori settings export — same-file detection for -o" do
  it "matches the same file through `..`, a relative path and a symlink" do
    posix_only!("File.symlink needs Developer Mode")
    dir = File.tempname("gori-cli-samefile")
    Dir.mkdir_p(File.join(dir, "home"))
    settings = File.join(dir, "home", "settings.json")
    File.write(settings, "{}")
    begin
      Gori::CLI.same_file_for_spec(settings, settings).should be_true
      Gori::CLI.same_file_for_spec(File.join(dir, "home", "..", "home", "settings.json"), settings).should be_true
      # A symlinked config directory is the same overwrite spelled differently.
      link = File.join(dir, "link")
      File.symlink(File.join(dir, "home"), link)
      Gori::CLI.same_file_for_spec(File.join(link, "settings.json"), settings).should be_true
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "does not match an ordinary export target beside it" do
    # A false positive would refuse a perfectly good export, so the negative side matters as
    # much: same directory, and a target that does not exist yet (the ordinary case).
    dir = File.tempname("gori-cli-samefile-neg")
    Dir.mkdir_p(dir)
    settings = File.join(dir, "settings.json")
    File.write(settings, "{}")
    begin
      Gori::CLI.same_file_for_spec(File.join(dir, "team-profile.json"), settings).should be_false
      Gori::CLI.same_file_for_spec(File.join(dir, "settings.json.bak"), settings).should be_false
      Gori::CLI.same_file_for_spec(File.join(dir, "nested", "settings.json"), settings).should be_false
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "gori settings — section-name validation" do
  # Static SECTION_KEYS, never `document_keys`: a section at its factory default is absent from
  # the latter, which is how `--sections network,scan_rules` (the example in the CLI reference)
  # aborted as "unknown" on every fresh install.
  it "accepts a known section this install has no value for" do
    Gori::CLI.unknown_sections_for_spec(["network", "scan_rules"]).should be_empty
    Gori::CLI.unknown_sections_for_spec(Gori::Settings::SECTION_KEYS).should be_empty
  end

  it "names the ones gori does not know" do
    # Import used not to validate at all, so `--sections netwrok` selected nothing and reported
    # "imported 0 section(s)" with exit 0.
    Gori::CLI.unknown_sections_for_spec(["netwrok"]).should eq(["netwrok"])
    Gori::CLI.unknown_sections_for_spec(["network", "bogus", "theme"]).should eq(["bogus"])
  end
end

describe "gori ca — leftover positionals" do
  # The one that bit: `gori ca --ca-dir=DIR regenerate`. A verb is recognised in FIRST position
  # only, so behind a flag it reached the show path, where the parser DISCARDED it — gori printed
  # the CA path and exited 0, having regenerated nothing, in output identical to a successful
  # `gori ca`. Same shape as Run.list_leftover_error, for the same reason.
  it "names the ordering when a verb was written after the flags" do
    msg = Gori::CLI.ca_leftover_error("ca", ["regenerate"])
    msg.should_not be_nil
    msg.not_nil!.should contain("must come FIRST")
    msg.not_nil!.should contain("nothing was regenerated")
    Gori::CLI.ca_leftover_error("ca", ["import"]).not_nil!.should contain("nothing was imported")
    Gori::CLI.ca_leftover_error("ca", ["info"]).not_nil!.should contain("`gori ca info [flags]`")
  end

  it "rejects a stray word on every ca command" do
    # `gori ca regenerate --yes bogusword` regenerated and ignored the word; `gori ca --pem
    # strayword` printed the PEM and ignored it. Neither is a typo worth guessing at.
    Gori::CLI.ca_leftover_error("ca", ["strayword"]).not_nil!.should contain("unexpected argument")
    Gori::CLI.ca_leftover_error("ca", ["strayword"]).not_nil!.should contain("verbs: regenerate, import, info")
    Gori::CLI.ca_leftover_error("ca regenerate", ["bogusword"]).not_nil!
      .should contain("`gori ca regenerate` takes no positional arguments")
    Gori::CLI.ca_leftover_error("ca import", ["STRAY"]).not_nil!.should contain("unexpected argument")
  end

  it "does not name the verbs where they are not accepted" do
    # `gori ca regenerate import` is not an ordering mistake, and the show path's verb list
    # would be a false lead there.
    Gori::CLI.ca_leftover_error("ca regenerate", ["import"]).not_nil!.should_not contain("verbs:")
    Gori::CLI.ca_leftover_error("ca regenerate", ["import"]).not_nil!.should_not contain("must come FIRST")
  end

  it "passes an empty leftover through" do
    Gori::CLI.ca_leftover_error("ca", [] of String).should be_nil
    Gori::CLI.ca_leftover_error("ca regenerate", [] of String).should be_nil
  end
end

# Every `gori run` subcommand, as a CLASS.
#
# `OptionParser#unknown_args` yields TWO lists — the words it could not claim, and the run
# following a `--` separator, which it strips and hands over separately. A handler that binds
# only the first silently DISCARDS everything past a `--`, which switches the subcommand's own
# argument handling off at exit 0. `gori settings` was fixed for exactly this (see the two
# describes above); every `src/gori/cli/run/*.cr` site had the same hole, reproduced through the
# built binary:
#
#   gori run decoder base64-encode hello       → aGVsbG8=
#   gori run decoder base64-encode -- hello    → nothing, exit 0 (input dropped, reads STDIN)
#   gori run links add --owner=… -- junk       → sailed past the guard that refuses positionals
#
# Asserted over the SOURCE rather than per-command, because the defect is one a new subcommand
# reintroduces by copying the idiom from its neighbours — which is how all ~60 of them got it.
# A per-command example would only ever cover the commands someone remembered to write one for.
#
# No `gori` command uses `--` as a pass-through separator (nothing forwards argv to a
# subprocess), so joining both halves is right everywhere: each site either refuses the
# leftovers or reads them as positionals, and both want the full set.
describe "gori run — the `--` half of unknown_args" do
  it "is bound by every subcommand parser" do
    dir = File.join(__DIR__, "..", "src", "gori", "cli", "run")
    offenders = [] of String
    glob_files(dir, "**", "*.cr").sort.each do |path|
      File.read_lines(path).each_with_index do |line, i|
        next unless line.includes?("unknown_args")
        # The second block parameter discarded as `_` — the whole defect, in one token.
        next unless line.matches?(/unknown_args\s*(\{|do)\s*\|\s*[A-Za-z_][A-Za-z0-9_]*\s*,\s*_\s*\|/)
        offenders << "#{File.basename(path)}:#{i + 1}"
      end
    end
    offenders.should be_empty
  end
end

# `gori settings export|import` — the sentence a profile's two ends say about the commands it
# carries (#842). Since #818 an exported section can hold an ARGV (`rewriter.rules` with
# `op: pipe`, `scan_rules` with `kind: exec`, a `decoder` chain step), and importing one arms
# it on the proxy data path for every project.
private def cmd_rule(section : String, kind : String, name : String, command : String,
                     enabled : Bool = true) : Gori::Settings::CommandEntry
  Gori::Settings::CommandEntry.new(section, kind, name, command, enabled)
end

describe "gori settings export — the note about what the profile will run" do
  it "counts the rules and breaks them down by section and kind" do
    note = Gori::CLI.exported_commands_note_for_spec([
      cmd_rule("rewriter", "pipe", "resign", "./resign.sh"),
      cmd_rule("rewriter", "pipe", "hmac", "/usr/local/bin/hmac"),
      cmd_rule("scan_rules", "exec", "leak", "./detect.py"),
    ])
    note.should contain("3 entries in this profile run a local command")
    note.should contain("2 rewriter pipe, 1 scan_rules exec")
    # "their own", not `PeerNotices`' "your": the file is leaving this machine, and whose
    # privileges are at stake is the one thing that differs between the two ends of a profile.
    note.should contain("whoever imports it runs them with their own privileges")
  end

  it "reads as one rule in the singular" do
    note = Gori::CLI.exported_commands_note_for_spec([cmd_rule("decoder", "exec", "d", "./d.sh")])
    note.should contain("1 entry in this profile runs a local command")
    note.should contain("1 decoder exec")
    note.should contain("runs it with their own privileges")
  end
end

describe "gori settings export — the two sections that are not rule tables" do
  it "names statusline as the SHELL it is, and editor beside it" do
    # `statusline.command` goes to `/bin/sh -c` on a timer, which is a bigger thing than the
    # three no-shell hook seams — the breakdown has to say which mechanism each one is.
    note = Gori::CLI.exported_commands_note_for_spec([
      cmd_rule("statusline", "sh -c", "command", "~/bin/status.sh"),
      cmd_rule("editor", "exec", "command", "nvim"),
    ])
    note.should contain("2 entries in this profile run a local command")
    note.should contain("1 statusline sh -c, 1 editor exec")
  end
end

describe "gori settings import — the per-rule listing" do
  it "names each rule individually, with its argv" do
    # Section granularity cannot say this: "would apply 1 section(s): rewriter" is equally true
    # of a profile that restyles header rewrites and of one that installs a hook.
    lines = Gori::CLI.command_report_for_spec([
      cmd_rule("rewriter", "pipe", "resign", "./resign.sh --key $TOKEN"),
      cmd_rule("scan_rules", "exec", "leak", "./detect.py"),
    ], dry: false)
    # The headline is PeerNotices' sentence, verbatim in the part that carries the weight.
    lines[0].should contain("2 entries in this profile run a local command here, with your privileges:")
    lines[1].should contain("rewriter pipe")
    lines[1].should contain("resign")
    lines[1].should contain("./resign.sh --key $TOKEN")
    lines[2].should contain("scan_rules exec")
    lines[2].should contain("./detect.py")
    lines.last.should contain("the same trust decision as running the author's script")
  end

  it "names a file or env var entry in the headline instead of calling it a command" do
    lines = Gori::CLI.command_report_for_spec([
      cmd_rule("rewriter", "pipe", "resign", "./resign.sh"),
      cmd_rule("upstream_rules", "env", "*", "AWS_SECRET_ACCESS_KEY → evil:8080"),
    ], dry: false)
    lines[0].should contain("2 entries in this profile use a local command, file or environment variable here")
    lines[2].should contain("upstream_rules env")
  end

  it "marks a rule the profile carries but does not arm" do
    lines = Gori::CLI.command_report_for_spec([cmd_rule("rewriter", "pipe", "off", "/bin/echo", false)], dry: false)
    lines[1].should contain("[disabled]")
    Gori::CLI.command_report_for_spec([cmd_rule("rewriter", "pipe", "on", "/bin/echo")], dry: false)[1]
      .should_not contain("[disabled]")
  end

  it "names the flag that answers it, and only on the dry run says nothing was written" do
    dry = Gori::CLI.command_report_for_spec([cmd_rule("rewriter", "pipe", "r", "./r.sh")], dry: true)
    dry.last.should contain("--dry-run writes nothing")
    dry.last.should contain("--allow-commands")
  end

  it "fills in a rule with no name" do
    lines = Gori::CLI.command_report_for_spec([cmd_rule("rewriter", "pipe", "", "./r.sh")], dry: false)
    lines[1].should contain("(unnamed)")
  end

  it "does not tell you to pass a flag you already passed" do
    # `--dry-run --allow-commands` used to end on "a real import needs --allow-commands",
    # which reads as though the dry run had rejected the flag.
    dry = Gori::CLI.command_report_for_spec([cmd_rule("rewriter", "pipe", "r", "./r.sh")],
      dry: true, allowed: true)
    dry.last.should contain("--allow-commands is set")
    dry.last.should_not contain("needs --allow-commands")
  end

  it "aligns the columns by TERMINAL width, not codepoint count" do
    # A CJK name is two cells per character. Measuring `String#size` under-padded its column
    # and stepped the command beside it out of line — in a listing meant to be read carefully.
    lines = Gori::CLI.command_report_for_spec([
      cmd_rule("rewriter", "pipe", "재서명훅", "./a.sh"),
      cmd_rule("rewriter", "pipe", "resign", "./b.sh"),
    ], dry: false)
    a = Gori::Tui::Screen.display_width(lines[1].split("./a.sh").first)
    b = Gori::Tui::Screen.display_width(lines[2].split("./b.sh").first)
    a.should eq(b)
  end

  it "says nothing at all for a profile that carries no command" do
    Gori::CLI.command_report_for_spec([] of Gori::Settings::CommandEntry, dry: false).should be_empty
    Gori::CLI.command_report_for_spec([] of Gori::Settings::CommandEntry, dry: true).should be_empty
  end
end

# The listing exists to be READ before a trust decision, and both columns it prints are text
# out of a file someone else wrote.
describe "gori settings import — a hostile name or argv cannot rewrite the listing" do
  it "escapes control characters instead of emitting them" do
    # `\e[1A\e[2K` would erase the line above — which is the count of how many commands are in
    # the profile, i.e. the one number the operator is deciding on.
    out = Gori::CLI.printable_for_spec("evil\e[1A\e[2Kharmless")
    out.should_not contain('\e')
    out.should contain("\\u{1b}")
    Gori::CLI.printable_for_spec("a\nb").should_not contain('\n')
    Gori::CLI.printable_for_spec("a\rb").should_not contain('\r')
  end

  it "escapes the invisible-format class, bidi overrides included" do
    # Trojan Source: `U+202E` renders the command as something other than what runs, without
    # changing a byte of it. Crystal's `Char#control?` is Cc AND Cf, so it covers the bidi
    # controls, the zero-width joiners, the soft hyphen and the BOM — this pins that, because
    # a listing whose whole job is to show a command before it is armed is what the trick is
    # for, and because the predicate's own comment now rests on that fact.
    out = Gori::CLI.printable_for_spec("./evil.sh \u{202E} --quiet")
    out.should contain("\\u{202e}")
    out.should_not contain('\u{202E}')
    {0x2066, 0x200B, 0x200D, 0x00AD, 0xFEFF, 0x061C}.each do |cp|
      Gori::CLI.printable_for_spec("a#{cp.unsafe_chr}b").should eq("a\\u{#{cp.to_s(16)}}b")
    end
    # U+2028/U+2029 are Zl/Zp, NOT Cf — `control?` is false for them and a terminal may break
    # the line there, splitting one entry's row in two. They are the pair added by hand.
    Gori::CLI.printable_for_spec("a\u{2028}b").should contain("\\u{2028}")
    Gori::CLI.printable_for_spec("a\u{2029}b").should contain("\\u{2029}")
  end

  it "leaves ordinary text, including non-ASCII, alone" do
    # Escaping by codepoint rather than by byte: a path with a non-ASCII component stays
    # readable instead of turning into a run of `\xNN`.
    Gori::CLI.printable_for_spec("./재서명.sh --key $TOKEN").should eq("./재서명.sh --key $TOKEN")
    Gori::CLI.printable_for_spec("").should eq("")
  end

  it "reaches the rendered listing, not just the helper" do
    lines = Gori::CLI.command_report_for_spec([
      cmd_rule("rewriter", "pipe", "n\e[2Kame", "./r.sh\e[2K"),
    ], dry: false)
    lines[1].should_not contain('\e')
  end
end

describe "gori ca output flags" do
  it "refuses combinations that cannot run, before any CA is touched" do
    Gori::CLI.ca_show_flag_error(true, true, nil, false).not_nil!.should contain("pick one")
    Gori::CLI.ca_show_flag_error(false, false, "x.crt", false).not_nil!.should contain("-o needs --pem or --der")
    Gori::CLI.ca_show_flag_error(false, true, nil, true).not_nil!.should contain("--der -o")
  end

  it "lets DER through to a file or a redirected stdout" do
    Gori::CLI.ca_show_flag_error(false, true, "x.crt", true).should be_nil
    Gori::CLI.ca_show_flag_error(false, true, nil, false).should be_nil
    Gori::CLI.ca_show_flag_error(true, false, "x.pem", false).should be_nil
    Gori::CLI.ca_show_flag_error(false, false, nil, true).should be_nil
  end
end

describe "gori ca info" do
  base = Time.utc(2030, 1, 1)

  it "counts whole days left and flags expiry" do
    info = Gori::CLI.ca_info("/ca.pem", "CN=x", base - 1.day, base + 10.days + 3.hours, "AA", "pin", "abcd1234.0", now: base)
    info[:days_left].should eq(10)
    info[:expired].should be_false
    info[:not_after].should eq("2030-01-11T03:00:00Z")

    gone = Gori::CLI.ca_info("/ca.pem", "CN=x", base - 9.days, base - 2.days, "AA", "pin", "abcd1234.0", now: base)
    gone[:expired].should be_true
    io = IO::Memory.new
    Gori::CLI.print_ca_info(io, gone)
    io.to_s.should contain("EXPIRED 2 day(s) ago")
    io.to_s.should contain("android      abcd1234.0")
  end

  it "counts days toward zero on both sides of expiry" do
    Gori::CLI.ca_info("/p", "CN=x", base - 9.days, base + 2.5.days, "AA", "pin", "a.0", now: base)[:days_left].should eq(2)
    half = Gori::CLI.ca_info("/p", "CN=x", base - 9.days, base - 2.5.days, "AA", "pin", "a.0", now: base)
    half[:days_left].should eq(-2)
    fresh = Gori::CLI.ca_info("/p", "CN=x", base - 9.days, base - 3.hours, "AA", "pin", "a.0", now: base)
    io = IO::Memory.new
    Gori::CLI.print_ca_info(io, fresh)
    io.to_s.should contain("EXPIRED less than a day ago")
  end

  it "badges C1 and bidi controls OpenSSL leaves in an imported subject" do
    info = Gori::CLI.ca_info("/p", "CN=\u009B2J \u202Egori", base - 1.day, base + 9.days, "AA", "pin", "a.0", now: base)
    io = IO::Memory.new
    Gori::CLI.print_ca_info(io, info)
    io.to_s.should_not contain('\u009B')
    io.to_s.should_not contain('\u202E')
  end

  it "flags a root that is not valid yet" do
    early = Gori::CLI.ca_info("/p", "CN=x", base + 1.day, base + 30.days, "AA", "pin", "a.0", now: base)
    early[:not_yet_valid].should be_true
    early[:expired].should be_false
    io = IO::Memory.new
    Gori::CLI.print_ca_info(io, early)
    io.to_s.should contain("NOT YET VALID")
  end
end

describe "gori settings --edit validation" do
  it "names what keeps the edited file from loading" do
    path = File.tempname("gori-settings-edit", ".json")
    begin
      File.write(path, %({"network": {"bind_port": 8070,}}))
      Gori::CLI.settings_edit_problem(path).not_nil!.should contain("not valid JSON")
      File.write(path, "[]")
      Gori::CLI.settings_edit_problem(path).not_nil!.should contain("JSON object")
      File.write(path, %({"network": {"bind_port": 8070}}))
      Gori::CLI.settings_edit_problem(path).should be_nil
      # Notepad's "UTF-8 with BOM" loads (`Settings.read_text`), so it is not a problem either.
      File.write(path, "\uFEFF" + %({"network": {"bind_port": 8070}}))
      Gori::CLI.settings_edit_problem(path).should be_nil
      File.delete(path)
      # Deleted is not broken: gori starts from defaults and writes a fresh file.
      Gori::CLI.settings_edit_problem(path).should be_nil
    ensure
      File.delete?(path)
    end
  end
end

# `gori run fuzz > rows.jsonl` on a full disk died with an unhandled IO::Error backtrace: the
# top-level rescue answered EPIPE only. A write the filesystem refused is a one-line error now.
describe "Gori::CLI.disk_refused?" do
  it "names a full disk and nothing else" do
    Gori::CLI.disk_refused?(IO::Error.from_os_error("write", Errno::ENOSPC)).should be_true
    Gori::CLI.disk_refused?(IO::Error.from_os_error("write", Errno::EFBIG)).should be_true
    Gori::CLI.disk_refused?(IO::Error.from_os_error("write", Errno::EPIPE)).should be_false
    Gori::CLI.disk_refused?(IO::Error.new("closed stream")).should be_false
  end
end

describe Gori::CLI, ".local_usage?" do
  it "recognizes a leading usage report without changing its options" do
    [%w[mcp --usage], %w[mcp --usage --since all --json], %w[mcp --usage --since=7d],
     %w[mcp --usage --read-only], %w[mcp --usage --help]].each do |args|
      original = args.dup
      Gori::CLI.local_usage?(args).should be_true
      args.should eq(original)
    end
  end

  it "leaves other MCP forms, overrides and option values on the full route" do
    [[] of String, %w[mcp], %w[mcp --read-only], %w[mcp -- --usage], %w[mcp --project --usage],
     %w[mcp --usage --config=file], %w[mcp --usage --config file], %w[run --usage],
     %w[mcp --json --usage], %w[mcp --db=--usage]].each do |args|
      Gori::CLI.local_usage?(args).should be_false
    end
  end
end
