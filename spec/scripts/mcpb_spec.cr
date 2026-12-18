require "spec"
require "file_utils"
require "../../scripts/mcpb/cli"

private def icon : Bytes
  pixels = Bytes.new(8 * 8 * 4, 255_u8)
  # A 8x8 RGBA PNG is more than the signature check needs, but pack() only
  # checks the magic. The committed icon is checked on its own below.
  Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + pixels
end

private def elf_stub : Bytes
  Bytes[0x7F, 'E'.ord.to_u8, 'L'.ord.to_u8, 'F'.ord.to_u8, 1, 0, 0xFF]
end

private def exe_stub : Bytes
  Bytes['M'.ord.to_u8, 'Z'.ord.to_u8, 0, 1]
end

private def with_tmpdir(&)
  dir = File.tempname("mcpb-spec")
  Dir.mkdir(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def write_tar(archive : String, files : Array({String, Bytes})) : Nil
  with_tmpdir do |dir|
    files.each do |name, data|
      path = File.join(dir, name)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, data)
      File.chmod(path, 0o755) if name == "gori"
    end
    names = files.map(&.[0])
    status = Process.run("tar", ["-czf", archive, "-C", dir] + names, error: Process::Redirect::Inherit)
    status.success?.should be_true
  end
end

describe Mcpb do
  describe ".asset_name" do
    it "matches the release asset and its version-less alias" do
      Mcpb.asset_name("0.11.1", Mcpb::Os::Osx, "arm64").should eq("gori-v0.11.1-osx-arm64.mcpb")
      Mcpb.asset_name("0.11.1", Mcpb::Os::Linux, "x64").should eq("gori-v0.11.1-linux-x86_64.mcpb")
      Mcpb.asset_name("0.11.1", Mcpb::Os::Windows, "amd64").should eq("gori-v0.11.1-windows-x86_64.mcpb")
      Mcpb.alias_asset_name(Mcpb::Os::Osx, "aarch64").should eq("gori-osx-arm64.mcpb")
    end

    it "refuses a v prefix" do
      expect_raises(Mcpb::Error, /semver/) { Mcpb.asset_name("v0.11.1", Mcpb::Os::Linux, "x86_64") }
    end
  end

  describe ".pack" do
    it "packs a linux binary the zip reader can launch" do
      bytes = Mcpb.pack(Mcpb::Os::Linux, "0.11.1", [Mcpb::Entry.new("gori", elf_stub, Mcpb::MODE_EXEC)], icon)
      summary = Mcpb.validate!(bytes)
      summary.version.should eq("0.11.1")
      summary.platform.should eq("linux")
      summary.entry.should eq("gori")
      Mcpb.pack(Mcpb::Os::Linux, "0.11.1", [Mcpb::Entry.new("gori", elf_stub, Mcpb::MODE_EXEC)], icon).should eq(bytes)
    end

    it "names the windows executable and keeps it executable" do
      bytes = Mcpb.pack(Mcpb::Os::Windows, "0.11.1", [Mcpb::Entry.new("gori.exe", exe_stub, Mcpb::MODE_EXEC)], icon)
      summary = Mcpb.validate!(bytes)
      summary.platform.should eq("win32")
      summary.entry.should eq("gori.exe")
      manifest = JSON.parse(manifest_text(bytes))
      manifest["server"]["mcp_config"]["command"].as_s.should eq("${__dirname}/gori.exe")
      manifest["server"]["mcp_config"]["args"].as_a.map(&.as_s).should eq(Mcpb::LAUNCH_ARGS)
    end

    it "refuses a binary that is not marked executable" do
      bytes = Mcpb.pack(Mcpb::Os::Linux, "0.11.1", [Mcpb::Entry.new("gori", elf_stub, Mcpb::MODE_FILE)], icon)
      expect_raises(Mcpb::Error, /not executable/) { Mcpb.validate!(bytes) }
    end

    it "refuses a linux input that is not ELF and a windows input that is not MZ" do
      with_tmpdir do |dir|
        path = File.join(dir, "gori")
        File.write(path, "not a binary")
        expect_raises(Mcpb::Error, /ELF/) { Mcpb.read_input(Mcpb::Os::Linux, path) }
        expect_raises(Mcpb::Error, /Windows/) { Mcpb.read_input(Mcpb::Os::Windows, path) }
      end
    end
  end

  describe "macOS tarball" do
    it "packs gori and lib/ and refuses to follow a symlink" do
      with_tmpdir do |dir|
        archive = File.join(dir, "gori.tar.gz")
        write_tar(archive, [
          {"gori", elf_stub},
          {"lib/libssl.3.dylib", Bytes[1, 2, 3, 4]},
        ])
        bytes = Mcpb.pack_input(Mcpb::Os::Osx, "0.11.1", archive, icon)
        summary = Mcpb.validate!(bytes)
        summary.platform.should eq("darwin")
        names = zip_names(bytes)
        names.should contain("gori")
        names.should contain("lib/libssl.3.dylib")

        link_dir = File.join(dir, "linksrc")
        Dir.mkdir(link_dir)
        target = File.join(dir, "secret")
        File.write(target, "secret")
        File.symlink(target, File.join(link_dir, "gori"))
        File.write(File.join(link_dir, "libssl"), "x")
        Dir.mkdir(File.join(link_dir, "lib"))
        File.write(File.join(link_dir, "lib", "libssl.3.dylib"), "dylib")
        link_archive = File.join(dir, "link.tar.gz")
        status = Process.run("tar", ["-czf", link_archive, "-C", link_dir, "gori", "lib"], error: Process::Redirect::Inherit)
        status.success?.should be_true
        expect_raises(Mcpb::Error, /symlink/) { Mcpb.read_input(Mcpb::Os::Osx, link_archive) }
      end
    end

    it "refuses a member that escapes the archive" do
      expect_raises(Mcpb::Error, /escapes/) do
        Mcpb.select_macos_members(["gori", "lib/libssl.dylib", "../evil"])
      end
      expect_raises(Mcpb::Error, /lib\//) do
        Mcpb.select_macos_members(["gori"])
      end
      expect_raises(Mcpb::Error, /unexpected/) do
        Mcpb.select_macos_members(["gori", "lib/libssl.dylib", "README"])
      end
      expect_raises(Mcpb::Error, /unexpected/) do
        Mcpb.select_macos_members(["gori", "lib/.hidden", "lib/nested/libssl.dylib"])
      end
      expect_raises(Mcpb::Error, /unexpected/) do
        Mcpb.pack(Mcpb::Os::Osx, "0.11.1", [
          Mcpb::Entry.new("gori", elf_stub, Mcpb::MODE_EXEC),
          Mcpb::Entry.new("lib/nested/libssl.dylib", Bytes[1], Mcpb::MODE_FILE),
        ], icon)
      end
    end
  end

  it "ships a 512px PNG icon" do
    path = File.expand_path("../../packaging/mcpb/icon.png", __DIR__)
    data = File.open(path) { |file| bytes = Bytes.new(file.size); file.read_fully(bytes); bytes }
    Mcpb.png?(data).should be_true
    # IHDR width and height are the big-endian UInt32s at offset 16 and 20.
    io = IO::Memory.new(data[16, 8])
    width = io.read_bytes(UInt32, IO::ByteFormat::BigEndian)
    height = io.read_bytes(UInt32, IO::ByteFormat::BigEndian)
    width.should eq(512)
    height.should eq(512)
  end
end

describe Mcpb::CLI do
  it "writes a bundle and checks it back" do
    with_tmpdir do |dir|
      input = File.join(dir, "gori")
      output = File.join(dir, "out.mcpb")
      File.write(input, elf_stub)
      Mcpb::CLI.run(["--os", "linux", "--arch", "x86_64", "--version", "0.11.1",
                     "--input", input, "--output", output, "--icon", icon_path(dir)])
      File.exists?(output).should be_true
      Mcpb::CLI.run(["--check", output])
    end
  end

  it "refuses an unknown arch before writing" do
    with_tmpdir do |dir|
      input = File.join(dir, "gori")
      output = File.join(dir, "out.mcpb")
      File.write(input, elf_stub)
      expect_raises(Mcpb::Error, /arch/) do
        Mcpb::CLI.run(["--os", "linux", "--arch", "ppc", "--version", "0.11.1",
                       "--input", input, "--output", output, "--icon", icon_path(dir)])
      end
      File.exists?(output).should be_false
    end
  end
end

private def manifest_text(bytes : Bytes) : String
  text = ""
  Compress::Zip::Reader.open(IO::Memory.new(bytes)) do |zip|
    zip.each_entry do |entry|
      text = String.new(entry.io.getb_to_end) if entry.filename == "manifest.json"
    end
  end
  text
end

private def zip_names(bytes : Bytes) : Array(String)
  names = [] of String
  Compress::Zip::Reader.open(IO::Memory.new(bytes)) do |zip|
    zip.each_entry { |entry| names << entry.filename }
  end
  names
end

private def icon_path(dir : String) : String
  path = File.join(dir, "icon.png")
  File.write(path, icon)
  path
end
