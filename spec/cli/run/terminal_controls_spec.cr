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
