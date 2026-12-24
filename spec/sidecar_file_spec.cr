require "./support/unit"
require "../src/gori/sidecar_file"

private def in_dir(&)
  dir = File.tempname("gori-sidecar")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Gori::SidecarFile do
  it "creates a missing file, appends to one that is there and reads it back" do
    in_dir do |dir|
      path = File.join(dir, "x.lock")
      Gori::SidecarFile.open(path, "a", File::Permissions.new(0o600)).tap(&.print("one")).close
      Gori::SidecarFile.open(path, "a").tap(&.print("two")).close
      file = Gori::SidecarFile.open(path, "r")
      file.gets_to_end.should eq("onetwo")
      file.close
      {% unless flag?(:win32) %}
        File.info(path).permissions.value.should eq(0o600)
      {% end %}
    end
  end

  it "takes no lock away from a peer that holds the file" do
    in_dir do |dir|
      path = File.join(dir, "x.lock")
      held = Gori::SidecarFile.open(path, "a")
      held.flock_exclusive(blocking: false)
      peer = Gori::SidecarFile.open(path, "a")
      expect_raises(IO::Error, /already locked/) { peer.flock_exclusive(blocking: false) }
      held.close
      peer.flock_exclusive(blocking: false)
      peer.close
    end
  end

  it "reports a missing file and a missing directory as the ordinary open failure" do
    in_dir do |dir|
      expect_raises(File::NotFoundError) { Gori::SidecarFile.open(File.join(dir, "gone"), "r") }
      ex = expect_raises(File::NotFoundError) { Gori::SidecarFile.open(File.join(dir, "gone", "x"), "a") }
      Gori::SidecarFile.fix(ex).should be_nil
    end
  end

  it "refuses a directory" do
    in_dir do |dir|
      {"r", "a"}.each do |mode|
        expect_raises(Gori::SidecarFile::NotRegular, /directory/) { Gori::SidecarFile.open(dir, mode) }
      end
    end
  end

  it "refuses a link, dangling or not, without touching the target" do
    posix_only!("File.symlink needs Developer Mode")
    in_dir do |dir|
      target, link = File.join(dir, "target"), File.join(dir, "link")
      File.symlink(target, link)
      {"r", "a"}.each do |mode|
        expect_raises(Gori::SidecarFile::NotRegular, /symlink/) { Gori::SidecarFile.open(link, mode) }
      end
      File.exists?(target).should be_false
      File.write(target, "keep")
      {"r", "a"}.each do |mode|
        expect_raises(Gori::SidecarFile::NotRegular, /symlink/) { Gori::SidecarFile.open(link, mode) }
      end
      File.read(target).should eq("keep")
    end
  end

  it "refuses a FIFO nobody has open, at once" do
    posix_only!("mkfifo")
    in_dir do |dir|
      path = File.join(dir, "fifo")
      Process.run("mkfifo", [path]).success?.should be_true
      {"r", "a"}.each do |mode|
        expect_raises(Gori::SidecarFile::NotRegular, /pipe/) { Gori::SidecarFile.open(path, mode) }
      end
    end
  end
end
