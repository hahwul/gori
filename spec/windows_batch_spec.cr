require "./support/unit"
require "../src/gori/windows_batch"

# The Windows runner selects the literal it lines. A macro around the
# describe block attributes both examples to the macro's opening line.
{% skip_file unless flag?(:win32) %}

private def with_batch_dir(&)
  dir = File.tempname("gori-batch")
  begin
    Dir.mkdir(dir)
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Gori::WindowsBatch do
  it "resolves batch launchers and hands off quoted arguments and the exit code" do
    with_batch_dir do |dir|
      launcher = File.join(dir, "launch & check.cmd")
      File.write(launcher, "@echo off\r\necho %1\r\nexit /b 7\r\n")
      captured = IO::Memory.new
      status = Gori::WindowsBatch.run("launch & check", ["path with spaces & text"],
        env: {"Path" => dir}, output: captured)
      status.exit_code.should eq(7)
      captured.to_s.strip.should eq(%q("path with spaces & text"))
    end
  end

  it "refuses batch arguments that cannot be handed off literally" do
    with_batch_dir do |dir|
      launcher = File.join(dir, "launcher.bat")
      File.write(launcher, "@exit /b 0\r\n")
      ["embedded\"quote", "%PATH%", "has!bang", "has\r\nnewline"].each do |value|
        expect_raises(IO::Error, /batch paths and arguments/) do
          Gori::WindowsBatch.run(launcher, [value])
        end
      end
    end
  end
end
