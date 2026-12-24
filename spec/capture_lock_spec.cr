require "./spec_helper"
require "file_utils"

describe Gori::CaptureLock do
  it "acquires a free dir, denies a second concurrent holder, and frees on close" do
    dir = File.tempname("gori-lock")
    begin
      a = Gori::CaptureLock.try_at(Gori::CaptureLock.path(dir))
      a.should_not be_nil
      # A second acquire opens a NEW fd on the same path; flock treats separate
      # opens as independent OFDs and denies the second while `a` holds it.
      Gori::CaptureLock.try_at(Gori::CaptureLock.path(dir)).should be_nil
      a.not_nil!.close
      b = Gori::CaptureLock.try_at(Gori::CaptureLock.path(dir)) # freed on close
      b.should_not be_nil
      b.not_nil!.close
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end

  it "creates the project dir if it does not exist yet" do
    parent = File.tempname("gori-lock-parent")
    dir = File.join(parent, "proj")
    begin
      Dir.exists?(dir).should be_false
      lock = Gori::CaptureLock.try_at(Gori::CaptureLock.path(dir))
      lock.should_not be_nil
      Dir.exists?(dir).should be_true
      File.exists?(Gori::CaptureLock.path(dir)).should be_true
      lock.not_nil!.close
    ensure
      FileUtils.rm_rf(parent) if Dir.exists?(parent)
    end
  end

  it "keys the lock on the DB FILE so two --db files sharing a directory don't collide" do
    dir = File.tempname("gori-lock-db")
    Dir.mkdir_p(dir)
    begin
      pa = Gori::Project.new("a", File.join(dir, "a.db"))
      pb = Gori::Project.new("b", File.join(dir, "b.db"))
      # Distinct db files ⇒ distinct lock files (the bug: they shared <dir>/.capture.lock).
      pa.capture_lock_path.should_not eq(pb.capture_lock_path)

      la = Gori::CaptureLock.try_at(pa.capture_lock_path)
      la.should_not be_nil
      # A DIFFERENT database in the SAME directory must still acquire its own lock — no false
      # serialization (previously this failed with "another instance holds this ... lock").
      lb = Gori::CaptureLock.try_at(pb.capture_lock_path)
      lb.should_not be_nil
      # A second holder of the SAME database is still denied.
      Gori::CaptureLock.try_at(pa.capture_lock_path).should be_nil

      la.not_nil!.close
      lb.not_nil!.close
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end

  it "keeps the canonical registry db on the legacy per-directory lock (dir-based held? still works)" do
    dir = File.tempname("gori-lock-reg")
    begin
      proj = Gori::Project.new("reg", File.join(dir, Gori::Project::DB_FILE)) # gori.db
      # The canonical db keeps <dir>/.capture.lock, so the registry's dir-based held? guards
      # (delete/rename, project picker, mcp) keep detecting a live capturer — no regression.
      proj.capture_lock_path.should eq(Gori::CaptureLock.path(dir))
      lock = Gori::CaptureLock.try_at(proj.capture_lock_path)
      lock.should_not be_nil
      Gori::CaptureLock.held?(dir).should be_true # dir-based probe sees the db-keyed acquire
      lock.not_nil!.close
      Gori::CaptureLock.held?(dir).should be_false
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end
end

describe "Gori::CaptureLock on a filesystem without flock" do
  # Any flock failure used to read as "another instance holds it": every session opened
  # view-only and the project could not be deleted, with no other gori running.
  it "captures anyway instead of reporting a holder that does not exist" do
    with_unlockable_descriptor do |file|
      lock = Gori::CaptureLock.hold(file)
      lock.should_not be_nil
      lock.not_nil!.close
    end
  end
end

# A `--db` in a folder somebody else packed: gori used to truncate whatever `x.db.capture.lock`
# pointed at. Raised, never nil: nil is "another instance is capturing".
describe "Gori::CaptureLock on a planted lock file" do
  it "refuses a link and leaves its target alone" do
    posix_only!("File.symlink needs Developer Mode")
    dir = File.tempname("gori-lock-link")
    Dir.mkdir_p(dir)
    begin
      lock = File.join(dir, "x.db.capture.lock")
      target = File.join(dir, "victim.txt")
      File.write(target, "keep me")
      File.symlink(target, lock)
      2.times do |i|
        ex = expect_raises(File::Error, /not a regular file \(symlink\)/) { Gori::CaptureLock.try_at(lock) }
        ex.message.to_s.should contain(lock)
        Gori::SidecarFile.fix(ex).should eq("remove #{lock}")
        File.exists?(target).should eq(i == 0)
        File.read(target).should eq("keep me") if i == 0
        File.delete?(target) # and a dangling link creates nothing
      end
      expect_raises(File::Error) { Gori::CaptureLock.held_at?(lock) }
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "refuses a FIFO instead of locking or waiting on it" do
    posix_only!("mkfifo")
    dir = File.tempname("gori-lock-fifo")
    Dir.mkdir_p(dir)
    begin
      lock = File.join(dir, "x.db.capture.lock")
      Process.run("mkfifo", [lock]).success?.should be_true
      # Both ends held here, so the open under test cannot block either way.
      File.open(lock, "r+") do
        expect_raises(File::Error, /not a regular file \(pipe\)/) { Gori::CaptureLock.try_at(lock) }
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "keeps the bytes of a lock file that has some" do
    dir = File.tempname("gori-lock-bytes")
    Dir.mkdir_p(dir)
    begin
      lock = File.join(dir, "x.db.capture.lock")
      File.write(lock, "a hard link to something else")
      Gori::CaptureLock.try_at(lock).not_nil!.close
      File.read(lock).should eq("a hard link to something else")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "still locks a project reached through a linked directory" do
    posix_only!("File.symlink needs Developer Mode")
    real = File.tempname("gori-lock-real")
    link = File.tempname("gori-lock-linkdir")
    Dir.mkdir_p(real)
    File.symlink(real, link)
    begin
      lock = Gori::CaptureLock.try_at(Gori::CaptureLock.path(link)).not_nil!
      Gori::CaptureLock.held?(real).should be_true
      lock.close
    ensure
      File.delete?(link)
      FileUtils.rm_rf(real)
    end
  end
end
