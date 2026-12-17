require "./bind_address"
require "./paths"
require "./settings"
require "./proxy/tls/key_pair"

module Gori
  # Detect installed browsers and launch one pre-configured to trust gori's CA
  # and route through gori's proxy — the "open browser" feature Burp/Caido ship.
  #
  # Chromium-family browsers trust the CA without touching the system store: an
  # isolated `--user-data-dir` profile plus `--ignore-certificate-errors-spki-list`
  # pinned to the CA's SubjectPublicKeyInfo hash (so ONLY gori's CA is trusted for
  # that session, and the served chain now carries the root — see ContextFactory).
  # Firefox keeps its own trust store, so it gets a dedicated profile with proxy
  # prefs and, when `certutil` (NSS tools) is available, an import of the CA.
  module Browser
    enum Kind
      Chromium
      Firefox
    end

    # A browser found on this system, ready to launch.
    record Found, id : String, name : String, kind : Kind, path : String

    # Everything launch() needs, resolved by the caller from the live session.
    # `proxy_host` is the RAW bind, exactly as the session holds it — the resolution to
    # something a browser can dial happens here (see `dial_host`) so every launch path
    # gets it, rather than in each caller.
    #
    # `remote_debugging_port` opens a Chrome DevTools Protocol port (0: Chromium picks one) so
    # an automation client can drive the browser (#1594). It hands any local process
    # unauthenticated control of the profile — cookies, script in every origin — so it is
    # only ever an explicit per-launch request, never a default or a setting. Chromium binds
    # it to loopback on its own; `--remote-debugging-address` and `--remote-allow-origins`
    # are never passed, since the Origin check is what keeps a web page off the socket.
    record LaunchSpec,
      proxy_host : String,
      proxy_port : Int32,
      ca_cert_path : String,
      spki_sha256 : String,
      profile_root : String,
      remote_debugging_port : Int32? = nil do
      # The proxy host to actually WRITE INTO the browser's config. Under a wildcard bind
      # the raw value is "0.0.0.0", and a browser pointed at http://0.0.0.0:port proxies
      # nothing — it opens, captures no traffic, and looks like gori is broken. Bare, so
      # Firefox's host-only pref gets no brackets.
      def dial_host : String
        BindAddress.dial_host(proxy_host)
      end

      # "host:port" for the places that need one string, with an IPv6 literal bracketed —
      # a `::1` bind interpolated bare yields the unparseable "::1:8070".
      def dial_authority : String
        BindAddress.authority(dial_host, proxy_port)
      end
    end

    # Where launched profiles live, per browser (and CA for Firefox). Shared by every surface,
    # so `gori run browser` reopens the profile (and the logins) the TUI's Open browser made.
    def self.default_profile_root : String
      File.join(Paths.home_dir, "browser")
    end

    # A candidate browser + where to look for it: absolute app binaries on macOS
    # (checked with File.exists?), bare command names on Linux (looked up on PATH), and on
    # Windows install paths under `%VAR%` roots, which move with the install.
    # A leading "~" expands to the home dir. First location that resolves wins.
    private record Candidate, id : String, name : String, kind : Kind, locations : Array(String)

    {% if flag?(:darwin) %}
      CANDIDATES = [
        Candidate.new("chrome", "Google Chrome", Kind::Chromium,
          ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
           "~/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"]),
        Candidate.new("chromium", "Chromium", Kind::Chromium,
          ["/Applications/Chromium.app/Contents/MacOS/Chromium",
           "~/Applications/Chromium.app/Contents/MacOS/Chromium"]),
        Candidate.new("brave", "Brave", Kind::Chromium,
          ["/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
           "~/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"]),
        Candidate.new("edge", "Microsoft Edge", Kind::Chromium,
          ["/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"]),
        Candidate.new("vivaldi", "Vivaldi", Kind::Chromium,
          ["/Applications/Vivaldi.app/Contents/MacOS/Vivaldi"]),
        Candidate.new("firefox", "Firefox", Kind::Firefox,
          ["/Applications/Firefox.app/Contents/MacOS/firefox",
           "~/Applications/Firefox.app/Contents/MacOS/firefox"]),
      ]
    {% elsif flag?(:win32) %}
      CANDIDATES = [
        Candidate.new("chrome", "Google Chrome", Kind::Chromium,
          [%q(%ProgramFiles%\Google\Chrome\Application\chrome.exe),
           %q(%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe),
           %q(%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe)]),
        Candidate.new("chromium", "Chromium", Kind::Chromium,
          [%q(%LOCALAPPDATA%\Chromium\Application\chrome.exe)]),
        Candidate.new("brave", "Brave", Kind::Chromium,
          [%q(%ProgramFiles%\BraveSoftware\Brave-Browser\Application\brave.exe),
           %q(%LOCALAPPDATA%\BraveSoftware\Brave-Browser\Application\brave.exe)]),
        Candidate.new("edge", "Microsoft Edge", Kind::Chromium,
          [%q(%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe),
           %q(%ProgramFiles%\Microsoft\Edge\Application\msedge.exe)]),
        Candidate.new("vivaldi", "Vivaldi", Kind::Chromium,
          [%q(%LOCALAPPDATA%\Vivaldi\Application\vivaldi.exe)]),
        Candidate.new("firefox", "Firefox", Kind::Firefox,
          [%q(%ProgramFiles%\Mozilla Firefox\firefox.exe),
           %q(%ProgramFiles(x86)%\Mozilla Firefox\firefox.exe)]),
      ]
    {% else %}
      CANDIDATES = [
        Candidate.new("chrome", "Google Chrome", Kind::Chromium, ["google-chrome", "google-chrome-stable"]),
        Candidate.new("chromium", "Chromium", Kind::Chromium, ["chromium", "chromium-browser"]),
        Candidate.new("brave", "Brave", Kind::Chromium, ["brave-browser", "brave"]),
        Candidate.new("edge", "Microsoft Edge", Kind::Chromium, ["microsoft-edge", "microsoft-edge-stable"]),
        Candidate.new("vivaldi", "Vivaldi", Kind::Chromium, ["vivaldi", "vivaldi-stable"]),
        Candidate.new("firefox", "Firefox", Kind::Firefox, ["firefox", "firefox-esr"]),
      ]
    {% end %}

    # Installed browsers, in preference order (empty when none are found).
    def self.detect : Array(Found)
      CANDIDATES.compact_map do |c|
        if path = c.locations.each.compact_map { |loc| resolve(loc) }.first?
          Found.new(c.id, c.name, c.kind, path)
        end
      end
    end

    # How long a freshly-spawned browser has to stay alive before the launch counts as
    # a success. `Process.new` only proves the *exec* worked; a browser that refuses to
    # start (a Chromium whose sandbox can't get a user namespace, a Windows .exe handed a
    # Linux `--user-data-dir`) exec's fine and is gone milliseconds later — every such
    # death lands well inside this window. Spent inside the key handler, so it is a
    # visible pause on the picker: deliberate, since a wrong "opened" costs the operator
    # a debugging session and this costs 0.4s.
    SPAWN_GRACE = 400.milliseconds

    # Cap on the browser's stderr we hold on to. Enough for the line that explains a
    # refusal, bounded because a LIVE Chromium narrates crashpad warnings for as long as
    # it runs and this buffer outlives the grace window.
    private STDERR_CAP = 4096

    # How long to wait for the dead browser's stderr to reach EOF before reporting what
    # was read by then. Only spent when a launch has already failed.
    private STDERR_SETTLE = 200.milliseconds

    # How long a launch with a DevTools port waits for Chromium to report the port it bound.
    # A cold start writes it within a second or two; the cap only bounds how long a launch
    # that never will (see `await_endpoint`) takes to be refused.
    ENDPOINT_WAIT = 15.seconds

    # A browser still up after the grace window. `exited` yields its exit status once: the
    # reaping fiber `spawn_detached` started owns the one `Process#wait` a child allows.
    record Running, process : Process, exited : Channel(Process::Status)

    # What `start` did: the one-line status, whether the browser is up, and — when this
    # process spawned it and it is still running — the handle on it and its CDP endpoint.
    # `running` is nil after a launcher handed off to an instance that was already open.
    record Started, status : String, ok : Bool, running : Running? = nil, endpoint : String? = nil,
      warning : Bool = false

    # Launch `found` pre-trusted; returns a one-line status for the UI. Raises only
    # on a hard spawn failure. Creates the profile dir (and, for Firefox, writes
    # prefs + imports the CA) as a side effect.
    #
    # The status reports whether the browser is actually UP, not merely spawned: it used
    # to say "opened" the instant exec returned, so a browser that died on the spot was
    # announced as a success with its explanation discarded along with its stderr (#700).
    #
    # `grace` is injectable so specs need not race a deadline: a browser that really does
    # exit is reported the moment it does, whatever the window, so tests pass a generous
    # one and stay deterministic under any machine load.
    def self.launch(found : Found, spec : LaunchSpec, grace : Time::Span = SPAWN_GRACE) : String
      start(found, spec, grace).status
    end

    # `launch` for a caller that keeps hold of the browser (`gori run browser` stays in the
    # foreground until it exits). Raises `Gori::Error` when a requested DevTools port cannot
    # be delivered, rather than reporting an endpoint nothing listens on.
    def self.start(found : Found, spec : LaunchSpec, grace : Time::Span = SPAWN_GRACE,
                   endpoint_wait : Time::Span = ENDPOINT_WAIT) : Started
      cdp = spec.remote_debugging_port
      if cdp && found.kind.firefox?
        raise Gori::Error.new("#{found.name} has no DevTools Protocol port (Firefox dropped CDP " \
                              "for WebDriver BiDi) — use a Chromium-based browser")
      end
      # A peer's marker and an explicit proxy also reach this path. Reject bad
      # addresses before interpolating them into a proxy URL or Firefox user.js.
      if Settings.bind_host_error(spec.dial_host) || !spec.proxy_port.in?(1..65_535)
        raise Gori::Error.new("invalid browser proxy address")
      end
      profile = File.expand_path(File.join(spec.profile_root, found.id))
      # A copy left by an earlier run would hand back a port nothing listens on any more, so
      # only a newer write counts. Not deleted: a browser still open on this profile owns it.
      stale = File.info?(File.join(profile, ACTIVE_PORT_FILE)).try(&.modification_time) if cdp
      # Firefox's profile has to be written BEFORE it is spawned — hence the setup call
      # sitting here, in the branch that also picks its args.
      args, warning =
        case found.kind
        in Kind::Chromium
          Paths.ensure_dir(profile)
          {chromium_args(profile, spec, found.id), nil}
        in Kind::Firefox
          setup_firefox_profile(profile, spec)
        end
      case child = spawn_detached(found.path, args, grace)
      in String
        Started.new("#{found.name} #{child}", ok: false)
      in Nil
        raise already_open(found, profile) if cdp
        # Chromium takes the window but ignores the new proxy and SPKI switches.
        Started.new("#{found.name}: proxy unverified — close all profile windows and retry " \
                    "(an existing session may still use its old proxy and CA instead of #{spec.dial_authority})",
          ok: true, warning: true)
      in Running
        endpoint = cdp ? await_endpoint(found, profile, child, endpoint_wait, stale) : nil
        note = warning || "CA trusted, proxy → #{spec.dial_authority}"
        Started.new("opened #{found.name} — #{note}", ok: true, running: child, endpoint: endpoint, warning: !warning.nil?)
      end
    end

    # The file Chromium writes into its user-data-dir once the DevTools server is up: the
    # port on line 1, the browser websocket path on line 2.
    ACTIVE_PORT_FILE = "DevToolsActivePort"

    # Wait for the port Chromium actually bound, read from its own `DevToolsActivePort` —
    # never probed over HTTP, which would be a gori-originated request outside Outbound.
    # A browser that exits first never opened one: exit 0 is a launcher that handed the
    # launch to an instance already running on this profile, which took it as "open a
    # window" and ignored the flag. One that never writes it is closed, not left behind
    # holding a port nobody was told about.
    private def self.await_endpoint(found : Found, profile : String, child : Running, wait : Time::Span,
                                    stale : Time?) : String
      path = File.join(profile, ACTIVE_PORT_FILE)
      deadline = Time.instant + wait
      loop do
        fresh = stale.nil? || File.info?(path).try(&.modification_time.> stale)
        if fresh && (port = read_active_port(path))
          return "http://127.0.0.1:#{port}"
        end
        select
        when status = child.exited.receive?
          raise already_open(found, profile) if status.nil? || status.success?
          raise Gori::Error.new("#{found.name} quit before opening its DevTools port (#{failure_reason("", status)})")
        when timeout(50.milliseconds)
        end
        next if Time.instant < deadline
        child.process.terminate rescue nil
        raise Gori::Error.new("#{found.name} did not report a DevTools port within " \
                              "#{wait.total_seconds.to_i}s, so it was closed")
      end
    end

    private def self.already_open(found : Found, profile : String) : Gori::Error
      Gori::Error.new("#{found.name} is already open on #{profile} and took this launch as a new " \
                      "window, without a DevTools port — close that #{found.name} and retry")
    end

    # Line 1 of `DevToolsActivePort`, or nil until the file holds a whole first line: it is
    # written in place, so a read can land mid-write.
    def self.read_active_port(path : String) : Int32?
      text = File.read(path) rescue return nil
      first, newline, _ = text.partition('\n')
      return nil if newline.empty?
      first.strip.to_i?.try { |port| port if port.in?(1..65_535) }
    end

    # Chromium launch flags. Pinning the CA's SPKI trusts exactly gori's CA for the
    # session — safer than --ignore-certificate-errors, which trusts EVERY bad cert.
    # NOTE: Chrome added the spki-list flag to kBadFlags, so it shows the
    # "unsupported command-line flag" infobar; --test-type is the only non-policy way
    # to suppress it (what Burp/Caido/Selenium use for an isolated MITM profile).
    # Brave 1.92+ treats that switch as "this is a unit test" and CHECK_IS_TEST()s
    # during wallet init — SIGTRAP, exit 133, no FATAL line in official builds
    # (brave-browser#56903, closed not-planned). Omit it for Brave and accept the
    # infobar there; Chrome still gets the switch. (#700)
    # --disable-quic keeps traffic on the TCP CONNECT proxy (QUIC/UDP would bypass
    # it); the --disable-* trio + --no-pings cut Google background chatter that adds
    # latency and floods the flow list. "<-loopback>" un-bypasses loopback so
    # localhost targets are proxied too.
    def self.chromium_args(profile : String, spec : LaunchSpec, browser_id : String = "") : Array(String)
      args = [
        "--user-data-dir=#{profile}",
        "--proxy-server=http://#{spec.dial_authority}",
        "--proxy-bypass-list=<-loopback>",
        "--ignore-certificate-errors-spki-list=#{spec.spki_sha256}",
      ]
      args << "--test-type" unless browser_id == "brave"
      args.concat [
        "--disable-quic",
        "--disable-component-update",
        "--disable-sync",
        "--disable-features=OptimizationHints,MediaRouter",
        "--no-pings",
        "--no-first-run",
        "--no-default-browser-check",
      ]
      spec.remote_debugging_port.try { |port| args << "--remote-debugging-port=#{port}" }
      args
    end

    def self.firefox_args(profile : String) : Array(String)
      ["--no-remote", "--profile", profile]
    end

    # The proxy prefs Firefox reads from its profile's user.js (it ignores Chrome
    # flags). share_proxy_settings routes https through the same host:port.
    # These prefs take a BARE host (the port is its own pref), so they get `dial_host`
    # rather than `dial_authority` — brackets here would be parsed as part of the name.
    #
    # allow_hijacking_localhost is what makes localhost targets actually reach gori, the
    # job Chromium's "<-loopback>" does. Emptying no_proxies_on is NOT enough: since
    # Firefox 67, nsProtocolProxyService::CanUseProxy refuses loopback (the `localhost`
    # names, 127.0.0.0/8, ::1) *before* it consults that bypass list, unless this
    # scary-named pref is true — and it defaults to false (bug 1507110, bug 1535581).
    # Without it, a Firefox opened here captures nothing from a locally-running app: no
    # error, no warning, just an empty History that reads as gori being broken.
    # http3.enable is the counterpart to --disable-quic, and like it it is belt-and-braces
    # rather than a live hole: Firefox already declines h3 Alt-Svc upgrades behind a
    # non-direct proxy, and disables HTTP/3 outright when the chain roots in a third-party
    # root — which gori's certutil-imported CA is. Set anyway so the two profiles agree
    # and neither depends on those two behaviours staying true.
    def self.firefox_user_js(spec : LaunchSpec) : String
      host = spec.dial_host
      String.build do |s|
        s << %(user_pref("network.proxy.type", 1);\n)
        s << %(user_pref("network.proxy.http", "#{host}");\n)
        s << %(user_pref("network.proxy.http_port", #{spec.proxy_port});\n)
        s << %(user_pref("network.proxy.ssl", "#{host}");\n)
        s << %(user_pref("network.proxy.ssl_port", #{spec.proxy_port});\n)
        s << %(user_pref("network.proxy.share_proxy_settings", true);\n)
        s << %(user_pref("network.proxy.no_proxies_on", "");\n)
        s << %(user_pref("network.proxy.allow_hijacking_localhost", true);\n)
        s << %(user_pref("network.http.http3.enable", false);\n)
        s << %(user_pref("browser.shell.checkDefaultBrowser", false);\n)
      end
    end

    # Whether Firefox's CA auto-import path is available on this system — exposed
    # so the picker can warn BEFORE launch rather than only via the post-launch
    # toast (which is easy to miss once focus jumps to the new browser window).
    def self.certutil_available? : Bool
      !nss_certutil.nil?
    end

    # NSS's `certutil`, or nil. Windows ships an unrelated `certutil.exe` (Microsoft's certificate
    # services tool) in System32, which comes first on its default PATH: it is not the NSS one,
    # and the import's arguments mean nothing to it. So the search skips the system root, and
    # an NSS `certutil` installed anywhere else on PATH is still found behind it.
    def self.nss_certutil(path : String? = ENV["PATH"]?, system_root : String? = ENV["SystemRoot"]?,
                          delimiter : Char = Process::PATH_DELIMITER) : String?
      root = system_root.presence
      return Process.find_executable("certutil", path) unless root
      # Each directory by name, never a bare `certutil`: Windows tries the current directory before
      # PATH, and an elevated shell starts in System32.
      path.try &.split(delimiter).each do |dir|
        next if dir.empty? || under_root?(dir, root)
        found = Process.find_executable(File.join(dir, "certutil"))
        return found if found
      end
      nil
    end

    # Whether `path` is `root` or inside it, compared as Windows compares paths.
    def self.under_root?(path : String, root : String) : Bool
      key = ->(p : String) { p.downcase.tr("/", "\\").rstrip('\\') }
      k, r = key.call(path), key.call(root)
      k == r || k.starts_with?("#{r}\\")
    end

    # NSS can keep several trusted roots under the SAME nickname. Separate Firefox's
    # persistent profiles by certificate so a CA change never adds trust to the old one.
    # Keep logins in the original profile when its gori root is exactly this one.
    private def self.setup_firefox_profile(legacy : String, spec : LaunchSpec) : {Array(String), String?}
      cert = Proxy::Tls::Cert.read_pem(spec.ca_cert_path)
      unless cert.spki_sha256_base64 == spec.spki_sha256
        raise Gori::Error.new("CA on disk differs from the running proxy's CA — restart capture")
      end
      der = cert.to_der
      certutil = nss_certutil
      profile = "#{legacy}-#{Digest::SHA256.hexdigest(der)}"
      if certutil && !Dir.exists?(profile) && File.file?(File.join(legacy, "cert9.db"))
        # -r returns all matching DER certificates concatenated. A mixed store cannot match.
        profile = legacy if firefox_nss(certutil, legacy) == der
      end
      Paths.ensure_dir(profile)
      DurableFile.write(File.join(profile, "user.js"), firefox_user_js(spec), perm: File::Permissions.new(0o600))
      warning = unless certutil && firefox_nss(certutil, profile, der)
        reason = certutil ? "CA import failed" : "NSS certutil missing"
        "#{reason}, HTTPS may show errors. Proxy → #{spec.dial_authority}. " \
        "Import the CA in about:preferences#privacy → View Certificates → Authorities → Import"
      end
      {firefox_args(profile), warning}
    end

    # Read the gori root or import exactly the bytes used to choose the profile.
    # A locked NSS database or a password prompt must not hang the picker indefinitely.
    private def self.firefox_nss(certutil : String, profile : String, der : Bytes? = nil) : Bytes?
      args = der ? ["-A", "-t", "C,,"] : ["-L", "-r"]
      args.concat ["-n", "gori Root CA", "-d", "sql:#{profile}"]
      output = IO::Memory.new
      input = der ? IO::Memory.new(der) : Process::Redirect::Close
      process = Process.new(certutil, args, input: input, output: output, error: Process::Redirect::Close)
      done = Channel(Process::Status).new(1)
      spawn { done.send(process.wait) rescue done.close }
      select
      when status = done.receive?
        output.to_slice if status.try(&.success?)
      when timeout(2.seconds)
        process.terminate(graceful: false) rescue nil
        nil
      end
    rescue File::Error | IO::Error
      nil
    end

    # Start the browser without it touching gori's terminal, and reap it on a
    # detached fiber so a closed browser never becomes a zombie or blocks the UI.
    #
    # Returns the browser once it is up, nil when a launcher handed off to an instance that
    # was already running, or the reason it isn't up. stderr is piped rather
    # than closed: closing it threw away the browser's own account of why it quit, which
    # is the one thing that could explain a failed launch to the operator (#700).
    private def self.spawn_detached(path : String, args : Array(String), grace : Time::Span) : (Running | String)?
      reader, writer = IO.pipe
      process =
        begin
          Process.new(path, args,
            input: Process::Redirect::Close,
            output: Process::Redirect::Close,
            error: writer)
        rescue ex
          # `resolve` only proves the file EXISTS, so a non-executable browser binary
          # raises here. The caller turns that into a toast and the operator can pick the
          # same broken entry again — leak both ends and that is 2 fds per attempt.
          reader.close rescue nil
          writer.close rescue nil
          raise ex
        end
      writer.close # our copy; the child holds the only remaining one, so EOF means it died
      tail = StderrTail.new
      eof = Channel(Nil).new
      spawn { drain_stderr(reader, tail, eof) }
      # WAIT on the child rather than sample `terminated?` after a fixed sleep. That
      # predicate is `!exists?`, which only flips once Crystal has reaped the child, and
      # under load that hand-off outlasts the grace window — a browser that died in 1ms
      # was reported "opened" again, on exactly the slow machines #700 came from (five of
      # five failure-path specs flipped green-to-wrong under 8 CPU spinners). Waiting is
      # exact, and it returns the moment a browser refuses instead of always burning the
      # full window in the key handler. On timeout the wait fiber stays on to reap it.
      exited = Channel(Process::Status).new(1)
      spawn { exited.send(process.wait) rescue exited.close }
      status = select
      when s = exited.receive?
        s # nil: the reaper could not wait on it, so it is not known to have exited
      when timeout(grace)
        nil
      end
      return Running.new(process, exited) if status.nil?
      # Exiting 0 inside the grace window is a LAUNCHER handing off, not a failure: the
      # `firefox` and packaged-Chrome entry points hand the URL to an already-running
      # instance and return. Only a non-zero exit is a browser that refused to start.
      return nil if status.success?
      # Wake on EOF rather than sleep a fixed settle: EOF means every writer is gone, so
      # `tail` holds everything the browser ever said. Bounded, because EOF may never come
      # — a Chromium zygote can outlive its parent still holding the write end.
      settled = select
      when eof.receive?
        true
      when timeout(STDERR_SETTLE)
        false
      end
      reason = failure_reason(tail.text, status)
      # Unblocks the drain fiber (its `read` raises) instead of stranding it and its fd.
      reader.close rescue nil
      # No EOF means something the browser left behind still holds its stderr, so we can
      # report what exited non-zero but not that nothing is running — a wrapper that
      # backgrounds the real browser and returns non-zero lands here too.
      settled ? "quit right after starting — #{reason}" : "may not have started — #{reason}"
    end

    # Read the child's stderr until it ends or the reader is closed under us. Draining is
    # not optional: stop reading and a chatty browser fills the pipe and blocks on its own
    # logging, so this runs for the browser's whole life on the success path.
    private def self.drain_stderr(reader : IO::FileDescriptor, tail : StderrTail, eof : Channel(Nil)) : Nil
      buf = Bytes.new(1024)
      while (n = reader.read(buf)) > 0
        tail << buf[0, n]
      end
    rescue
      # pipe torn down with the process, or closed by spawn_detached once it had enough
    ensure
      reader.close rescue nil
      eof.close # every writer is gone: `tail` is now the browser's complete account
    end

    # What the browser has written to stderr so far. Readable at any moment rather than
    # only at EOF: on the failure path EOF may never arrive, and what has been read by
    # then is the whole explanation the operator is ever going to get.
    private class StderrTail
      def initialize
        @buf = IO::Memory.new
        @mutex = Mutex.new
      end

      # Past the cap we keep reading and discard — a LIVE Chromium narrates crashpad
      # warnings for as long as it runs, and this buffer outlives the grace window.
      def <<(bytes : Bytes) : Nil
        @mutex.synchronize { @buf.write(bytes) if @buf.bytesize < STDERR_CAP }
      end

      def text : String
        @mutex.synchronize { @buf.to_s }
      end
    end

    # The toast for a browser that quit on the spot: its own first words if it left any,
    # and always how it died — which is what a bug report needs when stderr was silent.
    private def self.failure_reason(stderr : String, status : Process::Status) : String
      # `exit_code` RAISES on an abnormal exit, and this is exactly where those happen:
      # Chromium's sandbox refusal is a LOG(FATAL), i.e. an abort, so the browser dies on
      # a SIGNAL. Asking for its code there would trade the stderr line we came for
      # against a "browser launch failed: Abnormal exit has no exit code" toast (#700).
      how =
        if code = status.exit_code?
          "exit #{code}"
        elsif signal = status.exit_signal?
          "killed by #{signal}"
        else
          status.exit_reason.to_s
        end
      line = stderr.each_line.map { |l| toast_safe(l) }.find { |l| !l.empty? }
      line ? "#{line} (#{how})" : how
    end

    # Whole escape sequences, not just their ESC: dropping the ESC alone leaves a
    # colorized wrapper error reading "[31mred failure[0m" in the status row.
    private ANSI_SEQUENCE = /\e\[[0-9;?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|\e[@-Z\\-_]/

    # Browser stderr is arbitrary bytes headed for the TUI's status row: distro wrappers
    # colorize their errors, and a raw ESC written there corrupts the rest of the frame's
    # attributes. Drop invalid UTF-8 and control bytes, then cap it to a status-row length.
    private def self.toast_safe(line : String) : String
      # scrub first: gsub with a 1-byte needle over invalid UTF-8 corrupts the rest.
      cleaned = line.scrub("").gsub(ANSI_SEQUENCE, "").gsub { |c| c.control? ? "" : c }.strip
      cleaned.size > 160 ? "#{cleaned[0, 159]}…" : cleaned
    end

    # Resolve a candidate location to an existing executable path, or nil.
    private def self.resolve(loc : String) : String?
      if loc.starts_with?('%')
        path = loc.gsub(/%([^%]+)%/) { ENV[$1]? || return nil }
        File.exists?(path) ? path : nil
      elsif loc.starts_with?('/') || loc.starts_with?('~')
        path = loc.starts_with?('~') ? Path.home.join(loc[2..]).to_s : loc
        File.exists?(path) ? path : nil
      else
        Process.find_executable(loc)
      end
    end
  end
end
