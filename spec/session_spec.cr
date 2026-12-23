require "./spec_helper"
require "file_utils"

private def pending_request(target : String)
  Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80, method: "GET",
    target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy)
end

# A project to open sessions on, with the bind settings isolated from a developer's live proxy:
# `Session.open` replaces its Config bind with the effective Settings bind.
private def with_endpoint_project(&)
  root = File.tempname("gori-session-endpoint")
  Dir.mkdir_p(root)
  prev_host = Gori::Settings.bind_host
  prev_port = Gori::Settings.bind_port
  prev_cli_port = Gori::Settings.cli_bind_port
  begin
    Gori::Settings.path_override = File.join(root, "settings.json")
    Gori::Settings.project_bind_host = nil
    Gori::Settings.project_bind_port = nil
    Gori::Settings.cli_bind_port = nil
    Gori::Settings.bind_host = "127.0.0.1"
    Gori::Settings.bind_port = 0
    yield root, Gori::ProjectRegistry.new(File.join(root, "projects")).create("endpoint")
  ensure
    Gori::Settings.path_override = nil
    Gori::Settings.bind_host = prev_host
    Gori::Settings.bind_port = prev_port
    Gori::Settings.cli_bind_port = prev_cli_port
    FileUtils.rm_rf(root)
  end
end

# A capturing session and a second, view-only one on the same project, with the call that
# closes the holder: an example that ends the capture early uses it, so the holder is closed
# once either way.
#
# The viewer loads a CA of its own, as a second gori started with another `--ca-dir` does: the
# endpoint has to name the holder's.
private def with_endpoint_sessions(&)
  with_endpoint_project do |root, project|
    config = Gori::Config.new(listen: "127.0.0.1", port: 0)
    ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
    viewer_ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "viewer-ca"))
    holder = Gori::Session.open(config, ca, Gori::Verbs.registry, project)
    open = true
    close_holder = -> do
      holder.close if open
      open = false
    end
    begin
      viewer = Gori::Session.open(config, viewer_ca, Gori::Verbs.registry, project)
      begin
        yield holder, viewer, ca, close_holder
      ensure
        viewer.close
      end
    ensure
      close_holder.call
    end
  end
end

describe Gori::Session, "#close" do
  # Pending rows are project-wide and belong to the instance holding the capture lock. A second,
  # view-only instance closing must not turn the capturer's in-flight flows into errors.
  it "leaves the capturer's Pending flows alone when a view-only instance closes" do
    root = File.tempname("gori-session-close")
    Dir.mkdir_p(root)
    prev_host = Gori::Settings.bind_host
    prev_port = Gori::Settings.bind_port
    begin
      Gori::Settings.path_override = File.join(root, "settings.json")
      Gori::Settings.project_bind_host = nil
      Gori::Settings.project_bind_port = nil
      Gori::Settings.bind_host = "127.0.0.1"
      Gori::Settings.bind_port = 0
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      project = Gori::ProjectRegistry.new(File.join(root, "projects")).create("close")
      config = Gori::Config.new(listen: "127.0.0.1", port: 0)
      capturer = Gori::Session.open(config, ca, Gori::Verbs.registry, project)
      begin
        capturer.capturing_lock_held?.should be_true
        flow = capturer.store.insert_flow(pending_request("/long-poll"))
        viewer = Gori::Session.open(config, ca, Gori::Verbs.registry, project)
        viewer.capturing_lock_held?.should be_false
        viewer.close
        capturer.store.get_flow(flow).not_nil!.row.state.should eq(Gori::Store::FlowState::Pending)
      ensure
        capturer.close
      end
    ensure
      Gori::Settings.path_override = nil
      Gori::Settings.bind_host = prev_host
      Gori::Settings.bind_port = prev_port
      FileUtils.rm_rf(root)
    end
  end
end

# A view-only window binds nothing, so its own `proxy.port` is only the port it would take.
# What it tells a browser, a shell or the operator has to be the holder's address.
describe Gori::Session, "#capture_endpoint" do
  it "is the holder's own listener" do
    with_endpoint_sessions do |holder, _viewer, _ca, _close|
      endpoint = holder.capture_endpoint
      endpoint.port.should eq(holder.proxy.port)
      endpoint.listening.should be_true
      endpoint.peer?.should be_false
    end
  end

  it "is the holder's listener in a view-only window, not the port that window would take" do
    with_endpoint_sessions do |holder, viewer, ca, _close|
      viewer.capturing_lock_held?.should be_false
      viewer.proxy.port.should_not eq(holder.proxy.port)
      endpoint = viewer.capture_endpoint
      endpoint.host.should eq("127.0.0.1")
      endpoint.port.should eq(holder.proxy.port)
      endpoint.listening.should be_true
      endpoint.peer?.should be_true
      endpoint.ca_cert_path.should eq(File.expand_path(ca.ca_cert_path))
    end
  end

  it "follows the holder pausing capture, at most one probe interval late" do
    with_endpoint_sessions do |holder, viewer, _ca, _close|
      now = Time.instant
      port = holder.proxy.port
      viewer.capture_endpoint(now).listening.should be_true
      holder.toggle_capture.should be_false
      viewer.capture_endpoint(now).listening.should be_true
      later = viewer.capture_endpoint(now + Gori::Session::PEER_CAPTURE_TTL)
      later.listening.should be_false
      later.port.should eq(port)
      later.peer?.should be_true
    end
  end

  it "refreshes the holder's state immediately for a client launch without waiting for a frame" do
    with_endpoint_sessions do |holder, viewer, _ca, close_holder|
      now = Time.instant
      viewer.capture_endpoint(now).listening.should be_true
      holder.toggle_capture.should be_false
      paused = viewer.capture_endpoint(now, refresh: true)
      paused.peer?.should be_true
      paused.listening.should be_false
      viewer.capture_endpoint(now).should eq(paused)
      holder.toggle_capture.should be_true
      viewer.capture_endpoint(now, refresh: true).port.should eq(holder.proxy.port)
      viewer.capture_endpoint(now).listening.should be_true
      close_holder.call
      viewer.capture_endpoint(now, refresh: true).listening.should be_false
    end
  end

  it "falls back to its own address once the holder closes" do
    with_endpoint_sessions do |_holder, viewer, _ca, close_holder|
      now = Time.instant
      viewer.capture_endpoint(now).peer?.should be_true
      close_holder.call
      endpoint = viewer.capture_endpoint(now + Gori::Session::PEER_CAPTURE_TTL)
      endpoint.peer?.should be_false
      endpoint.listening.should be_false
      endpoint.port.should eq(viewer.proxy.port)
    end
  end

  it "does not believe the marker a killed holder left behind" do
    with_endpoint_project do |root, project|
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      held = Gori::CaptureLock.try_at(project.capture_lock_path).not_nil!
      begin
        Gori::CaptureStatus.write_at(project.capture_status_path, "127.0.0.1", 45_678, true)
        viewer = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
        begin
          now = Time.instant
          viewer.capture_endpoint(now).port.should eq(45_678)
          held.close
          endpoint = viewer.capture_endpoint(now + Gori::Session::PEER_CAPTURE_TTL)
          endpoint.peer?.should be_false
          endpoint.port.should eq(viewer.proxy.port)

          # Found dead once, the marker is left alone: each probe takes the lock for an
          # instant, and a capture starting in that instant would be refused.
          File.delete(project.capture_lock_path)
          viewer.capture_endpoint(now + Gori::Session::PEER_CAPTURE_TTL * 2).peer?.should be_false
          File.exists?(project.capture_lock_path).should be_false

          # The next capture replaces the marker, and that one is believed again.
          held = Gori::CaptureLock.try_at(project.capture_lock_path).not_nil!
          Gori::CaptureStatus.write_at(project.capture_status_path, "127.0.0.1", 45_679, true)
          revived = viewer.capture_endpoint(now + Gori::Session::PEER_CAPTURE_TTL * 3)
          revived.peer?.should be_true
          revived.port.should eq(45_679)
        ensure
          viewer.close
        end
      ensure
        held.close
      end
    end
  end

  it "takes its own listener back when the view-only window takes over capture" do
    with_endpoint_sessions do |_holder, viewer, _ca, close_holder|
      viewer.capture_endpoint.peer?.should be_true
      close_holder.call
      viewer.toggle_capture.should be_true
      endpoint = viewer.capture_endpoint
      endpoint.peer?.should be_false
      endpoint.listening.should be_true
      endpoint.port.should eq(viewer.proxy.port)
    end
  end
end

# A peer's `gori run project rename` writes the `.name` sidecar only; the TUI polls this so its
# header and Project card stop naming the old project.
describe Gori::Session, "#refresh_project_name" do
  it "adopts a rename made by another process, once" do
    root = File.tempname("gori-session-rename")
    Dir.mkdir_p(root)
    begin
      registry = Gori::ProjectRegistry.new(File.join(root, "projects"))
      project = registry.create("before")
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
      begin
        session.refresh_project_name.should be_false
        registry.rename(project, "after") # the peer
        session.refresh_project_name.should be_true
        session.project.name.should eq("after")
        session.project.db_path.should eq(project.db_path)
        session.refresh_project_name.should be_false
      ensure
        session.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

# What an open has to say on entry, carried for the surface that opened it (W#9, W#12).
describe Gori::Session, ".open notices" do
  it "counts the Pending flows a crashed session left behind" do
    root = File.tempname("gori-session-orphans")
    Dir.mkdir_p(root)
    begin
      project = Gori::ProjectRegistry.new(File.join(root, "projects")).create("crash")
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      # A session that died before its close resolved these: written straight into the db.
      store = Gori::Store.open(project.db_path)
      2.times { |i| store.insert_flow(pending_request("/in-flight-#{i}")) }
      store.close
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
      begin
        session.orphaned_on_open.should eq(2)
        session.capture_lock_unavailable?.should be_false
      ensure
        session.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "counts the flows past the configured retention cap, and nothing with no cap" do
    root = File.tempname("gori-session-retention")
    Dir.mkdir_p(root)
    prev_cap = Gori::Settings.retention_max_flows
    begin
      project = Gori::ProjectRegistry.new(File.join(root, "projects")).create("big")
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      store = Gori::Store.open(project.db_path, retention_flows: Gori::Store::RETENTION_UNLIMITED)
      5.times { |i| store.insert_flow(pending_request("/f-#{i}")) }
      store.close
      {2 => 3_i64, 0 => 0_i64, 5 => 0_i64}.each do |cap, over|
        Gori::Settings.retention_max_flows = cap
        session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
        begin
          session.over_retention_on_open.should eq(over)
        ensure
          session.close
        end
      end
    ensure
      Gori::Settings.retention_max_flows = prev_cap
      FileUtils.rm_rf(root)
    end
  end

  it "tells a lock file that cannot be created from a lock another instance holds" do
    root = File.tempname("gori-session-lockfile")
    Dir.mkdir_p(root)
    begin
      project = Gori::ProjectRegistry.new(File.join(root, "projects")).create("ro")
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      # A directory where the lock file goes: opening it for write fails the way a read-only
      # project dir does, and does so for root too.
      Dir.mkdir_p(project.capture_lock_path)
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
      begin
        session.capturing_lock_held?.should be_false
        session.capture_lock_unavailable?.should be_true
        session.bind_error.should_not be_nil
      ensure
        session.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A `--db` in a folder somebody else packed, with links where gori keeps its own files.
  it "names a planted lock file as the thing to remove, and survives a planted status loop" do
    posix_only!("File.symlink needs Developer Mode")
    root = File.tempname("gori-session-planted")
    Dir.mkdir_p(root)
    begin
      project = Gori::Project.new("x", File.join(root, "x.db"))
      victim = File.join(root, "victim.txt")
      File.write(victim, "keep me")
      File.symlink(victim, project.capture_lock_path)
      File.symlink(project.capture_status_path, project.capture_status_path)
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
      session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0), ca, Gori::Verbs.registry, project)
      begin
        session.capturing_lock_held?.should be_false
        session.capture_lock_unavailable?.should be_true
        session.bind_error.to_s.should contain("#{project.capture_lock_path}: not a regular file (symlink)")
        session.capture_lock_fix.should eq("remove #{project.capture_lock_path}")
        # The top bar asks on every frame.
        session.capture_endpoint.listening.should be_false
      ensure
        session.close
      end
      File.read(victim).should eq("keep me")
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
