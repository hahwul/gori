require "./spec_helper"
require "file_utils"

private def with_tmp_dir(&)
  dir = File.tempname("gori-project")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Gori::Project do
  it "uses the literal database parent for both relative and absolute project paths" do
    ["demo.db", "a/../b/gori.db", File.join(Dir.tempdir, "작업 폴더", "test #1.db")].each do |path|
      p = Gori::Project.new("demo", path)
      p.dir.should eq(File.dirname(path))
      p.db_path.should eq(path)
      p.should eq(Gori::Project.new("demo", path))
    end
  end

  it "shares the capture lock and status marker for the registry database's Windows case aliases" do
    with_tmp_dir do |dir|
      registry_db = Gori::Project.new("p", File.join(dir, "gori.db"))
      upper_db = Gori::Project.new("p", File.join(dir, "GORI.DB"))
      another_db = Gori::Project.new("p", File.join(dir, "other.db"))

      {% if flag?(:win32) %}
        upper_db.canonical?.should be_true
        upper_db.capture_lock_path.should eq(registry_db.capture_lock_path)
        upper_db.capture_status_path.should eq(registry_db.capture_status_path)
      {% else %}
        upper_db.canonical?.should be_false
        upper_db.capture_lock_path.should_not eq(registry_db.capture_lock_path)
        upper_db.capture_status_path.should_not eq(registry_db.capture_status_path)
      {% end %}
      another_db.capture_lock_path.should_not eq(registry_db.capture_lock_path)
      another_db.capture_status_path.should_not eq(registry_db.capture_status_path)
    end
  end

  # The TUI used to answer a failed open by dropping the operator on the project picker
  # with NOTHING on screen — the reason reachable only by knowing to read ~/.gori/gori.log.
  # A typo'd `--db` therefore rendered as "no projects yet", which reads as "my capture is
  # gone". These pin the message the picker now shows.
  describe "#open_failure_reason" do
    # SQLite raises the same DB::ConnectionRefused whether the directory is missing, the
    # file is not a database, or it simply cannot be read — so the message has to come from
    # the path, not the exception. Both examples below pass the SAME exception.
    it "names the missing parent directory" do
      with_tmp_dir do |dir|
        project = Gori::Project.new("p", File.join(dir, "nope", "gori.db"))
        reason = project.open_failure_reason(DB::ConnectionRefused.new)
        reason.should contain("no such directory")
        reason.should contain(File.join(dir, "nope"))
      end
    end

    # It runs inside the surfaces' rescue blocks, so a parent it cannot stat must not raise.
    it "answers for a database under a symlink loop without raising" do
      posix_only!("a symlink loop")
      with_tmp_dir do |dir|
        loop_path = File.join(dir, "loop")
        File.symlink(loop_path, loop_path)
        reason = Gori::Project.new("p", File.join(loop_path, "gori.db")).open_failure_reason(DB::ConnectionRefused.new)
        reason.should contain("'p'")
      end
    end

    it "says a present file is not a database" do
      with_tmp_dir do |dir|
        path = File.join(dir, "notes.txt")
        File.write(path, "not a database")
        reason = Gori::Project.new("p", path).open_failure_reason(DB::ConnectionRefused.new)
        reason.should contain("not a valid SQLite database")
        reason.should contain(path)
      end
    end

    # "The file is not there" is not a failure on its own — the TUI CREATES a db at a fresh
    # path in a directory that exists. Reaching here with one means something else broke, so
    # the exception is all there is to report; claiming "not a valid SQLite database" about
    # a file that does not exist would be a wrong answer stated confidently.
    it "falls back to the exception when the path explains nothing" do
      with_tmp_dir do |dir|
        project = Gori::Project.new("mydb", File.join(dir, "fresh.db"))
        reason = project.open_failure_reason(Gori::Error.new("disk is full"))
        reason.should contain("mydb")
        reason.should contain("disk is full")
      end
    end

    # `Store.open` diagnoses two cases itself and raises a Gori::Error that already names the
    # db — "cannot open <path>: not a valid SQLite database". Wrapping that in "could not open
    # 'p': …" prints the path twice and adds nothing, and re-deriving a guess from the path
    # would be free to contradict a reason the store actually established.
    it "passes through a reason that already names the database" do
      with_tmp_dir do |dir|
        path = File.join(dir, "gori.db")
        File.write(path, "not a database")
        reason = Gori::Project.new("p", path)
          .open_failure_reason(Gori::Error.new("cannot open #{path}: not a valid SQLite database"))
        reason.should eq("cannot open #{path}: not a valid SQLite database")
        reason.should_not contain("could not open")
      end
    end

    # A non-DB exception against an EXISTING file takes the same fallback: only a driver
    # error is evidence about the file's contents.
    it "does not blame the file for a non-database error" do
      with_tmp_dir do |dir|
        path = File.join(dir, "gori.db")
        File.write(path, "")
        reason = Gori::Project.new("p", path).open_failure_reason(Gori::Error.new("migration failed"))
        reason.should_not contain("not a valid SQLite database")
        reason.should contain("migration failed")
      end
    end

    # Never blank: the picker prints this verbatim, and an empty red row is worse than a
    # class name.
    it "still says something when the exception has no message" do
      with_tmp_dir do |dir|
        project = Gori::Project.new("p", File.join(dir, "fresh.db"))
        project.open_failure_reason(Exception.new).presence.should_not be_nil
      end
    end
  end
end

describe "Gori::Project#created" do
  it "does not move when the project is opened again" do
    # It read the DIRECTORY's mtime, which moves whenever an entry is added or removed inside
    # (the open lock, the WAL), so a project with no flows showed the time it was last opened.
    root = File.tempname("gori-created")
    Dir.mkdir_p(root)
    begin
      project = Gori::ProjectRegistry.new(root).create("when")
      made = Time.utc(2026, 1, 2, 3, 4, 5)
      File.utime(made, made, File.join(project.dir, Gori::Project::CREATED_MARKER))
      File.write(File.join(project.dir, "later-entry"), "x") # bumps the directory's mtime
      project.created.should eq(made)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
