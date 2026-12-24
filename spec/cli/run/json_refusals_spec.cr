require "../../spec_helper"

# Under `--json` a refusal has to put an object on stdout, or a script reading stdout gets
# nothing. Three shapes were still bare `abort`s: a write that did not commit (`busy_abort` —
# MCP's `PROJECT_BUSY`, retryable), a delete that took no `--json`, and a stray flag counted
# as a second positional. The stderr line and the exit code of each are what they were.
module Gori::CLI::Run
  def self.one_positional_list_for_spec(before : Array(String), after : Array(String)) : Array(String)
    one_positional_list(before, after, "gori run x", "name")
  end

  def self.one_positional_list_for_spec(args : Array(String)) : Array(String)
    one_positional_list(args, "gori run x", "name") { }
  end

  def self.value_flags_for_spec : Set(String)
    VALUE_FLAGS
  end

  def self.context_value_flags_for_spec : Set(String)
    VALUE_OPTION_PATHS.keys.to_set
  end

  def self.short_switches_for_spec : Set(String)
    SHORT_SWITCHES
  end
end

module JsonRefusals
  ROOT = File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run")

  BUSY = /busy|unwritable|not writable|could not (be )?writ|failed to persist|failed to delete|did not commit|did not persist|nothing was saved/i

  # Each `abort`/`abort_closing` call, with the string continuation lines that follow it.
  def self.abort_calls(path : String) : Array(String)
    lines = File.read_lines(path)
    calls = [] of String
    lines.each_with_index do |line, i|
      next if line.lstrip.starts_with?('#')
      next unless line =~ /(?<![\w])abort(_closing)?[ (]/
      call = line
      j = i
      while lines[j].rstrip.ends_with?('\\') && j + 1 < lines.size
        j += 1
        call += lines[j]
      end
      calls << call
    end
    calls
  end

  # The body of `def self.<name>`, up to the next method at the same indent.
  def self.method(file : String, name : String) : String
    src = File.read(File.join(ROOT, file))
    start = src.index("def self.#{name}(") || raise "#{file}: no #{name}"
    stop = src.index(/\n      (private )?def self\./, start + 1) || src.size
    src[start...stop]
  end
end

describe "gori run — a write that did not commit answers --json" do
  it "leaves no bare abort carrying a busy phrasing, in any command file" do
    left = [] of String
    glob_files(JsonRefusals::ROOT, "*.cr").sort.each do |path|
      file = File.basename(path)
      JsonRefusals.abort_calls(path).each do |call|
        next if call.includes?("retryable: ") # coded by hand, with more to say than `busy_abort`
        left << "#{file}: #{call.strip}" if call =~ JsonRefusals::BUSY
      end
    end
    left.should eq([] of String)
  end

  it "builds repeater's write-failure aborts through busy_abort" do
    src = File.read(File.join(JsonRefusals::ROOT, "repeater.cr"))
    src.should_not contain("abort project_write_failure")
    src.should contain("busy_abort(\"gori run repeater create\", project_write_failure(")
  end

  it "keys Bindings' commit refusal off its constant, as MCP does" do
    File.read(File.join(JsonRefusals::ROOT, "rewriter.cr")).scan("if err == Bindings::STORE_REFUSED").size.should eq(2)
  end
end

describe "gori run <delete> --json — the deletes that took none" do
  it "routes each one's not-found and its success through the shared helpers" do
    {
      {"issues.cr", %(refuse_missing_issues(store, ids, "gori run issues delete", "deleted", format))},
      {"issues.cr", "not_found_abort(cmd, \"no issue with id"},
      {"issues.cr", "deleted_json(ids)"},
      {"history.cr", "not_found_abort(\"gori run history delete\""},
      {"history.cr", "deleted_json(ids)"},
      {"history.cr", "deleted_count_json(n)"},
      {"notes.cr", %(resolve_note_index(store, persisted, n_arg, note_id, "gori run notes delete", format, !position.nil?))},
      {"notes.cr", "not_found_abort(cmd, \"no note"},
      {"notes.cr", %(deleted_json("id", target_id, project_id: project_id))},
      {"oast.cr", %(oast_provider_row_id(store, id, "delete", format))},
      {"oast.cr", "not_found_abort(\"gori run oast providers \#{verb}\""},
      {"oast.cr", "deleted_json(\"id\", \"p_\#{row}\")"},
      {"project.cr", %(abort_unknown_project(registry, name, "gori run project delete", format))},
      {"project.cr", "not_found_abort(cmd, \"no project matching"},
    }.each do |file, needle|
      File.read(File.join(JsonRefusals::ROOT, file)).should contain(needle), failure_message: "#{file}: #{needle}"
    end
  end

  it "probe delete: the id, or the count under --all" do
    body = JsonRefusals.method("probe.cr", "cmd_probe_delete")
    body.should contain("format_flag(p, [:text, :json]")
    body.should contain("not_found_abort(\"gori run probe delete\"")
    body.should contain(%(deleted_json("id", issue.id)))
    JsonRefusals.method("probe.cr", "probe_delete_all").should contain("deleted_count_json(n.to_i64)")
  end

  it "views rm and wordlist delete: the name, not-found through each one's shared helper" do
    body = JsonRefusals.method("views.cr", "cmd_views_rm")
    body.should contain(%(views_find_or_abort(store, name, scope, "rm", format)))
    body.should contain(%(deleted_json("name", view.name)))
    JsonRefusals.method("views.cr", "views_find_or_abort").scan("not_found_abort(").size.should eq(2)
    body = JsonRefusals.method("wordlist.cr", "cmd_wordlist_delete")
    body.should contain(%(wordlist_error("delete", ex, format)))
    body.should contain(%(deleted_json("name", name)))
    JsonRefusals.method("wordlist.cr", "wordlist_error").should contain("not_found_abort(")
  end

  it "grpc forget: the target, or the count under --all, and PROJECT_BUSY when it did not save" do
    JsonRefusals.method("grpc.cr", "cmd_grpc_forget").should contain("not_found_abort(\"gori run grpc forget\"")
    report = JsonRefusals.method("grpc.cr", "grpc_forget_report")
    report.should contain(%(deleted_json("target", target)))
    report.should contain("deleted_count_json(known.to_i64)")
    report.should contain("busy_abort(\"gori run grpc forget\"")
  end

  it "redact rm: the name, and NOT_FOUND in both scopes" do
    body = JsonRefusals.method("redact.cr", "cmd_redact_rm")
    body.should contain("not_found_abort(\"gori run redact rm\"")
    body.should contain("RedactMissing.new(")
    body.scan(%(deleted_json("name", name))).size.should eq(2)
  end
end

# `redact rm NAME --json` refused as "too many arguments": a parser kept whole counts its
# positionals inside `unknown_args`, which OptionParser runs before `invalid_option`.
describe "gori run — one positional, counted inside unknown_args" do
  it "leaves a stray flag to invalid_option, and keeps `-` and what follows `--`" do
    Gori::CLI::Run.one_positional_list_for_spec(["work", "--json"], [] of String).should eq(["work"])
    Gori::CLI::Run.one_positional_list_for_spec(["-"], [] of String).should eq(["-"])
    Gori::CLI::Run.one_positional_list_for_spec([] of String, ["--odd-name"]).should eq(["--odd-name"])
  end

  # The parsed-args path joins both halves before the count, so nothing is filtered there:
  # `probe mode off -- -extra` must stay "too many arguments", never a write with a word dropped.
  it "drops nothing on the parsed-args path" do
    Gori::CLI::Run.one_positional_list_for_spec(["--", "-x"]).should eq(["-x"])
    Gori::CLI::Run.extra_positional_error(["off", "-extra"], "gori run probe mode", "<mode>").should_not be_nil
    src = File.read(File.join(JsonRefusals::ROOT, "..", "run.cr"))
    src.scan("before.reject").size.should eq(1)
  end
end

# Fifteen refusals printed nothing on stdout under `--json` (not-found on `repeater
# update/move/timing/race/ws`, `notes update`, `retest …`, `session edit/baseline/refresh`,
# `oast resume`, `project switch`, `wordlist rename`, `probe dismiss/promote`, `evidence
# freeze/link`), and so did `send`'s pre-send checks and the shared usage refusals.
describe "gori run --json — the refusals that printed nothing" do
  it "reads --json off argv before any parser runs, and never past --" do
    {
      %w[history --limit 0 --json]   => true,
      %w[history --format=JSONL]     => true,
      %w[history --format json]      => true,
      %w[history --format text]      => false,
      %w[capture -- curl --json]     => false,
      %w[history --view -- --json]   => true,
      %w[history --view x -- --json] => false,
      %w[send -d x --format=har]     => false,
      # Another flag's value, as OptionParser reads it: a search for "--json", not the flag.
      %w[history -q --json]               => false,
      %w[fuzz 3 --payloads --json]        => false,
      %w[history --query --format json]   => false,
      %w[history -k --json]               => true,
      %w[issues --count --json]           => true,
      %w[history -q x --json]             => true,
      %w[history --json --format=text]    => false,
      %w[show 1 --json --format raw]      => false,
      %w[history --format=text --json]    => true,
      %w[history --json --format nope]    => true,
      %w[history --json -q --format=text] => true,
    }.each do |argv, want|
      Gori::CLI::Run.json_requested?(argv).should eq(want), failure_message: argv.join(' ')
    end
  end

  it "keeps format-like values out of the format scan in each command's option syntax" do
    {
      %w[show 1 --json --find --format=text]            => true,
      %w[sequence --json --regex --format=text]         => true,
      %w[probe rules add --regex --json]                => true,
      %w[seq --count --json]                            => false,
      %w[repeater --project demo timing --count --json] => false,
      %w[fuzz create --encode --json]                   => false,
      %w[fuzz --record-history --json]                  => false,
      %w[jwt --encode --json]                           => true,
      %w[send --location --json]                        => true,
      %w[sitemap params --location --json]              => false,
      %w[project scope --project demo edit -k --json]   => false,
      %w[send -kH --json]                               => false,
      %w[send -kHinline --json]                         => true,
    }.each do |argv, want|
      Gori::CLI::Run.json_requested?(argv).should eq(want), failure_message: argv.join(' ')
    end
  end

  # `VALUE_FLAGS` against the parsers: every flag defined with a value (`--query=QL`, `-qQL`),
  # less the few that are valueless in another subcommand.
  it "knows every flag that takes the next word as its value" do
    valued = Set(String).new
    plain = Set(String).new
    # Forward slashes: `Dir.glob` reads a backslash as an escape, so a Windows-joined pattern matched nothing.
    (Dir.glob("#{Path[JsonRefusals::ROOT].to_posix}/**/*.cr") << "#{JsonRefusals::ROOT}.cr").each do |path|
      # Only the leading strings that spell options. A description can itself start
      # with a flag followed by punctuation or prose, such as "--find: …".
      File.read(path).scan(/p\.on\(\s*("-[A-Za-z0-9-]+(?:[= ]?[A-Z<\[][^\"]*)?"(?:,\s*"-[A-Za-z0-9-]+(?:[= ]?[A-Z<\[][^\"]*)?")*)/) do |m|
        m[1].scan(/"(-[A-Za-z]|--[a-z0-9-]+)([^\"]*)"/) do |f|
          (f[2].empty? ? plain : valued) << f[1]
        end
      end
    end
    want = valued - plain - Set{"--format"}
    Gori::CLI::Run.value_flags_for_spec.should eq(want)
    Gori::CLI::Run.context_value_flags_for_spec.should eq(valued & plain)
    Gori::CLI::Run.short_switches_for_spec.should eq(plain.select { |flag| flag.size == 2 }.to_set)
  end

  it "routes each not-found through not_found_abort" do
    {
      {"repeater.cr", "not_found_abort(\"gori run repeater move\", \"no repeater session"},
      {"repeater.cr", "get_repeater(id) || not_found_abort(cmd, \"no repeater session"},
      {"repeater.cr", "not_found_abort(cmd, \"no repeater session #\#{id}\") unless rec"},
      {"repeater.cr", "err == ws_not_found_line(id)"},
      {"notes.cr", "resolve_note_index(store, doc, n, note_id, \"gori run notes update\", format, explicit)"},
      {"session.cr", "not_found_abort(\"gori run session refresh\""},
      {"session.cr", "not_found_abort(\"gori run session edit\""},
      {"session.cr", "not_found_abort(\"gori run session baseline\""},
      {"oast.cr", "oast_bind_session(store, id, \"resume\", json)"},
      {"project_default.cr", "not_found_abort(\"gori run project switch\""},
      {"wordlist.cr", "wordlist_error(\"rename\", ex, format)"},
      {"probe.cr", "not_found_abort(\"gori run probe promote\""},
      {"evidence.cr", "not_found_abort(\"gori run evidence freeze\", \"no issue"},
      {"evidence.cr", "not_found_abort(\"gori run evidence freeze\", snap"},
    }.each do |file, needle|
      File.read(File.join(JsonRefusals::ROOT, file)).should contain(needle), failure_message: "#{file}: #{needle}"
    end
    File.read(File.join(JsonRefusals::ROOT, "retest.cr")).should_not match(/abort "gori run retest \w+: no /)
  end

  it "gives send's pre-send refusals the delivered:false object" do
    body = JsonRefusals.method("send.cr", "send_arg_abort")
    body.should contain(%(failure_json(reason, "invalid_argument", "INVALID_ARGUMENT", delivered: false)))
    File.read(File.join(JsonRefusals::ROOT, "send.cr")).should_not contain(%(abort "gori run send: ))
  end

  it "routes unreadable request files and command usage through the JSON refusal helpers" do
    run = File.read(File.join(JsonRefusals::ROOT, "..", "run.cr"))
    reader = run[run.index("private def self.read_input_file(").not_nil!..run.index("# The bytes an operator piped", run.index("private def self.read_input_file(").not_nil!).not_nil!]
    reader.should contain("usage_abort(")
    JsonRefusals.method("history.cr", "cmd_history_list").should contain("usage_abort(\"gori run history: --sort")
    JsonRefusals.method("notes.cr", "note_delete_position").should contain("usage_abort(\"gori run notes delete: missing")
    JsonRefusals.method("notes.cr", "parse_note_index").should contain("usage_abort(\"gori run notes: invalid note number")
    JsonRefusals.method("repeater.cr", "cmd_repeater_send").should contain("usage_abort(\"gori run repeater send: missing")
  end

  it "returns structured notes refusals for bad arguments, missing confirmation and a missing readback" do
    {
      {"cmd_notes", "usage_abort(\"gori run notes: unknown subcommand"},
      {"cmd_notes_create", "usage_abort(\"gori run notes create: pass the text"},
      {"cmd_notes_create", "usage_abort(\"gori run notes create: no note text"},
      {"note_update_position", "usage_abort(\"gori run notes update: pass --position N or --id ID"},
      {"cmd_notes_delete", %(usage_abort("gori run notes delete: \#{err}", "CONFIRM_REQUIRED", store))},
      {"note_created_output", "not_found_abort(\"gori run notes create\""},
    }.each do |method, call|
      JsonRefusals.method("notes.cr", method).should contain(call)
    end
    JsonRefusals.method("notes.cr", "apply_note_update").scan("not_found_abort(\"gori run notes update\"").size.should eq(2)
  end

  it "says ok in the project and repeater delete replies" do
    JsonRefusals.method("project.cr", "cmd_project_delete").should contain(%(j.field "ok", true))
    File.read(File.join(JsonRefusals::ROOT, "repeater.cr")).should contain(%("ok"        => failed.empty?))
  end
end

describe "local note and project argument errors" do
  it "uses the JSON-aware refusal even before the parser reaches --json" do
    JsonRefusals.method("notes.cr", "parse_note_id").should contain("|| usage_abort(")
    JsonRefusals.method("project.cr", "cmd_project_create").scan("usage_abort ").size.should eq(2)
    JsonRefusals.method("project.cr", "create_project_entry").should contain("usage_abort ")
    JsonRefusals.method("project.cr", "project_create_failure").should contain(%("open_failed", "NO_PROJECT"))
  end
end

describe "gori run argument refusals" do
  it "routes single input options through the duplicate check before writing or converting" do
    {
      {"notes.cr", "cmd_notes_create", "text", "--text"},
      {"notes.cr", "cmd_notes_update", "text", "--text"},
      {"project.cr", "cmd_project_create", "description", "--description"},
      {"decoder.cr", "cmd_decoder", "input_flag", "--input"},
    }.each do |file, command, field, flag|
      JsonRefusals.method(file, command).should contain("#{field} = once(#{field}, v, #{flag.inspect})")
    end
  end

  it "uses structured errors for shared argument and input failures" do
    %w[refuse_two_targets refuse_list_leftovers take_id require_positional_id parse_id
      take_flow_id parse_flow_id read_stdin_text read_stdin_fallback].each do |name|
      body = JsonRefusals.method("../run.cr", name)
      body.should contain("usage_abort"), failure_message: name
      body.lines.reject(&.lstrip.starts_with?('#')).join("\n").should_not match(/(?<!\w)abort[ (]/), failure_message: name
    end
    JsonRefusals.method("decoder.cr", "parse_render_mode").should contain("usage_abort")
  end
end

# Half of the refused `--json` calls still printed nothing: each bare `abort` had to remember the
# object by itself. `Run.abort` now prints it for all of them.
describe "gori run --json — every abort answers" do
  it "gives the reason without the command it starts with" do
    {
      "gori run fuzz: no §…§ positions"                    => "no §…§ positions",
      "gori run project scope add: invalid rule"           => "invalid rule",
      "gori: --db needs a path"                            => "--db needs a path",
      "gori run fuzz --message-frame: expected text"       => "gori run fuzz --message-frame: expected text",
      "could not open the project: gori run is not a word" => "could not open the project: gori run is not a word",
    }.each { |line, want| Gori::CLI::Run.refusal_reason(line).should eq(want) }
  end

  it "prints the object in one place, once, and never beside a report already printed" do
    src = File.read(File.join(JsonRefusals::ROOT, "..", "run.cr"))
    body = src[src.index!("def self.refuse(")..][0, 400]
    # The line first: with nobody reading stdout, the write of the object can end the process.
    body.index!("STDERR.puts message").should be < body.index!("puts object")
    body.should contain("if object && !answered?")
    # A refusal can quote a captured host or a stored name; the object keeps the raw text.
    body.index!("message = Output.term_safe_multiline(message)").should be < body.index!("STDERR.puts message")
    src[src.index!("def self.puts(")..][0, 200].should contain("self.answered = true")
    # Nothing else prints the object, and the top-level `abort`, which prints none, is not used.
    (glob_files(JsonRefusals::ROOT, "*.cr") << File.join(JsonRefusals::ROOT, "..", "run.cr")).each do |path|
      File.read(path).should_not match(/^ *(puts failure_json|::abort)/), failure_message: path
    end
  end

  it "codes a backlog, a peer that did not answer and a missing row as MCP does" do
    glob_files(JsonRefusals::ROOT, "*.cr").each do |path|
      File.read(path).each_line.with_index do |line, i|
        next unless line.includes?("if err = fts_backlog_error(")
        File.read_lines(path)[i, 4].join.should contain("fts_backlog_abort("), failure_message: "#{path}:#{i + 1}"
      end
    end
    JsonRefusals.method("history.cr", "fts_backlog_abort").should contain(%("FTS_BACKLOG", retryable: true))
    JsonRefusals.method("issues.cr", "refuse_missing_issue_evidence").should contain("not_found_abort")
    JsonRefusals.method("notes.cr", "cmd_notes_delete").should contain(%("CONFIRM_REQUIRED"))
    JsonRefusals.method("capture.cr", "refuse_capture").should contain(%(retryable: kind == "busy"))
  end

  it "drops the command from every line of a reason that has two" do
    Gori::CLI::Run.refusal_reason("gori run steps run: 3 requests.\ngori run steps run: refusing without --yes")
      .should eq("3 requests.\nrefusing without --yes")
  end

  it "refuses an unknown subcommand through usage_abort, not a line on stderr alone" do
    glob_files(JsonRefusals::ROOT, "*.cr").each do |path|
      File.read(path).should_not match(/STDERR\.puts "gori run [^"]*unknown subcommand/), failure_message: path
    end
  end

  it "codes a WebSocket session refusal by its cause" do
    body = JsonRefusals.method("repeater.cr", "cmd_repeater_ws")
    body.should contain(%(scope_abort("gori run repeater ws", err.lchop("gori run repeater ws: "), format) if code == "SCOPE_BLOCKED"))
    body.should contain(%(code == "INTERNAL" ? failed_abort(err) : abort(err)))
  end
end
