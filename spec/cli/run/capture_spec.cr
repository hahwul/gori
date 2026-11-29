require "../../spec_helper"
require "file_utils"

# `gori run capture` as a host app runs it: unattended, told when it is ready by a file, and
# stopped by a signal.
describe "gori run capture for a host" do
  it "exits 129 on HUP, as dying by it did, and 130 on INT/TERM" do
    Gori::CLI::Run.capture_exit_status(Signal::INT).should eq(130)
    Gori::CLI::Run.capture_exit_status(Signal::TERM).should eq(130)
    {% unless flag?(:win32) %}
      Gori::CLI::Run.capture_exit_status(Signal::HUP).should eq(129)
    {% end %}
  end

  it "writes the ready file atomically with the capture status fields, the pid and the db" do
    dir = File.tempname("gori-ready")
    Dir.mkdir_p(dir)
    begin
      path = File.join(dir, "ready.json")
      Gori::App.write_ready_file(path, "127.0.0.1", 54_321, File.join(dir, "ca", "root.crt.pem"),
        File.join(dir, "p", "gori.db"), pid: 42_i64, applied_generation: 7_i64)
      doc = JSON.parse(File.read(path))
      doc.as_h.keys.should eq(%w[host port listening ca pid db applied_generation])
      doc["applied_generation"].as_i64.should eq(7)
      doc["host"].as_s.should eq("127.0.0.1")
      doc["port"].as_i.should eq(54_321)
      doc["listening"].as_bool.should be_true
      doc["pid"].as_i.should eq(42)
      doc["db"].as_s.should eq(File.join(dir, "p", "gori.db"))
      # The project's own marker reads the same document: the four shared fields mean one thing.
      status = Gori::CaptureStatus.read_at(path).not_nil!
      status.port.should eq(54_321)
      status.ca_cert_path.should eq(File.join(dir, "ca", "root.crt.pem"))
      status.applied_generation.should eq(7)
      Dir.children(dir).should eq(["ready.json"]) # no temp file left beside it
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
