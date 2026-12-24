require "./support/settings"
require "../src/gori/hotkeys"
require "file_utils"

private def reset_net
  Gori::Settings.project_bind_host = nil
  Gori::Settings.project_bind_port = nil
  Gori::Settings.project_upstream_proxy = nil
  Gori::Settings.project_upstream_destination = nil
  Gori::Settings.project_upstream_auth = nil
  Gori::Settings.project_upstream_auth_error = nil
  Gori::Settings.project_connect_timeout_secs = nil
  Gori::Settings.project_io_timeout_secs = nil
  Gori::Settings.project_capture_max_mib = nil
  Gori::Settings.bind_host = "127.0.0.1"
  Gori::Settings.bind_port = 8070
  Gori::Settings.upstream_proxy = ""
  Gori::Settings.connect_timeout_secs = Gori::Settings::DEFAULT_CONNECT_TIMEOUT_SECS
  Gori::Settings.io_timeout_secs = Gori::Settings::DEFAULT_IO_TIMEOUT_SECS
  Gori::Settings.capture_max_mib = Gori::Settings::DEFAULT_CAPTURE_MAX_MIB
end

private def with_recovery_path(&)
  dir = File.tempname("gori-settings-recovery")
  Dir.mkdir(dir)
  previous = Gori::Settings.path_override
  begin
    Gori::Settings.path_override = File.join(dir, "settings.json")
    yield Gori::Settings.path
  ensure
    Gori::Settings.path_override = previous
    Gori::Settings.load
    FileUtils.rm_rf(dir)
  end
end

private def with_net_store(&)
  path = File.tempname("gori-projnet", ".db")
  store = Gori::Store.open(path)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

# The same fixture the "refuses to write back a settings file it could only half read"
# example below uses: valid JSON that is not an object, so `apply_sections` raises at its
# first section and `load` latches the partial-read flag, which makes every later
# `Settings.save` return false without touching the disk.
private def with_refused_save(&)
  dir = File.tempname("gori-settings-refused")
  Dir.mkdir_p(dir)
  prev_home = ENV["GORI_HOME"]?
  prev_rules = Gori::Settings.rewriter_rules
  prev_next = Gori::Settings.rewriter_next_rule_id
  prev_theme = Gori::Settings.theme
  # Neither load below touches the `colormarker` section — the entry file is not an object, so
  # `load` returns early, and the exit file has no `colormarker` key, which deliberately KEEPS
  # the in-memory value (see `parse_colormarker_colors`). So the custom-colour registry survives
  # this helper unless it is captured here, and the examples that mutate it would otherwise hand
  # their leftovers to every later example in the run.
  prev_colors = Gori::Settings.colormarker_colors
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.warning_io = nil
    Gori::Settings.reset_load_warning_guard
    File.write(Gori::Settings.path, %([{"theme":"dracula"}]))
    Gori::Settings.load
    Gori::Settings.load_degraded?.should be_true
    Gori::Settings.save.should be_false
    yield
  ensure
    # Clear the latch BEFORE restoring the properties: this load resets them.
    File.write(Gori::Settings.path, %({"theme":"goridark"}))
    Gori::Settings.load
    Gori::Settings.rewriter_rules = prev_rules
    Gori::Settings.rewriter_next_rule_id = prev_next
    Gori::Settings.colormarker_colors = prev_colors
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    FileUtils.rm_rf(dir)
    # That clearing load also reset every other section to a factory default; put back the
    # two the partial-read example restores, so this helper cannot decide a later
    # example's result.
    Gori::Settings.theme = prev_theme
    Gori::Settings.bind_port = 8070
  end
end

private def seed_rewriter_rule : Gori::Settings::RewriterRule
  Gori::Settings::RewriterRule.new(7_i64, true, "seed", "request", "head",
    "X-Seed", "v", "set_header", "literal", "", "")
end

describe Gori::Settings do
  # Driven through `upstream_route` — the one decision point `Upstream.dial` actually calls —
  # rather than a scalar-only helper beside it. The scalar's parse is what is under test here;
  # the rule table and the project pin have their own coverage in spec/proxy/upstream_rules_spec.
  describe ".upstream_route (the legacy scalar as catch-all)" do
    it "is DIRECT when the scalar is unset/blank" do
      Gori::Settings.upstream_proxy = "  "
      Gori::Settings.upstream_route("example.com").direct?.should be_true
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "parses host:port" do
      Gori::Settings.upstream_proxy = "127.0.0.1:8080"
      route = Gori::Settings.upstream_route("example.com")
      {route.kind, route.host, route.port}.should eq({"http", "127.0.0.1", 8080})
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "strips an http:// scheme + trailing slash" do
      Gori::Settings.upstream_proxy = "http://proxy.local:3128/"
      route = Gori::Settings.upstream_route("example.com")
      {route.host, route.port}.should eq({"proxy.local", 3128})
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "defaults the port to 8080 when omitted" do
      Gori::Settings.upstream_proxy = "proxy.local"
      route = Gori::Settings.upstream_route("example.com")
      {route.host, route.port}.should eq({"proxy.local", 8080})
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "parses a bracketed IPv6 literal, with and without a port" do
      Gori::Settings.upstream_proxy = "[::1]"
      route = Gori::Settings.upstream_route("example.com")
      {route.host, route.port}.should eq({"::1", 8080})
      Gori::Settings.upstream_proxy = "[2001:db8::1]:3128"
      route = Gori::Settings.upstream_route("example.com")
      {route.host, route.port}.should eq({"2001:db8::1", 3128})
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "keeps the SOCKS5 local-DNS and SOCKS5H proxy-DNS kinds distinct" do
      Gori::Settings.upstream_proxy = "socks5://proxy.local"
      route = Gori::Settings.upstream_route("not-locally-resolvable.test")
      {route.kind, route.host, route.port}.should eq({"socks5", "proxy.local", 1080})

      Gori::Settings.upstream_proxy = "socks5h://[::1]:9050/"
      route = Gori::Settings.upstream_route("not-locally-resolvable.test")
      {route.kind, route.host, route.port}.should eq({"socks5h", "::1", 9050})
      route.remote_dns?.should be_true
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "projects and composes the split proxy fields without changing storage shape" do
      Gori::Settings.upstream_proxy_fields("proxy.local").should eq({"http", "proxy.local", "8080"})
      Gori::Settings.upstream_proxy_fields("socks5h://[::1]:9050").should eq({"socks5h", "::1", "9050"})
      Gori::Settings.upstream_proxy_fields("").should eq({"none", "", ""})
      Gori::Settings.upstream_proxy_fields("socks4://bad").should be_nil

      Gori::Settings.build_upstream_proxy("http", "proxy.local", "3128").should eq(
        {"http://proxy.local:3128", nil})
      Gori::Settings.build_upstream_proxy("socks5h", "2001:db8::1", "1080").should eq(
        {"socks5h://[2001:db8::1]:1080", nil})
      Gori::Settings.build_upstream_proxy("none", "ignored", "9999").should eq({"", nil})
      Gori::Settings.build_upstream_proxy("socks5", "", "1080")[1].to_s.should contain("host is required")
      Gori::Settings.build_upstream_proxy("http", "proxy.local", "0")[1].to_s.should contain("between 1 and 65535")
    end

    it "marks malformed non-blank proxy declarations invalid instead of direct" do
      ["socks4://proxy.test:1080", "socks5://user:pass@proxy.test", "socks5://proxy.test/path",
       "socks5://proxy.test:", "proxy.test:8O80"].each do |value|
        Gori::Settings.upstream_proxy = value
        route = Gori::Settings.upstream_route("example.com")
        route.invalid?.should be_true
        route.direct?.should be_false
        route.configuration_error.should_not be_nil
      end
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    # Both credential homes, because this same parse backs the PROJECT pin — a user who typed
    # URI credentials there was being sent to the one place that could not hold them.
    it "names both credential homes when a proxy URI carries them" do
      message = Gori::Settings.upstream_proxy_error("http://alice:secret@proxy.test:8080").to_s
      message.should contain("Project settings proxy auth")
      message.should contain("password_env")
    end

    # `http+tls://` is the TLS-to-proxy hop; `https://` is NOT, and never was. The pair is
    # asserted together because the whole risk in adding the first is quietly redefining the
    # second — an upgrade that did would fire a ClientHello at every plaintext CONNECT proxy an
    # operator has configured.
    it "routes http+tls:// over TLS and leaves https:// as the plaintext CONNECT proxy" do
      Gori::Settings.upstream_proxy = "http+tls://proxy.local:8443"
      route = Gori::Settings.upstream_route("example.com")
      {route.kind, route.host, route.port}.should eq({"http+tls", "proxy.local", 8443})
      route.tls?.should be_true
      route.socks5?.should be_false

      Gori::Settings.upstream_proxy = "https://proxy.local:3128"
      legacy = Gori::Settings.upstream_route("example.com")
      {legacy.kind, legacy.host, legacy.port}.should eq({"http", "proxy.local", 3128})
      legacy.tls?.should be_false
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    # 443, not 8080: a portless TLS proxy that fell back to the plaintext default would dial
    # the cleartext listener of the same appliance and fail in the handshake.
    it "defaults a portless http+tls:// proxy to 443" do
      Gori::Settings.upstream_proxy = "http+tls://proxy.local"
      Gori::Settings.upstream_route("example.com").port.should eq(443)
      Gori::Settings.upstream_default_port("http+tls").should eq(443)
      Gori::Settings.upstream_default_port("http").should eq(8080)
      Gori::Settings.upstream_default_port("socks5h").should eq(1080)
    ensure
      Gori::Settings.upstream_proxy = ""
    end

    it "names http+tls among the schemes it accepts when one is unsupported" do
      Gori::Settings.upstream_proxy_error("httpstls://proxy.test").to_s.should contain("http+tls")
    end

    it "projects and composes the http+tls fields like every other kind" do
      Gori::Settings.upstream_proxy_fields("http+tls://proxy.local").should eq(
        {"http+tls", "proxy.local", "443"})
      Gori::Settings.build_upstream_proxy("http+tls", "proxy.local", "8443").should eq(
        {"http+tls://proxy.local:8443", nil})
      Gori::Settings.build_upstream_proxy("http+tls", "2001:db8::1", "443").should eq(
        {"http+tls://[2001:db8::1]:443", nil})
    end

    # An ADVISORY, not an error: `https://` has a defined meaning and a settings.json full of
    # them has to keep dialing. Reported, never enforced.
    it "advises on the ambiguous legacy https:// spelling without refusing it" do
      advice = Gori::Settings.upstream_proxy_advisory("https://proxy.local:3128").to_s
      advice.should contain("PLAINTEXT")
      advice.should contain("http://")
      advice.should contain("http+tls://")
      Gori::Settings.upstream_proxy_error("https://proxy.local:3128").should be_nil

      Gori::Settings.upstream_proxy_advisory("http://proxy.local:3128").should be_nil
      Gori::Settings.upstream_proxy_advisory("http+tls://proxy.local:8443").should be_nil
      Gori::Settings.upstream_proxy_advisory("").should be_nil
    end
  end

  # The proxy leg's own TLS policy. Deliberately not reachable from `verify_upstream` /
  # --insecure-upstream, which are the ORIGIN's; these pin the surfaces that say so.
  describe "upstream proxy TLS policy" do
    it "defaults to verifying the proxy with no extra CA" do
      Gori::Settings.upstream_proxy_ca.should eq("")
      Gori::Settings.upstream_proxy_insecure?.should be_false
    end

    it "refuses a CA path that cannot be read, at save time" do
      Gori::Settings.upstream_proxy_ca_error("").should be_nil
      Gori::Settings.upstream_proxy_ca_error("/nonexistent/gori-spec/ca.pem").to_s
        .should contain("does not exist")
      Gori::Settings.upstream_proxy_ca_error(Dir.tempdir).to_s.should contain("not a regular file")
    end

    it "warns about the legacy spelling and about unverified proxy TLS, and refuses neither" do
      prev = {Gori::Settings.upstream_proxy, Gori::Settings.upstream_proxy_insecure?}
      begin
        Gori::Settings.upstream_proxy = "https://proxy.local:3128"
        Gori::Settings.upstream_proxy_warnings.join("\n").should contain("PLAINTEXT")

        Gori::Settings.upstream_proxy = "http+tls://proxy.local:8443"
        Gori::Settings.upstream_proxy_insecure = true
        joined = Gori::Settings.upstream_proxy_warnings.join("\n")
        joined.should contain("upstream_proxy_insecure is on")
        joined.should contain("Proxy-Authorization")

        # …and nothing to say once the proxy is verified again.
        Gori::Settings.upstream_proxy_insecure = false
        Gori::Settings.upstream_proxy_warnings.should be_empty
      ensure
        Gori::Settings.upstream_proxy, Gori::Settings.upstream_proxy_insecure = prev
      end
    end

    # The environment used to be the one route no surface named: `settings:network` rendered
    # "None", the banner said nothing, and a malformed value refused every dial with the same
    # silence (#1114). Named at startup, never with its credentials.
    it "names an environment proxy that is in effect, and one that fails every dial closed" do
      proxy_keys = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                    "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
      previous_env = proxy_keys.map { |key| {key, ENV[key]?} }
      previous_proxy = Gori::Settings.upstream_proxy
      previous_project_proxy = Gori::Settings.project_upstream_proxy
      previous_rules = Gori::Settings.upstream_rules
      begin
        proxy_keys.each { |key| ENV.delete(key) }
        Gori::Settings.upstream_proxy = ""
        Gori::Settings.project_upstream_proxy = nil
        Gori::Settings.upstream_rules = [] of Gori::Settings::UpstreamRule

        ENV["HTTPS_PROXY"] = "http://alice:super-secret@corp.example:3128"
        joined = Gori::Settings.upstream_proxy_warnings.join("\n")
        joined.should contain("$HTTPS_PROXY")
        joined.should contain("http proxy corp.example:3128")
        joined.should contain("https origins")
        joined.should_not contain("super-secret")
        joined.should_not contain("alice")

        ENV["HTTP_PROXY"] = "http://not a proxy:::"
        joined = Gori::Settings.upstream_proxy_warnings.join("\n")
        joined.should contain("$HTTP_PROXY")
        joined.should contain("fails closed")
        joined.should contain("http origin") # HTTPS_PROXY still covers https

        # An explicit gori upstream shadows the variables, so there is nothing to announce.
        Gori::Settings.upstream_proxy = "http://gori-proxy.test:8080"
        Gori::Settings.upstream_proxy_warnings.join("\n").should_not contain("_PROXY")
      ensure
        previous_env.each do |key, value|
          value ? (ENV[key] = value) : ENV.delete(key)
        end
        Gori::Settings.upstream_proxy = previous_proxy
        Gori::Settings.project_upstream_proxy = previous_project_proxy
        Gori::Settings.upstream_rules = previous_rules
      end
    end

    it "warns when an environment-selected TLS proxy is not verified" do
      proxy_keys = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                    "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
      previous_env = proxy_keys.map { |key| {key, ENV[key]?} }
      previous_proxy = Gori::Settings.upstream_proxy
      previous_insecure = Gori::Settings.upstream_proxy_insecure?
      previous_project_proxy = Gori::Settings.project_upstream_proxy
      previous_rules = Gori::Settings.upstream_rules
      begin
        proxy_keys.each { |key| ENV.delete(key) }
        ENV["HTTPS_PROXY"] = "https://env-proxy.test:8443"
        Gori::Settings.upstream_proxy = ""
        Gori::Settings.project_upstream_proxy = nil
        # `tls_proxy_configured?` answers from the rule table before it reaches the environment
        # arm this example exercises — a leftover `http+tls` rule satisfied it vacuously.
        Gori::Settings.upstream_rules = [] of Gori::Settings::UpstreamRule
        Gori::Settings.upstream_proxy_insecure = true

        Gori::Settings.upstream_proxy_warnings.join("\n").should contain("upstream_proxy_insecure is on")
      ensure
        previous_env.each do |key, value|
          value ? (ENV[key] = value) : ENV.delete(key)
        end
        Gori::Settings.upstream_proxy = previous_proxy
        Gori::Settings.upstream_proxy_insecure = previous_insecure
        Gori::Settings.project_upstream_proxy = previous_project_proxy
        Gori::Settings.upstream_rules = previous_rules
      end
    end

    it "round-trips both keys through settings.json" do
      dir = File.tempname("gori-settings-proxy-tls")
      Dir.mkdir_p(dir)
      prev_home = ENV["GORI_HOME"]?
      begin
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path,
          %({"network":{"upstream_proxy_ca":"/tmp/ca.pem","upstream_proxy_insecure":true}}))
        Gori::Settings.load
        Gori::Settings.upstream_proxy_ca.should eq("/tmp/ca.pem")
        Gori::Settings.upstream_proxy_insecure?.should be_true

        Gori::Settings.save
        written = JSON.parse(File.read(Gori::Settings.path))["network"]
        written["upstream_proxy_ca"].as_s.should eq("/tmp/ca.pem")
        written["upstream_proxy_insecure"].as_bool.should be_true
      ensure
        prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.upstream_proxy_ca = ""
        Gori::Settings.upstream_proxy_insecure = false
      end
    end
  end

  it "retains a malformed persisted upstream-rule host as a fail-closed load error" do
    dir = File.tempname("gori-settings-upstream-host")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path,
        %({"upstream_rules":[{"host":"[","kind":"http","addr":"proxy.test:8080"}]}))
      Gori::Settings.load

      route = Gori::Settings.upstream_route("origin.test")
      route.invalid?.should be_true
      route.direct?.should be_false
      route.configuration_error.to_s.should contain("invalid upstream rule host pattern")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.upstream_rules = [] of Gori::Settings::UpstreamRule
      Gori::Settings.upstream_proxy = ""
    end
  end

  # The load error is retained OUTSIDE the scalar, so the editor that corrects the value has to
  # retire it too: settings:network assigns and SAVES, it never reloads. A setter that only
  # wrote the string left every dial failing closed on the old complaint until restart.
  it "retires a retained upstream_proxy load error when the scalar is reassigned" do
    dir = File.tempname("gori-settings-upstream-scalar")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path, %({"network":{"upstream_proxy":8080}}))
      Gori::Settings.load

      route = Gori::Settings.upstream_route("origin.test")
      route.invalid?.should be_true
      route.configuration_error.to_s.should contain("must be a string")

      Gori::Settings.upstream_proxy = "http://proxy.test:8080"
      fixed = Gori::Settings.upstream_route("origin.test")
      fixed.invalid?.should be_false
      {fixed.kind, fixed.host, fixed.port}.should eq({"http", "proxy.test", 8080})
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.upstream_proxy = ""
    end
  end

  # Memory holds a blank for a non-string declaration, and a save that wrote that blank turned
  # the refusal into DIRECT at the next start — after any unrelated network edit.
  it "writes a non-string upstream_proxy back verbatim until it is reassigned" do
    dir = File.tempname("gori-settings-upstream-keep")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev_port = Gori::Settings.bind_port
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path, %({"network":{"upstream_proxy":8080}}))
      Gori::Settings.load
      Gori::Settings.bind_port = 9191
      Gori::Settings.save.should be_true
      JSON.parse(File.read(Gori::Settings.path))["network"]["upstream_proxy"].should eq(JSON::Any.new(8080_i64))

      Gori::Settings.load
      Gori::Settings.upstream_route("origin.test").invalid?.should be_true
      Gori::Settings.upstream_proxy = "http://proxy.test:8080"
      Gori::Settings.save.should be_true
      JSON.parse(File.read(Gori::Settings.path))["network"]["upstream_proxy"].should eq("http://proxy.test:8080")
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.upstream_proxy = ""
      Gori::Settings.bind_port = prev_port
    end
  end

  # The passthrough list is the one network value that is not a scalar, so its JSON round trip
  # (and the pattern RECOMPILE that load has to trigger) is worth pinning separately: a list
  # that reloads as strings but never recompiles would read back correctly and match nothing.
  it "persists and reloads the TLS passthrough list, recompiling its patterns" do
    dir = File.tempname("gori-settings-passthrough")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.tls_passthrough
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.tls_passthrough = ["updates.acme.test", "*.push.acme.test"]
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("tls_passthrough"))

      Gori::Settings.tls_passthrough = [] of String
      Gori::Settings.tls_passthrough?("updates.acme.test").should be_false
      Gori::Settings.load
      Gori::Settings.tls_passthrough.should eq(["updates.acme.test", "*.push.acme.test"])
      # Matching works after a reload, not just the array contents.
      Gori::Settings.tls_passthrough?("api.updates.acme.test").should be_true
      Gori::Settings.tls_passthrough?("a.push.acme.test").should be_true
      Gori::Settings.tls_passthrough?("acme.test").should be_false
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.tls_passthrough = prev
    end
  end

  # Tolerant parsing, matching every other section: junk is dropped, not fatal.
  it "drops non-string and blank passthrough entries rather than failing the load" do
    dir = File.tempname("gori-settings-passthrough-junk")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.tls_passthrough
    begin
      ENV["GORI_HOME"] = dir
      File.write(File.join(dir, "settings.json"),
        %({"network":{"tls_passthrough":["  acme.test  ", "", 42, null, "  "]}}))
      Gori::Settings.load
      Gori::Settings.tls_passthrough.should eq(["acme.test"]) # trimmed, junk dropped
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.tls_passthrough = prev
    end
  end

  it "persists and reloads the update-check settings as JSON" do
    dir = File.tempname("gori-settings-update")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.update_check_enabled = false
      Gori::Settings.update_notified_version = "0.2.0"
      Gori::Settings.update_latest_seen = "0.2.0"
      Gori::Settings.update_checked_at = 1_700_000_000_i64
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("update"))

      Gori::Settings.update_check_enabled = true
      Gori::Settings.update_notified_version = ""
      Gori::Settings.update_latest_seen = ""
      Gori::Settings.update_checked_at = 0_i64
      Gori::Settings.load
      Gori::Settings.update_check_enabled?.should be_false # a stored false survives the reload
      Gori::Settings.update_notified_version.should eq("0.2.0")
      Gori::Settings.update_latest_seen.should eq("0.2.0")
      Gori::Settings.update_checked_at.should eq(1_700_000_000_i64)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.update_check_enabled = true
      Gori::Settings.update_notified_version = ""
      Gori::Settings.update_latest_seen = ""
      Gori::Settings.update_checked_at = 0_i64
    end
  end

  it "omits the update section from a default install" do
    dir = File.tempname("gori-settings-update-default")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.update_check_enabled = true
      Gori::Settings.update_notified_version = ""
      Gori::Settings.update_latest_seen = ""
      Gori::Settings.update_checked_at = 0_i64
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should_not contain(%("update"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  it "persists and reloads env settings as JSON" do
    dir = File.tempname("gori-settings-env")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.env_prefix = "%"
      Gori::Settings.env_vars = [{"HOST", "h.test"}, {"TOKEN", "t"}]
      Gori::Settings.save.should be_true

      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [] of {String, String}
      Gori::Settings.load
      Gori::Settings.env_prefix.should eq("%")
      Gori::Settings.env_vars.should eq([{"HOST", "h.test"}, {"TOKEN", "t"}])
      # The prefix is the SIGIL in both grammars and is orthogonal to `env.syntax`: this file
      # names no syntax, so the grammar is bare (the absence rule) and the round trip is
      # unchanged by the namespaces existing.
      Gori::Settings.env_syntax.should eq(Gori::Env::Syntax::Bare)
      Gori::Env.spell("HOST", Gori::Env::Namespace::Env).should eq("%HOST")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [] of {String, String}
    end
  end

  it "persists and reloads the network settings as JSON" do
    dir = File.tempname("gori-settings")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.bind_host = "0.0.0.0"
      Gori::Settings.bind_port = 9999
      Gori::Settings.upstream_proxy = "up:1234"
      Gori::Settings.serve_landing = false
      Gori::Settings.strip_alt_svc = true
      Gori::Settings.strip_extended_connect = true
      Gori::Settings.strip_available_dictionary = true
      Gori::Settings.save.should be_true

      Gori::Settings.bind_host = "x"
      Gori::Settings.bind_port = 1
      Gori::Settings.upstream_proxy = ""
      Gori::Settings.serve_landing = true
      Gori::Settings.strip_alt_svc = false
      Gori::Settings.strip_extended_connect = false
      Gori::Settings.strip_available_dictionary = false
      Gori::Settings.load
      Gori::Settings.bind_host.should eq("0.0.0.0")
      Gori::Settings.bind_port.should eq(9999)
      Gori::Settings.upstream_proxy.should eq("up:1234")
      Gori::Settings.serve_landing?.should be_false # a stored false survives the reload
      # …and the mirror case for a default-false bool: the stored TRUE survives, which is the
      # only thing load_bool can get wrong on it (an absent/misread key falls back to the
      # in-memory value, so a clobber-then-load is what tells the two apart).
      Gori::Settings.strip_alt_svc?.should be_true
      Gori::Settings.strip_extended_connect?.should be_true
      Gori::Settings.strip_available_dictionary?.should be_true
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.bind_host = "127.0.0.1"
      Gori::Settings.bind_port = 8070
      Gori::Settings.upstream_proxy = ""
      Gori::Settings.serve_landing = true
      Gori::Settings.strip_alt_svc = false
      Gori::Settings.strip_extended_connect = false
      Gori::Settings.strip_available_dictionary = false
    end
  end

  it "persists and reloads the active-scan notification mode" do
    dir = File.tempname("gori-settings-probe")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.save_probe_active_notify("off")
      File.read(Gori::Settings.path).should contain(%("active_notify"))

      Gori::Settings.probe_active_notify = "when-found"
      Gori::Settings.load
      Gori::Settings.probe_active_notify.should eq("off")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.probe_active_notify = "when-found"
    end
  end

  it "round-trips the number of hosts probed at once and holds it to 1..16" do
    dir = File.tempname("gori-settings-probehosts")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.probe_concurrency = 7
      Gori::Settings.save.should be_true
      Gori::Settings.probe_concurrency = 1
      Gori::Settings.load
      Gori::Settings.probe_concurrency.should eq(7)

      { {0, 1}, {99, 16}, {-3, 1} }.each do |written, read|
        File.write(Gori::Settings.path, %({"probe":{"concurrency":#{written}}}))
        Gori::Settings.load
        Gori::Settings.probe_concurrency.should eq(read)
      end
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.probe_concurrency = Gori::Settings::DEFAULT_PROBE_CONCURRENCY
    end
  end

  # settings:mouse "Drag release". The mode is clamped on the way IN and on the way OUT, the
  # stance every other enumerated setting takes: a hand-edited settings.json holding an unknown
  # word must not reach the drag path, and must not leave the settings row's ←/→ cycle looking
  # for a value that is not in its choice list.
  it "round-trips the mouse drag mode and clamps an unknown one to the default" do
    dir = File.tempname("gori-settings-mousedrag")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_drag = Gori::Settings.mouse_drag
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.mouse_drag = "copy"
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("mouse_drag": "copy"))

      Gori::Settings.mouse_drag = "select"
      Gori::Settings.load
      Gori::Settings.mouse_drag.should eq("copy")
      Gori::Settings.mouse_drag_copy?.should be_true

      File.write(Gori::Settings.path, %({"mouse_drag": "yank-everything"}))
      Gori::Settings.load
      Gori::Settings.mouse_drag.should eq(Gori::Settings::DEFAULT_MOUSE_DRAG)
      Gori::Settings.mouse_drag_copy?.should be_false
      # …and a value that got past the parser some other way is still clamped on read.
      Gori::Settings.mouse_drag = "yank-everything"
      Gori::Settings.mouse_drag_copy?.should be_false
      Gori::Settings.normalize_mouse_drag(Gori::Settings.mouse_drag).should eq("select")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.mouse_drag = prev_drag
    end
  end

  it "persists and reloads layout prefs; omits the layout section at factory defaults" do
    dir = File.tempname("gori-settings-layout")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_layout = {Gori::Settings.history_preview, Gori::Settings.history_list_order, Gori::Settings.sitemap_expand_depth}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.history_preview = true
      Gori::Settings.history_list_order = "oldest"
      Gori::Settings.sitemap_expand_depth = 2
      Gori::Settings.save.should be_true
      raw = File.read(Gori::Settings.path)
      raw.should contain(%("layout"))
      raw.should contain(%("history_preview": true))
      raw.should contain(%("history_list_order": "oldest"))

      Gori::Settings.history_preview = false
      Gori::Settings.history_list_order = "newest"
      Gori::Settings.sitemap_expand_depth = -1
      Gori::Settings.load
      Gori::Settings.history_preview.should be_true
      Gori::Settings.history_list_order.should eq("oldest")
      Gori::Settings.sitemap_expand_depth.should eq(2)

      # Back to defaults → section omitted
      Gori::Settings.history_preview = Gori::Settings::DEFAULT_HISTORY_PREVIEW
      Gori::Settings.history_list_order = Gori::Settings::DEFAULT_HISTORY_LIST_ORDER
      Gori::Settings.sitemap_expand_depth = Gori::Settings::DEFAULT_SITEMAP_EXPAND_DEPTH
      Gori::Settings.save
      File.read(Gori::Settings.path).should_not contain(%("layout"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.history_preview, Gori::Settings.history_list_order, Gori::Settings.sitemap_expand_depth = prev_layout
    end
  end

  it "persists and reloads the network dial timeouts + capture cap; exposes the byte/span helpers" do
    dir = File.tempname("gori-settings-net-dial")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_net = {Gori::Settings.connect_timeout_secs, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.connect_timeout_secs = 5
      Gori::Settings.io_timeout_secs = 7
      Gori::Settings.capture_max_mib = 9
      Gori::Settings.save.should be_true

      Gori::Settings.connect_timeout_secs = 1
      Gori::Settings.io_timeout_secs = 1
      Gori::Settings.capture_max_mib = 1
      Gori::Settings.load
      Gori::Settings.connect_timeout_secs.should eq(5)
      Gori::Settings.io_timeout_secs.should eq(7)
      Gori::Settings.capture_max_mib.should eq(9)
      # byte/span helpers derive from the stored ints
      Gori::Settings.capture_max.should eq(9 * 1024 * 1024)
      Gori::Settings.connect_timeout.should eq(5.seconds)
      Gori::Settings.io_timeout.should eq(7.seconds)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.connect_timeout_secs, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib = prev_net
    end
  end

  it "persists and reloads display prefs; omits the display section at factory defaults" do
    dir = File.tempname("gori-settings-display")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_display = {Gori::Settings.default_detail_pane, Gori::Settings.history_time_format,
                    Gori::Settings.show_gutter, Gori::Settings.wrap_lines?,
                    Gori::Settings.preview_body_kib, Gori::Settings.terminal_title, Gori::Settings.picker_wallpaper}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.default_detail_pane = "response"
      Gori::Settings.history_time_format = "relative"
      Gori::Settings.show_gutter = false
      Gori::Settings.wrap_lines = false
      Gori::Settings.preview_body_kib = 128
      Gori::Settings.terminal_title = "off"
      Gori::Settings.picker_wallpaper = "gold"
      Gori::Settings.save.should be_true
      raw = File.read(Gori::Settings.path)
      raw.should contain(%("display"))
      raw.should contain(%("detail_pane": "response"))
      raw.should contain(%("wrap_lines": false))
      raw.should contain(%("terminal_title": "off"))

      Gori::Settings.default_detail_pane = "request"
      Gori::Settings.history_time_format = "absolute"
      Gori::Settings.show_gutter = true
      Gori::Settings.wrap_lines = true
      Gori::Settings.preview_body_kib = 64
      Gori::Settings.terminal_title = "project"
      Gori::Settings.picker_wallpaper = "stars"
      Gori::Settings.load
      Gori::Settings.default_detail_pane.should eq("response")
      Gori::Settings.history_time_format.should eq("relative")
      Gori::Settings.show_gutter.should be_false # a stored false survives the reload
      Gori::Settings.wrap_lines?.should be_false # …and so does the wrap toggle's
      Gori::Settings.preview_body_kib.should eq(128)
      Gori::Settings.preview_body_cap.should eq(128 * 1024) # byte helper derives from the KiB int
      Gori::Settings.terminal_title.should eq("off")
      Gori::Settings.picker_wallpaper.should eq("gold")

      # An unknown mode (hand-edited config) falls back to the default rather than
      # leaving the Runner with a value it has no branch for.
      File.write(Gori::Settings.path, %({"display":{"terminal_title":"bogus","picker_wallpaper":"bogus"}}))
      Gori::Settings.load
      Gori::Settings.terminal_title.should eq(Gori::Settings::DEFAULT_TERMINAL_TITLE)
      Gori::Settings.picker_wallpaper.should eq("stars")

      # Back to defaults → section omitted
      Gori::Settings.default_detail_pane = Gori::Settings::DEFAULT_DETAIL_PANE
      Gori::Settings.history_time_format = Gori::Settings::DEFAULT_HISTORY_TIME_FORMAT
      Gori::Settings.show_gutter = Gori::Settings::DEFAULT_SHOW_GUTTER
      Gori::Settings.wrap_lines = Gori::Settings::DEFAULT_WRAP_LINES
      Gori::Settings.preview_body_kib = Gori::Settings::DEFAULT_PREVIEW_BODY_KIB
      Gori::Settings.terminal_title = Gori::Settings::DEFAULT_TERMINAL_TITLE
      Gori::Settings.save
      File.read(Gori::Settings.path).should_not contain(%("display"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.default_detail_pane, Gori::Settings.history_time_format, Gori::Settings.show_gutter, Gori::Settings.wrap_lines, Gori::Settings.preview_body_kib, Gori::Settings.terminal_title, Gori::Settings.picker_wallpaper = prev_display
    end
  end

  it "persists and reloads notification prefs; omits the section at factory defaults (false survives)" do
    dir = File.tempname("gori-settings-notif")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_notif = {Gori::Settings.notify_bell?, Gori::Settings.notify_toast?, Gori::Settings.notify_retention}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.notify_bell = true
      Gori::Settings.notify_toast = false
      Gori::Settings.notify_retention = 25
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("notifications"))

      Gori::Settings.notify_bell = false
      Gori::Settings.notify_toast = true
      Gori::Settings.notify_retention = 100
      Gori::Settings.load
      Gori::Settings.notify_bell?.should be_true
      Gori::Settings.notify_toast?.should be_false # a stored false survives the reload
      Gori::Settings.notify_retention.should eq(25)

      # Back to defaults → section omitted
      Gori::Settings.notify_bell = Gori::Settings::DEFAULT_NOTIFY_BELL
      Gori::Settings.notify_toast = Gori::Settings::DEFAULT_NOTIFY_TOAST
      Gori::Settings.notify_retention = Gori::Settings::DEFAULT_NOTIFY_RETENTION
      Gori::Settings.save
      File.read(Gori::Settings.path).should_not contain(%("notifications"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.notify_bell, Gori::Settings.notify_toast, Gori::Settings.notify_retention = prev_notif
    end
  end

  # Miss Ring SHIPS ON, so "off" is the answer that has to reach disk — under the old default
  # it was written by OMITTING the section, which is exactly why flipping the default reaches
  # an install that had already declined her (a deliberate one-off; see CHANGELOG). Both
  # directions are pinned here: an explicit off survives a reload, and a file that says
  # nothing about her does not take her away.
  it "persists and reloads companion prefs; ships her on, so \"off\" is what reaches the file" do
    Gori::Settings::DEFAULT_COMPANION.should be_true

    dir = File.tempname("gori-settings-companion")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_companion = {Gori::Settings.companion?, Gori::Settings.companion_placement,
                      Gori::Settings.companion_motion, Gori::Settings.companion_notices?,
                      Gori::Settings.companion_replies}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.companion = true
      Gori::Settings.companion_replies = "timed"
      Gori::Settings.companion_placement = "bar"
      Gori::Settings.companion_motion = "calm"
      Gori::Settings.companion_notices = false
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("companion"))

      Gori::Settings.companion = false
      Gori::Settings.companion_placement = "body"
      Gori::Settings.companion_motion = "lively"
      Gori::Settings.companion_notices = true
      Gori::Settings.companion_replies = "hold"
      Gori::Settings.load
      Gori::Settings.companion?.should be_true
      Gori::Settings.companion_replies.should eq("timed")
      Gori::Settings.companion_placement.should eq("bar")
      Gori::Settings.companion_motion.should eq("calm")
      Gori::Settings.companion_notices?.should be_false # a stored false survives the reload

      # A hand-edited motion outside the known set falls back to the default.
      File.write(Gori::Settings.path, %({"companion":{"enabled":true,"motion":"bogus"}}))
      Gori::Settings.load
      Gori::Settings.companion_motion.should eq(Gori::Settings::DEFAULT_COMPANION_MOTION)

      # A hand-edited placement outside the known set falls back too.
      File.write(Gori::Settings.path, %({"companion":{"enabled":true,"placement":"corner"}}))
      Gori::Settings.load
      Gori::Settings.companion_placement.should eq(Gori::Settings::DEFAULT_COMPANION_PLACEMENT)

      # ...and so does a hand-edited replies mode.
      File.write(Gori::Settings.path, %({"companion":{"enabled":true,"replies":"forever"}}))
      Gori::Settings.load
      Gori::Settings.companion_replies.should eq(Gori::Settings::DEFAULT_COMPANION_REPLIES)

      # An explicit OFF differs from the factory default now, so it is written out and read
      # back — the answer someone gives once has to survive every later upgrade.
      Gori::Settings.companion = false
      Gori::Settings.companion_placement = Gori::Settings::DEFAULT_COMPANION_PLACEMENT
      Gori::Settings.companion_motion = Gori::Settings::DEFAULT_COMPANION_MOTION
      Gori::Settings.companion_notices = Gori::Settings::DEFAULT_COMPANION_NOTICES
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("companion"))
      Gori::Settings.companion = true # what the next process would start at
      Gori::Settings.load
      Gori::Settings.companion?.should be_false

      # ...and a file that says NOTHING about her leaves her where a fresh process starts,
      # which is on. `load` is tolerant of an absent section rather than resetting it, so the
      # assignment below is the fresh-process value, not a shortcut around the assertion.
      File.write(Gori::Settings.path, %({})) # a whole file that names no section at all
      Gori::Settings.companion = Gori::Settings::DEFAULT_COMPANION
      Gori::Settings.load
      Gori::Settings.companion?.should be_true

      # Back to defaults → section omitted, so a default install's file stays quiet
      Gori::Settings.companion = Gori::Settings::DEFAULT_COMPANION
      Gori::Settings.companion_placement = Gori::Settings::DEFAULT_COMPANION_PLACEMENT
      Gori::Settings.companion_motion = Gori::Settings::DEFAULT_COMPANION_MOTION
      Gori::Settings.companion_notices = Gori::Settings::DEFAULT_COMPANION_NOTICES
      Gori::Settings.companion_replies = Gori::Settings::DEFAULT_COMPANION_REPLIES
      Gori::Settings.save
      File.read(Gori::Settings.path).should_not contain(%("companion"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.companion, Gori::Settings.companion_placement = prev_companion[0], prev_companion[1]
      Gori::Settings.companion_motion, Gori::Settings.companion_notices = prev_companion[2], prev_companion[3]
      Gori::Settings.companion_replies = prev_companion[4]
    end
  end

  # Pre-v0.3 upgrade shims are gone: the `pet` section, `decoder.sessions` and `rewriter.presets`
  # are no longer read or migrated, but a file still carrying them must load, keep every other
  # section, and save without crashing.
  it "tolerates retired pet / decoder.sessions / rewriter.presets keys" do
    dir = File.tempname("gori-settings-retired-keys")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.decoder_chains = [] of {String, String}
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      File.write(Gori::Settings.path, %({"theme":"goridark","pet":{"enabled":true},) +
                                      %("decoder":{"sessions":[{"input":"tok","chain":"base64"}],"chains":[{"name":"h","spec":"md5"}]},) +
                                      %("rewriter":{"presets":[{"name":"strip csp","pattern":"x"}]}}))
      Gori::Settings.load
      Gori::Settings.theme.should eq("goridark")
      Gori::Settings.decoder_chains.should eq([{"h", "md5"}])
      Gori::Settings.rewriter_rules.should be_empty
      Gori::Settings.save.should be_true
      saved = File.read(Gori::Settings.path)
      saved.should contain("goridark")
      saved.should contain("md5")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.decoder_chains = [] of {String, String}
    end
  end

  it "rewrites a retired verb id in stored hotkey bindings" do
    dir = File.tempname("gori-settings-verb-rename")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_overrides = Gori::Settings.keymap_overrides.dup
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path,
        %({"hotkeys":{"os":"auto","bindings":{"pet.toggle":["shift-r"],"settings.pet":["shift-g"],"settings.layout":["shift-l"]}}}))
      Gori::Settings.load
      Gori::Settings.keymap_overrides["companion.toggle"]?.should eq(["shift-r"])
      Gori::Settings.keymap_overrides["settings.companion"]?.should eq(["shift-g"])
      Gori::Settings.keymap_overrides["settings.display"]?.should eq(["shift-l"]) # Layout merged into Display
      Gori::Settings.keymap_overrides.has_key?("pet.toggle").should be_false

      # A file carrying both keeps the current id's binding, not the legacy one.
      File.write(Gori::Settings.path,
        %({"hotkeys":{"os":"auto","bindings":{"pet.toggle":["shift-r"],"companion.toggle":["shift-y"]}}}))
      Gori::Settings.load
      Gori::Settings.keymap_overrides["companion.toggle"]?.should eq(["shift-y"])
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.keymap_overrides = prev_overrides
    end
  end

  it "persists and reloads general prefs; omits the section at factory defaults (false survives)" do
    dir = File.tempname("gori-settings-general")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_gen = {Gori::Settings.clipboard_osc52?, Gori::Settings.confirm_quit?}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.clipboard_osc52 = false
      Gori::Settings.confirm_quit = true
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("general"))

      Gori::Settings.clipboard_osc52 = true
      Gori::Settings.confirm_quit = false
      Gori::Settings.load
      Gori::Settings.clipboard_osc52?.should be_false # a stored false survives the reload
      Gori::Settings.confirm_quit?.should be_true

      # Back to defaults → section omitted
      Gori::Settings.clipboard_osc52 = Gori::Settings::DEFAULT_CLIPBOARD_OSC52
      Gori::Settings.confirm_quit = Gori::Settings::DEFAULT_CONFIRM_QUIT
      Gori::Settings.save
      File.read(Gori::Settings.path).should_not contain(%("general"))
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.clipboard_osc52, Gori::Settings.confirm_quit = prev_gen
    end
  end

  it "normalizes invalid sitemap expand depths to the default" do
    Gori::Settings.normalize_sitemap_depth(-1).should eq(-1)
    Gori::Settings.normalize_sitemap_depth(0).should eq(0)
    Gori::Settings.normalize_sitemap_depth(3).should eq(3)
    Gori::Settings.normalize_sitemap_depth(99).should eq(Gori::Settings::DEFAULT_SITEMAP_EXPAND_DEPTH)
  end

  it "merges a concurrent writer's unrelated change instead of clobbering it" do
    dir = File.tempname("gori-settings-merge")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    begin
      ENV["GORI_HOME"] = dir
      # Baseline file, then load it → establishes the 3-way-merge base.
      Gori::Settings.theme = "goriday"
      Gori::Settings.bind_port = 8070
      Gori::Settings.save
      Gori::Settings.load

      # A concurrent writer (another instance / hand-edit) changes an UNRELATED field
      # directly on disk, without touching this process's in-memory state.
      disk = JSON.parse(File.read(Gori::Settings.path)).as_h
      net = disk["network"].as_h
      net["bind_port"] = JSON::Any.new(4321_i64)
      disk["network"] = JSON::Any.new(net)
      File.write(Gori::Settings.path, disk.to_json)

      # This process changes a DIFFERENT field and saves.
      Gori::Settings.theme = "monokai"
      Gori::Settings.save

      Gori::Settings.load
      Gori::Settings.theme.should eq("monokai")    # my change won
      Gori::Settings.bind_port.should eq(4321_i32) # concurrent writer's change preserved (was clobbered to 8070)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  describe "independent preference edits in two windows" do
    it "keeps peer display and notification choices when both sections started at factory defaults" do
      previous = {Gori::Settings.wrap_lines?, Gori::Settings.notify_bell?}
      with_recovery_path do |path|
        Gori::Settings.wrap_lines = true
        Gori::Settings.notify_bell = false
        File.write(path, %({"env":{"syntax":"bare"}}))
        Gori::Settings.load
        File.write(path, %({"display":{"terminal_title":"off","future_field":"kept"},"notifications":{"toast":false}}))
        Gori::Settings.wrap_lines = false
        Gori::Settings.notify_bell = true
        Gori::Settings.save.should be_true
        written = JSON.parse(File.read(path))
        written["display"]["terminal_title"].as_s.should eq("off")
        written["display"]["future_field"].as_s.should eq("kept")
        written["display"]["wrap_lines"].as_bool.should be_false
        written["notifications"]["toast"].as_bool.should be_false
        written["notifications"]["bell"].as_bool.should be_true
      end
    ensure
      previous.try { |p| Gori::Settings.wrap_lines, Gori::Settings.notify_bell = p }
    end

    it "resets the last local preference without deleting a peer's new field" do
      previous = Gori::Settings.wrap_lines?
      with_recovery_path do |path|
        File.write(path, %({"display":{"wrap_lines":false}}))
        Gori::Settings.load
        File.write(path, %({"display":{"wrap_lines":false,"terminal_title":"off"}}))
        Gori::Settings.wrap_lines = true
        Gori::Settings.save.should be_true
        written = JSON.parse(File.read(path))["display"]
        written["terminal_title"].as_s.should eq("off")
        written["wrap_lines"]?.try(&.as_bool).should_not be_false
      end
    ensure
      Gori::Settings.wrap_lines = previous unless previous.nil?
    end

    it "preserves a normalized field through a sibling edit and drops its original spelling when the panel is reset" do
      previous = {Gori::Settings.wrap_lines?, Gori::Settings.terminal_title}
      with_recovery_path do |path|
        File.write(path, %({"display":{"wrap_lines":true,"terminal_title":"unknown-mode"}}))
        Gori::Settings.load
        Gori::Settings.wrap_lines = false
        Gori::Settings.save.should be_true
        JSON.parse(File.read(path))["display"]["terminal_title"].as_s.should eq("unknown-mode")
        Gori::Settings.wrap_lines = true
        Gori::Settings.save.should be_true
        JSON.parse(File.read(path)).as_h.has_key?("display").should be_false
      end
    ensure
      previous.try { |p| Gori::Settings.wrap_lines, Gori::Settings.terminal_title = p }
    end

    it "waits for another writer to publish before reading the file to merge" do
      previous = Gori::Settings.wrap_lines?
      with_recovery_path do |path|
        File.write(path, %({"display":{"wrap_lines":true}}))
        Gori::Settings.load
        Gori::Settings.wrap_lines = false
        done = Channel(Bool).new(1)
        File.open("#{path}.write.lock", "a") do |peer|
          peer.flock_exclusive
          spawn { done.send(Gori::Settings.save) }
          Fiber.yield
          File.write(path, %({"update":{"check_enabled":false}}))
        end
        done.receive.should be_true
        written = JSON.parse(File.read(path))
        written["display"]["wrap_lines"].as_bool.should be_false
        written["update"]["check_enabled"].as_bool.should be_false
      end
    ensure
      Gori::Settings.wrap_lines = previous unless previous.nil?
    end

    it "refuses a save while a peer holds the config lock and can retry after it closes" do
      previous = Gori::Settings.wrap_lines?
      with_recovery_path do |path|
        original = %({"display":{"wrap_lines":true}})
        File.write(path, original)
        Gori::Settings.load
        Gori::Settings.wrap_lines = false
        File.open("#{path}.write.lock", "a") do |peer|
          peer.flock_exclusive
          Gori::Settings.save.should be_false
          File.read(path).should eq(original)
        end
        Gori::Settings.save.should be_true
        JSON.parse(File.read(path))["display"]["wrap_lines"].as_bool.should be_false
      end
    ensure
      Gori::Settings.wrap_lines = previous unless previous.nil?
    end

    it "refuses a save through a planted lock link, creating nothing where it points" do
      posix_only!("File.symlink needs Developer Mode")
      with_recovery_path do |path|
        original = %({"display":{"wrap_lines":true}})
        File.write(path, original)
        Gori::Settings.load
        File.symlink("#{path}.elsewhere", "#{path}.write.lock")
        Gori::Settings.save.should be_false
        File.exists?("#{path}.elsewhere").should be_false
        File.read(path).should eq(original)
        File.delete("#{path}.write.lock")
        Gori::Settings.save.should be_true
      end
    end

    it "shares a settings lock with a writer addressing the same config through a symlink" do
      posix_only!("File.symlink needs Developer Mode")
      previous = Gori::Settings.wrap_lines?
      with_recovery_path do |path|
        target = "#{path}.target"
        File.write(target, %({"display":{"wrap_lines":true}}))
        File.symlink(target, path)
        Gori::Settings.load
        Gori::Settings.wrap_lines = false
        done = Channel(Bool).new(1)
        File.open("#{target}.write.lock", "a") do |peer|
          peer.flock_exclusive
          spawn { done.send(Gori::Settings.save) }
          Fiber.yield
          File.write(target, %({"update":{"check_enabled":false}}))
        end
        done.receive.should be_true
        File.symlink?(path).should be_true
        written = JSON.parse(File.read(target))
        written["display"]["wrap_lines"].as_bool.should be_false
        written["update"]["check_enabled"].as_bool.should be_false
      end
    ensure
      Gori::Settings.wrap_lines = previous unless previous.nil?
    end

    it "records an update check without re-enabling it or marking a peer's unseen notice as read" do
      previous = {Gori::Settings.update_latest_seen, Gori::Settings.update_checked_at, Gori::Settings.update_notified_version, Gori::Settings.update_check_enabled?}
      with_recovery_path do |path|
        File.write(path, %({"update":{"check_enabled":true,"latest_seen":"1","checked_at":10,"notified_version":"1"}}))
        Gori::Settings.load
        File.write(path, %({"update":{"check_enabled":false,"latest_seen":"2","checked_at":20,"notified_version":"2"}}))
        # This check saw version 1 again. Its timestamp and result describe one observation.
        Gori::Settings.update_checked_at = 30_i64
        Gori::Settings.save.should be_true
        written = JSON.parse(File.read(path))["update"]
        written["check_enabled"].as_bool.should be_false
        written["notified_version"].as_s.should eq("2")
        written["latest_seen"].as_s.should eq("1")
        written["checked_at"].as_i64.should eq(30)
      end
    ensure
      previous.try { |p| Gori::Settings.update_latest_seen, Gori::Settings.update_checked_at, Gori::Settings.update_notified_version, Gori::Settings.update_check_enabled = p }
    end

    it "keeps per-verb bindings and the peer's choice of editor keyset when unbinding a verb" do
      previous = {Gori::Settings.keymap_overrides, Gori::Settings.editor_keyset}
      with_recovery_path do |path|
        File.write(path, %({"hotkeys":{"keyset":"helix","bindings":{"settings.layout":["g"],"first":["x"]}}}))
        Gori::Settings.load
        File.write(path, %({"hotkeys":{"keyset":"vim","bindings":{"settings.layout":["g"],"peer":["v"]}}}))
        Gori::Settings.keymap_overrides = {"first" => [] of String}
        Gori::Settings.save.should be_true
        written = JSON.parse(File.read(path))["hotkeys"]
        written["keyset"].as_s.should eq("vim")
        written["bindings"].as_h.keys.sort!.should eq(["first", "peer"])
        written["bindings"]["first"].as_a.should be_empty
      end
    ensure
      previous.try { |p| Gori::Settings.keymap_overrides, Gori::Settings.editor_keyset = p }
    end
  end

  it "refuses to save over a settings file that became unreadable after load" do
    dir = File.tempname("gori-settings-merge-unreadable")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    prev_port = Gori::Settings.bind_port
    begin
      ENV["GORI_HOME"] = dir
      path = Gori::Settings.path
      File.write(path, %({"theme":"goriday","network":{"bind_port":8070}}))
      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_false

      peer = %({"theme":"goriday","network":{"bind_port":4321}})
      File.write(path, peer)
      File.chmod(path, 0o000)
      # Root and filesystems that ignore UNIX modes cannot reproduce the read failure.
      next if File::Info.readable?(path)

      Gori::Settings.theme = "monokai"
      Gori::Settings.save.should be_false
      File.chmod(path, 0o600)
      File.read(path).should eq(peer)

      Gori::Settings.save.should be_true
      Gori::Settings.load
      Gori::Settings.theme.should eq("monokai")
      Gori::Settings.bind_port.should eq(4321)
    ensure
      File.chmod(Gori::Settings.path, 0o600) rescue nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = prev_port
    end
  end

  # No file at load time left the merge with no base, so the first save wrote this process's
  # state WHOLE over a file a peer had created since — a `gori mcp` started on a fresh home erased
  # the wizard's theme and bind the moment it saved anything.
  it "merges with a file a peer created after a load that found none" do
    dir = File.tempname("gori-settings-nofile")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    prev_mouse = Gori::Settings.mouse
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.theme = "goriday"
      Gori::Settings.bind_port = 8070
      Gori::Settings.load
      File.exists?(Gori::Settings.path).should be_false
      Gori::Settings.load_degraded?.should be_false

      File.write(Gori::Settings.path, %({"theme":"dracula","network":{"bind_port":9999}}))

      Gori::Settings.mouse = !prev_mouse
      Gori::Settings.save.should be_true

      Gori::Settings.load
      Gori::Settings.theme.should eq("dracula")
      Gori::Settings.bind_port.should eq(9999)
      Gori::Settings.mouse.should eq(!prev_mouse) # and this process's own change landed
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.mouse = prev_mouse
      Gori::Settings.bind_port = 8070
    end
  end

  it "does not clobber a concurrent writer's change on a SECOND save with no intervening load" do
    dir = File.tempname("gori-settings-merge2")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.theme = "goriday"
      Gori::Settings.bind_port = 8070
      Gori::Settings.save
      Gori::Settings.load # base = {theme goriday, port 8070}

      # A peer changes an UNRELATED field on disk; this process never learns the new port.
      disk = JSON.parse(File.read(Gori::Settings.path)).as_h
      net = disk["network"].as_h
      net["bind_port"] = JSON::Any.new(4321_i64)
      disk["network"] = JSON::Any.new(net)
      File.write(Gori::Settings.path, disk.to_json)

      # Two consecutive saves of a DIFFERENT field with NO load in between (a long-running
      # process editing its own settings, e.g. TUI toggles + a background update-check).
      # The peer's port must survive BOTH — the second save previously reverted it because
      # the merge base had been resynced to disk (which held the peer's port for a section
      # this process never changed), so save #2 saw current != base and wrongly "won".
      Gori::Settings.theme = "monokai"
      Gori::Settings.save
      Gori::Settings.theme = "dracula"
      Gori::Settings.save

      Gori::Settings.load
      Gori::Settings.theme.should eq("dracula")    # my latest change won
      Gori::Settings.bind_port.should eq(4321_i32) # peer's change preserved across both saves
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  # Both merge examples above build their baseline with `Settings.save`, so the file they load
  # is ALREADY gori's canonical serialization and `mine == base` holds for free. That is
  # precisely why neither caught this: the merge base was the operator's RAW TEXT, and a
  # section written by a HUMAN is routinely valid-but-non-canonical — a `listeners` entry
  # omitting the defaulted `"mode"` is the documented minimal form. `mine != base` then read
  # as "this process changed the section", so gori WON the merge and deleted an edit made in
  # between. `listeners` is the sharpest case because it is the one section with no editor,
  # hand-edited by design.
  it "does not clobber a hand edit to a section it never changed, written non-canonically" do
    dir = File.tempname("gori-settings-merge-raw")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    prev_listeners = Gori::Settings.listeners
    begin
      ENV["GORI_HOME"] = dir
      path = File.join(dir, "settings.json")
      # Hand-written: `listeners` omits "mode", which gori fills in on serialize.
      File.write(path, %({"theme":"goriday","listeners":[{"host":"127.0.0.1","port":9000}]}))
      Gori::Settings.load
      Gori::Settings.listeners.map(&.port).should eq([9000])

      # While gori runs, the operator hand-adds a second listener.
      File.write(path, %({"theme":"goriday","listeners":[) +
                       %({"host":"127.0.0.1","port":9000},) +
                       %({"host":"127.0.0.1","port":9200,"mode":"transparent"}]}))

      # An UNRELATED save (a theme toggle in the TUI).
      Gori::Settings.theme = "monokai"
      Gori::Settings.save.should be_true

      written = JSON.parse(File.read(path))
      written["listeners"].as_a.map(&.["port"].as_i).should eq([9000, 9200])
      written["theme"].as_s.should eq("monokai") # this process's own change still won
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.listeners = prev_listeners
    end
  end

  it "keeps defaults on a missing/garbled settings file" do
    dir = File.tempname("gori-settings-empty")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.bind_port = 7000
      Gori::Settings.load # no file → unchanged
      Gori::Settings.bind_port.should eq(7000)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.bind_port = 8070
    end
  end

  # The same promise when the file breaks AFTER a clean load: a hand edit left a trailing comma
  # while a TUI was running, and that TUI's next save replaces the file.
  it "keeps a .corrupt copy of a file that broke after load before saving over it" do
    dir = File.tempname("gori-settings-corrupt-late")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path, %({"theme":"goriday"}))
      Gori::Settings.load
      broken = %({"theme":"dracula",})
      File.write(Gori::Settings.path, broken)
      Gori::Settings.save.should be_true
      File.read("#{Gori::Settings.path}.corrupt").should eq(broken)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
    end
  end

  # A `--config` in a folder somebody else packed: the copy holds that file's bytes, so a link
  # under its name chose both where they landed and what they said.
  {true, false}.each do |broken_at_start|
    it "keeps the .corrupt copy beside the file, not through a planted link (broken at startup: #{broken_at_start})" do
      posix_only!("File.symlink needs Developer Mode")
      with_recovery_path do |path|
        victim = "#{path}.victim"
        File.write(victim, "keep me")
        File.symlink(victim, "#{path}.corrupt")
        broken = %({"theme":"recover-me",)
        File.write(path, broken_at_start ? broken : %({"env":{"syntax":"bare"}}))
        Gori::Settings.load
        File.write(path, broken) unless broken_at_start
        Gori::Settings.save.should be_true
        File.read(victim).should eq("keep me")
        File.symlink?("#{path}.corrupt").should be_false
        File.read("#{path}.corrupt").should eq(broken)
      end
    end
  end

  {true, false}.each do |broken_at_start|
    it "preserves the original and retries a failed recovery backup (broken at startup: #{broken_at_start})" do
      with_recovery_path do |path|
        backup = "#{path}.corrupt"
        broken = %({"theme":"recover-me",)
        Dir.mkdir(backup)
        File.write(path, broken_at_start ? broken : %({"env":{"syntax":"bare"}}))
        Gori::Settings.load
        File.write(path, broken) unless broken_at_start

        Gori::Settings.save.should be_false
        File.read(path).should eq(broken)
        if broken_at_start
          Gori::Settings.load_degraded?.should be_true
          Gori::Settings.load_warning.to_s.should contain("could not back up")
        end

        Dir.delete(backup)
        Gori::Settings.save.should be_true
        File.read(backup).should eq(broken)
        JSON.parse(File.read(path)).as_h.should_not be_empty
      end
    end
  end

  it "merges a peer's repair after a failed recovery backup" do
    with_recovery_path do |path|
      Dir.mkdir("#{path}.corrupt")
      File.write(path, %({"theme":"recover-me",))
      Gori::Settings.load
      previous_mouse = Gori::Settings.mouse
      begin
        Gori::Settings.mouse = !previous_mouse
        File.write(path, %({"theme":"goriday","peer_field":"restored"}))
        Gori::Settings.save.should be_true
        written = JSON.parse(File.read(path))
        written["mouse"].as_bool.should eq(!previous_mouse)
        written["peer_field"].as_s.should eq("restored")
        written["theme"].as_s.should eq("goriday")
        # The peer supplied a theme that this process has never read.
        Gori::Settings.load_degraded?.should be_true
      ensure
        Gori::Settings.mouse = previous_mouse
      end
    end
  end

  it "preserves a recoverable .corrupt copy when the settings file is unparseable" do
    dir = File.tempname("gori-settings-corrupt")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    begin
      ENV["GORI_HOME"] = dir
      corrupt = %({"theme":"dracula","network":{"bind_port":9999,) # truncated / invalid JSON
      File.write(Gori::Settings.path, corrupt)

      Gori::Settings.theme = "goridark"
      Gori::Settings.bind_port = 8070
      Gori::Settings.reset_load_warning_guard
      Gori::Settings.load # unparseable → keep defaults AND back up the file
      # The reason before the path: a toast or the picker's row cuts the line at its width (W#11).
      Gori::Settings.load_warning.not_nil!.should start_with("settings.json is not valid JSON — using defaults")

      Gori::Settings.theme.should eq("goridark") # defaults kept, not the corrupt "dracula"
      backup = "#{Gori::Settings.path}.corrupt"
      File.exists?(backup).should be_true
      File.read(backup).should eq(corrupt) # original content is recoverable

      # A later save (e.g. the background update-check) overwrites settings.json with
      # defaults but must NOT destroy the recoverable backup, nor merge against corrupt bytes.
      Gori::Settings.save
      File.read(backup).should eq(corrupt)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  # A section that RAISES is a different degradation from an unparseable file: `load_raw` and
  # `load_root` both succeeded, so the file-shaped `load_degraded?` test answered false while
  # every section below the raise sat at its factory default — and the next save (a tab
  # toggle, the update-check stamp, `gori settings import`) wrote that half-document over the
  # operator's real file, which is the #594 loss. The base is no defence: a section that never
  # loaded is either absent from `serialize` or holds a default, so the 3-way merge drops it
  # either way. The only safe answer is to refuse the write until a load gets through.
  #
  # A top-level ARRAY reproduces it at the very first section — `JSON::Any#[]?` raises on a
  # non-object, the same coercion `object_section` was written for.
  it "refuses to write back a settings file it could only half read" do
    dir = File.tempname("gori-settings-partial")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    sink = IO::Memory.new
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.warning_io = sink
      Gori::Settings.reset_load_warning_guard
      original = %([{"theme":"dracula"}])
      File.write(Gori::Settings.path, original)

      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_true
      Gori::Settings.load_warning.not_nil!.should contain(Gori::Settings.path)
      sink.to_s.should contain("will not overwrite") # and it SAYS so, like the corrupt path

      Gori::Settings.save.should be_false
      File.read(Gori::Settings.path).should eq(original) # byte-unchanged

      # Cleared by the next load that gets all the way through, so the refusal never outlives
      # the file that caused it.
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_false
      Gori::Settings.load_warning.should be_nil
      Gori::Settings.save.should be_true
    ensure
      Gori::Settings.warning_io = nil # spec_helper's default: never on the suite's STDERR
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  # The same refusal for a file that is there and could not be READ at all — EACCES on a
  # settings.json a `sudo gori` left root-owned. Nothing of it reached memory, the merge has no
  # base, and the directory is still the operator's, so `DurableFile`'s rename landed a factory
  # document on top of a file gori never opened — on the very first save of the session, which
  # the project picker's update check makes on every launch. `reset_to_factory` already refused
  # here; the ordinary save did not. A 0000 file stages the read failure under one uid.
  it "refuses to write over a settings file it could not read" do
    dir = File.tempname("gori-settings-unreadable")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    sink = IO::Memory.new
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.warning_io = sink
      Gori::Settings.reset_load_warning_guard
      original = %({"theme":"dracula","network":{"bind_port":9999}})
      File.write(Gori::Settings.path, original)
      File.chmod(Gori::Settings.path, 0o000)
      # Root reads through a 0000 mode, so there is no read failure to stage.
      next if File::Info.readable?(Gori::Settings.path)

      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_true
      Gori::Settings.load_warning.not_nil!.should contain(Gori::Settings.path)
      sink.to_s.should contain("will not overwrite")

      Gori::Settings.theme = "goriday"
      Gori::Settings.save.should be_false
      File.chmod(Gori::Settings.path, 0o600)
      File.read(Gori::Settings.path).should eq(original) # still the operator's file

      # A load that can read it again clears the refusal.
      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_false
      Gori::Settings.load_warning.should be_nil
      Gori::Settings.save.should be_true
    ensure
      File.chmod(Gori::Settings.path, 0o600) rescue nil
      Gori::Settings.warning_io = nil
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  # Preserving the file was only half of it: the fallback to defaults was SILENT, so a
  # hand-edited comma reset the bind address, the upstream connection rules and the TLS
  # pass-through list with the only trace a `.corrupt` sibling nobody was told to look for.
  describe ".load_warning" do
    # The line itself, not just the recorded state. It is guarded to fire once per PROCESS,
    # so the guard is reset here — otherwise whichever corrupt-file example ran first spends
    # it and this passes or fails on spec ordering.
    it "puts the warning on the warning io, once" do
      dir = File.tempname("gori-settings-io")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      sink = IO::Memory.new
      begin
        ENV["GORI_HOME"] = dir
        Gori::Settings.warning_io = sink
        Gori::Settings.reset_load_warning_guard
        File.write(Gori::Settings.path, "{{{")

        Gori::Settings.load
        Gori::Settings.load # a second surface loading the same bad file must not repeat it

        sink.to_s.lines.size.should eq(1)
        sink.to_s.should contain("not valid JSON")
        sink.to_s.should contain("using defaults")
      ensure
        Gori::Settings.warning_io = nil # spec_helper's default: never on the suite's STDERR
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.bind_port = 8070
      end
    end

    it "reports the fallback to defaults, naming the file and the preserved copy" do
      dir = File.tempname("gori-settings-warn")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      begin
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path, %({"network":{"bind_port":9999,))
        Gori::Settings.load

        warning = Gori::Settings.load_warning
        warning.should_not be_nil
        warning.not_nil!.should contain(Gori::Settings.path)
        warning.not_nil!.should contain("using defaults")
        warning.not_nil!.should contain("#{Gori::Settings.path}.corrupt")
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.bind_port = 8070
      end
    end

    # A Latin-1 byte from a hand edit is not valid UTF-8, and the grammar recovery's regex
    # raised on it: the warning was never recorded and the stated grammar was lost.
    it "still reports an unparseable file that is not valid UTF-8, and recovers its grammar" do
      dir = File.tempname("gori-settings-latin1")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      prev_syntax = Gori::Settings.env_syntax
      begin
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path, %({"env":{"syntax":"namespaced"},"theme":"caf\xE9",}))
        Gori::Settings.load

        Gori::Settings.load_warning.not_nil!.should contain("not valid JSON")
        Gori::Settings.env_syntax.should eq(Gori::Env::Syntax::Namespaced)
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.env_syntax = prev_syntax
        Gori::Settings.bind_port = 8070
      end
    end

    it "is nil after a load that parses" do
      dir = File.tempname("gori-settings-ok")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      begin
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path, %({"network":{"bind_port":9999}}))
        Gori::Settings.load
        Gori::Settings.load_warning.should be_nil
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.bind_port = 8070
      end
    end

    # Cleared by load, not by load_root, so a file that is REMOVED between runs drops the
    # warning too — load returns early on a missing file and never reaches the parser.
    it "is nil again once the file is gone" do
      dir = File.tempname("gori-settings-gone")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      begin
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path, "{{{")
        Gori::Settings.load
        Gori::Settings.load_warning.should_not be_nil

        File.delete(Gori::Settings.path)
        Gori::Settings.load
        Gori::Settings.load_warning.should be_nil
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        Gori::Settings.bind_port = 8070
      end
    end
  end

  describe ".editor_command" do
    it "splits a configured command into program + args" do
      Gori::Settings.editor = "code --wait"
      Gori::Settings.editor_command.should eq(["code", "--wait"])
    ensure
      Gori::Settings.editor = ""
    end

    # The Windows shape: an `.exe` under `C:\Program Files`, quoted for its space.
    it "keeps a quoted program path with spaces whole" do
      Gori::Settings.editor = %("C:\\Program Files\\Notepad++\\notepad++.exe" -multiInst)
      Gori::Settings.editor_command.should eq(["C:\\Program Files\\Notepad++\\notepad++.exe", "-multiInst"])
      Gori::Settings.editor = %(vi "unclosed)
      Gori::Settings.editor_command.should eq(["vi", "\"unclosed"])
    ensure
      Gori::Settings.editor = ""
    end

    it "falls back to $VISUAL → $EDITOR → vi when unset" do
      Gori::Settings.editor = ""
      v = ENV["VISUAL"]?; e = ENV["EDITOR"]?
      begin
        ENV["VISUAL"] = "nvim"
        Gori::Settings.editor_command.should eq(["nvim"])
        ENV.delete("VISUAL"); ENV["EDITOR"] = "nano"
        Gori::Settings.editor_command.should eq(["nano"])
        ENV.delete("EDITOR")
        Gori::Settings.editor_command.should eq([{{ flag?(:win32) ? "notepad" : "vi" }}])
      ensure
        v ? (ENV["VISUAL"] = v) : ENV.delete("VISUAL")
        e ? (ENV["EDITOR"] = e) : ENV.delete("EDITOR")
      end
    end
  end

  it "round-trips the editor command + loads it even with no network block" do
    dir = File.tempname("gori-settings-ed")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.editor = "vim -u NONE"
      Gori::Settings.save.should be_true
      Gori::Settings.editor = "" # clear, then reload from disk
      Gori::Settings.load
      Gori::Settings.editor.should eq("vim -u NONE")

      # regression: an editor-only file (no "network" block) still loads the editor
      File.write(Gori::Settings.path, %({"editor":{"command":"emacs -nw"}}))
      Gori::Settings.editor = ""
      Gori::Settings.load
      Gori::Settings.editor.should eq("emacs -nw")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.editor = ""
    end
  end

  it "round-trips the colour theme" do
    dir = File.tempname("gori-settings-theme")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.theme = "tokyonight"
      Gori::Settings.save.should be_true
      Gori::Settings.theme = "goridark" # flip, then reload from disk
      Gori::Settings.load
      Gori::Settings.theme.should eq("tokyonight")

      # an older file with no "theme" key keeps the in-memory default
      File.write(Gori::Settings.path, %({"network":{"bind_host":"127.0.0.1"}}))
      Gori::Settings.theme = "goridark"
      Gori::Settings.load
      Gori::Settings.theme.should eq("goridark")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = "goridark"
    end
  end

  it "round-trips the editor markdown toggle (false must survive, not default to true)" do
    dir = File.tempname("gori-settings-md")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.editor_markdown = false
      Gori::Settings.save.should be_true
      Gori::Settings.editor_markdown = true # flip, then reload from disk
      Gori::Settings.load
      Gori::Settings.editor_markdown.should be_false

      # a file without the markdown key keeps the in-memory default (true)
      File.write(Gori::Settings.path, %({"editor":{"command":"vi"}}))
      Gori::Settings.editor_markdown = true
      Gori::Settings.load
      Gori::Settings.editor_markdown.should be_true
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.editor_markdown = true
    end
  end

  it "round-trips the tab-bar layout (order + a hidden tab; false must survive)" do
    dir = File.tempname("gori-settings-tabs")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.tab_prefs = [{"help", true}, {"project", true}, {"miner", false}]
      Gori::Settings.save.should be_true
      Gori::Settings.tab_prefs = [] of {String, Bool} # clear, then reload from disk
      Gori::Settings.load
      Gori::Settings.tab_prefs.should eq([{"help", true}, {"project", true}, {"miner", false}])

      # an older file with no "tabs" key keeps the current in-memory value (the default
      # [] at real startup), like the other fields — never resurrects a phantom layout
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.tab_prefs = [{"notes", false}]
      Gori::Settings.load
      Gori::Settings.tab_prefs.should eq([{"notes", false}])

      # malformed entries are tolerated: blank/missing id dropped, non-bool visible ⇒ visible
      File.write(Gori::Settings.path, %({"tabs":[{"id":"repeater"},{"id":""},{"visible":false},{"id":"notes","visible":"x"}]}))
      Gori::Settings.load
      Gori::Settings.tab_prefs.should eq([{"repeater", true}, {"notes", true}])
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.tab_prefs = [] of {String, Bool}
    end
  end

  it "omits the tabs key entirely when tab_prefs is empty" do
    dir = File.tempname("gori-settings-notabs")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.tab_prefs = [] of {String, Bool}
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).includes?("tabs").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.tab_prefs = [] of {String, Bool}
    end
  end

  it "round-trips the Decoder named chains" do
    dir = File.tempname("gori-settings-decoder")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.decoder_chains = [{"hash", "base64 > sha256"}, {"enc", "url-encode"}]
      Gori::Settings.save.should be_true
      Gori::Settings.decoder_chains = [] of {String, String}
      Gori::Settings.load
      Gori::Settings.decoder_chains.should eq([{"hash", "base64 > sha256"}, {"enc", "url-encode"}])

      # a file with no "decoder" key keeps the current in-memory defaults
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.decoder_chains = [{"x", "hex"}]
      Gori::Settings.load
      Gori::Settings.decoder_chains.should eq([{"x", "hex"}])

      # malformed named chains tolerated: entries missing name/spec are dropped
      File.write(Gori::Settings.path, %({"decoder":{"chains":[{"name":"ok","spec":"hex"},{"name":""},{"spec":"md5"}]}}))
      Gori::Settings.load
      Gori::Settings.decoder_chains.should eq([{"ok", "hex"}])

      # The picker's ^X. Name is the key the library is addressed by, so there is no id.
      Gori::Settings.decoder_chains = [{"a", "hex"}, {"b", "md5"}]
      Gori::Settings.delete_decoder_chain("a").should be_true
      Gori::Settings.decoder_chains.should eq([{"b", "md5"}])
      Gori::Settings.load
      Gori::Settings.decoder_chains.should eq([{"b", "md5"}]) # it really reached disk

      # A name that is not there is a successful no-op — the caller's intent already holds.
      Gori::Settings.delete_decoder_chain("gone").should be_true
      Gori::Settings.decoder_chains.should eq([{"b", "md5"}])

      # Emptying the library drops the whole section, so a cleared workbench leaves no
      # "decoder" key behind (serialize_decoder omits it) rather than an empty array.
      Gori::Settings.delete_decoder_chain("b").should be_true
      Gori::Settings.decoder_chains.should be_empty
      File.read(Gori::Settings.path).includes?("decoder").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.decoder_chains = [] of {String, String}
    end
  end

  it "omits the decoder key entirely when the Decoder state is empty" do
    dir = File.tempname("gori-settings-nodecoder")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.decoder_chains = [] of {String, String}
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).includes?("decoder").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  # The Rewriter's GLOBAL rules (settings.json `rewriter.rules`) — the half of the Match &
  # Replace list that every project reads, and the store `Rules.merged` folds in first.
  it "round-trips the Rewriter global rules" do
    dir = File.tempname("gori-settings-rewriter")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.rewriter_next_rule_id = 1_i64
      id = Gori::Settings.add_rewriter_rule("response", "head", "Content-Security-Policy", "",
        "remove_header", "literal", "strip csp", "*.corp.internal", "")
      # Ids count from 1 so that 0 stays free to mean "the write did not commit".
      id.should eq(1_i64)

      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.load
      Gori::Settings.rewriter_rules.size.should eq(1)
      r = Gori::Settings.rewriter_rules.first
      r.name.should eq("strip csp")
      r.op.should eq("remove_header")
      r.host.should eq("*.corp.internal")
      r.enabled.should be_true
      r.to_rule.scope.global?.should be_true

      # The default is the rule's own; a project's disagreement lives in the project DB, so
      # nothing here is per-project.
      Gori::Settings.set_rewriter_rule_enabled(id, false).should be_true
      Gori::Settings.load
      Gori::Settings.rewriter_rules.first.enabled.should be_false

      # Ids are monotonic and never reused: a project that overrode #0 must not find its
      # override silently reattached to a rule created after #0 was deleted.
      second = Gori::Settings.add_rewriter_rule("request", "head", "X-Debug", "1",
        "set_header", "literal", "", "", "")
      second.should eq(2_i64)
      Gori::Settings.delete_rewriter_rule(second).should be_true
      Gori::Settings.add_rewriter_rule("request", "head", "X-Trace", "on",
        "set_header", "literal", "", "", "").should eq(3_i64)
      Gori::Settings.load
      Gori::Settings.rewriter_next_rule_id.should eq(4_i64)

      # apply order is the array order, and move swaps within it
      Gori::Settings.move_rewriter_rule(3_i64, -1).should be_true
      Gori::Settings.rewriter_rules.map(&.id).should eq([3_i64, 1_i64])
      Gori::Settings.move_rewriter_rule(3_i64, -1).should be_false # already first

      # a file with no "rewriter" key keeps the current in-memory value
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.load
      Gori::Settings.rewriter_rules.size.should eq(2)

      # Malformed rules tolerated: an entry with no pattern is dropped, an unknown enum label
      # is preserved rather than raised (`from_label` would raise, and load's blanket rescue
      # would turn one typo into a factory reset of every section), a missing `enabled` reads
      # as OFF, and a duplicated id is renumbered so every by-id mutation stays unambiguous.
      File.write(Gori::Settings.path, %({"rewriter":{"rules":[\
{"id":7,"enabled":true,"name":"ok","pattern":"foo","op":"nonsense","part":"nope","target":"sideways","match_kind":"fuzzy"},\
{"id":7,"name":"dup","pattern":"bar"},\
{"id":9,"name":"nopattern"}]}}))
      Gori::Settings.load
      Gori::Settings.rewriter_rules.size.should eq(2)
      kept = Gori::Settings.rewriter_rules.first
      kept.name.should eq("ok")
      kept.op.should eq("nonsense")
      kept.part.should eq("nope")
      kept.target.should eq("sideways")
      kept.match_kind.should eq("fuzzy")
      kept.to_rule.op.replace?.should be_true # legacy projection is preserved
      kept.to_rule.inert?.should be_true      # raw unknown labels keep it out of live traffic
      dup = Gori::Settings.rewriter_rules[1]
      dup.id.should_not eq(7_i64)
      dup.enabled.should be_false # no "enabled" key => OFF, never armed by a hand edit
      Gori::Settings.rewriter_next_rule_id.should be >= 9_i64

      Gori::Settings.delete_rewriter_rule(7_i64).should be_true
      Gori::Settings.rewriter_rules.size.should eq(1)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.rewriter_next_rule_id = 1_i64
    end
  end

  # The negative twin of the round-trip above. A global rewriter-rule mutation must leave
  # memory agreeing with the answer it returns. The mutators replace `rewriter_rules` BEFORE
  # they ask `save`, so a refused save left the new/edited/deleted rule live in memory while
  # every caller was told the write did not commit: the TUI lists a rule its own toast says
  # was not added, and the proxy rewrites traffic with it.
  # Same shape for the global OAST provider library, whose mutators dropped `save`'s answer
  # entirely: a refused write stayed live under an "added provider" toast and was gone at the
  # next start.
  # The form saves a blank token as "none"; a hand-edited `""` must read the same, or a
  # resumed session polls with an empty token instead of its own.
  it "reads a blank global OAST provider token as no token" do
    dir = File.tempname("gori-settings-oast-token")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev = Gori::Settings.oast_providers
    begin
      ENV["GORI_HOME"] = dir
      File.write(Gori::Settings.path,
        %({"oast_providers":[{"id":"p1","name":"n","kind":"interactsh","host":"o.test","token":""}]}))
      Gori::Settings.load
      Gori::Settings.oast_providers.first.token.should be_nil
    ensure
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      Gori::Settings.oast_providers = prev
      FileUtils.rm_rf(dir)
    end
  end

  describe "global OAST provider CRUD on a refused save" do
    it "answers, and leaves the library as it was" do
      prev = Gori::Settings.oast_providers
      begin
        with_refused_save do
          seed = Gori::Settings::OastProvider.new("p1", "seed", "interactsh", "oast.test", nil, true)
          Gori::Settings.oast_providers = [seed]

          Gori::Settings.add_oast_provider("new", "interactsh", "x.test", nil).should eq("")
          Gori::Settings.update_oast_provider("p1", "renamed", "interactsh", "y.test", nil).should be_false
          Gori::Settings.set_oast_provider_enabled("p1", false).should be_false
          Gori::Settings.delete_oast_provider("p1").should be_false
          Gori::Settings.oast_providers.should eq([seed])
        end
      ensure
        Gori::Settings.oast_providers = prev
      end
    end
  end

  describe "global rewriter CRUD on a refused save" do
    it "does not leave the rule in the list when add reports 0" do
      with_refused_save do
        Gori::Settings.rewriter_rules = [seed_rewriter_rule]
        Gori::Settings.rewriter_next_rule_id = 8_i64

        Gori::Settings.add_rewriter_rule("request", "head", "Authorization", "Bearer x",
          "set_header", "literal", "", "", "").should eq(0_i64)
        Gori::Settings.rewriter_rules.size.should eq(1)
        Gori::Settings.rewriter_rules.map(&.pattern).should_not contain("Authorization")
      end
    end

    it "does not burn a rule id when add reports 0" do
      with_refused_save do
        Gori::Settings.rewriter_rules = [seed_rewriter_rule]
        Gori::Settings.rewriter_next_rule_id = 8_i64

        Gori::Settings.add_rewriter_rule("request", "head", "Authorization", "Bearer x",
          "set_header", "literal", "", "", "").should eq(0_i64)
        Gori::Settings.rewriter_next_rule_id.should eq(8_i64)
      end
    end

    it "keeps the rule rewriting when delete reports false" do
      with_refused_save do
        Gori::Settings.rewriter_rules = [seed_rewriter_rule]

        Gori::Settings.delete_rewriter_rule(7_i64).should be_false
        Gori::Settings.rewriter_rules.map(&.id).should contain(7_i64)
      end
    end

    it "keeps the old field values when update reports false" do
      with_refused_save do
        Gori::Settings.rewriter_rules = [seed_rewriter_rule]

        Gori::Settings.update_rewriter_rule(7_i64, "request", "head", "X-Edited", "w",
          "set_header", "literal", "edited", "", "").should be_false
        Gori::Settings.rewriter_rules.first.pattern.should eq("X-Seed")
      end
    end

    it "keeps the old default state when set-enabled reports false" do
      with_refused_save do
        Gori::Settings.rewriter_rules = [seed_rewriter_rule]

        Gori::Settings.set_rewriter_rule_enabled(7_i64, false).should be_false
        Gori::Settings.rewriter_rules.first.enabled.should be_true
      end
    end

    it "keeps the old apply order when move reports false" do
      with_refused_save do
        other = Gori::Settings::RewriterRule.new(9_i64, true, "other", "request", "head",
          "X-Other", "v", "set_header", "literal", "", "")
        Gori::Settings.rewriter_rules = [seed_rewriter_rule, other]

        Gori::Settings.move_rewriter_rule(7_i64, 1).should be_false
        Gori::Settings.rewriter_rules.map(&.id).should eq([7_i64, 9_i64])
      end
    end
  end

  # The same negative twin, for the GLOBAL custom-colour palette. These three shared the
  # rewriter defect above for longer, because they never got the snapshot: a refused save left
  # `colormarker_colors` mutated, which puts the colour in every project's picker, primes
  # `Theme.set_custom_marks` with a hue no file holds, and hands the next unrelated `save` a
  # change the operator was told did not happen.
  describe "custom colour CRUD on a refused save" do
    it "does not leave the colour in the registry when add reports a refusal" do
      with_refused_save do
        Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor

        Gori::Settings.add_colormarker_color("coral", "#ff6b6b").should eq("settings not writable")
        Gori::Settings.colormarker_colors.should be_empty
      end
    end

    # The retry is the observable half. A failed save leaves the file's BYTES unchanged, so
    # `reload_colormarker_from_disk` short-circuits on its own cache and cannot sweep a phantom
    # out of memory — the second attempt came back "already exists" for a colour that had never
    # been created, and the operator had no way to get past it short of restarting.
    it "lets the operator retry the same colour after a refused add" do
      with_refused_save do
        Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor

        Gori::Settings.add_colormarker_color("coral", "#ff6b6b").should eq("settings not writable")
        Gori::Settings.add_colormarker_color("coral", "#ff6b6b").should eq("settings not writable")
      end
    end

    it "keeps the colour in the registry when delete reports false" do
      with_refused_save do
        Gori::Settings.colormarker_colors = [Gori::Settings::ColormarkerColor.new("coral", "#ff6b6b")]

        Gori::Settings.delete_colormarker_color("coral").should be_false
        Gori::Settings.colormarker_colors.map(&.name).should eq(["coral"])
      end
    end

    it "keeps the old name and hex when update reports a refusal" do
      with_refused_save do
        Gori::Settings.colormarker_colors = [Gori::Settings::ColormarkerColor.new("coral", "#ff6b6b")]

        Gori::Settings.update_colormarker_color("coral", "salmon", "#00ff00").should eq("settings not writable")
        Gori::Settings.colormarker_color_map.should eq({"coral" => "#ff6b6b"})
      end
    end
  end

  # Colormarker's GLOBAL rules (settings.json `colormarker.rules`) — the half of the row-colour
  # list every project reads, and the half `Colormarker.merged` folds in FIRST (so a standing
  # policy wins over a project-local rule under first-match-wins).
  it "round-trips the Colormarker global rules" do
    dir = File.tempname("gori-settings-colormarker")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_next_rule_id = 1_i64

      # An untouched install writes no "colormarker" section at all.
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should_not contain("colormarker")

      id = Gori::Settings.add_colormarker_rule("status:>=500", "red", "full", "prod 5xx")
      # Ids count from 1 so that 0 stays free to mean "the write did not commit".
      id.should eq(1_i64)

      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.load
      Gori::Settings.colormarker_rules.size.should eq(1)
      r = Gori::Settings.colormarker_rules.first
      r.name.should eq("prod 5xx")
      r.match_filter.should eq("status:>=500")
      r.color.should eq("red")
      r.style.should eq("full")
      r.enabled.should be_true
      r.to_rule.scope.global?.should be_true
      r.to_rule.color.should eq("red")
      r.to_rule.style.full?.should be_true

      # The default is the rule's own; a project's disagreement lives in the project DB.
      Gori::Settings.set_colormarker_rule_enabled(id, false).should be_true
      Gori::Settings.load
      Gori::Settings.colormarker_rules.first.enabled.should be_false

      # Ids are monotonic and never reused: a project that overrode #2 must not find its
      # override silently reattached to a rule created after #2 was deleted.
      second = Gori::Settings.add_colormarker_rule("host:cdn", "blue", "strip")
      second.should eq(2_i64)
      Gori::Settings.delete_colormarker_rule(second).should be_true
      Gori::Settings.add_colormarker_rule("method:DELETE", "orange", "full").should eq(3_i64)
      Gori::Settings.load
      Gori::Settings.colormarker_next_rule_id.should eq(4_i64)

      # Precedence is the array order, and move swaps within it.
      Gori::Settings.move_colormarker_rule(3_i64, -1).should be_true
      Gori::Settings.colormarker_rules.map(&.id).should eq([3_i64, 1_i64])
      Gori::Settings.move_colormarker_rule(3_i64, -1).should be_false # already first

      # a file with no "colormarker" key keeps the current in-memory value
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.load
      Gori::Settings.colormarker_rules.size.should eq(2)

      # Malformed rules tolerated: an unknown style label is CLAMPED rather than raised, an
      # unknown colour label is KEPT (see below), and a duplicated id is renumbered so every
      # by-id mutation stays unambiguous.
      #
      # The two entries below pin the DELIBERATE departures from parse_rewriter_rules:
      #   * a missing `enabled` reads as TRUE here (a colour rule touches no traffic, so the
      #     failure mode to avoid is a hand-written rule that silently never appears);
      #   * an entry with an EMPTY condition is KEPT, because InterceptFilter::EMPTY matches
      #     everything — it is a legal "paint every row" rule, and dropping it would delete a
      #     rule its author can see in their own file. Creation still refuses to make one.
      File.write(Gori::Settings.path, %({"colormarker":{"rules":[\
{"id":7,"enabled":true,"name":"ok","when":"host:a.test","color":"chartreuse","style":"sideways"},\
{"id":7,"name":"dup","when":"status:404"},\
{"id":9,"name":"paints everything","when":""}]}}))
      Gori::Settings.load
      Gori::Settings.colormarker_rules.size.should eq(3)
      kept = Gori::Settings.colormarker_rules.first
      kept.name.should eq("ok")
      # The colour label is NOT clamped: this parser cannot tell an unknown word from a custom
      # colour's name, and clamping destroyed the latter (see the round trip below). It is kept
      # verbatim; `Theme.mark_color` resolves anything it does not know to a visible yellow.
      kept.color.should eq("chartreuse")
      kept.style.should eq("full")
      kept.to_rule.color.should eq("chartreuse") # the parsed labels really rebuild a rule
      dup = Gori::Settings.colormarker_rules[1]
      dup.id.should_not eq(7_i64)
      dup.enabled.should be_true # no "enabled" key => ON, unlike a rewriter rule
      Gori::Settings.colormarker_rules[2].match_filter.should be_empty
      Gori::Settings.colormarker_next_rule_id.should be >= 9_i64

      Gori::Settings.delete_colormarker_rule(7_i64).should be_true
      Gori::Settings.colormarker_rules.size.should eq(2)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_next_rule_id = 1_i64
    end
  end

  # `max(id) + 1` on a hand-edited `"id": 9223372036854775807` is CHECKED arithmetic, so it
  # raised OverflowError inside apply_sections — the third door into the #594 room `int_field`
  # and `object_section` each closed one of: everything below the raising section kept its
  # factory default, load's blanket rescue said nothing, and the next save wrote the result
  # over the operator's file. Both parsers and both mint sites saturate now.
  it "keeps reading a settings file past a rule id at the Int64 ceiling" do
    dir = File.tempname("gori-settings-idceiling")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.confirm_quit = false

      File.write(Gori::Settings.path, %({"rewriter":{"rules":[\
{"id":9223372036854775807,"enabled":true,"name":"top","pattern":"x"}]},\
"colormarker":{"rules":[{"id":9223372036854775807,"when":"status:500","color":"red"}]},\
"general":{"confirm_quit":true}}))
      Gori::Settings.load

      # `general` is parsed AFTER both of those, so it is the canary for "apply_sections ran
      # to the end". Before the fix it sat at its default here.
      Gori::Settings.confirm_quit?.should be_true
      Gori::Settings.load_degraded?.should be_false

      # The rules themselves survive — only the unusable id is renumbered, the same answer a
      # duplicate id gets, because a counter cannot be advanced past Int64::MAX.
      Gori::Settings.rewriter_rules.map(&.name).should eq(["top"])
      Gori::Settings.rewriter_rules.first.id.should_not eq(Int64::MAX)
      Gori::Settings.colormarker_rules.size.should eq(1)
      Gori::Settings.colormarker_rules.first.id.should_not eq(Int64::MAX)

      # And a counter read straight off the file at the ceiling must not raise at the MINT
      # site either (`next_rule_id` parses fine on its own, so nothing else bounds it).
      Gori::Settings.rewriter_next_rule_id = Int64::MAX
      Gori::Settings.add_rewriter_rule("request", "head", "X-Trace", "on",
        "set_header", "literal", "", "", "").should eq(Int64::MAX)
      Gori::Settings.rewriter_next_rule_id.should eq(Int64::MAX)
      Gori::Settings.colormarker_next_rule_id = Int64::MAX
      Gori::Settings.add_colormarker_rule("status:404", "red", "full").should eq(Int64::MAX)
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.rewriter_next_rule_id = 1_i64
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_next_rule_id = 1_i64
      Gori::Settings.confirm_quit = Gori::Settings::DEFAULT_CONFIRM_QUIT
    end
  end

  # The GLOBAL custom-colour palette (settings.json `colormarker.colors`) — the names the picker
  # offers in every project on top of the six built-ins.
  it "round-trips, validates and tolerantly parses the Colormarker custom colours" do
    dir = File.tempname("gori-settings-cmcolors")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
      Gori::Settings.colormarker_next_rule_id = 1_i64

      # CRUD + validation: a good add, then the three refusals, said out loud.
      Gori::Settings.add_colormarker_color("Coral", "ff6b6b").should be_nil # normalises name + hex
      Gori::Settings.colormarker_colors.first.name.should eq("coral")
      Gori::Settings.colormarker_colors.first.hex.should eq("#ff6b6b")
      Gori::Settings.add_colormarker_color("coral", "#000000").should_not be_nil # duplicate
      Gori::Settings.add_colormarker_color("red", "#000000").should_not be_nil   # built-in word
      Gori::Settings.add_colormarker_color("bad", "nothex").should_not be_nil    # unparseable hex
      # A C0 control or DEL in the name (printed raw by `gori run colormarker colors`).
      Gori::Settings.add_colormarker_color("esc\e]0;pwned\ax", "#000000").should_not be_nil
      Gori::Settings.add_colormarker_color("del\u007f", "#000000").should_not be_nil
      Gori::Settings.colormarker_colors.size.should eq(1)

      # A colours-only config still writes the section (the guard is not rules-only).
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain("colors")

      # Reload from disk.
      Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
      Gori::Settings.load
      Gori::Settings.colormarker_colors.map(&.name).should eq(["coral"])

      # Update in place, and the name→hex map the resolver consults.
      Gori::Settings.update_colormarker_color("coral", "coral", "#00ff00").should be_nil
      Gori::Settings.colormarker_color_map.should eq({"coral" => "#00ff00"})

      # Tolerant parse: a blank name, a built-in collision and a bad hex are DROPPED, not raised.
      File.write(Gori::Settings.path, %({"colormarker":{"colors":[\
{"name":"teal","hex":"#008080"},\
{"name":"","hex":"#111111"},\
{"name":"blue","hex":"#0000ff"},\
{"name":"bad","hex":"zzz"}]}}))
      Gori::Settings.load
      Gori::Settings.colormarker_colors.map(&.name).should eq(["teal"])

      Gori::Settings.delete_colormarker_color("teal").should be_true
      Gori::Settings.colormarker_colors.should be_empty

      # A GLOBAL rule painted with a custom colour survives the round trip. The rule parser used
      # to clamp `color` to the six built-in words, so the name came back "yellow" — and because
      # every later mutation re-serialises what is in memory, the next `save` wrote that loss to
      # disk permanently. The reference has to outlive a load, including one where the colour
      # itself is momentarily absent (deleted, or defined further down the file).
      Gori::Settings.add_colormarker_color("hotpink", "#ff69b4").should be_nil
      rid = Gori::Settings.add_colormarker_rule("host:acme.test", "hotpink", "full", "mine")
      rid.should_not eq(0_i64)
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
      Gori::Settings.load
      Gori::Settings.colormarker_rules.first.color.should eq("hotpink")
      Gori::Settings.colormarker_rules.first.to_rule.color.should eq("hotpink")

      # …and it is still there after a save/load cycle driven by an unrelated mutation, which is
      # the step that made the old clamp permanent rather than merely wrong on screen.
      Gori::Settings.set_colormarker_rule_enabled(rid, false).should be_true
      Gori::Settings.load
      Gori::Settings.colormarker_rules.first.color.should eq("hotpink")

      # Deleting the colour leaves the REFERENCE intact — the resolver falls back to a visible
      # default rather than the deletion cascading into a rewrite of the rule.
      Gori::Settings.delete_colormarker_color("hotpink").should be_true
      Gori::Settings.load
      Gori::Settings.colormarker_rules.first.color.should eq("hotpink")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
      Gori::Settings.colormarker_rules = [] of Gori::Settings::ColormarkerRule
      Gori::Settings.colormarker_next_rule_id = 1_i64
    end
  end

  it "omits the rewriter key entirely when there are no global rules" do
    dir = File.tempname("gori-settings-norewriter")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.rewriter_next_rule_id = 1_i64
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).includes?("rewriter").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
      Gori::Settings.rewriter_next_rule_id = 1_i64
    end
  end

  it "round-trips the hotkey overrides + OS profile (an unbind [] must survive)" do
    dir = File.tempname("gori-settings-hotkeys")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.keymap_os = "linux"
      Gori::Settings.keymap_overrides = {"rules.edit" => ["g"], "scope.edit" => [] of String}
      Gori::Settings.save.should be_true

      Gori::Settings.keymap_os = "auto"
      Gori::Settings.keymap_overrides = {} of String => Array(String)
      Gori::Settings.load
      Gori::Settings.keymap_os.should eq("linux")
      Gori::Settings.keymap_overrides.should eq({"rules.edit" => ["g"], "scope.edit" => [] of String})

      # tolerant: non-array entry dropped, unparseable chord dropped, [] preserved
      File.write(Gori::Settings.path,
        %({"hotkeys":{"os":"WINDOWS","bindings":{"a":"x","b":["ctrl-g","nope"],"c":[],"d":["ctl-y"]}}}))
      Gori::Settings.keymap_overrides = {} of String => Array(String)
      Gori::Settings.load
      Gori::Settings.keymap_os.should eq("windows")                 # normalized lowercase
      Gori::Settings.keymap_overrides.has_key?("a").should be_false # non-array dropped
      Gori::Settings.keymap_overrides["b"].should eq(["ctrl-g"])    # garbage label dropped
      Gori::Settings.keymap_overrides["c"].should eq([] of String)  # explicit unbind kept
      # Every label garbage is NOT an unbind: kept raw, so the default stands (chord_overrides
      # falls back) and the next save does not erase what the operator wrote.
      Gori::Settings.keymap_overrides["d"].should eq(["ctl-y"])
      Gori::Hotkeys.chord_overrides.has_key?("d").should be_false

      # a file with no "hotkeys" block keeps the in-memory defaults
      File.write(Gori::Settings.path, %({"theme":"goridark"}))
      Gori::Settings.keymap_os = "darwin"
      Gori::Settings.keymap_overrides = {"x" => ["y"]}
      Gori::Settings.load
      Gori::Settings.keymap_os.should eq("darwin")
      Gori::Settings.keymap_overrides.should eq({"x" => ["y"]})
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.keymap_overrides = {} of String => Array(String)
    end
  end

  it "round-trips the editor keyset in the same block as the bindings" do
    dir = File.tempname("gori-settings-keyset")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.editor_keyset = "vim"
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).should contain(%("keyset": "vim"))

      Gori::Settings.editor_keyset = "helix"
      Gori::Settings.load
      Gori::Settings.editor_keyset.should eq("vim")

      # Unknown name → the shipped keyset, not an editor with no keys.
      File.write(Gori::Settings.path, %({"hotkeys":{"os":"auto","keyset":"emacs"}}))
      Gori::Settings.load
      Gori::Settings.editor_keyset.should eq("helix")

      # A hotkeys block written before keysets existed keeps the in-memory value, the way
      # `command_modifier` does — it is read only WHEN PRESENT.
      Gori::Settings.editor_keyset = "vim"
      File.write(Gori::Settings.path, %({"hotkeys":{"os":"linux"}}))
      Gori::Settings.load
      Gori::Settings.editor_keyset.should eq("vim")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.editor_keyset = Gori::Settings::DEFAULT_EDITOR_KEYSET
    end
  end

  it "omits the hotkeys block entirely when untouched (auto + default modifier + no overrides)" do
    dir = File.tempname("gori-settings-nohotkeys")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.command_modifier = Gori::Settings::DEFAULT_COMMAND_MODIFIER
      Gori::Settings.keymap_overrides = {} of String => Array(String)
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).includes?("hotkeys").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.command_modifier = Gori::Settings::DEFAULT_COMMAND_MODIFIER
      Gori::Settings.keymap_overrides = {} of String => Array(String)
    end
  end

  it "round-trips the command modifier — a modifier-only change must still write the block" do
    dir = File.tempname("gori-settings-cmdmod")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      # Everything else at its default: the omit guard must NOT swallow the block here, or
      # the setting would silently fail to persist.
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.keymap_overrides = {} of String => Array(String)
      Gori::Settings.command_modifier = "alt"
      Gori::Settings.save.should be_true
      written = File.read(Gori::Settings.path)
      written.includes?("hotkeys").should be_true
      written.includes?("command_modifier").should be_true

      Gori::Settings.command_modifier = "ctrl"
      Gori::Settings.load
      Gori::Settings.command_modifier.should eq("alt")

      # Tolerant: an unknown value clamps to the default.
      File.write(Gori::Settings.path, %({"hotkeys":{"os":"auto","command_modifier":"meta"}}))
      Gori::Settings.load
      Gori::Settings.command_modifier.should eq(Gori::Settings::DEFAULT_COMMAND_MODIFIER)

      # A hotkeys block written before this key existed must KEEP the current value rather
      # than being reset by the absent key (the display.cr parse shape).
      File.write(Gori::Settings.path, %({"hotkeys":{"os":"linux","bindings":{"rules.edit":["g"]}}}))
      Gori::Settings.command_modifier = "alt"
      Gori::Settings.load
      Gori::Settings.command_modifier.should eq("alt")
      Gori::Settings.keymap_os.should eq("linux")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.keymap_os = "auto"
      Gori::Settings.command_modifier = Gori::Settings::DEFAULT_COMMAND_MODIFIER
      Gori::Settings.keymap_overrides = {} of String => Array(String)
    end
  end

  it "round-trips the Fuzzer wordlist recent + favorite paths" do
    dir = File.tempname("gori-settings-fuzzer-wordlists")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.fuzz_recent_wordlists = [] of String
      Gori::Settings.fuzz_favorite_wordlists = [] of String

      Gori::Settings.record_recent_wordlist("/tmp/a.txt")
      Gori::Settings.record_recent_wordlist("/tmp/b.txt")
      # re-using an already-recent path moves it back to the front instead of duplicating it
      Gori::Settings.record_recent_wordlist("/tmp/a.txt")
      Gori::Settings.fuzz_recent_wordlists.should eq(["/tmp/a.txt", "/tmp/b.txt"])

      # re-recording the path ALREADY at the front is a true no-op — no rebuild, no save.
      # Proven by deleting the persisted file and confirming record doesn't recreate it
      # (an mtime check could pass even with a broken guard if both saves land in the
      # same clock tick, so absence/presence of the file is the deterministic signal).
      File.delete?(Gori::Settings.path)
      Gori::Settings.record_recent_wordlist("/tmp/a.txt")
      Gori::Settings.fuzz_recent_wordlists.should eq(["/tmp/a.txt", "/tmp/b.txt"])
      File.exists?(Gori::Settings.path).should be_false

      Gori::Settings.toggle_favorite_wordlist("/tmp/b.txt").should be_true
      Gori::Settings.favorite_wordlist?("/tmp/b.txt").should be_true

      Gori::Settings.fuzz_recent_wordlists = [] of String
      Gori::Settings.fuzz_favorite_wordlists = [] of String
      Gori::Settings.load
      Gori::Settings.fuzz_recent_wordlists.should eq(["/tmp/a.txt", "/tmp/b.txt"])
      Gori::Settings.fuzz_favorite_wordlists.should eq(["/tmp/b.txt"])

      # toggling again removes it
      Gori::Settings.toggle_favorite_wordlist("/tmp/b.txt").should be_false
      Gori::Settings.favorite_wordlist?("/tmp/b.txt").should be_false
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.fuzz_recent_wordlists = [] of String
      Gori::Settings.fuzz_favorite_wordlists = [] of String
    end
  end

  it "caps the recent-wordlists MRU list and omits the fuzzer key when both lists are empty" do
    dir = File.tempname("gori-settings-fuzzer-wordlists-cap")
    Dir.mkdir_p(dir)
    prev = ENV["GORI_HOME"]?
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.fuzz_recent_wordlists = [] of String
      Gori::Settings.fuzz_favorite_wordlists = [] of String
      Gori::Settings.save.should be_true
      File.read(Gori::Settings.path).includes?("fuzzer").should be_false

      15.times { |i| Gori::Settings.record_recent_wordlist("/tmp/wl#{i}.txt") }
      Gori::Settings.fuzz_recent_wordlists.size.should eq(Gori::Settings::RECENT_WORDLISTS_CAP)
      Gori::Settings.fuzz_recent_wordlists.first.should eq("/tmp/wl14.txt")
    ensure
      prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.fuzz_recent_wordlists = [] of String
      Gori::Settings.fuzz_favorite_wordlists = [] of String
    end
  end

  describe "per-project network override layer" do
    it "effective_* falls back to the global when no override is set" do
      reset_net
      Gori::Settings.upstream_proxy = "glob:3128"
      Gori::Settings.effective_bind_host.should eq("127.0.0.1")
      Gori::Settings.effective_bind_port.should eq(8070)
      Gori::Settings.effective_upstream_proxy.should eq("glob:3128")
    ensure
      reset_net
    end

    it "a project override wins over the global (incl. the resolved route)" do
      reset_net
      Gori::Settings.upstream_proxy = "glob:3128"
      Gori::Settings.project_bind_host = "0.0.0.0"
      Gori::Settings.project_bind_port = 9100
      Gori::Settings.project_upstream_proxy = "corp:8888"
      Gori::Settings.effective_bind_host.should eq("0.0.0.0")
      Gori::Settings.effective_bind_port.should eq(9100)
      Gori::Settings.effective_upstream_proxy.should eq("corp:8888")
      route = Gori::Settings.upstream_route("example.com")
      {route.kind, route.host, route.port}.should eq({"http", "corp", 8888})
    ensure
      reset_net
    end

    it "an explicit project '' upstream (direct) beats a non-blank global" do
      reset_net
      Gori::Settings.upstream_proxy = "glob:3128"
      Gori::Settings.project_upstream_proxy = ""
      Gori::Settings.effective_upstream_proxy.should eq("")
      Gori::Settings.upstream_route("example.com").direct?.should be_true # "" ⇒ direct
    ensure
      reset_net
    end

    it "never serializes the runtime project layer to settings.json" do
      dir = File.tempname("gori-settings-projnet")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      begin
        ENV["GORI_HOME"] = dir
        Gori::Settings.project_bind_host = "10.9.9.9"
        Gori::Settings.project_bind_port = 9100
        Gori::Settings.project_upstream_proxy = "corp:8888"
        Gori::Settings.project_upstream_destination = "*.project-only.test"
        Gori::Settings.project_upstream_auth =
          Gori::Settings::ProjectProxyAuth.new("basic", "alice", "project-only-secret")
        Gori::Settings.save.should be_true
        raw = File.read(Gori::Settings.path)
        raw.includes?("10.9.9.9").should be_false
        raw.includes?("9100").should be_false
        raw.includes?("corp:8888").should be_false
        raw.includes?("project-only.test").should be_false
        raw.includes?("project-only-secret").should be_false
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        reset_net
      end
    end
  end

  describe ".upstream_proxy_port_error" do
    it "accepts blank / no-port / valid ports (incl. bracketed IPv6)" do
      Gori::Settings.upstream_proxy_port_error("").should be_nil
      Gori::Settings.upstream_proxy_port_error("proxy.local").should be_nil
      Gori::Settings.upstream_proxy_port_error("proxy.local:3128").should be_nil
      Gori::Settings.upstream_proxy_port_error("[::1]:8080").should be_nil
    end

    it "rejects a non-numeric / out-of-range explicit port" do
      Gori::Settings.upstream_proxy_port_error("proxy:8O80").should_not be_nil
      Gori::Settings.upstream_proxy_port_error("proxy:99999").should_not be_nil
    end
  end

  # #538 — the ONE loader every surface that opens a project store calls. Session.open passes
  # bind: true (it listens), CLI::Run.open_store and the MCP bind path pass bind: false.
  describe ".load_project_network" do
    # Nothing validates a row on the way OUT of the store — an older gori or a hand edit wrote
    # it — so the read applies the floors the global section's load does: a 0 timeout was a
    # zero-second dial on every request, and a port past 65535 failed every rebind.
    it "reads out-of-range rows under the same floors as the global section" do
      with_net_store do |store|
        reset_net
        store.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, "99999")
        store.set_setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY, "0")
        store.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, "-5")
        store.set_setting(Gori::Settings::PROJECT_CAPTURE_MAX_KEY, "999999")

        Gori::Settings.load_project_network(store, bind: true)

        Gori::Settings.project_bind_port.should be_nil
        Gori::Settings.effective_bind_port.should eq(8070)
        Gori::Settings.effective_connect_timeout_secs.should eq(1)
        Gori::Settings.effective_io_timeout_secs.should eq(1)
        Gori::Settings.effective_capture_max_mib.should eq(Gori::Settings::MAX_CAPTURE_MAX_MIB)
      ensure
        reset_net
      end
    end

    it "keeps the global bind port when the file holds one past 65535" do
      dir = File.tempname("gori-settings-port")
      Dir.mkdir_p(dir)
      prev = ENV["GORI_HOME"]?
      begin
        reset_net
        ENV["GORI_HOME"] = dir
        File.write(Gori::Settings.path, %({"network":{"bind_port":99999}}))
        Gori::Settings.load
        Gori::Settings.bind_port.should eq(8070)
      ensure
        prev ? (ENV["GORI_HOME"] = prev) : ENV.delete("GORI_HOME")
        FileUtils.rm_rf(dir)
        reset_net
      end
    end

    it "installs every key with bind: true, including the destination and proxy credentials" do
      with_net_store do |store|
        reset_net
        auth = Gori::Settings::ProjectProxyAuth.new("basic", "alice", "s3cret")
        store.set_setting(Gori::Settings::PROJECT_BIND_HOST_KEY, "0.0.0.0")
        store.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, "9100")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "jump:8888")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY, "*.example.com")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, auth.to_json)
        store.set_setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY, "7")
        store.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, "9")
        store.set_setting(Gori::Settings::PROJECT_CAPTURE_MAX_KEY, "16")

        Gori::Settings.load_project_network(store, bind: true)

        Gori::Settings.effective_bind_host.should eq("0.0.0.0")
        Gori::Settings.effective_bind_port.should eq(9100)
        Gori::Settings.effective_upstream_proxy.should eq("jump:8888")
        Gori::Settings.effective_project_upstream_destination.should eq("*.example.com")
        Gori::Settings.effective_connect_timeout_secs.should eq(7)
        Gori::Settings.effective_io_timeout_secs.should eq(9)
        Gori::Settings.effective_capture_max_mib.should eq(16)
        # The routing decision Upstream.dial actually consults, not just the scalar.
        route = Gori::Settings.upstream_route("example.com")
        route.direct?.should be_true
        route = Gori::Settings.upstream_route("api.example.com")
        {route.kind, route.host, route.port}.should eq({"http", "jump", 8888})
        {route.username, route.password}.should eq({"alice", "s3cret"})
      ensure
        reset_net
      end
    end

    # MCP `switch_project unbind:true` (#1558): an unbound server still dials OAST collectors,
    # and must not leave through the old project's jump host on its credentials.
    it "with a nil store clears every override, a stale credential error included" do
      with_net_store do |store|
        reset_net
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "jump:8888")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, "{malformed")
        store.set_setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY, "7")
        Gori::Settings.load_project_network(store, bind: true)
        Gori::Settings.project_upstream_auth_error.should_not be_nil

        Gori::Settings.load_project_network(nil, bind: false)

        Gori::Settings.project_upstream_proxy.should be_nil
        Gori::Settings.project_upstream_auth.should be_nil
        Gori::Settings.project_upstream_auth_error.should be_nil
        Gori::Settings.project_connect_timeout_secs.should be_nil
        Gori::Settings.upstream_route("api.example.com").host.should_not eq("jump")
      ensure
        reset_net
      end
    end

    # The whole point of the named flag: a headless command that never opens a socket must
    # not end up holding a bind address, because effective_bind_* is also read for display
    # and for the listeners duplicate check.
    it "with bind: false applies the outbound/capture keys and CLEARS the two bind keys" do
      with_net_store do |store|
        reset_net
        auth = Gori::Settings::ProjectProxyAuth.new("basic", "alice", "s3cret")
        store.set_setting(Gori::Settings::PROJECT_BIND_HOST_KEY, "0.0.0.0")
        store.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, "9100")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "jump:8888")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, auth.to_json)
        store.set_setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY, "7")
        store.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, "9")
        store.set_setting(Gori::Settings::PROJECT_CAPTURE_MAX_KEY, "16")
        # Pre-set, so "cleared" is distinguishable from "never assigned".
        Gori::Settings.project_bind_host = "10.9.9.9"
        Gori::Settings.project_bind_port = 9999

        Gori::Settings.load_project_network(store, bind: false)

        Gori::Settings.project_bind_host.should be_nil
        Gori::Settings.project_bind_port.should be_nil
        Gori::Settings.effective_bind_host.should eq("127.0.0.1") # the global
        Gori::Settings.effective_bind_port.should eq(8070)
        Gori::Settings.effective_upstream_proxy.should eq("jump:8888")
        route = Gori::Settings.upstream_route("example.com")
        {route.username, route.password}.should eq({"alice", "s3cret"})
        Gori::Settings.effective_connect_timeout_secs.should eq(7)
        Gori::Settings.effective_io_timeout_secs.should eq(9)
        Gori::Settings.effective_capture_max_mib.should eq(16)
      ensure
        reset_net
      end
    end

    # A process global: switching projects (MCP switch_project, the TUI picker) must not
    # carry the previous project's jump host into the next one.
    it "assigns nil for absent rows, so a project with no pins falls back to the globals" do
      with_net_store do |store|
        reset_net
        Gori::Settings.upstream_proxy = "glob:3128"
        # Whatever the previously-bound project left behind.
        Gori::Settings.project_upstream_proxy = "stale:8888"
        Gori::Settings.project_upstream_destination = "stale.test"
        Gori::Settings.project_upstream_auth = Gori::Settings::ProjectProxyAuth.new("basic", "stale", "old")
        Gori::Settings.project_connect_timeout_secs = 7
        Gori::Settings.project_capture_max_mib = 16

        Gori::Settings.load_project_network(store, bind: true)

        Gori::Settings.project_upstream_proxy.should be_nil
        Gori::Settings.project_upstream_destination.should be_nil
        Gori::Settings.effective_project_upstream_destination.should eq("*")
        Gori::Settings.project_upstream_auth.should be_nil
        Gori::Settings.project_upstream_auth_error.should be_nil
        Gori::Settings.project_connect_timeout_secs.should be_nil
        Gori::Settings.project_capture_max_mib.should be_nil
        Gori::Settings.effective_upstream_proxy.should eq("glob:3128")
        Gori::Settings.effective_connect_timeout_secs.should eq(Gori::Settings::DEFAULT_CONNECT_TIMEOUT_SECS)
        Gori::Settings.effective_capture_max_mib.should eq(Gori::Settings::DEFAULT_CAPTURE_MAX_MIB)
      ensure
        reset_net
      end
    end

    # An unparseable hand-edited row reads as "unset" (to_i? → nil) rather than raising and
    # taking the whole project open down with it. Matches how the TUI editor's values arrive.
    it "treats a non-numeric row as unset" do
      with_net_store do |store|
        reset_net
        store.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, "nine-thousand")
        store.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, "")
        Gori::Settings.load_project_network(store, bind: true)
        Gori::Settings.project_bind_port.should be_nil
        Gori::Settings.project_io_timeout_secs.should be_nil
        Gori::Settings.effective_bind_port.should eq(8070)
      ensure
        reset_net
      end
    end

    # "" is an explicit "go direct", which must beat a non-blank global — the nil-vs-empty
    # distinction the loader has to preserve when it reads the row back off disk.
    it "preserves an explicit empty upstream row as direct" do
      with_net_store do |store|
        reset_net
        Gori::Settings.upstream_proxy = "glob:3128"
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "")
        Gori::Settings.load_project_network(store, bind: true)
        Gori::Settings.effective_upstream_proxy.should eq("")
        Gori::Settings.upstream_route("example.com").direct?.should be_true
      ensure
        reset_net
      end
    end

    it "fails closed on malformed or orphaned project proxy authentication" do
      with_net_store do |store|
        reset_net
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, %({"method":"basic","username":"alice"}))
        Gori::Settings.load_project_network(store, bind: true)

        route = Gori::Settings.upstream_route("example.com")
        route.invalid?.should be_true
        route.configuration_error.to_s.should contain("malformed")

        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY,
          Gori::Settings::ProjectProxyAuth.new("basic", "alice", "secret").to_json)
        Gori::Settings.load_project_network(store, bind: true)
        route = Gori::Settings.upstream_route("example.com")
        route.invalid?.should be_true
        route.configuration_error.to_s.should contain("no project upstream proxy")

        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "socks5://proxy.test:1080")
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY,
          Gori::Settings::ProjectProxyAuth.new("basic", "alice", "secret").to_json)
        Gori::Settings.load_project_network(store, bind: true)
        route = Gori::Settings.upstream_route("example.com")
        route.invalid?.should be_true
        route.configuration_error.to_s.should contain("does not match the socks5 proxy")
      ensure
        reset_net
      end
    end
  end

  describe ".build_project_proxy_auth" do
    it "chooses Basic for HTTP and RFC 1929 for SOCKS5" do
      basic, basic_error = Gori::Settings.build_project_proxy_auth("http://proxy.test:8080", true, "alice", "secret")
      basic_error.should be_nil
      basic.try(&.method).should eq("basic")

      socks, socks_error = Gori::Settings.build_project_proxy_auth("socks5h://proxy.test:1080", true, "bob", "pass")
      socks_error.should be_nil
      socks.try(&.method).should eq("socks5")
    end

    it "rejects credentials that cannot be encoded safely" do
      _, error = Gori::Settings.build_project_proxy_auth("proxy.test:8080", true, "a:b", "secret")
      error.to_s.should contain("cannot contain ':'")

      _, error = Gori::Settings.build_project_proxy_auth("socks5://proxy.test", true, "bob", "")
      error.to_s.should contain("1-255 bytes")
    end

    it "redacts the password from string and inspection output" do
      auth = Gori::Settings::ProjectProxyAuth.new("basic", "alice", "do-not-print")
      auth.to_s.should_not contain("do-not-print")
      auth.inspect.should_not contain("do-not-print")
      auth.to_json.should contain("do-not-print")
    end
  end

  describe ".upstream_destination_error" do
    it "accepts the shared host wildcard dialect and IP literals" do
      ["*", "example.com", "*.example.com", "10.*", "127.0.0.1", "::1", "[::1]"].each do |value|
        Gori::Settings.upstream_destination_error(value).should be_nil
      end
    end

    # Underscore names are not legal DNS, but the scope editor this dialect is shared with has
    # always taken them and internal networks use them. Since the same validator runs over
    # EXISTING upstream_rules at load — where one rejected rule refuses every route — rejecting
    # them would brick egress on upgrade for a pattern gori itself accepted.
    it "accepts underscore labels the shared scope dialect already matches" do
      ["internal_api.corp", "_service._tcp.corp.test", "*_staging.test"].each do |value|
        Gori::Settings.upstream_destination_error(value).should be_nil
      end
      rule = Gori::Settings::UpstreamRule.new("internal_api.corp", "http", "proxy.test:8080")
      Gori::Settings.upstream_rule_error(rule).should be_nil
    end

    it "rejects values that cannot match a bare destination host" do
      ["", "https://example.com", "example.com/path", "example.com:443", "bad host", "[::1]:443"].each do |value|
        Gori::Settings.upstream_destination_error(value).should_not be_nil
      end
    end
  end

  describe ".save_project_network" do
    it "pins an inherited proxy when saving auth and removes both pins when auth is disabled" do
      with_net_store do |store|
        reset_net
        Gori::Settings.upstream_proxy = "http://proxy.test:8080"
        auth = Gori::Settings::ProjectProxyAuth.new("basic", "alice", "secret")
        config = Gori::Settings::ProjectNetworkConfig.new(
          "127.0.0.1", 8070, "http://proxy.test:8080", auth, 30, 30, 2, "*.example.test"
        )

        Gori::Settings.save_project_network(store, config).should be_true
        # Equal-to-global normally deletes a project row. Auth is the exception: its address
        # must remain pinned so a later global edit cannot move the credential.
        store.setting(Gori::Settings::PROJECT_UPSTREAM_KEY).should eq("http://proxy.test:8080")
        store.setting(Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY).should eq("*.example.test")
        stored = store.setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY).not_nil!
        stored.should contain("secret")
        Gori::Settings.project_upstream_proxy.should eq("http://proxy.test:8080")
        Gori::Settings.upstream_route("example.test").direct?.should be_true
        Gori::Settings.upstream_route("api.example.test").username.should eq("alice")

        without_auth = config.copy_with(auth: nil, destination_host: "*")
        Gori::Settings.save_project_network(store, without_auth).should be_true
        store.setting(Gori::Settings::PROJECT_UPSTREAM_KEY).should be_nil
        store.setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY).should be_nil
        store.setting(Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY).should be_nil
        Gori::Settings.project_upstream_proxy.should be_nil
        Gori::Settings.project_upstream_destination.should be_nil
        Gori::Settings.project_upstream_auth.should be_nil
      ensure
        reset_net
      end
    end

    # The pane re-submits every field it displayed, so a save of the connect timeout also hands
    # back the upstream it showed. A `gori run project network set upstream_proxy=` pin (dial
    # DIRECT) beside a blank global equals the global, and folding it to "inherit" sent the
    # project through `upstream_rules` instead — a routing change nobody asked for.
    it "keeps a pin the pane re-submits unchanged, even when it equals the global" do
      with_net_store do |store|
        reset_net
        previous_rules = Gori::Settings.upstream_rules
        Gori::Settings.upstream_rules = [Gori::Settings::UpstreamRule.new("*", "http", "corp.test:3128")]
        store.set_setting(Gori::Settings::PROJECT_UPSTREAM_KEY, "").should be_true
        store.set_setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY, Gori::Settings.io_timeout_secs.to_s).should be_true
        Gori::Settings.load_project_network(store, bind: true)
        Gori::Settings.upstream_route("target.test").direct?.should be_true

        config = Gori::Settings::ProjectNetworkConfig.new(
          "127.0.0.1", 8070, "", nil, 7, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib
        )
        Gori::Settings.save_project_network(store, config).should be_true
        store.setting(Gori::Settings::PROJECT_UPSTREAM_KEY).should eq("")
        store.setting(Gori::Settings::PROJECT_IO_TIMEOUT_KEY).should eq(Gori::Settings.io_timeout_secs.to_s)
        store.setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY).should eq("7")
        Gori::Settings.upstream_route("target.test").direct?.should be_true
        # The live layer reads the same rows the store got.
        Gori::Settings.project_upstream_proxy.should eq("")
        Gori::Settings.project_io_timeout_secs.should eq(Gori::Settings.io_timeout_secs)
        # A value equal to the global on a row that held something else still folds to inherit.
        Gori::Settings.save_project_network(store, config.copy_with(connect_secs: Gori::Settings.connect_timeout_secs)).should be_true
        store.setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY).should be_nil
        Gori::Settings.project_connect_timeout_secs.should be_nil
      ensure
        Gori::Settings.upstream_rules = previous_rules if previous_rules
        reset_net
      end
    end

    # A blanked field says "inherit" outright, where the same value re-submitted does not.
    it "drops a pin the pane blanked, even one that equals the global" do
      with_net_store do |store|
        reset_net
        port = Gori::Settings.bind_port
        store.set_setting(Gori::Settings::PROJECT_BIND_PORT_KEY, port.to_s).should be_true
        Gori::Settings.load_project_network(store, bind: true)
        config = Gori::Settings::ProjectNetworkConfig.new(
          Gori::Settings.bind_host, port, "", nil, 7, Gori::Settings.io_timeout_secs, Gori::Settings.capture_max_mib
        )
        Gori::Settings.save_project_network(store, config).should be_true
        store.setting(Gori::Settings::PROJECT_BIND_PORT_KEY).should eq(port.to_s)

        blanked = config.copy_with(inherit: [Gori::Settings::PROJECT_BIND_PORT_KEY])
        Gori::Settings.save_project_network(store, blanked).should be_true
        store.setting(Gori::Settings::PROJECT_BIND_PORT_KEY).should be_nil
        Gori::Settings.project_bind_port.should be_nil
        store.setting(Gori::Settings::PROJECT_CONNECT_TIMEOUT_KEY).should eq("7")
      ensure
        reset_net
      end
    end

    # The pin, the credential and the destination gate are one decision about where this
    # project's traffic goes. Written as three tasks, a busy row could commit the credential
    # beside the address the project used to have — and the next open would send the secret
    # there — so they share one writer task, sets and deletes together.
    it "writes the pin, its credential and the destination gate in one store task" do
      with_net_store do |store|
        reset_net
        store.set_settings([
          {Gori::Settings::PROJECT_UPSTREAM_KEY, "http://old.test:8080".as(String?)},
          {Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, %({"method":"basic","username":"a","password":"b"}).as(String?)},
        ] of {String, String?}).should be_true

        store.set_settings([
          {Gori::Settings::PROJECT_UPSTREAM_KEY, "http://new.test:8080".as(String?)},
          {Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY, nil.as(String?)},
          {Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY, "*.example.test".as(String?)},
        ] of {String, String?}).should be_true
        store.setting(Gori::Settings::PROJECT_UPSTREAM_KEY).should eq("http://new.test:8080")
        store.setting(Gori::Settings::PROJECT_UPSTREAM_AUTH_KEY).should be_nil
        store.setting(Gori::Settings::PROJECT_UPSTREAM_DESTINATION_KEY).should eq("*.example.test")
      ensure
        reset_net
      end
    end
  end

  describe ".bind_host_error" do
    it "accepts blank, IPv4/IPv6 literals, and plausible hostnames" do
      Gori::Settings.bind_host_error("").should be_nil # caller defaults blank
      Gori::Settings.bind_host_error("127.0.0.1").should be_nil
      Gori::Settings.bind_host_error("0.0.0.0").should be_nil
      Gori::Settings.bind_host_error("::").should be_nil
      Gori::Settings.bind_host_error("::1").should be_nil
      Gori::Settings.bind_host_error("localhost").should be_nil
      Gori::Settings.bind_host_error("proxy.example.com").should be_nil
    end

    it "rejects a malformed IP typo and a string no host can contain" do
      Gori::Settings.bind_host_error("999.999.999.999").should_not be_nil
      Gori::Settings.bind_host_error("invalid_ip").should_not be_nil
      Gori::Settings.bind_host_error("1.2.3").should_not be_nil
      Gori::Settings.bind_host_error("gg::1").should_not be_nil
    end
  end
end

# #440: three keys promoted from global-only to per-project. The assertions go through the
# three LIVE helpers (connect_timeout / io_timeout / capture_max), not the effective_* readers,
# because those helpers are what every functional read in the codebase actually calls — testing
# the readers alone would pass even if the helpers had been left pointing at the global value.
describe "per-project network overrides" do
  it "prefers the project value and falls back to the global when unset" do
    Gori::Settings.connect_timeout_secs = 30
    Gori::Settings.io_timeout_secs = 30
    Gori::Settings.capture_max_mib = 2

    Gori::Settings.connect_timeout.should eq(30.seconds)
    Gori::Settings.io_timeout.should eq(30.seconds)
    Gori::Settings.capture_max.should eq(2 * 1024 * 1024)

    Gori::Settings.project_connect_timeout_secs = 5
    Gori::Settings.project_io_timeout_secs = 120
    Gori::Settings.project_capture_max_mib = 20

    Gori::Settings.connect_timeout.should eq(5.seconds)
    Gori::Settings.io_timeout.should eq(120.seconds)
    Gori::Settings.capture_max.should eq(20 * 1024 * 1024)
  ensure
    Gori::Settings.project_connect_timeout_secs = nil
    Gori::Settings.project_io_timeout_secs = nil
    Gori::Settings.project_capture_max_mib = nil
    Gori::Settings.connect_timeout_secs = Gori::Settings::DEFAULT_CONNECT_TIMEOUT_SECS
    Gori::Settings.io_timeout_secs = Gori::Settings::DEFAULT_IO_TIMEOUT_SECS
    Gori::Settings.capture_max_mib = Gori::Settings::DEFAULT_CAPTURE_MAX_MIB
  end

  # Clearing the override must restore inheritance, so a later global edit propagates — the
  # reason the Project pane deletes a KV key that equals the global instead of storing it.
  it "resumes inheriting once the override is cleared" do
    Gori::Settings.io_timeout_secs = 30
    Gori::Settings.project_io_timeout_secs = 99
    Gori::Settings.io_timeout.should eq(99.seconds)
    Gori::Settings.project_io_timeout_secs = nil
    Gori::Settings.io_timeout_secs = 45 # a later global edit
    Gori::Settings.io_timeout.should eq(45.seconds)
  ensure
    Gori::Settings.project_io_timeout_secs = nil
    Gori::Settings.io_timeout_secs = Gori::Settings::DEFAULT_IO_TIMEOUT_SECS
  end

  # The Int32 clamp has to live at the EFFECTIVE layer: a hand-edited project value reaches
  # capture_max the same way a global one does, and an unclamped one overflows the proxy hot path.
  it "clamps an out-of-range project capture cap, not just the global one" do
    Gori::Settings.project_capture_max_mib = 99_999
    Gori::Settings.capture_max.should eq(Gori::Settings::MAX_CAPTURE_MAX_MIB * 1024 * 1024)
  ensure
    Gori::Settings.project_capture_max_mib = nil
  end
end

# A list in the global wordlist catalog is remembered by NAME (#1353), whichever spelling it was
# picked or stored under, and anything else is remembered exactly as given.
describe "Settings wordlist history and the catalog" do
  around_each do |example|
    Gori::Settings.fuzz_recent_wordlists = [] of String
    Gori::Settings.fuzz_favorite_wordlists = [] of String
    with_wordlist_home { |_| example.run }
    Gori::Settings.fuzz_recent_wordlists = [] of String
    Gori::Settings.fuzz_favorite_wordlists = [] of String
  end

  it "canonicalizes an absolute path into the catalog to its name and leaves everything else alone" do
    dir = Gori::Paths.wordlists_dir
    Gori::Settings.canonical_wordlist(File.join(dir, "common.txt")).should eq("common.txt")
    Gori::Settings.canonical_wordlist("  #{File.join(dir, "common.txt")}  ").should eq("common.txt")
    Gori::Settings.canonical_wordlist("common.txt").should eq("common.txt")
    Gori::Settings.canonical_wordlist("/tmp/common.txt").should eq("/tmp/common.txt")
    Gori::Settings.canonical_wordlist("./common.txt").should eq("./common.txt")
    # a subdirectory of the catalog, a hidden file and a name the catalog cannot address are paths
    Gori::Settings.canonical_wordlist(File.join(dir, "sub", "x.txt")).should eq(File.join(dir, "sub", "x.txt"))
    Gori::Settings.canonical_wordlist(File.join(dir, ".hidden")).should eq(File.join(dir, ".hidden"))
    Gori::Settings.canonical_wordlist(File.join(dir, "trailing.")).should eq(File.join(dir, "trailing."))
    # a sibling directory that merely shares the prefix is not the catalog
    Gori::Settings.canonical_wordlist("#{dir}-other/x.txt").should eq("#{dir}-other/x.txt")
  end

  it "records a catalog pick by name, and an absolute spelling of it is the same entry" do
    dir = Gori::Paths.wordlists_dir
    Gori::Settings.record_recent_wordlist(File.join(dir, "common.txt"))
    Gori::Settings.fuzz_recent_wordlists.should eq(["common.txt"])
    Gori::Settings.record_recent_wordlist("/tmp/other.txt")
    Gori::Settings.record_recent_wordlist("common.txt")
    Gori::Settings.fuzz_recent_wordlists.should eq(["common.txt", "/tmp/other.txt"])
  end

  it "replaces an entry an older gori stored as the absolute path instead of listing it twice" do
    dir = Gori::Paths.wordlists_dir
    Gori::Settings.fuzz_recent_wordlists = ["/tmp/other.txt", File.join(dir, "common.txt")]
    Gori::Settings.record_recent_wordlist("common.txt")
    Gori::Settings.fuzz_recent_wordlists.should eq(["common.txt", "/tmp/other.txt"])
  end

  it "treats a path and the name of the same catalog list as one favorite" do
    dir = Gori::Paths.wordlists_dir
    Gori::Settings.fuzz_favorite_wordlists = [File.join(dir, "common.txt")] # stored by an older gori
    Gori::Settings.favorite_wordlist?("common.txt").should be_true
    Gori::Settings.favorite_wordlist?(File.join(dir, "common.txt")).should be_true
    Gori::Settings.favorite_wordlist?("other.txt").should be_false
    # toggling by the name removes the old spelling, rather than adding a second entry
    Gori::Settings.toggle_favorite_wordlist("common.txt").should be_false
    Gori::Settings.fuzz_favorite_wordlists.should be_empty
    Gori::Settings.toggle_favorite_wordlist(File.join(dir, "common.txt")).should be_true
    Gori::Settings.fuzz_favorite_wordlists.should eq(["common.txt"])
  end

  # A bare name reads the working directory first. Where a file of that name sits beside the
  # catalog's list, the PATH is what keeps meaning "the catalog list", so it is what is stored —
  # while the key stays the name, so it is still one entry however it was written.
  it "remembers the path, not the name, of a catalog list a working-directory file shadows" do
    path = File.join(Gori::Paths.wordlists_dir, "common.txt")
    Gori::WordlistCatalog.save_values("common.txt", ["a"])
    Gori::Settings.remembered_wordlist(path).should eq("common.txt") # nothing shadows it: the name is enough
    File.write("common.txt", "cwd copy\n")
    Gori::Settings.remembered_wordlist(path).should eq(path)
    Gori::Settings.remembered_wordlist("common.txt").should eq("common.txt") # a bare name stays as typed
    Gori::Settings.remembered_wordlist("/tmp/x.txt").should eq("/tmp/x.txt")
    Gori::Settings.record_recent_wordlist(path)
    Gori::Settings.fuzz_recent_wordlists.should eq([path])
    Gori::Settings.record_recent_wordlist(path) # the same pick again changes nothing
    Gori::Settings.fuzz_recent_wordlists.should eq([path])
    Gori::Settings.record_recent_wordlist("common.txt") # same key: replaces, never lists it twice
    Gori::Settings.fuzz_recent_wordlists.should eq(["common.txt"])
  end

  it "keeps a path outside the catalog exactly as given" do
    Gori::Settings.toggle_favorite_wordlist("/home/me/lists/api.txt").should be_true
    Gori::Settings.fuzz_favorite_wordlists.should eq(["/home/me/lists/api.txt"])
    Gori::Settings.favorite_wordlist?("api.txt").should be_false # a bare name is not that path
  end
end

# Windows PowerShell 5.1's `-Encoding UTF8` and Notepad's "UTF-8 with BOM" both lead the file
# with U+FEFF, which `JSON.parse` refuses: the whole file read as corrupt, and the next save
# replaced it with defaults.
describe "a settings file that starts with a UTF-8 BOM" do
  it "loads, and a BOM'd peer write merges instead of reading as corrupt" do
    previous = {Gori::Settings.wrap_lines?, Gori::Settings.notify_bell?, Gori::Settings.warning_io}
    with_recovery_path do |path|
      Gori::Settings.warning_io = nil
      File.write(path, "﻿" + %({"display":{"wrap_lines":true}}))
      Gori::Settings.load
      Gori::Settings.load_degraded?.should be_false
      Gori::Settings.wrap_lines?.should be_true
      File.write(path, "﻿" + %({"display":{"wrap_lines":true},"notifications":{"bell":false}}))
      Gori::Settings.wrap_lines = false
      Gori::Settings.save.should be_true
      File.exists?("#{path}.corrupt").should be_false
      written = JSON.parse(File.read(path))
      written["display"]["wrap_lines"].as_bool.should be_false
      written["notifications"]["bell"].as_bool.should be_false
    end
  ensure
    previous.try { |p| Gori::Settings.wrap_lines, Gori::Settings.notify_bell, Gori::Settings.warning_io = p }
  end
end
