require "../spec_helper"

private def doctor_summary(env = {} of String => String, size : {Int32, Int32}? = nil) : String
  String.build do |io|
    Gori::CLI::Doctor.write(io, report: false, env: env, size: size)
  end
end

# Exercise the executable's early dispatcher with both output streams redirected.
private def redirected_doctor(args : Array(String)) : String
  {% if flag?(:win32) %}
    pending!("Redirecting the standard descriptors requires POSIX dup")
  {% else %}
    errors = File.tempfile("gori-doctor", ".err")
    STDERR.flush
    saved = IO::FileDescriptor.new(LibC.dup(STDERR.fd))
    begin
      STDERR.reopen(errors)
      output = stdout_captured { Gori::CLI.print_standalone_info(args).should be_true }
      STDERR.flush
      errors.size.should eq(0)
      output
    ensure
      STDERR.reopen(saved)
      saved.close
      errors.delete
    end
  {% end %}
end

describe Gori::CLI::Doctor do
  it "reports the linked SQLite version and marks missing terminal metadata unknown" do
    doctor_summary.lines.should eq([
      "gori: #{Gori::VERSION}",
      "SQLite: #{String.new(LibSQLite3.libversion)}",
      "OS: #{Gori::Update.current_os}",
      "Architecture: #{Gori::Update.current_arch}",
      "Terminal: unknown",
      "Terminal size: unknown",
      "Session: unknown",
    ])
  end

  it "uses fixed terminal names, numeric dimensions and concurrent session labels" do
    env = {
      "TERM_PROGRAM"    => "WezTerm",
      "TERM"            => "tmux-256color",
      "WSL_INTEROP"     => "/run/WSL/private",
      "WAYLAND_DISPLAY" => "private-wayland",
      "DISPLAY"         => "private-host:0",
      "SSH_CLIENT"      => "private-address",
    }
    doctor_summary(env, {132, 42}).lines.last(3).should eq([
      "Terminal: WezTerm", "Terminal size: 132x42", "Session: WSL, Wayland, SSH, tmux",
    ])
    doctor_summary({"TERM" => "xterm-kitty", "DISPLAY" => "private-host:1"}).lines.last(3).should eq([
      "Terminal: kitty", "Terminal size: unknown", "Session: X11",
    ])
    doctor_summary({"WT_SESSION" => "private-guid", "XDG_SESSION_TYPE" => "wayland"}).lines.last(3).should eq([
      "Terminal: Windows Terminal", "Terminal size: unknown", "Session: Wayland",
    ])
  end

  it "recognizes the same tmux program for the terminal and session regardless of case" do
    doctor_summary({"TERM_PROGRAM" => "TmUx"}).lines.last(3).should eq([
      "Terminal: tmux", "Terminal size: unknown", "Session: tmux",
    ])
  end

  it "never treats partial matches or arbitrary environment strings as printable metadata" do
    env = {
      "TERM_PROGRAM"     => "iTerm.app\nprivate",
      "TERM"             => "xterm-256color\e]0;private\a",
      "XDG_SESSION_TYPE" => "x11\u{9b}31m",
      "COLUMNS"          => "80\rprivate",
      "LINES"            => "12345678901234567890",
    }
    doctor_summary(env).should eq(doctor_summary)
  end

  it "prints the same summary in the draft, keeps stderr empty and leaves GORI_HOME untouched" do
    home = File.tempname("gori-private-home", dir: GORI_TEST_HOME)
    secret = "/private/user@private-host\e]0;private-title\a\n\r\u{9b}31m"
    vars = %w[TERM TERM_PROGRAM TERM_PROGRAM_VERSION XDG_SESSION_TYPE DISPLAY SSH_CONNECTION
      TMUX WSL_DISTRO_NAME COLUMNS LINES USER HOSTNAME GORI_PROJECT SSLKEYLOGFILE].to_h { |key| {key, secret} }
    vars["GORI_HOME"] = home
    saved = vars.keys.to_h { |key| {key, ENV[key]?} }
    begin
      vars.each { |key, value| ENV[key] = value }
      summary = redirected_doctor(%w[doctor])
      File.exists?(home).should be_false

      Dir.mkdir(home)
      settings = File.join(home, "settings.json")
      File.write(settings, "private broken settings")
      report = redirected_doctor(%w[doctor --report])
      Dir.children(home).should eq(["settings.json"])
      File.read(settings).should eq("private broken settings")

      summary.should start_with("gori: #{Gori::VERSION}\n")
      report.should eq("## Environment\n\n```text\n#{summary}```\n\n" \
                       "## Steps to reproduce\n\n## Expected behavior\n\n## Actual behavior\n")
      report.should_not contain("private")
      report.should_not match(/[^\x20-\x7e\n]/)
    ensure
      saved.each { |key, value| ENV[key] = value }
      FileUtils.rm_rf(home)
    end
  end
end
