require "../../spec_helper"
require "file_utils"

# `gori run project list` — which projects it prints, and which project a `--project`-less
# `gori run` actually reads.
#
# Both answer the same operator question: an operator with a project per worktree has
# hundreds of them, all but a few holding nothing, and every `gori run` silently reads
# whichever was touched last. `gori run history` printing "no flows" against a project
# created a minute earlier — while the one they meant still held 1609 — is that question
# going unanswered twice over.

# Private CLI glue — reopen the module for bare-call wrappers (see project_spec.cr).
module Gori::CLI::Run
  def self.project_list_tags_for_spec(tags : Array(String)) : String
    project_list_tags(tags)
  end

  # `default_db` defaults to the head of `counted`, which is what the caller derived before
  # `--query` could narrow the list — so an example that passes none keeps meaning exactly
  # what it did when `project_list_rows` took the head itself.
  def self.project_list_rows_for_spec(counted : Array({Gori::Project, Int64?}), active_db : String?,
                                      all : Bool,
                                      default_db : String? = counted.first?.try(&.[0].db_path)) : Array(ProjectListRow)
    registry = Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
    entries = counted.map do |project, _|
      Gori::ProjectRegistry::Entry.new(project, registry.id_of(project),
        File.basename(project.dir), registry.workspace_of(project))
    end
    counts = counted.map { |_, flows| Gori::Store::ProjectCensus.new(flows, nil) }
    project_list_rows(entries, counts, default_db, active_db, all)
  end

  def self.project_list_notes_for_spec(query : String?, entries : Array(Gori::ProjectRegistry::Entry),
                                       matched : Array(Gori::ProjectRegistry::Entry),
                                       rows : Array(ProjectListRow), hidden : Int32,
                                       default_db : String?) : Array(String)
    project_list_notes(query, entries, matched, rows, hidden, default_db)
  end

  def self.resolve_read_project_for_spec(project_name : String?, db_path : String?) : Gori::Project
    resolve_read_project(project_name, db_path)
  end

  # The notice is deliberately once-per-PROCESS, and a spec run is one process.
  def self.reset_default_project_notice_for_spec : Nil
    @@said_default_project = false
  end
end

private def with_project_root(&)
  root = File.tempname("gori-listroot")
  begin
    yield Gori::ProjectRegistry.new(root)
  ensure
    FileUtils.rm_rf(root)
  end
end

# A fresh `$GORI_HOME`, so `resolve_read_project` (which reads `Paths.projects_dir`) sees
# only this example's projects and not the suite-wide temp home.
private def with_gori_home(&)
  previous = ENV["GORI_HOME"]?
  home = File.tempname("gori-listhome")
  Dir.mkdir_p(File.join(home, "projects"))
  ENV["GORI_HOME"] = home
  begin
    yield Gori::ProjectRegistry.new(Gori::Paths.projects_dir)
  ensure
    previous ? (ENV["GORI_HOME"] = previous) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(home)
  end
end

describe Gori::Store do
  describe ".project_empty?" do
    it "is true for a fresh project and false once anything is in it" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { }
        Gori::Store.project_empty?(project.db_path).should be_true
        # Not a flow: a scope rule alone is something the operator made.
        with_project_store(project) { |store| store.add_scope_rule("include", "host", "ex.test") }
        Gori::Store.project_empty?(project.db_path).should be_false
      end
    end

    it "cannot tell for a missing database" do
      Gori::Store.project_empty?(File.tempname("gori-nodb")).should be_nil
    end
  end
end

describe "gori run project prune" do
  it "selects only empty projects whose bound workspace directory is gone" do
    with_project_root do |registry|
      root = File.tempname("gori-ws")
      begin
        Dir.mkdir_p(root)
        ws = ->(name : String) { File.join(root, name).tap { |d| Dir.mkdir(d) } }
        gone = registry.create_for_workspace("gone", ws.call("gone"))
        live = registry.create_for_workspace("live", ws.call("live"))
        full = registry.create_for_workspace("full", ws.call("full"))
        backup = registry.create_for_workspace("backup", ws.call("backup"))
        manual = registry.create("manual")
        [gone, live, full, backup, manual].each { |pr| with_project_store(pr) { } }
        with_project_store(full) { |store| seed_project_flow(store) }
        # A file gori did not write there (an env-migration backup) is content too.
        File.write(File.join(backup.dir, "gori.db.pre-bare-1"), "x")
        %w[gone full backup].each { |name| FileUtils.rm_rf(File.join(root, name)) }

        picked = Gori::CLI::Run.prunable_projects(registry.entries).map(&.project.db_path)
        picked.should eq([gone.db_path])
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
end

private def seed_project_flow(store) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "ex.test", port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1",
    head: "GET / HTTP/1.1\r\nHost: ex.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
end

# One handle, closed exactly once — Store#close is NOT idempotent.
private def with_project_store(project : Gori::Project, &)
  store = Gori::Store.open(project.db_path)
  begin
    yield store
  ensure
    store.close
  end
end

private def project_at(dir : String) : Gori::Project
  Gori::Project.new(File.basename(dir), File.join(dir, Gori::Project::DB_FILE))
end

describe Gori::Store do
  describe ".project_census" do
    it "counts a project's flows without opening (and migrating) it as a Store" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        Gori::Store.project_census(project.db_path).flows.should eq(0)
        with_project_store(project) { |store| 2.times { seed_project_flow(store) } }
        Gori::Store.project_census(project.db_path).flows.should eq(2)
      end
    end

    it "counts the issues in the same read, for MCP list_projects and the JSON listing" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        Gori::Store.project_census(project.db_path).issues.should eq(0)
        with_project_store(project) do |store|
          store.insert_issue("t", Gori::Store::Severity::Low, nil, nil)
          store.flush
        end
        Gori::Store.project_census(project.db_path).issues.should eq(1)
      end
    end

    it "selects just the requested fields without losing counts on older schemas" do
      with_project_root do |registry|
        project = registry.create("Example")
        path = File.join(project.dir, "tables +#%.db")
        DB.open(Gori::Store.sqlite_url(path, "busy_timeout=2000")) do |db|
          db.exec("CREATE TABLE flows(id INTEGER PRIMARY KEY)")
          db.exec("INSERT INTO flows(id) VALUES(1)")
          db.exec("CREATE TABLE issues(id INTEGER PRIMARY KEY)")
          db.exec("INSERT INTO issues(id) VALUES(1), (2)")
        end
        counts = Gori::Store::ProjectCensus.new(1_i64, nil, 2_i64)
        Gori::Store.project_census(path).should eq(counts)
        DB.open(Gori::Store.sqlite_url(path, "busy_timeout=2000")) do |db|
          db.exec("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
          db.exec("INSERT INTO settings VALUES (?, ?)", Gori::Project::DESCRIPTION_KEY, "한국어")
        end
        Gori::Store.project_census(path, with_description: false).should eq(counts)
        Gori::Store.project_census(path, with_description: false, with_issues: false)
          .should eq(Gori::Store::ProjectCensus.new(1_i64, nil))
        Gori::Store.project_census(path).should eq(Gori::Store::ProjectCensus.new(1_i64, "한국어", 2_i64))
        DB.open(Gori::Store.sqlite_url(path, "busy_timeout=2000")) { |db| db.exec("DROP TABLE issues") }
        Gori::Store.project_census(path).should eq(Gori::Store::ProjectCensus.new(1_i64, "한국어"))
      end
    end

    it "leaves missing files absent for the census and the empty check" do
      with_project_root do |registry|
        project = registry.create("Example")
        path = File.join(project.dir, "missing.db")
        Gori::Store.project_census(path).flows.should be_nil
        Gori::Store.project_empty?(path).should be_nil
        File.exists?(path).should be_false
      end
    end

    it "leaves the db's mtime alone, so a census cannot re-order the projects" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { |store| seed_project_flow(store) }
        # Backdate it: `Project#last_modified` is what sorts the registry MRU-first, and a
        # listing that stamped every project "now" would destroy the very ordering the
        # "current project" marker is read off.
        old = Time.utc(2020, 1, 2, 3, 4, 5)
        File.utime(old, old, project.db_path)
        Gori::Store.project_census(project.db_path).flows.should eq(1)
        File.info(project.db_path).modification_time.to_unix.should eq(old.to_unix)
      end
    end

    # A database with no WAL beside it (copied in, restored from an archive, or closed on a
    # platform that deletes the file): the census's first read creates one, stamped now, and
    # `last_modified` is the newer of the two files.
    it "does not stamp a project active through the WAL its own read creates" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { |store| seed_project_flow(store) }
        File.delete?("#{project.db_path}-wal")
        File.delete?("#{project.db_path}-shm")
        old = Time.utc(2020, 1, 2, 3, 4, 5)
        File.utime(old, old, project.db_path)
        project.last_modified.try(&.to_unix).should eq(old.to_unix) # the premise

        Gori::Store.project_census(project.db_path).flows.should eq(1)
        project.last_modified.try(&.to_unix).should eq(old.to_unix)
      end
    end

    # A legacy project has no `.id` sidecar, so `Project#created` is the directory mtime.
    # The census creates the WAL (and a close may delete it); either one moves that mtime.
    it "does not move a legacy project's creation time" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { |store| seed_project_flow(store) }
        File.delete?("#{project.db_path}-wal")
        File.delete?("#{project.db_path}-shm")
        File.delete?(File.join(project.dir, Gori::Project::CREATED_MARKER))
        old = Time.utc(2020, 1, 2, 3, 4, 5)
        File.utime(old, old, project.dir)
        project.created.try(&.to_unix).should eq(old.to_unix) # the premise

        Gori::Store.project_census(project.db_path).flows.should eq(1)
        project.created.try(&.to_unix).should eq(old.to_unix)
      end
    end

    # Another reader (a second census, a picker counting the same row) has the database open
    # for a few milliseconds, and its empty WAL is stamped now. Where the last close deletes
    # the WAL (Linux), taking that stamp for the project's activity wrote it onto the db file.
    it "does not take another reader's empty WAL for the project's activity" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { |store| seed_project_flow(store) }
        File.delete?("#{project.db_path}-shm")
        File.write("#{project.db_path}-wal", "")
        old = Time.utc(2020, 1, 2, 3, 4, 5)
        File.utime(old, old, project.db_path)

        Gori::Store.project_census(project.db_path).flows.should eq(1)
        File.info(project.db_path).modification_time.to_unix.should eq(old.to_unix)
      end
    end

    # `Project#last_modified` is the newer of the db file and its WAL, and a dirty WAL is
    # what a crashed or killed session leaves behind. The census's close checkpoints it — the
    # db file is rewritten and the WAL is gone — so putting the db file back to its OWN old
    # stamp threw the activity time away: the same listing sorted the project by the WAL's
    # time and printed the older one, and every later reader saw the older one for good.
    it "restores the WAL's activity time when its close checkpoints the WAL away" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        with_project_store(project) { |store| seed_project_flow(store) }
        old = Time.utc(2020, 1, 2, 3, 4, 5)
        File.utime(old, old, project.db_path)
        # A WAL whose header SQLite will not accept reads as an empty log — so the open
        # succeeds and the count is right — and what happens to the file on close differs by
        # platform: macOS resets it IN PLACE (the file stays, stamped now), Linux deletes it
        # and never touches the db file. Both have to leave the activity time where it was,
        # and CI runs both.
        wal = "#{project.db_path}-wal"
        File.write(wal, "not a wal")
        newer = old + 30.minutes
        File.utime(newer, newer, wal)
        project.last_modified.try(&.to_unix).should eq(newer.to_unix) # the premise

        Gori::Store.project_census(project.db_path).flows.should eq(1)
        project.last_modified.try(&.to_unix).should eq(newer.to_unix)
      end
    end

    it "answers nil — not 0 — for something that is not a readable project db" do
      with_project_root do |registry|
        project = registry.create("spec proj")
        Gori::Store.project_census(File.join(project.dir, "nope.db")).flows.should be_nil
        junk = File.join(project.dir, "junk.db")
        File.write(junk, "this is not a database")
        Gori::Store.project_census(junk).flows.should be_nil
      end
    end
  end
end

describe "gori run project list" do
  it "renders listing tags in order with the terminal-safe spelling of each tag" do
    Gori::CLI::Run.project_list_tags_for_spec([] of String).should eq("")
    tags = ["Team", "한글", "a\u202eb"]
    expected = "  #Team  #한글  #" + Gori::CLI::Output.term_safe(tags.last)
    Gori::CLI::Run.project_list_tags_for_spec(tags).should eq(expected)
  end

  it "marks the head of the original listing unless a pin overrides it" do
    with_project_root do |registry|
      first = registry.create("First")
      other = registry.create("Other")
      timestamp = Time.utc(2025, 1, 1)
      File.touch(first.db_path, timestamp)
      File.touch(other.db_path, timestamp + 1.second)
      listing = registry.entries
      File.touch(first.db_path, timestamp + 2.seconds)
      Gori::CLI::Run.default_project(registry, nil, nil, listing: listing).should eq({other, Gori::CLI::Run::DefaultSource::Recent})
      Gori::CLI::Run.default_project(registry, nil, "first", listing: listing).should eq({first, Gori::CLI::Run::DefaultSource::Pinned})
    end
  end

  it "neutralizes legacy terminal controls in human project names" do
    safe_name = Gori::CLI::Output.term_safe("bad\e]0;owned\a")
    safe_name.should contain("bad")
    safe_name.should contain("owned")
    safe_name.should_not contain('\e')
    safe_name.should_not contain('\a')

    safe_c1_name = Gori::CLI::Output.term_safe("bad\u{009b}name")
    safe_c1_name.should contain("bad")
    safe_c1_name.should contain("name")
    safe_c1_name.should_not contain("\u{009b}")

    source = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "project.cr"))
    source.should contain("CLI::Output.pad(terminal_project_name(pr.name), 24)")
    source.should contain("terminal_project_name(project.name, quoted: true)")
    source.should contain("terminal_project_name(project.name)}  (id")
    # The "no project matching" list moved to one helper for every surface (#1705).
    default_source = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "project_default.cr"))
    default_source.should contain(%q("#{CLI::Output.term_safe(project.name)} [#{CLI::Output.term_safe(handle)}]"))

    cli_root = File.join(__DIR__, "..", "..", "..", "src", "gori", "cli")
    run_source = File.read(File.join(cli_root, "run.cr"))
    run_source.should contain("CLI::Output.term_safe(project.name)")
    run_source.should contain("CLI::Output.term_safe(name)")
    run_source.should contain("CLI::Output.term_safe(name).inspect")
    run_source.should contain("CLI::Output.term_safe(line)")
    rewriter = File.read(File.join(cli_root, "run", "rewriter.cr"))
    rewriter.should contain("CLI::Output.term_safe(project.name)")
    colormarker = File.read(File.join(cli_root, "run", "colormarker.cr"))
    colormarker.should contain("CLI::Output.term_safe(project.name)")
    source.should contain(%q(no project matching '#{terminal_project_name(name)}'))
    source.should contain("terminal_project_name(name)}'")
  end

  it "omits a project with nothing captured in it" do
    with_project_root do |registry|
      busy = registry.create("busy")
      leftover = registry.create("leftover")
      counted = [{busy, 3_i64.as(Int64?)}, {leftover, 0_i64.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, nil, false)
      rows.map(&.project.name).should eq(["busy"])
    end
  end

  it "includes it under --all" do
    with_project_root do |registry|
      busy = registry.create("busy")
      leftover = registry.create("leftover")
      counted = [{busy, 3_i64.as(Int64?)}, {leftover, 0_i64.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, nil, true)
      rows.map(&.project.name).should eq(["busy", "leftover"])
      rows.map(&.empty?).should eq([false, true])
    end
  end

  it "always lists the project a --project-less run would read, empty or not" do
    with_project_root do |registry|
      # Head of an MRU-sorted list = what `ProjectRegistry.default_of` picks, so this is a
      # brand-new project the operator just made: 0 flows, and the very one they want to see.
      fresh = registry.create("just made")
      busy = registry.create("busy")
      counted = [{fresh, 0_i64.as(Int64?)}, {busy, 9_i64.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, nil, false)
      rows.map(&.project.name).should eq(["just made", "busy"])
      rows.map(&.current).should eq([true, false])
    end
  end

  it "always lists the project the TUI has open, even when it is neither busy nor current" do
    with_project_root do |registry|
      busy = registry.create("busy")
      open_in_tui = registry.create("open in tui")
      empty = registry.create("empty")
      counted = [{busy, 9_i64.as(Int64?)}, {open_in_tui, 0_i64.as(Int64?)}, {empty, 0_i64.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, open_in_tui.db_path, false)
      rows.map(&.project.name).should eq(["busy", "open in tui"])
      rows.map(&.tui_active).should eq([false, true])
    end
  end

  # `--query` (#1085). It narrows the ROW SOURCE, so the two things derived from that source
  # — the `◆` marker and the "empty projects hidden" tally — have to keep meaning what they
  # meant, and every way the shortened list could be misread has to be said out loud.
  it "keeps the ◆ marker on the project a --project-less run reads, whatever --query left first" do
    with_project_root do |registry|
      default = registry.create("default project")
      other = registry.create("acme staging")
      # What `--query=acme` hands the row builder: `default` is gone from the list, but it
      # is still the project every `gori run` without --project would read.
      counted = [{other, 9_i64.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, nil, false, default.db_path)
      rows.map(&.project.name).should eq(["acme staging"])
      rows.map(&.current).should eq([false]) # NOT promoted by being first in a filtered list
      # Same list, no filter: the head is the default and wears the marker.
      unfiltered = [{default, 0_i64.as(Int64?)}, {other, 9_i64.as(Int64?)}]
      Gori::CLI::Run.project_list_rows_for_spec(unfiltered, nil, false)
        .map(&.current).should eq([true, false])
    end
  end

  it "says why the list is short, and never lets a --query miss read as an empty host" do
    with_project_root do |registry|
      default = registry.create("default project")
      busy = registry.create("acme busy")
      quiet = registry.create("acme quiet")
      entries = [default, busy, quiet].map do |pr|
        Gori::ProjectRegistry::Entry.new(pr, "id#{pr.name.size}", File.basename(pr.dir), nil)
      end

      # A query that matched nothing: the count of what IS here, so nobody re-creates a
      # project they already have.
      miss = Gori::CLI::Run.project_list_notes_for_spec("zzz", entries, [] of Gori::ProjectRegistry::Entry,
        [] of Gori::CLI::Run::ProjectListRow, 0, default.db_path)
      miss.size.should eq(1) # and NOT a second line re-listing the default as excluded
      miss.first.should contain("no project matched --query=zzz")
      miss.first.should contain("3 projects on this host")

      # A query that matched, but whose empty projects were hidden: the tally counts within
      # the MATCHED set, not against the whole registry.
      matched = entries[1..]
      rows = Gori::CLI::Run.project_list_rows_for_spec([{busy, 9_i64.as(Int64?)}], nil, false, default.db_path)
      notes = Gori::CLI::Run.project_list_notes_for_spec("acme", entries, matched, rows, 1, default.db_path)
      notes.first.should contain("1 empty project hidden")
      # ...and the ◆ the query filtered out is named, because that marker is this listing's
      # only answer to "which project am I on?".
      notes.last.should contain("does not match --query=acme")
      notes.last.should contain(File.basename(default.dir))

      # No query, nothing hidden, the default present: nothing to say.
      full = Gori::CLI::Run.project_list_rows_for_spec(
        [{default, 1_i64.as(Int64?)}], nil, false, default.db_path)
      Gori::CLI::Run.project_list_notes_for_spec(nil, entries, entries, full, 0, default.db_path)
        .should be_empty
    end
  end

  it "keeps a project the census could not read, because unmeasured is not empty" do
    with_project_root do |registry|
      busy = registry.create("busy")
      unreadable = registry.create("unreadable")
      counted = [{busy, 9_i64.as(Int64?)}, {unreadable, nil.as(Int64?)}]
      rows = Gori::CLI::Run.project_list_rows_for_spec(counted, nil, false)
      rows.map(&.project.name).should eq(["busy", "unreadable"])
    end
  end
end

describe "gori run — the defaulted project" do
  it "says which project it used when --project and --db are both omitted" do
    with_gori_home do |registry|
      registry.create("demo")
      notice = IO::Memory.new
      Gori::CLI::Run.default_project_io = notice
      Gori::CLI::Run.reset_default_project_notice_for_spec
      begin
        Gori::CLI::Run.resolve_read_project_for_spec(nil, nil).name.should eq("demo")
        notice.to_s.should contain("using project demo (most recently active)")
        # Once per PROCESS: one command resolves its project up to three times, and three
        # copies of the line read like three different projects.
        Gori::CLI::Run.resolve_read_project_for_spec(nil, nil)
        notice.to_s.scan("using project").size.should eq(1)
      ensure
        Gori::CLI::Run.default_project_io = STDERR
      end
    end
  end

  it "stays quiet when --project names the project outright" do
    with_gori_home do |registry|
      registry.create("demo")
      notice = IO::Memory.new
      Gori::CLI::Run.default_project_io = notice
      Gori::CLI::Run.reset_default_project_notice_for_spec
      begin
        Gori::CLI::Run.resolve_read_project_for_spec("demo", nil).name.should eq("demo")
        notice.to_s.should be_empty
      ensure
        Gori::CLI::Run.default_project_io = STDERR
      end
    end
  end

  it "stays quiet when --db names the database outright" do
    with_gori_home do |registry|
      project = registry.create("demo")
      notice = IO::Memory.new
      Gori::CLI::Run.default_project_io = notice
      Gori::CLI::Run.reset_default_project_notice_for_spec
      begin
        Gori::CLI::Run.resolve_read_project_for_spec(nil, project.db_path)
        notice.to_s.should be_empty
      ensure
        Gori::CLI::Run.default_project_io = STDERR
      end
    end
  end
end

module Gori::CLI::Run
  def self.project_json_for_spec(rows : Array(ProjectListRow), meta : Bool) : JSON::Any
    JSON.parse(project_list_json(rows, 0, meta))
  end

  def self.empty_project_list_for_spec(hidden : Int32, meta : Bool) : JSON::Any
    JSON.parse(project_list_json([] of ProjectListRow, hidden, meta))
  end
end

describe "project list --meta" do
  it "keeps project JSON replacement characters and local offsets byte-compatible" do
    with_project_root do |registry|
      project = registry.create("Example")
      stamp = Time.unix(1_700_000_000)
      File.touch(project.db_path, stamp)
      bad = "서울\xff\xe2\x82"
      source = Gori::Project.new(bad, project.db_path)
      entry = Gori::ProjectRegistry::Entry.new(source, bad, bad, bad)
      row = Gori::CLI::Run::ProjectListRow.new(entry, 7_i64, bad, false, false, 3_i64)
      json = Gori::CLI::Run.project_json_for_spec([row], true)["projects"][0]
      %w[name id slug workspace description].each { |field| json[field].should eq(bad.scrub) }
      json["time"].should eq(Gori::LocalTime.of(stamp).to_s("%Y-%m-%dT%H:%M:%S%:z"))
    end
  end

  it "grows long project output beyond the initial JSON capacity" do
    with_project_root do |registry|
      first = registry.create("ABC")
      entry = registry.entries.first
      note = "서울\n\"A\"" * 222
      rows = Array.new(3) { |i| Gori::CLI::Run::ProjectListRow.new(entry, i.to_i64, note, i == 0, false) }
      plain = Gori::CLI::Run.project_json_for_spec(rows, false)
      meta = Gori::CLI::Run.project_json_for_spec(rows, true)
      meta["projects"].should eq(plain)
      plain[0]["db_path"].should eq(first.db_path)
      plain[2]["description"].should eq(note)
      plain.as_a.map(&.["flows"].as_i).should eq([0, 1, 2])
    end
  end

  it "distinguishes hidden matches from no match without changing the plain list" do
    Gori::CLI::Run.empty_project_list_for_spec(1, false).as_a.should be_empty
    Gori::CLI::Run.empty_project_list_for_spec(0, true)["matched"].should eq(0)
    result = Gori::CLI::Run.empty_project_list_for_spec(1, true)
    result["matched"].should eq(1)
    result["hidden"].should eq(1)
    result["projects"].as_a.should be_empty
  end
end

describe "gori run project metadata" do
  it "keeps legacy bytes on disk while returning valid JSON with and without --meta" do
    with_gori_home do |registry|
      invalid = String.new(Bytes[0x61, 0xff])
      project = registry.create("demo")
      with_project_store(project) { |store| store.set_setting(Gori::Project::DESCRIPTION_KEY, invalid).should be_true }
      File.write(File.join(project.dir, Gori::ProjectRegistry::NAME_FILE), invalid)
      [false, true].each do |meta|
        args = %w[project list --all --json]
        args << "--meta" if meta
        output = stdout_captured { Gori::CLI::Run.dispatch(args) }
        output.valid_encoding?.should be_true
        result = JSON.parse(output)
        row = (meta ? result["projects"] : result)[0]
        row["description"].as_s.should eq("a\u{fffd}")
        row["name"].as_s.should eq("a\u{fffd}")
      end
      with_project_store(project) { |store| store.setting(Gori::Project::DESCRIPTION_KEY).should eq(invalid) }
    end
  end

  it "still resolves the default project when the notice stream is closed" do
    with_gori_home do |registry|
      registry.create("demo")
      previous = Gori::CLI::Run.default_project_io
      Gori::CLI::Run.default_project_io = IO::Memory.new.tap(&.close)
      Gori::CLI::Run.reset_default_project_notice_for_spec
      begin
        Gori::CLI::Run.resolve_read_project_for_spec(nil, nil).name.should eq("demo")
      ensure
        Gori::CLI::Run.default_project_io = previous
        Gori::CLI::Run.reset_default_project_notice_for_spec
      end
    end
  end
end

describe "Project list row ownership" do
  it "keeps project counts aligned after filtering several empty rows" do
    values = [0_i64, 5_i64, 0_i64, 8_i64, 0_i64, nil].map_with_index do |n, i|
      {Gori::Project.new("item#{i}", "/p/item#{i}/gori.db"), n}
    end
    rows = Gori::CLI::Run.project_list_rows_for_spec(values, nil, false, default_db: nil)
    rows.map { |r| {r.project.name, r.flows} }.should eq([{"item1", 5_i64}, {"item3", 8_i64}, {"item5", nil}])
  end

  it "keeps the original census available when hiding empty projects" do
    values = Array.new(32) do |i|
      n = (i.odd? ? 1_i64 : 0_i64).as(Int64?)
      {Gori::Project.new("row#{i}", "/p/row#{i}/gori.db"), n}
    end
    picked = Gori::CLI::Run.project_list_rows_for_spec(values, nil, false)
    picked.size.should eq(17)
    picked.first.current.should be_true
    Gori::CLI::Run.project_list_rows_for_spec(values, nil, true).size.should eq(32)
  end
end
