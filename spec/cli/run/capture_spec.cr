require "../../spec_helper"
require "file_utils"

# A capture as `gori run capture` serves one, on a temp project: the session, the App whose
# `serve_capture` runs it, and the ready file's path. `serve_capture` is driven on its own fiber;
# the example reads how it ended from the returned channel.
private def with_served_capture(&)
  root = File.tempname("gori-capture-stop")
  Dir.mkdir_p(root)
  begin
    project = Gori::ProjectRegistry.new(File.join(root, "projects")).create("host")
    config = Gori::Config.new(listen: "127.0.0.1", port: 0, ca_dir: File.join(root, "ca"))
    app = Gori::App.new(config)
    session = Gori::Session.open(config, app.ca, app.registry, project)
    yield app, session, File.join(root, "ready.json"), project
  ensure
    FileUtils.rm_rf(root)
  end
end

private def serve(app, session, ready, notices = IO::Memory.new, **opts) : Channel(Gori::App::CaptureEnd)
  ended = Channel(Gori::App::CaptureEnd).new(1)
  spawn { ended.send(app.serve_capture(session, :jsonl, nil, nil, ready, **opts.merge(notices: notices))) }
  ended
end

private def ended_within(ended : Channel(Gori::App::CaptureEnd), span : Time::Span) : Gori::App::CaptureEnd
  select
  when e = ended.receive then e
  when timeout(span) then raise "the capture did not stop within #{span}"
  end
end

private def still_running(ended : Channel(Gori::App::CaptureEnd), span : Time::Span) : Nil
  select
  when e = ended.receive then fail "the capture stopped (#{e.cause.inspect}) while it should be running"
  when timeout(span)
  end
end

# One finished flow, as the proxy would commit it, so the printer has a row to write.
private def complete_a_flow(session : Gori::Session) : Nil
  id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "host.test", port: 80, method: "GET",
    target: "/", http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\nHost: host.test\r\n\r\n".to_slice,
    source: Gori::FlowSource::Kind::Proxy))
  session.store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
    head: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice))
end

# Stopped the way SIGTERM stops it: the ready file and the project's status are gone, and the
# capture lock is free for the next capture.
private def stopped_cleanly(app, session, ready, project) : Nil
  File.exists?(ready).should be_false
  File.exists?(project.capture_status_path).should be_false
  next_capture = Gori::Session.open(app.config, app.ca, app.registry, project)
  begin
    next_capture.capturing_lock_held?.should be_true
  ensure
    next_capture.close
  end
end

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

  it "exits 141 when its reader went away, 4 when its host did, and 1 when STDOUT refused a write" do
    Gori::CLI::Run.capture_exit_status(Gori::App::CaptureStop::OutputClosed).should eq(141)
    Gori::CLI::Run.capture_exit_status(Gori::App::CaptureStop::HostGone).should eq(4)
    Gori::CLI::Run.capture_exit_status(Gori::App::CaptureStop::OutputFailed).should eq(1)
  end

  # Crystal 1.22 exits 141 from inside a write to a broken STDOUT, before any rescue: the
  # printer's orderly stop never ran and the status and ready files stayed behind.
  it "turns off the runtime's exit on a broken STDOUT or STDERR pipe" do
    {% if IO::FileDescriptor.has_method?(:exit_on_broken_pipe=) %}
      was = {STDOUT.exit_on_broken_pipe?, STDERR.exit_on_broken_pipe?}
      begin
        Gori::App.quiet_broken_stdio
        STDOUT.exit_on_broken_pipe?.should be_false
        STDERR.exit_on_broken_pipe?.should be_false
      ensure
        STDOUT.exit_on_broken_pipe = was[0]
        STDERR.exit_on_broken_pipe = was[1]
      end
    {% else %}
      pending!("this Crystal has no exit on a broken stdio pipe")
    {% end %}
  end

  it "reads a broken pipe or a closed stream as the reader gone, and a full disk as a failure" do
    Gori::App.output_gone?(IO::Error.from_os_error("write", Errno::EPIPE)).should be_true
    Gori::App.output_gone?(IO::Error.new("Closed stream")).should be_true
    Gori::App.output_gone?(IO::Error.from_os_error("write", Errno::ENOSPC)).should be_false
  end

  # A closed terminal answers EIO, and so does a failing disk under a redirected STDOUT.
  it "does not take a failing disk for a closed terminal" do
    Gori::App.terminal_gone?(IO::Error.from_os_error("write", Errno::EIO)).should be_false
    Gori::App.reader_gone?(IO::Error.from_os_error("write", Errno::EIO)).should be_false
    Gori::App.reader_gone?(IO::Error.from_os_error("write", Errno::EPIPE)).should be_true
  end

  # `CLI.run`'s top-level rescue exits 0 on this. It knew EPIPE alone, so on a stream whose
  # runtime exit gori turned off, Windows' closed reader re-raised where POSIX's exited quietly.
  it "reads Windows' closed-pipe write errors as a broken pipe, as EPIPE is" do
    Gori::App.broken_pipe?(IO::Error.from_os_error("write", Errno::EPIPE)).should be_true
    Gori::App.broken_pipe?(IO::Error.from_os_error("WriteFile", WinError::ERROR_NO_DATA)).should be_true
    Gori::App.broken_pipe?(IO::Error.from_os_error("WriteFile", WinError::ERROR_BROKEN_PIPE)).should be_true
    Gori::App.broken_pipe?(IO::Error.new("Closed stream")).should be_false
    Gori::App.broken_pipe?(IO::Error.from_os_error("write", WinError::ERROR_DISK_FULL)).should be_false
  end

  it "stops as on SIGTERM when STDOUT's reader is gone and a flow arrives" do
    with_served_capture do |app, session, ready, project|
      reader, writer = IO.pipe
      reader.close # the host that read the stream died
      begin
        notices = IO::Memory.new
        ended = serve(app, session, ready, notices, output: writer)
        still_running(ended, 100.milliseconds)
        File.exists?(ready).should be_true
        complete_a_flow(session)
        result = ended_within(ended, 5.seconds)
        result.cause.should eq(Gori::App::CaptureStop::OutputClosed)
        result.output_stuck.should be_false
        notices.to_s.should eq("gori run capture: STDOUT's reader went away; stopping\n")
        stopped_cleanly(app, session, ready, project)
      ensure
        writer.close rescue nil
      end
    end
  end

  it "keeps running while --parent-pid lives, and stops as on SIGTERM once it exits" do
    posix_only!("a `sleep` helper process")
    with_served_capture do |app, session, ready, project|
      host = Process.new("sleep", ["30"])
      parent = Gori::HostWatch::Parent.new(host.pid.to_i64)
      begin
        notices = IO::Memory.new
        ended = serve(app, session, ready, notices, output: IO::Memory.new, parent: parent,
          parent_poll: 20.milliseconds)
        still_running(ended, 150.milliseconds)
        host.terminate(graceful: false)
        host.wait
        ended_within(ended, 2.seconds).cause.should eq(Gori::App::CaptureStop::HostGone)
        notices.to_s.should eq("gori run capture: process #{host.pid} (--parent-pid) exited; stopping\n")
        stopped_cleanly(app, session, ready, project)
      ensure
        parent.close
        unless host.terminated?
          host.terminate(graceful: false) rescue nil
          host.wait
        end
      end
    end
  end

  it "stops as on SIGTERM when STDIN closes under --exit-on-stdin-close" do
    with_served_capture do |app, session, ready, project|
      stdin, host_end = IO.pipe
      begin
        notices = IO::Memory.new
        ended = serve(app, session, ready, notices, output: IO::Memory.new, stdin: stdin)
        still_running(ended, 100.milliseconds)
        host_end.close # the host died
        ended_within(ended, 2.seconds).cause.should eq(Gori::App::CaptureStop::HostGone)
        notices.to_s.should eq("gori run capture: STDIN closed (--exit-on-stdin-close); stopping\n")
        stopped_cleanly(app, session, ready, project)
      ensure
        host_end.close rescue nil
        stdin.close rescue nil
      end
    end
  end

  # A reader that keeps the pipe open and never reads does not slow the proxy (the printer parks,
  # and events past the channel's depth are dropped), but the exit's STDOUT flush would wait for
  # it forever. The capture says so, and `gori run capture` then exits without that flush.
  it "reports a printer still stuck on a full pipe after the teardown" do
    with_served_capture do |app, session, ready, project|
      reader, writer = IO.pipe
      stdin, host_end = IO.pipe
      begin
        ended = Channel(Gori::App::CaptureEnd).new(1)
        spawn do
          ended.send(app.serve_capture(session, :jsonl, nil, nil, ready, output: writer, stdin: stdin,
            notices: IO::Memory.new, printer_drain: 100.milliseconds))
        end
        300.times { complete_a_flow(session) } # well past a pipe buffer of JSON lines
        host_end.close                         # then stop it
        result = ended_within(ended, 5.seconds)
        result.output_stuck.should be_true
        result.cause.should eq(Gori::App::CaptureStop::HostGone)
        stopped_cleanly(app, session, ready, project)
      ensure
        reader.close rescue nil # the parked printer gets EPIPE and ends
        writer.close rescue nil
        host_end.close rescue nil
        stdin.close rescue nil
      end
    end
  end

  # Without the flag nothing reads STDIN, so a shell, `< /dev/null` or a closed descriptor
  # cannot end an interactive capture: only its own --for does here.
  it "ignores a closed STDIN without --exit-on-stdin-close" do
    with_served_capture do |app, session, ready, project|
      ended = Channel(Gori::App::CaptureEnd).new(1)
      spawn { ended.send(app.serve_capture(session, :jsonl, nil, 300.milliseconds, ready, output: IO::Memory.new, notices: IO::Memory.new)) }
      still_running(ended, 150.milliseconds)
      ended_within(ended, 2.seconds).cause.should be_nil
      stopped_cleanly(app, session, ready, project)
    end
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
