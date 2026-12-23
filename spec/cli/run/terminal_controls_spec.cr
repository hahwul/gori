require "../../spec_helper"

module Gori::CLI::Run
  def self.mine_baseline_for_spec(ev : Miner::BaselineEvent) : Nil
    mine_baseline(ev)
  end

  def self.discover_done_for_spec(ev : Discover::DoneEvent) : Nil
    discover_done(ev, -> { nil.as(Discover::PoolStats?) })
  end

  def self.race_member_line_for_spec(label : String, r : Repeater::Result) : String
    race_member_line(label, r)
  end
end

# A window-title OSC, then the 8-bit CSI that no byte filter below 0x20 sees.
private EVIL = "\e]0;PWN\a\u{9b}31m"

# STDERR pointed at a file for the block, as `stdout_captured` does STDOUT.
private def stderr_captured(&) : String
  {% if flag?(:win32) %}
    pending!("STDERR is a handle on Windows, not an fd to dup")
  {% else %}
    path = File.tempname("gori-stderr", ".out")
    STDERR.flush
    saved = LibC.dup(STDERR.fd)
    File.open(path, "w") { |f| STDERR.reopen(f) }
    begin
      yield
    ensure
      STDERR.flush
      STDERR.reopen(IO::FileDescriptor.new(saved))
    end
    File.read(path).tap { File.delete?(path) }
  {% end %}
end

private def no_controls(text : String) : Nil
  text.each_char.select { |c| c.control? && c != '\n' }.to_a.should be_empty
end

# What an origin sent back reaches these lines inside an engine's own sentence.
describe "gori run — engine events on a terminal" do
  it "neutralises a mine baseline's warning and note, and keeps the note's line" do
    shown = stderr_captured do
      Gori::CLI::Run.mine_baseline_for_spec(Gori::Miner::BaselineEvent.new(false, "reset #{EVIL}", "calibrated #{EVIL}"))
    end
    no_controls(shown)
    shown.should start_with("baseline: UNSTABLE — reset ")
    shown.should contain("\n  calibrated ⟨ESC⟩]0;PWN⟨BEL⟩")

    plain = stderr_captured do
      Gori::CLI::Run.mine_baseline_for_spec(Gori::Miner::BaselineEvent.new(true, "size varies", "a note"))
    end
    plain.should eq("baseline: stable — size varies\n  a note\n")
  end

  it "neutralises the Location a discover seed redirected to" do
    progress = Gori::Discover::Progress.new(1_i64, nil, 0, 0_i64, 0, Gori::Discover::Phase.values.first)
    stats = Gori::Discover::RunStats.new(1_i64, 0, 0, 0, 0, 0, 0, [0, 0, 0, 0],
      seed_status: 302, seed_redirect: "/a#{EVIL}")
    shown = stderr_captured do
      Gori::CLI::Run.discover_done_for_spec(Gori::Discover::DoneEvent.new(progress, stats, false))
    end
    no_controls(shown)
    shown.should contain("the seed redirected (302 → /a")
  end

  it "neutralises a race member's error" do
    result = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, "peer closed (#{EVIL})")
    line = Gori::CLI::Run.race_member_line_for_spec("#1 GET /", result)
    no_controls(line)
    line.should start_with("  #1 GET /\n    ✗ peer closed (")
  end

  it "leaves no engine event's text raw in a print" do
    glob_files(File.join(__DIR__, "../../../src/gori/cli/run"), "*.cr").each do |path|
      File.read(path).should_not match(/#\{ev\.(message|warning|note)\}/), failure_message: path
    end
  end
end

# The teardown stays out of an `ensure`, as in `with_store`: on Windows `stdout_captured` goes
# pending inside it.
private def with_db(&)
  db = File.tempname("gori-term-controls", ".db")
  store = Gori::Store.open(db)
  raised = run_capturing { yield store, db }
  store.close
  delete_db_files(db)
  raise raised if raised
end

# A capture, an import or another project's archive wrote these.
describe "gori run — stored fields on a terminal" do
  it "neutralises the HTTP version `history show` heads the request with" do
    with_db do |store, db|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "c.test", port: 80, method: "GET", target: "/",
        http_version: "HTTP/1.1#{EVIL}", head: "GET / HTTP/1.1\r\nHost: c.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      shown = stdout_captured { Gori::CLI::Run.dispatch(["history", "show", id.to_s, "--db", db]) }
      no_controls(shown)
      shown.should contain("=== REQUEST (HTTP/1.1 ]0;PWN 31m) ===")
    end
  end

  it "neutralises a session slot's header names, rules and refresh steps" do
    slot = Gori::SessionSlot.new("s", [{"X#{EVIL}", "v"}], ["Y#{EVIL}"], false, ["R#{EVIL}"])
    [true, false].each { |values| no_controls(Gori::CLI::Run.session_slot_row(slot, values)) }
    no_controls(Gori::CLI::Run.session_slot_detail(slot, false))
    plain = Gori::SessionSlot.new("s", [{"Cookie", "v"}], [] of String, false, ["TOKEN"])
    Gori::CLI::Run.session_slot_row(plain, false).should contain(plain.summary)
  end

  it "neutralises the bypass hosts and host overrides a project lists" do
    with_db do |store, db|
      store.set_setting(Gori::Scope::SETTING_BYPASS, ["b#{EVIL}.test"].to_json)
      store.add_host_override("h#{EVIL}.test", "127.0.0.1")
      store.add_host_override("plain.test", "127.0.0.2")
      scope = stdout_captured { Gori::CLI::Run.dispatch(["project", "scope", "list", "--db", db]) }
      no_controls(scope)
      hosts = stdout_captured { Gori::CLI::Run.dispatch(["project", "host-override", "list", "--db", db]) }
      no_controls(hosts)
      hosts.should contain("#2  127.0.0.2        plain.test\n")
    end
  end
end

describe "gori run --json — C1 controls on a terminal" do
  it "escapes them in a listing and in one flow, and the parsed value is unchanged" do
    with_db do |store, db|
      host = "c\u{9b}2J.test"
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: host, port: 80, method: "GET", target: "/é",
        http_version: "HTTP/1.1", head: "GET /é HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      list = stdout_captured { Gori::CLI::Run.dispatch(["history", "--json", "--db", db]) }
      show = stdout_captured { Gori::CLI::Run.dispatch(["history", "show", id.to_s, "--json", "--db", db]) }
      {list, show}.each do |doc|
        no_controls(doc)
        doc.should contain("/é")
      end
      JSON.parse(list).as_a[0]["host"].as_s.should eq(host)
      JSON.parse(show)["flow"]["host"].as_s.should eq(host)
    end
  end
end
