require "./support/unit"
require "../src/gori/program_path"
require "../src/gori/process_hook"
require "file_utils"

private EXE = {{ flag?(:win32) ? ".exe" : "" }}

# `here` is the current directory for the block, `installed` a directory a PATH can name.
private def with_dirs(&)
  root = File.tempname("gori-progpath")
  here, installed = File.join(root, "here"), File.join(root, "installed")
  Dir.mkdir_p(here)
  Dir.mkdir_p(installed)
  Dir.cd(here) { yield here, installed }
ensure
  FileUtils.rm_rf(root) if root
end

private def plant(dir : String, name : String) : String
  path = File.join(dir, "#{name}#{EXE}")
  File.write(path, "")
  File.chmod(path, 0o755)
  path
end

describe Gori::ProgramPath do
  it "never takes a bare name from the current directory" do
    with_dirs do |here, installed|
      plant(here, "gori-tool")
      Gori::ProgramPath.on_path("gori-tool", installed).should be_nil
      Gori::ProgramPath.find("gori-tool", installed).should be_nil
      found = plant(installed, "gori-tool")
      File.realpath(Gori::ProgramPath.find("gori-tool", installed).not_nil!).should eq(File.realpath(found))
      # An empty entry names no directory here. (To `find` on POSIX it is the current one.)
      path = "#{Process::PATH_DELIMITER}#{installed}"
      File.realpath(Gori::ProgramPath.on_path("gori-tool", path).not_nil!).should eq(File.realpath(found))
      Gori::ProgramPath.on_path("gori-tool", nil).should be_nil
      Gori::ProgramPath.on_path("", installed).should be_nil
    end
  end

  it "takes a name with a directory in it as written" do
    with_dirs do |here, installed|
      plant(here, "gori-tool")
      Gori::ProgramPath.find("./gori-tool", installed).should_not be_nil
      Gori::ProgramPath.to_run("./gori-tool", installed).should eq("./gori-tool")
      Gori::ProgramPath.bare?("gori-tool.exe").should be_true
      ["./x", "a\\x", "C:x", "/bin/x"].each { |name| Gori::ProgramPath.bare?(name).should be_false }
    end
  end

  it "knows a program the current directory would supply, with or without its extension" do
    with_dirs do |here, _|
      Gori::ProgramPath.in_current_dir?("gori-tool").should be_false
      File.write(File.join(here, "gori-tool.exe"), "")
      Gori::ProgramPath.in_current_dir?("gori-tool").should be_true
      Gori::ProgramPath.in_current_dir?("gori-tool.exe").should be_true
    end
  end

  # What a Store alias gets: Windows can start it, and Crystal cannot see it.
  it "leaves a name found nowhere to the system" do
    with_dirs { |_, installed| Gori::ProgramPath.to_run("gori-alias", installed).should eq("gori-alias") }
  end

  it "does not run a hook found only in the current directory" do
    with_dirs do |here, _|
      plant(here, "gori-planted-hook")
      result = Gori::ProcessHook.run(["gori-planted-hook"], Bytes.empty)
      result.ok?.should be_false
      result.failure.to_s.should contain("gori-planted-hook")
    end
  end
end
