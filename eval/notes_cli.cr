# Offline checks against the built CLI. Each call gets a new process, including
# failures that invoke exit and cannot be caught by the in-process specs.
require "json"
require "file_utils"

private class NotesCheck
  BIN = File.expand_path({{ flag?(:win32) ? "../bin/gori.exe" : "../bin/gori" }}, __DIR__)

  @calls = 0
  @bytes = 0

  def initialize(@home : String)
  end

  def run : Nil
    help = invoke(%w[help notes])
    raise "wrong help page" unless help == invoke(%w[notes --help]) && help.includes?("--if-revision")
    refusal(%w[notes], "NO_PROJECT")
    alpha = json(%w[project create alpha])
    raise "unexpected reopen" unless alpha["created"].as_bool
    raise "duplicate project" if json(%w[project create alpha])["created"].as_bool
    json(%w[project switch alpha])
    check_retries
    check_targets
    check_errors
    check_projects(alpha["id"].as_s)
    check_preview
    puts "Passed #{@calls} local calls, #{@bytes} stdout bytes"
  end

  private def invoke(args : Array(String), code = 0, body = "") : String
    output = IO::Memory.new
    error = IO::Memory.new
    status = Process.run(BIN, ["run"] + args, chdir: @home,
      env: {"GORI_HOME" => @home, "GORI_PROJECT" => nil}, input: IO::Memory.new(body),
      output: output, error: error)
    @calls += 1
    @bytes += output.size
    unless status.exit_code == code
      raise "#{args.join(' ')} expected exit #{code}, got #{status}: #{error}"
    end
    output.to_s
  end

  private def json(args : Array(String)) : JSON::Any
    JSON.parse(invoke(args + ["--json"]))
  end

  private def refusal(args : Array(String), code = "INVALID_ARGUMENT") : Nil
    result = JSON.parse(invoke(args.includes?("--json") ? args : args + ["--json"], 1))
    raise "missing error message" if result["error"].as_s.empty? || result["error_kind"].as_s.empty?
    raise "unexpected success or retry" if result["ok"].as_bool || result["retryable"].as_bool
    raise "unexpected error for #{args}" unless result["error_code"] == code
  end

  private def check_retries : Nil
    create = %w[notes create --text Minutes --if-revision] << json(%w[notes --meta])["revision"].as_s
    json(create)
    refusal(create, "REVISION_CONFLICT")
    append = %w[notes append --id 1 --text Done --if-revision] << json(%w[notes --meta])["revision"].as_s
    json(append)
    refusal(append, "REVISION_CONFLICT")
    notes = json(%w[notes --all]).as_a
    raise "repeated write" unless notes.size == 1 && notes.first["text"] == "Minutes\nDone"
  end

  private def check_targets : Nil
    json(%w[notes create --text Second])
    before = json(%w[notes --all])
    %w[--id --position].each do |flag|
      [%w[notes], %w[notes update --text Changed], %w[notes append --text Changed], %w[notes delete --yes]].each do |args|
        refusal(args + [flag, "1", "#{flag}=2"])
      end
    end
    raise "ambiguous write changed notes" unless json(%w[notes --all]) == before
  end

  private def check_errors : Nil
    [%w[note], %w[notes --badflag], %w[notes --id x], %w[notes --position x],
     %w[notes create], %w[notes update --id 1 --position 2 --text fail], %w[notes delete --id 1],
     %w[project create], %w[project create two words], %w[notes --project alpha --project beta],
     %w[--json notes], %w[notes --json list], %w[notes update --id 2 fail]].each { |args| refusal(args) }
    refusal(%w[notes --id 99], "NOT_FOUND")
    refusal(%w[notes --project missing], "NOT_FOUND")
    refusal(%w[notes --json --id])
  end

  private def check_projects(alpha_id : String) : Nil
    before = json(%w[notes --meta])
    raise "wrong project" unless before["project_id"] == alpha_id
    beta = json(%w[project create beta])
    json(%w[project switch beta])
    json(%w[notes create --text Minutes])
    refusal(%w[notes append --id 1 --text Done --if-revision] << before["revision"].as_s, "REVISION_CONFLICT")
    note = json(%w[notes --id 1])
    raise "wrong write target" unless note["text"] == "Minutes" && note["project_id"] == beta["id"]
    list = json(%w[project list --query alpha --meta])
    raise "hidden match" unless list["hidden"] == 1 && list["matched"] == 1
    raise "missing match" unless json(%w[project list --query missing --meta])["matched"] == 0
  end

  private def check_preview : Nil
    body = "가" * 10_000
    invoke(%w[notes create --json], body: body)
    summary = invoke(%w[notes --json])
    raise "large preview" if summary.bytesize > 1024
    raise "missing truncation flag" unless JSON.parse(summary)[1]["title_truncated"].as_bool
    brief = json(%w[notes append --id 2 --text Done --brief])
    raise "brief update echoed the body" if brief["text"]?
    raise "lost text" unless json(%w[notes --id 2])["text"] == body + "\nDone"
  end
end

home = File.tempname("gori-notes-check")
Dir.mkdir(home)
begin
  NotesCheck.new(home).run
ensure
  FileUtils.rm_rf(home)
end
