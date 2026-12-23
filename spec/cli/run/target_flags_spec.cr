require "../../spec_helper"
require "file_utils"

# Which database a `gori run` command actually opens, when the argv answers that twice.
#
# `--db PATH` and `--project NAME` are the same question — WHICH project — and `--db` used to
# win in silence. So `gori run history --db "$DB" --project "$PROJ"` read `$DB` and exited 0
# with a `$PROJ` that need not have existed at all: never resolved, never checked, never
# mentioned. On a read that only misleads. `history delete -q … --yes`, `history clear --yes`
# and `project delete` take the SAME pair, and there the invisible winner decides which
# project gets emptied.
#
# The sentence is asserted rather than the abort, for the reason `colormarker_rule_row` and
# `view_row` are public: `refuse_two_targets` ends in `abort`, and a spec cannot drive a call
# that exits the process.
describe "gori run — --db and --project are one question, not two" do
  it "refuses the pair rather than picking a winner" do
    msg = Gori::CLI::Run.two_targets_error("acme", "/tmp/x.db")
    msg.should_not be_nil
    msg.not_nil!.should contain("not both")
    # It names the flag that would have LOST, because that is the one the operator will be
    # surprised about — the whole defect is that --project went unread.
    msg.not_nil!.should contain(%("acme"))
  end

  it "carries the subcommand's own prefix, so capture's error reads like capture's" do
    Gori::CLI::Run.two_targets_error("acme", "/tmp/x.db", "gori run capture")
      .not_nil!.should start_with("gori run capture:")
  end

  # capture, import and discover create-or-reopen a `--db`; `Dir.exists?` raised on a path
  # gori cannot stat, so the command backtraced. That case now defers to `Store.open`.
  {"gori run capture", "gori run import", "gori run discover"}.each do |prefix|
    it "#{prefix} refuses an unusable --db by name and defers an unstatable one" do
      dir = File.tempname("gori-explicit-db")
      Dir.mkdir_p(dir)
      begin
        Gori::CLI::Run.explicit_db_error(dir, prefix).not_nil!
          .should start_with("#{prefix}: --db is a directory")
        Gori::CLI::Run.explicit_db_error(File.join(dir, "nope", "x.db"), prefix).not_nil!
          .should contain("parent directory does not exist")
        Gori::CLI::Run.explicit_db_error(File.join(dir, "x.db"), prefix).should be_nil
        {% unless flag?(:win32) %}
          loop_path = File.join(dir, "loop.db")
          File.symlink(loop_path, loop_path)
          Gori::CLI::Run.explicit_db_error(loop_path, prefix).should be_nil
          Gori::CLI::Run.explicit_db_error(File.join(loop_path, "x.db"), prefix).should be_nil
        {% end %}
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  it "stays out of the way when only one names the target" do
    Gori::CLI::Run.two_targets_error("acme", nil).should be_nil
    Gori::CLI::Run.two_targets_error(nil, "/tmp/x.db").should be_nil
    Gori::CLI::Run.two_targets_error(nil, nil).should be_nil
  end

  # `--project=` / `--db=` with nothing after the `=` reach the resolvers as "". An empty
  # string is not a second answer to the question, so it must not start being refused as one:
  # `presence` here leaves the pre-existing precedence (--db first) to handle the pair exactly
  # as it always did, rather than turning a combination that worked into an abort.
  it "treats an empty flag value as unset, so no working argv starts failing" do
    Gori::CLI::Run.two_targets_error("", "/tmp/x.db").should be_nil
    Gori::CLI::Run.two_targets_error("acme", "").should be_nil
  end
end

# Private resolvers, reopened for a bare-call wrapper (the whitebox trick every CLI spec uses).
module Gori::CLI::Run
  def self.project_and_view_for_spec(args : Array(String)) : {ProjectFlags, String?}
    proj = ProjectFlags.new
    view = nil
    parse_args(args, "gori run history") do |p|
      project_options(p, proj, "read")
      p.on("--view=NAME", "Saved History view") { |v| view = v }
    end
    {proj, view}
  end

  def self.resolve_read_project_for_spec(project_name : String?, db_path : String?) : Gori::Project
    resolve_read_project(project_name, db_path)
  end

  def self.project_write_failure_for_spec(prefix : String, project : Gori::Project) : String
    project_write_failure(prefix, project)
  end
end

# What a failed `open_store` says, when the failure is not what the wrapper implies.
#
# A write subcommand opens for write and `Store.open` migrates, so a peer holding the write
# lock (a TUI, a `gori run capture`, an MCP server) fails the open after the CLI's bounded
# SQLite busy timeout
# with SQLite's bare "database is locked" — printed under "cannot open database <path>".
# That reads as a corrupt or unreadable FILE, and it is the opposite: the file is fine and the
# condition clears on its own. Reproduced against a peer holding `BEGIN IMMEDIATE`.
describe "gori run — what a refused open blames" do
  # The ADVICE is pinned word for word, not `contain("retry")`: any wording satisfies that,
  # which is how "read it with a read-only subcommand" — the one workaround an operator can
  # act on against a live TUI — drifted out and "close the other instance" (what they already
  # knew) drifted in without a spec noticing.
  it "names a peer's write lock as transient, and the read-only workaround" do
    hint = Gori::CLI::Run.open_failure_hint(Exception.new("database is locked"))
    hint.should contain("locked by another gori")
    hint.should contain("Nothing is wrong with the file")
    hint.should contain("read it with a read-only subcommand")
    hint.should contain("close the other instance")
  end

  it "does not tell a read-only open to use a read-only subcommand" do
    hint = Gori::CLI::Run.open_failure_hint(Exception.new("database is locked"), nil, true)
    hint.should contain("locked by another gori")
    hint.should_not contain("read-only subcommand")
  end

  # The pool-exhausted spelling carries the same advice as the lock spelling: both are "a peer
  # has it", and an operator should not have to read them differently.
  it "gives the busy-pool spelling the same advice" do
    hint = Gori::CLI::Run.open_failure_hint(
      Exception.new("Could not check out a connection in 1.0 seconds"))
    hint.should contain("another gori")
    hint.should contain("read it with a read-only subcommand")
    hint.should contain("close the other instance")
  end

  # `--db PATH` never names a project, so `resolve_read_project` synthesises `Project#name`
  # from the path's PARENT DIRECTORY. The lock hint used to print that as `project
  # "claude-501" is locked` — a project that does not exist. Driven through the real resolver
  # rather than a hand-fed name, so the derivation is what is under test.
  it "does not present a --db target's directory as a project" do
    with_tempdir do |dir|
      scratch = File.join(dir, "claude-501")
      Dir.mkdir_p(scratch)
      db = File.join(scratch, "mycap.db")
      File.write(db, "x")
      project = Gori::CLI::Run.resolve_read_project_for_spec(nil, db)
      project.name.should eq("claude-501") # the derivation that made the old sentence a lie
      # Through `open_failure_message`, the seam `open_store`'s abort uses, which is handed the
      # whole Project — not the hint helper with a hand-picked argument list.
      %w[database\ is\ locked Could\ not\ check\ out\ a\ connection].each do |msg|
        message = Gori::CLI::Run.open_failure_message(Exception.new(msg), project)
        message.should start_with("gori run: cannot open database #{db}: #{msg}")
        # The PATH carries the directory, and that is right; the quoted NAME is what must not.
        message.should_not contain(%("claude-501"))
        message.should_not contain("project \"")
        message.should contain("this project")
      end
      # The repeater write refusals name the PATH, which is true for both target forms.
      sentence = Gori::CLI::Run.project_write_failure_for_spec("gori run repeater send: response was NOT saved", project)
      sentence.should contain(db)
      sentence.should_not contain(%("claude-501"))
    end
  end

  it "covers the table-lock spelling SQLite also uses" do
    Gori::CLI::Run.open_failure_hint(Exception.new("database table is locked"))
      .should contain("another gori")
  end

  it "tells a read-only file from a broken one, when SQLite says so" do
    hint = Gori::CLI::Run.open_failure_hint(Exception.new("attempt to write a readonly database"))
    hint.should contain("not writable")
    hint.should_not contain("another gori")
  end

  # …and when it does NOT say so, which is the case that actually reaches an operator.
  # crystal-sqlite3 rescues everything `sqlite3_open_v2` and the pragmas raise and re-raises a
  # bare `DB::ConnectionRefused` — no message, no cause — so a write against a read-only file
  # arrived here as an empty message and was told "not a valid SQLite database (or unreadable)"
  # about a database it could still read perfectly well. Reproduced on the binary with mode
  # 0444; the message-matching branch above can never fire on that path.
  it "asks the filesystem when the driver threw the reason away" do
    next unless permissions_enforced?
    with_tempdir do |dir|
      db = File.join(dir, "gori.db")
      File.write(db, "x")
      File.chmod(db, 0o444)
      Gori::CLI::Run.open_failure_hint(DB::ConnectionRefused.new, db, false)
        .should contain("not writable")
    end
  end

  # SQLite writes `-wal` and `-shm` BESIDE the file, so a writable database in a read-only
  # directory fails exactly the same way and has to be named the same way.
  it "counts the directory, because WAL needs it" do
    posix_only!("a read-only directory (Windows has no directory write bit)")
    next unless permissions_enforced?
    with_tempdir do |dir|
      db = File.join(dir, "gori.db")
      File.write(db, "x")
      File.chmod(dir, 0o555)
      begin
        Gori::CLI::Run.open_failure_hint(DB::ConnectionRefused.new, db, false)
          .should contain("not writable")
      ensure
        File.chmod(dir, 0o755)
      end
    end
  end

  # A read-only open is ALLOWED to be on a non-writable FILE — that is the whole point of
  # `read_only: true`, and #752 is why the read commands use it. Verified on the binary: a
  # 0444 database in a writable directory lists its flows fine. So a failure there is not
  # about permissions and must not be blamed on them.
  it "does not blame the file's own mode for a read-only open" do
    with_tempdir do |dir|
      db = File.join(dir, "gori.db")
      File.write(db, "x")
      File.chmod(db, 0o444)
      Gori::CLI::Run.open_failure_hint(DB::ConnectionRefused.new, db, true).should eq("")
    end
  end

  # …but a read-only DIRECTORY defeats a read too, and that is the case an operator actually
  # meets: an archived engagement, or a colleague's project on a read-only mount. WAL keeps
  # `-shm`/`-wal` beside the file, so SQLite must create them there even to read. `gori run
  # history --db …` on one answered "not a valid SQLite database (or unreadable)" about a
  # database that is both — the single most misleading thing this surface could say.
  it "names the directory when even a READ needs it" do
    posix_only!("a read-only directory (Windows has no directory write bit)")
    next unless permissions_enforced?
    with_tempdir do |dir|
      db = File.join(dir, "gori.db")
      File.write(db, "x")
      File.chmod(dir, 0o555)
      begin
        hint = Gori::CLI::Run.open_failure_hint(DB::ConnectionRefused.new, db, true)
        hint.should contain("DIRECTORY")
        hint.should contain("READ")
      ensure
        File.chmod(dir, 0o755)
      end
    end
  end

  # Everything else keeps the wording it had — a genuinely unreadable or non-SQLite file must
  # still land on "not a valid SQLite database", with nothing appended to soften it.
  it "adds nothing to a failure it cannot explain" do
    with_tempdir do |dir|
      db = File.join(dir, "gori.db")
      File.write(db, "not a database")
      Gori::CLI::Run.open_failure_hint(Exception.new("file is not a database"), db, false).should eq("")
      Gori::CLI::Run.open_failure_hint(Exception.new(nil), db, false).should eq("")
    end
    # …including when there is no path to interrogate at all.
    Gori::CLI::Run.open_failure_hint(Exception.new(nil)).should eq("")
    Gori::CLI::Run.open_failure_hint(Exception.new(nil), "/nonexistent/gori.db", false).should eq("")
  end
end

# `File::Info.writable?` is `access(2)` against the REAL uid, and uid 0 gets W_OK on a 0444
# file and a 0555 directory. So under root — any plain `docker run … crystal spec`, which is
# how this repo's release container builds — the four permission examples below would fail on
# a hint that is behaving exactly as designed. Ask the filesystem instead of guessing the uid:
# it also covers a mount that ignores modes. (The same blindness means the hint never fires for
# a root operator in production, which is a limitation of `access(2)`, not of the branch.)
private def permissions_enforced? : Bool
  dir = File.tempname("gori-permcheck")
  Dir.mkdir_p(dir)
  begin
    probe = File.join(dir, "probe")
    File.write(probe, "x")
    File.chmod(probe, 0o444)
    !File::Info.writable?(probe)
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def with_tempdir(&)
  dir = File.tempname("gori-openhint")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    File.chmod(dir, 0o755) rescue nil
    FileUtils.rm_rf(dir)
  end
end

# `--project`/`--db` in front of a verb (#1625): every dispatcher routes on the words, so the
# flag is moved past them rather than taught to each one.
describe "gori run — a target flag before the verbs" do
  it "moves --project/--db past the leading words, in either spelling" do
    Gori::CLI::Run.hoist_target_flags(%w[--project=X project scope add --host=a])
      .should eq(%w[project scope add --project=X --host=a])
    Gori::CLI::Run.hoist_target_flags(%w[project --project X scope list])
      .should eq(%w[project scope list --project X])
    Gori::CLI::Run.hoist_target_flags(%w[--db /t/g.db history ls])
      .should eq(%w[history ls --db /t/g.db])
  end

  it "leaves everything from the first other flag or `--` alone" do
    Gori::CLI::Run.hoist_target_flags(%w[send -d --db=x http://a]).should eq(%w[send -d --db=x http://a])
    Gori::CLI::Run.hoist_target_flags(%w[shell --project p -- curl --db q]).should eq(%w[shell --project p -- curl --db q])
    Gori::CLI::Run.hoist_target_flags(%w[history --project]).should eq(%w[history --project])
  end

  it "leaves option values that look like a target flag to the command parser" do
    args = Gori::CLI::Run.hoist_target_flags(%w[--project alpha history --view --project --db=/tmp/g.db])
    args.shift.should eq("history")
    proj, view = Gori::CLI::Run.project_and_view_for_spec(args)
    proj.name.should eq("alpha")
    proj.db.should eq("/tmp/g.db")
    view.should eq("--project")
  end

  it "uses the already assigned value when checking every target option for duplicates" do
    root = File.join(__DIR__, "..", "..", "..", "src", "gori", "cli")
    files = glob_files(File.join(root, "run"), "*.cr") << File.join(root, "run.cr")
    unchecked = files.flat_map do |file|
      File.read_lines(file).select do |line|
        match = line.match(/p\.on\("(--project|--db)=[^\n]+?\{ \|v\| ([\w.]+) = /)
        match && !line.includes?(%(#{match[2]} = once(#{match[2]}, v, "#{match[1]}")))
      end
    end
    unchecked.should be_empty
  end
end

# `--target` is the dial origin; the path belongs to the request line, and one written in the
# flag used to vanish without a word.
describe "Gori::CLI::Run.target_path_note" do
  it "names a path the request will not use" do
    note = Gori::CLI::Run.target_path_note("https://a.test/api/login?x=1", "GET / HTTP/1.1\r\n\r\n").not_nil!
    note.should contain("/api/login?x=1")
    note.should contain("not used")
    Gori::CLI::Run.target_path_note("$ENV.BASE/api", nil).not_nil!.should contain("/api")
    Gori::CLI::Run.target_path_note("https://a.test?x=1", nil).not_nil!.should contain("?x=1")
  end

  it "says nothing for an origin, or for the path the request already sends" do
    ["https://a.test", "a.test:8443", "https://a.test/", "https://[::1]:8443"].each do |t|
      Gori::CLI::Run.target_path_note(t, nil).should be_nil, t
    end
    Gori::CLI::Run.target_path_note(nil, "GET / HTTP/1.1").should be_nil
    Gori::CLI::Run.target_path_note("https://a.test/api", "GET /api?q=§x§ HTTP/1.1\r\n\r\n").should be_nil
    Gori::CLI::Run.target_path_note("https://a.test/api?q=1", "GET /api?q=1 HTTP/1.1\r\n\r\n").should be_nil
    # However the request line spells that path: absolute-form, after a blank line, two spaces.
    ["GET https://a.test/api HTTP/1.1\r\n\r\n", "\r\nGET /api HTTP/1.1\r\n\r\n", "GET  /api HTTP/1.1\r\n\r\n"].each do |req|
      Gori::CLI::Run.target_path_note("https://a.test/api", req).should be_nil, req
    end
  end

  it "reads a target that is not UTF-8" do
    raw = String.new(Bytes[0x2f, 0xff])
    Gori::CLI::Run.target_path_note("http://a.test#{raw}", nil).not_nil!.should contain("not used")
    Gori::CLI::Run.target_path_note("http://a.test#{raw}", "GET #{raw} HTTP/1.1\r\n\r\n").should be_nil
  end
end
