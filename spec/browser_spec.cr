require "./spec_helper"
require "./support/fake_context"

private SPEC_LAUNCH = Gori::Browser::LaunchSpec.new(
  proxy_host: "127.0.0.1", proxy_port: 8070,
  ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
  profile_root: "/tmp/gori-browser")

describe Gori::Browser do
  describe "LaunchSpec#profile_path" do
    it "shares a profile for the same dial address and pin, including automation" do
      path = SPEC_LAUNCH.profile_path("chrome")
      SPEC_LAUNCH.copy_with(proxy_host: "0.0.0.0", remote_debugging_port: 0).profile_path("chrome").should eq(path)
      SPEC_LAUNCH.copy_with(ca_cert_path: "/other/root.pem").profile_path("chrome").should eq(path)
      SPEC_LAUNCH.copy_with(proxy_host: "::1").profile_path("chrome").should_not eq(path)
      SPEC_LAUNCH.copy_with(proxy_port: 8071).profile_path("chrome").should_not eq(path)
      SPEC_LAUNCH.copy_with(spki_sha256: "other").profile_path("chrome").should_not eq(path)
      SPEC_LAUNCH.profile_path("brave").should_not eq(path)
    end
  end

  describe ".chromium_args" do
    args = Gori::Browser.chromium_args("/tmp/prof", SPEC_LAUNCH)

    it "isolates the profile and sets the proxy" do
      args.should contain("--user-data-dir=/tmp/prof")
      args.should contain("--proxy-server=http://127.0.0.1:8070")
    end

    it "pins exactly the CA via the SPKI list (not the unsafe ignore-all flag)" do
      args.should contain("--ignore-certificate-errors-spki-list=PIN123=")
      args.includes?("--ignore-certificate-errors").should be_false
    end

    it "routes loopback targets through the proxy too" do
      args.should contain("--proxy-bypass-list=<-loopback>")
    end

    it "suppresses the bad-flags infobar and keeps traffic on the TCP proxy" do
      args.should contain("--test-type")    # suppress Chrome's spki-list infobar
      args.should contain("--disable-quic") # QUIC/UDP would bypass the CONNECT proxy
    end

    # Brave 1.92+ CHECK_IS_TEST()s on --test-type and dies with SIGTRAP (exit 133)
    # on every OS, WSL included. The reporter isolated that one flag; locally
    # Brave 1.93 exits 133 with it and stays up without it. (#700)
    it "omits --test-type for Brave so the wallet CHECK does not abort launch" do
      brave = Gori::Browser.chromium_args("/tmp/prof", SPEC_LAUNCH, "brave")
      brave.should_not contain("--test-type")
      brave.should contain("--disable-quic")
      brave.should contain("--ignore-certificate-errors-spki-list=PIN123=")
    end

    # #1594: a DevTools port only on request, and never the flags that would widen it past
    # loopback or past the Origin check that keeps a web page off the socket.
    it "opens a DevTools port only when asked, loopback-only and origin-checked" do
      args.any?(&.starts_with?("--remote-debugging")).should be_false
      cdp = Gori::Browser.chromium_args("/tmp/prof", SPEC_LAUNCH.copy_with(remote_debugging_port: 0))
      cdp.should contain("--remote-debugging-port=0")
      cdp.any?(&.starts_with?("--remote-debugging-address")).should be_false
      cdp.any?(&.starts_with?("--remote-allow-origins")).should be_false
    end
  end

  describe ".read_active_port" do
    it "reads line 1 once the line is whole, nil before" do
      path = File.tempname("devtools-active-port")
      begin
        Gori::Browser.read_active_port(path).should be_nil
        File.write(path, "92")
        Gori::Browser.read_active_port(path).should be_nil # mid-write
        File.write(path, "9222\n/devtools/browser/abc")
        Gori::Browser.read_active_port(path).should eq(9222)
        File.write(path, "0\n")
        Gori::Browser.read_active_port(path).should be_nil
      ensure
        File.delete?(path)
      end
    end
  end

  describe ".firefox_args" do
    it "launches a fresh isolated profile" do
      Gori::Browser.firefox_args("/tmp/ffp").should eq(["--no-remote", "--profile", "/tmp/ffp"])
    end
  end

  describe ".firefox_user_js" do
    js = Gori::Browser.firefox_user_js(SPEC_LAUNCH)

    it "configures the manual proxy for http + https" do
      js.should contain(%(user_pref("network.proxy.type", 1);))
      js.should contain(%(user_pref("network.proxy.http", "127.0.0.1");))
      js.should contain(%(user_pref("network.proxy.http_port", 8070);))
      js.should contain(%(user_pref("network.proxy.share_proxy_settings", true);))
    end

    # Firefox's counterpart to Chromium's "<-loopback>". Emptying no_proxies_on does NOT
    # do it: CanUseProxy refuses loopback before it reads that list unless this pref is
    # true, and it defaults to false — so localhost is captured silently by nothing.
    it "routes loopback targets through the proxy too" do
      js.should contain(%(user_pref("network.proxy.no_proxies_on", "");))
      js.should contain(%(user_pref("network.proxy.allow_hijacking_localhost", true);))
    end

    # Counterpart to --disable-quic: belt-and-braces, since Firefox already declines h3
    # behind a proxy and with a third-party root, but both profiles should say it.
    it "keeps traffic on the TCP proxy by disabling HTTP/3" do
      js.should contain(%(user_pref("network.http.http3.enable", false);))
    end
  end

  # A browser is the one surface that doesn't just PRINT the bind — it dials it. Under a
  # wildcard bind the raw "0.0.0.0" was written straight into the browser's proxy config,
  # which opens a browser that proxies nothing and looks like gori is broken.
  describe "proxy address resolution" do
    wildcard = Gori::Browser::LaunchSpec.new(
      proxy_host: "0.0.0.0", proxy_port: 8070,
      ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
      profile_root: "/tmp/gori-browser")
    v6_wildcard = Gori::Browser::LaunchSpec.new(
      proxy_host: "::", proxy_port: 8070,
      ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
      profile_root: "/tmp/gori-browser")
    v6 = Gori::Browser::LaunchSpec.new(
      proxy_host: "::1", proxy_port: 8070,
      ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
      profile_root: "/tmp/gori-browser")

    it "points Chromium at loopback when the bind is a wildcard" do
      Gori::Browser.chromium_args("/tmp/prof", wildcard)
        .should contain("--proxy-server=http://127.0.0.1:8070")
      # Same-family loopback: a :: listener isn't reliably reachable over 127.0.0.1.
      Gori::Browser.chromium_args("/tmp/prof", v6_wildcard)
        .should contain("--proxy-server=http://[::1]:8070")
    end

    it "brackets an IPv6 proxy host in the Chromium URL" do
      # Bare interpolation yielded "http://::1:8070", which Chromium cannot parse.
      Gori::Browser.chromium_args("/tmp/prof", v6)
        .should contain("--proxy-server=http://[::1]:8070")
    end

    it "points Firefox at loopback when the bind is a wildcard" do
      js = Gori::Browser.firefox_user_js(wildcard)
      js.should contain(%(user_pref("network.proxy.http", "127.0.0.1");))
      js.should contain(%(user_pref("network.proxy.ssl", "127.0.0.1");))
      js.should_not contain("0.0.0.0")
    end

    it "writes a BARE IPv6 host to Firefox's prefs (the port is a separate pref)" do
      js = Gori::Browser.firefox_user_js(v6)
      js.should contain(%(user_pref("network.proxy.http", "::1");))
      js.should contain(%(user_pref("network.proxy.http_port", 8070);))
      js.should_not contain("[::1]")
    end

    it "exposes the resolved authority for the launch status line" do
      wildcard.dial_authority.should eq("127.0.0.1:8070")
      v6.dial_authority.should eq("[::1]:8070")
      SPEC_LAUNCH.dial_authority.should eq("127.0.0.1:8070")
    end
  end

  describe ".certutil_available?" do
    it "matches whether NSS's certutil resolves on PATH (env-dependent)" do
      Gori::Browser.certutil_available?.should eq(!Gori::Browser.nss_certutil.nil?)
    end
  end

  describe ".under_root?" do
    it "compares Windows paths without case, by whole component" do
      root = %q(C:\WINDOWS)
      Gori::Browser.under_root?(%q(C:\WINDOWS\system32\certutil.exe), root).should be_true
      Gori::Browser.under_root?(%q(c:/windows/SysWOW64), %q(C:\Windows\)).should be_true
      Gori::Browser.under_root?(%q(C:\Windows), root).should be_true
      Gori::Browser.under_root?(%q(C:\nss\bin\certutil.exe), root).should be_false
      Gori::Browser.under_root?(%q(C:\WINDOWS-tools\certutil.exe), root).should be_false
    end
  end

  describe ".nss_certutil" do
    # A real executable: `find_executable` checks the PE header on Windows, the mode elsewhere.
    exe_name = {{ flag?(:win32) ? "certutil.exe" : "certutil" }}
    plant = ->(dir : String) do
      Dir.mkdir_p(dir)
      path = File.join(dir, exe_name)
      {% if flag?(:win32) %}
        FileUtils.cp(Process.executable_path.not_nil!, path)
      {% else %}
        File.write(path, "#!/bin/sh\n")
        File.chmod(path, 0o755)
      {% end %}
      path
    end

    it "finds an NSS certutil behind the one Windows ships under its system root" do
      tmp = File.tempname("gori-certutil-")
      begin
        root = File.join(tmp, "Windows")
        plant.call(File.join(root, "System32"))
        nss = plant.call(File.join(tmp, "nss", "bin"))
        path = [File.join(root, "System32"), File.join(tmp, "nss", "bin")].join(';')
        Gori::Browser.nss_certutil(path, root, ';').should eq(nss)
        Gori::Browser.nss_certutil(File.join(root, "System32"), root, ';').should be_nil
        # An elevated shell starts in System32, and Windows looks in the current directory first.
        Dir.cd(File.join(root, "System32")) { Gori::Browser.nss_certutil(path, root, ';').should eq(nss) }
        # No system root (macOS, Linux): the first certutil on PATH, as before.
        Gori::Browser.nss_certutil(path.tr(";", Process::PATH_DELIMITER.to_s), nil).should eq(File.join(root, "System32", exe_name))
      ensure
        FileUtils.rm_rf(tmp)
      end
    end
  end

  describe ".detect" do
    it "only returns browsers of a known kind (env-dependent, may be empty)" do
      Gori::Browser.detect.each do |f|
        {Gori::Browser::Kind::Chromium, Gori::Browser::Kind::Firefox}.includes?(f.kind).should be_true
        f.path.empty?.should be_false
      end
    end
  end

  # #700: "open browser" reported success the instant exec returned, so a browser that
  # refused to start (WSL sandbox, a Windows .exe handed a Linux profile path) was
  # announced as "opened" — and its stderr, the only account of why, was closed outright.
  describe ".launch" do
    root = File.join(Dir.tempdir, "gori-browser-launch-spec-#{Process.pid}")
    bin = ->(name : String, body : String) do
      posix_only!("a #!/bin/sh stand-in browser")
      Dir.mkdir_p(root)
      path = File.join(root, name)
      File.write(path, "#!/bin/sh\n#{body}\n")
      File.chmod(path, 0o755)
      Gori::Browser::Found.new("chromium", "Chromium", Gori::Browser::Kind::Chromium, path)
    end
    spec = Gori::Browser::LaunchSpec.new(
      proxy_host: "127.0.0.1", proxy_port: 8070,
      ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
      profile_root: root)

    after_all { FileUtils.rm_rf(root) }

    it "reports the browser's own words when it quits on the spot" do
      status = Gori::Browser.launch(bin.call("dies", "echo 'Failed to move to new namespace' >&2; exit 1"), spec, grace: 10.seconds)
      status.should_not contain("opened")
      status.should contain("quit right after starting")
      status.should contain("Failed to move to new namespace")
      status.should contain("exit 1")
    end

    # Chromium's sandbox refusal — the actual #700 shape — is a LOG(FATAL), so the browser
    # ABORTS rather than exiting. Process::Status#exit_code raises on that, which would
    # have thrown away the stderr line this whole change exists to surface.
    it "reports the browser's words when it dies on a signal, not an exit code" do
      status = Gori::Browser.launch(bin.call("aborts", "echo 'Failed to move to new namespace' >&2; kill -ABRT $$"), spec, grace: 10.seconds)
      status.should contain("quit right after starting")
      status.should contain("Failed to move to new namespace")
      status.should contain("ABRT")
      status.should_not contain("Abnormal exit")
    end

    # A grandchild holding the write end means EOF never comes; the reason is still in the
    # pipe and must reach the operator instead of being dropped for a bare exit code. It
    # also means we cannot claim nothing is running — hence the hedged wording.
    it "keeps the stderr it has read when the pipe never reaches EOF" do
      status = Gori::Browser.launch(
        bin.call("zygote", "echo 'sandbox refused' >&2; sleep 30 & exit 1"), spec, grace: 10.seconds)
      status.should contain("may not have started")
      status.should contain("sandbox refused")
      status.should contain("exit 1")
    end

    # Distro wrappers colorize their errors: a raw ESC in the status row corrupts the rest
    # of the frame's attributes, and dropping only the ESC leaves "[31m…" in the text.
    it "strips whole escape sequences out of the browser's stderr before toasting it" do
      status = Gori::Browser.launch(
        bin.call("ansi", "printf '\\033[31mred failure\\033[0m\\n' >&2; exit 1"), spec, grace: 10.seconds)
      status.should contain("red failure")
      status.should_not contain("\e")
      status.should_not contain("[31m")
      status.should_not contain("[0m")
    end

    it "keeps the final error and startup context across a long diagnostic stream" do
      script = <<-SHELL
        echo 'starting window' >&2
        i=0
        while [ "$i" -lt 500 ]; do echo 'routine startup message' >&2; i=$((i+1)); done
        echo 'window creation failed' >&2
        exit 17
        SHELL
      status = Gori::Browser.launch(bin.call("long-output", script), spec, grace: 10.seconds)
      status.should contain("window creation failed (exit 17)")
      status.should contain("starting window")
      status.should_not contain("routine startup message")
    end

    it "still reports the exit code when the browser dies silently" do
      status = Gori::Browser.launch(bin.call("mute", "exit 3"), spec, grace: 10.seconds)
      status.should contain("quit right after starting")
      status.should contain("exit 3")
    end

    # Guards the regression the fixed-sleep version shipped with: the verdict has to come
    # from WAITING on the child, not from sampling `terminated?` once the window is up.
    # `terminated?` only flips after the child is reaped, and under load that hand-off
    # outlasts SPAWN_GRACE — every failure-path example above then reported "opened",
    # which is #700 itself, on exactly the slow machines it was reported from. Waiting
    # also returns as soon as the browser refuses, so the failure path never burns the
    # window; that is what this asserts, because it is the observable half.
    it "decides a failed launch by waiting on the child, not by burning the grace window" do
      started = Time.instant
      Gori::Browser.launch(bin.call("quick", "exit 1"), spec, grace: 10.seconds).should contain("exit 1")
      (Time.instant - started).should be < 5.seconds
    end

    it "reports success once the browser survives the grace window" do
      status = Gori::Browser.launch(bin.call("lives", "sleep 30"), spec, grace: 100.milliseconds)
      status.should contain("started Chromium")
      status.should contain("proxy → 127.0.0.1:8070")
    end

    # `firefox` and the packaged-Chrome wrappers hand off to a running instance and
    # return 0. That is a launch, not a failure — calling it one would trade #700's
    # false success for an equally wrong false failure.
    it "warns on a clean handoff without claiming the requested proxy or CA took effect" do
      started = Gori::Browser.start(bin.call("handoff", "exit 0"), spec, grace: 10.seconds)
      started.ok.should be_true
      started.running.should be_nil
      started.warning.should be_true
      started.status.should contain("proxy unverified")
      started.status.should contain("retry")
      started.status.should_not contain("CA trusted")
      started.status.should_not contain("proxy →")
    end

    it "rejects invalid proxy settings before writing a profile or launching" do
      found = bin.call("reject-launch", "exit 0").copy_with(id: "invalid", kind: Gori::Browser::Kind::Firefox)
      [spec.copy_with(proxy_host: "host\";\n"), spec.copy_with(proxy_port: 0), spec.copy_with(proxy_port: 65_536)].each do |bad|
        expect_raises(Gori::Error, /invalid browser proxy/) { Gori::Browser.start(found, bad) }
      end
      Dir.glob(File.join(root, "invalid-*")).should be_empty
    end

    it "passes distinct Chromium data directories for different proxy ports and pins" do
      log = File.join(root, "profiles")
      found = bin.call("profiles-probe", %q(printf '%s\n' "$1" >> ) + %("#{log}"))
      [spec, spec.copy_with(proxy_port: 8071), spec.copy_with(spki_sha256: "new"), spec].each do |target|
        Gori::Browser.start(found, target, grace: 10.seconds).ok.should be_true
      end
      paths = File.read_lines(log)
      paths.size.should eq(4)
      paths.uniq.size.should eq(3)
      paths.first.should eq("--user-data-dir=#{spec.profile_path(found.id)}")
      paths.last.should eq(paths.first)
    end

    it "can refuse a stale target after Firefox preparation, before starting the executable" do
      marker = File.join(root, "spawned")
      found = bin.call("ff-stop", %(echo started > "#{marker}")).copy_with(id: "firefox", kind: Gori::Browser::Kind::Firefox)
      ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "stop-ca"))
      target = spec.copy_with(ca_cert_path: ca.ca_cert_path, spki_sha256: ca.spki_sha256_base64)
      profile = target.profile_path(found.id, Digest::SHA256.hexdigest(ca.cert.to_der))
      check = -> : Nil do
        File.read(File.join(profile, "user.js")).should eq(Gori::Browser.firefox_user_js(target))
        raise Gori::Error.new("proxy stopped")
      end
      expect_raises(Gori::Error, /proxy stopped/) { Gori::Browser.start(found, target, before_spawn: check) }
      File.exists?(marker).should be_false
    end

    it "isolates Firefox prefs by proxy and CA even without certutil and warns about HTTPS" do
      found = bin.call("ff-no-nss", "exec /bin/sleep 30").copy_with(id: "firefox", name: "Firefox", kind: Gori::Browser::Kind::Firefox)
      base = File.join(root, "no-nss")
      saved = ENV["PATH"]?
      begin
        ENV["PATH"] = root
        profiles = [{1, 8071}, {1, 8072}, {2, 8072}].map do |i, port|
          ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(base, "ca-#{i}"))
          launch = spec.copy_with(profile_root: base, ca_cert_path: ca.ca_cert_path, spki_sha256: ca.spki_sha256_base64, proxy_port: port)
          started = Gori::Browser.start(found, launch, grace: 50.milliseconds)
          running = started.running.not_nil!
          running.process.terminate
          running.exited.receive?
          started.warning.should be_true
          started.status.should contain("certutil missing")
          started.status.should contain("HTTPS")
          File.join(launch.profile_path(found.id, Digest::SHA256.hexdigest(ca.cert.to_der)), "user.js")
        end
        profiles.uniq.size.should eq(3)
        File.read(profiles.first).should contain(%(user_pref("network.proxy.ssl_port", 8071);))
        profiles.skip(1).each { |path| File.read(path).should contain(%(user_pref("network.proxy.ssl_port", 8072);)) }
      ensure
        ENV["PATH"] = saved
      end
    end

    it "leaves unbound legacy profiles alone and imports exactly one CA per Firefox profile" do
      found = bin.call("ff-nss", "exec /bin/sleep 30").copy_with(id: "firefox", name: "Firefox", kind: Gori::Browser::Kind::Firefox)
      certutil = Gori::Browser.nss_certutil || pending!("requires NSS certutil")
      base = File.join(root, "nss")
      legacy = File.join(base, "firefox")
      Dir.mkdir_p(legacy)
      first = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(base, "ca1"))
      other = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(base, "ca2"))
      Process.run(certutil, ["-A", "-n", "gori Root CA", "-t", "C,,", "-i", first.ca_cert_path, "-d", "sql:#{legacy}"]).success?.should be_true
      stores = {legacy => first}
      [first, other].each do |ca|
        launch = spec.copy_with(profile_root: base, ca_cert_path: ca.ca_cert_path, spki_sha256: ca.spki_sha256_base64)
        stores[launch.profile_path(found.id, Digest::SHA256.hexdigest(ca.cert.to_der))] = ca
        started = Gori::Browser.start(found, launch, grace: 50.milliseconds)
        running = started.running.not_nil!
        running.process.terminate
        running.exited.receive?
        started.warning.should be_false
      end
      File.file?(File.join(legacy, "user.js")).should be_false
      stores.size.should eq(3)
      stores.each do |profile, ca|
        output = IO::Memory.new
        Process.run(certutil, ["-L", "-r", "-n", "gori Root CA", "-d", "sql:#{profile}"], output: output).success?.should be_true
        output.to_slice.should eq(ca.cert.to_der)
      end
    end

    # launch() has to pass found.id into chromium_args — the unit spec above only
    # covers the builder. A wrapper that dies on --test-type is the #700 shape.
    it "launches Brave without --test-type so a 1.92+ CHECK does not fire" do
      posix_only!("a #!/bin/sh stand-in browser")
      Dir.mkdir_p(root)
      path = File.join(root, "brave-probe")
      File.write(path, "#!/bin/sh\necho \"$@\" | grep -q -- --test-type && exit 133\nsleep 30\n")
      File.chmod(path, 0o755)
      found = Gori::Browser::Found.new("brave", "Brave", Gori::Browser::Kind::Chromium, path)
      Gori::Browser.launch(found, spec, grace: 100.milliseconds).should contain("started Brave")
    end
  end

  # #1594: the endpoint printed is the one Chromium reports, or none at all.
  describe ".start with a DevTools port" do
    root = File.join(Dir.tempdir, "gori-browser-cdp-spec-#{Process.pid}")
    cdp_spec = Gori::Browser::LaunchSpec.new(
      proxy_host: "127.0.0.1", proxy_port: 8070,
      ca_cert_path: "/tmp/root.crt.pem", spki_sha256: "PIN123=",
      profile_root: root, remote_debugging_port: 0)
    # A stand-in Chromium: `body` runs with $DIR set to its --user-data-dir.
    bin = ->(name : String, body : String) do
      posix_only!("a #!/bin/sh stand-in browser")
      Dir.mkdir_p(root)
      path = File.join(root, "#{name}.sh")
      File.write(path, "#!/bin/sh\nfor a; do case $a in --user-data-dir=*) DIR=${a#*=};; esac; done\n#{body}\n")
      File.chmod(path, 0o755)
      Gori::Browser::Found.new(name, "Chromium", Gori::Browser::Kind::Chromium, path)
    end

    after_all { FileUtils.rm_rf(root) }

    it "reports the port Chromium wrote, and the browser it is waiting on" do
      started = Gori::Browser.start(bin.call("writes",
        "sleep 0.2; printf '9333\\n/devtools/browser/x' > \"$DIR/DevToolsActivePort\"; sleep 30"),
        cdp_spec, grace: 100.milliseconds)
      started.endpoint.should eq("http://127.0.0.1:9333")
      running = started.running.not_nil!
      running.process.terminate
      running.exited.receive?.should_not be_nil
    end

    it "never reports a stale DevToolsActivePort, and closes a browser that writes none" do
      Dir.mkdir_p(cdp_spec.profile_path("silent"))
      File.write(File.join(cdp_spec.profile_path("silent"), "DevToolsActivePort"), "1111\n/devtools/browser/old")
      silent = bin.call("silent", "sleep 30") # outside expect_raises: posix_only! pends by raising
      expect_raises(Gori::Error, /did not report a DevTools port/) do
        Gori::Browser.start(silent, cdp_spec, grace: 100.milliseconds, endpoint_wait: 300.milliseconds)
      end
    end

    # The profile is open in a running instance: the launcher hands the launch to it as a
    # new window and exits 0, so no port was ever opened.
    it "refuses when a running instance took the launch" do
      handoff = bin.call("handoff", "exit 0")
      late = bin.call("late", "sleep 0.3; exit 0")
      expect_raises(Gori::Error, /already open/) do
        Gori::Browser.start(handoff, cdp_spec, grace: 10.seconds)
      end
      expect_raises(Gori::Error, /already open/) do
        Gori::Browser.start(late, cdp_spec, grace: 50.milliseconds)
      end
    end

    it "leaves the running instance's DevToolsActivePort in place, and takes a newer write over it" do
      handoff = bin.call("handoff", "exit 0") # outside expect_raises: posix_only! pends by raising
      live = File.join(cdp_spec.profile_path("handoff"), "DevToolsActivePort")
      Dir.mkdir_p(File.dirname(live))
      File.write(live, "1111\n/devtools/browser/live")
      expect_raises(Gori::Error, /already open/) do
        Gori::Browser.start(handoff, cdp_spec, grace: 10.seconds)
      end
      File.read(live).should eq("1111\n/devtools/browser/live")
      File.touch(live, Time.utc - 1.minute)
      started = Gori::Browser.start(bin.call("handoff",
        "sleep 0.2; printf '9444\\n/devtools/browser/y' > \"$DIR/DevToolsActivePort\"; sleep 30"),
        cdp_spec, grace: 100.milliseconds)
      started.endpoint.should eq("http://127.0.0.1:9444")
      started.running.not_nil!.process.terminate
    end

    it "refuses Firefox, which has no CDP port" do
      firefox = Gori::Browser::Found.new("firefox", "Firefox", Gori::Browser::Kind::Firefox, "/nonexistent")
      expect_raises(Gori::Error, /no DevTools Protocol port/) { Gori::Browser.start(firefox, cdp_spec) }
    end
  end

  it "registers browser.open as a visible palette verb" do
    r = Gori::Verb::Registry.new
    Gori::Verbs.register_core(r)
    verb = r["browser.open"]
    verb.hidden?.should be_false
    verb.available?(FakeExecContext.new).should be_true
  end
end
