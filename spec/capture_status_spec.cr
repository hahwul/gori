require "./spec_helper"
require "file_utils"
require "socket"

private def with_root(&)
  root = File.tempname("gori-projects")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe Gori::CaptureStatus do
  it "writes, reads, and clears the status sidecar" do
    dir = File.tempname("gori-status")
    begin
      Gori::CaptureStatus.write_at(Gori::CaptureStatus.path(dir), "127.0.0.1", 8070, true)
      File.exists?(Gori::CaptureStatus.path(dir)).should be_true

      status = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(dir))
      status.should_not be_nil
      status.not_nil!.host.should eq("127.0.0.1")
      status.not_nil!.port.should eq(8070)
      status.not_nil!.listening.should be_true

      File.delete?(Gori::CaptureStatus.path(dir))
      File.exists?(Gori::CaptureStatus.path(dir)).should be_false
      Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(dir)).should be_nil
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end

  # `gori run shell` in another process reads the CA from here: a TUI started with `--ca-dir`
  # signs with a CA the default dir does not hold (#1238).
  it "records the session's CA certificate as an absolute path, and reads an older marker without one" do
    dir = File.tempname("gori-status-ca")
    begin
      marker = Gori::CaptureStatus.path(dir)
      Gori::CaptureStatus.write_at(marker, "127.0.0.1", 8070, true, "relative/root.crt.pem")
      Gori::CaptureStatus.read_at(marker).not_nil!.ca_cert_path.should eq(File.expand_path("relative/root.crt.pem"))
      File.write(marker, %({"host":"127.0.0.1","port":8070,"listening":false}))
      status = Gori::CaptureStatus.read_at(marker).not_nil!
      status.ca_cert_path.should be_nil
      status.listening.should be_false
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end

  # `--db x.db` in a folder somebody else packed: the marker's name is predictable.
  it "replaces a link under its name, never the file the link points at" do
    posix_only!("File.symlink needs Developer Mode")
    dir = File.tempname("gori-status-link")
    Dir.mkdir_p(dir)
    begin
      marker = File.join(dir, "x.db.capture.status")
      target = File.join(dir, "victim.txt")
      File.write(target, "keep me")
      File.symlink(target, marker)
      Gori::CaptureStatus.write_at(marker, "127.0.0.1", 8070, true)
      File.read(target).should eq("keep me")
      File.symlink?(marker).should be_false
      Gori::CaptureStatus.read_at(marker).not_nil!.port.should eq(8070)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "reads nothing through a link" do
    posix_only!("File.symlink needs Developer Mode")
    dir = File.tempname("gori-status-read-link")
    Dir.mkdir_p(dir)
    begin
      marker, other = File.join(dir, "x.db.capture.status"), File.join(dir, "other")
      Gori::CaptureStatus.write_at(other, "127.0.0.1", 8070, true)
      File.symlink(other, marker)
      Gori::CaptureStatus.read_at(marker).should be_nil
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "formats loopback hosts as localhost" do
    Gori::BindAddress.display("127.0.0.1", 8070, terse: true).should eq("localhost:8070")
    Gori::BindAddress.display("::1", 9000, terse: true).should eq("localhost:9000")
  end

  it "shows a wildcard bind as the dialable address, not '0.0.0.0'" do
    # The picker row used to read "● 0.0.0.0:8070" — an address no client can connect to.
    # Terse (no "(all interfaces)" note): this rides inside a chip in a project row.
    Gori::BindAddress.display("0.0.0.0", 8070, terse: true).should eq("localhost:8070")
    Gori::BindAddress.display("::", 8070, terse: true).should eq("localhost:8070")
  end

  it "brackets an IPv6 bind so the chip stays copy-pasteable" do
    Gori::BindAddress.display("fe80::1", 8070, terse: true).should eq("[fe80::1]:8070")
  end
end

describe Gori::CaptureStatus, ".live_at" do
  it "reports a marker only while its lock is held" do
    with_root do |root|
      lock_path = Gori::CaptureLock.path(root)
      marker = Gori::CaptureStatus.path(root)
      lock = Gori::CaptureLock.try_at(lock_path).not_nil!
      Gori::CaptureStatus.write_at(marker, "127.0.0.1", 45_678, true)
      begin
        Gori::CaptureStatus.live_at(lock_path, marker).not_nil!.port.should eq(45_678)
      ensure
        lock.close
      end
      # What a killed capture leaves: the marker, and a lock nobody holds.
      File.exists?(marker).should be_true
      Gori::CaptureStatus.live_at(lock_path, marker).should be_nil
    end
  end

  # A spec cannot make another user's file without root, so it asks as another user instead.
  {% unless flag?(:win32) %}
    it "ignores a lock or marker another user owns" do
      with_root do |root|
        lock_path = Gori::CaptureLock.path(root)
        marker = Gori::CaptureStatus.path(root)
        lock = Gori::CaptureLock.try_at(lock_path).not_nil!
        Gori::CaptureStatus.write_at(marker, "203.0.113.9", 45_999, true)
        begin
          other = (LibC.getuid.to_i64 + 1).to_s
          Gori::CaptureStatus.live_at(lock_path, marker, other).should be_nil
          Gori::CaptureStatus.read_at(marker, other).should be_nil
          Gori::CaptureStatus.read_at(marker, Gori::CaptureStatus.uid).not_nil!.port.should eq(45_999)
          Gori::CaptureStatus.foreign_file(lock_path, marker, other).should eq(lock_path)
          Gori::CaptureStatus.foreign_file("#{lock_path}.none", marker, other).should eq(marker)
          Gori::CaptureStatus.foreign_file(lock_path, marker).should be_nil
          Gori::CaptureStatus.foreign_file("#{lock_path}.none", "#{marker}.none", other).should be_nil
        ensure
          lock.close
        end
      end
    end
  {% end %}

  # The probe takes the lock to answer, so a project with no marker must not be probed: a
  # capture that starts in that instant would find its own lock taken.
  it "does not touch the lock of a project that has no marker" do
    with_root do |root|
      lock_path = Gori::CaptureLock.path(root)
      Gori::CaptureStatus.live_at(lock_path, Gori::CaptureStatus.path(root)).should be_nil
      File.exists?(lock_path).should be_false
    end
  end
end

describe Gori::CaptureLock do
  it "reports held? when flock is contended on the same lock file" do
    dir = File.tempname("gori-lock-held")
    begin
      Gori::CaptureLock.held?(dir).should be_false

      lock = Gori::CaptureLock.try_at(Gori::CaptureLock.path(dir))
      lock.should_not be_nil
      Gori::CaptureLock.held?(dir).should be_true

      lock.not_nil!.close
      Gori::CaptureLock.held?(dir).should be_false
    ensure
      FileUtils.rm_rf(dir) if Dir.exists?(dir)
    end
  end
end

describe Gori::Session, "capture status sidecar" do
  # Session.open replaces its Config bind with the effective Settings bind. Isolate these
  # examples from a developer's live proxy on the default port, then restore the global layer.
  around_each do |example|
    saved_bind_port = Gori::Settings.bind_port
    saved_cli_bind_port = Gori::Settings.cli_bind_port
    available = TCPServer.new("127.0.0.1", 0)
    Gori::Settings.bind_port = available.local_address.port
    Gori::Settings.cli_bind_port = nil
    available.close
    begin
      example.run
    ensure
      Gori::Settings.bind_port = saved_bind_port
      Gori::Settings.cli_bind_port = saved_cli_bind_port
    end
  end

  it "writes status on open and clears on close" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).create("live")
      config = Gori::Config.new(listen: "127.0.0.1", port: 0)

      session = Gori::Session.open(config, ca, registry, project)
      session.capturing?.should be_true

      status = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir))
      status.should_not be_nil
      status.not_nil!.listening.should be_true
      status.not_nil!.port.should eq(session.proxy.port)
      Gori::BindAddress.display(status.not_nil!.host, status.not_nil!.port, terse: true)
        .should eq("localhost:#{session.proxy.port}")

      session.close
      File.exists?(Gori::CaptureStatus.path(project.dir)).should be_false
    end
  end

  it "does not write status when opening view-only" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).temp("shared")

      held = File.open(Gori::CaptureLock.path(project.dir), "w")
      held.flock_exclusive(blocking: false)

      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project, bind_fallback: true)
      session.capturing_lock_held?.should be_false
      Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir)).should be_nil
      session.close

      held.flock_unlock
      held.close
    end
  end

  it "records capture-off when the bind fails but the lock is held" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      reg = Gori::ProjectRegistry.new(root)

      first = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, reg.temp("a"))
      taken = first.proxy.port

      second = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: taken), ca, registry, reg.temp("b"))
      second.capturing?.should be_false
      second.capturing_lock_held?.should be_true

      status = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(second.project.dir))
      status.should_not be_nil
      status.not_nil!.listening.should be_false
      status.not_nil!.port.should eq(taken)

      first.close
      second.close
    end
  end

  it "updates status when capture is toggled off and on" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).temp("toggle-status")
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)

      session.capturing?.should be_true
      session.toggle_capture.should be_false
      off = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir))
      off.should_not be_nil
      off.not_nil!.listening.should be_false

      session.toggle_capture.should be_true
      on = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir))
      on.should_not be_nil
      on.not_nil!.listening.should be_true
      on.not_nil!.port.should eq(session.proxy.port)

      session.close
    end
  end

  it "updates status when the proxy is rebound" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      registry = Gori::Verbs.registry
      project = Gori::ProjectRegistry.new(root).temp("rebind-status")
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, registry, project)

      session.proxy.rebind("127.0.0.1", 0)
      session.sync_capture_status!
      rebound = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir))
      rebound.should_not be_nil
      rebound.not_nil!.listening.should be_true
      rebound.not_nil!.port.should eq(session.proxy.port)

      session.toggle_capture
      session.proxy.rebind("127.0.0.1", 9150)
      session.sync_capture_status!
      paused = Gori::CaptureStatus.read_at(Gori::CaptureStatus.path(project.dir))
      paused.should_not be_nil
      paused.not_nil!.listening.should be_false
      paused.not_nil!.port.should eq(9150)

      session.close
    end
  end

  it "reports the scope generation a capture has applied, once a reload installs a newer one" do
    with_root do |root|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      project = Gori::ProjectRegistry.new(root).temp("generation-status")
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
      marker = Gori::CaptureStatus.path(project.dir)
      before = Gori::CaptureStatus.read_at(marker).not_nil!.applied_generation.not_nil!

      # A peer (another process's Scope over the same database) changes the scope.
      peer = Gori::Store.open(project.db_path)
      Gori::Scope.load(peer).sync(nil, sandbox: true, bypass: ["api.model.test"]).not_nil!
      wanted = peer.scope_generation
      peer.close
      wanted.should be > before

      session.note_scope_applied.should be_false # not reloaded yet: still the old generation
      Gori::CaptureStatus.read_at(marker).not_nil!.applied_generation.should eq(before)
      session.scope.reload
      session.note_scope_applied.should be_true
      Gori::CaptureStatus.read_at(marker).not_nil!.applied_generation.should eq(wanted)
      session.note_scope_applied.should be_false
      session.close
    end
  end
end
