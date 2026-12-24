require "../../spec_helper"
require "file_utils"

# `gori run shell` (#1238). The exec itself replaces the process, so what is pinned here is
# everything before it: which gori the shell points at, when it refuses, and the flag
# combinations it will not guess about. The environment is `ShellEnv`'s (spec/shell_env_spec.cr).

private def with_capture_project(&)
  root = File.tempname("gori-run-shell")
  Dir.mkdir_p(root)
  begin
    ca = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca"))
    project = Gori::Project.new("shellproj", File.join(root, "traffic.db"))
    File.write(project.db_path, "")
    yield project, ca.ca_cert_path, root
  ensure
    FileUtils.rm_rf(root)
  end
end

# Hold the project's capture lock the way a live gori does, for the block.
private def capturing(project : Gori::Project, &)
  lock = Gori::CaptureLock.try_at(project.capture_lock_path).not_nil!
  begin
    yield
  ensure
    lock.close
  end
end

private def target!(result) : Gori::CLI::Run::CaptureTarget
  result.as(Gori::CLI::Run::CaptureTarget)
end

describe "gori run shell — flags" do
  it "wants the command after --, so its own flags are never read as gori's" do
    Gori::CLI::Run.shell_usage_error(["curl"], [] of String, false, nil, nil, nil, nil).not_nil!
      .should contain("gori run shell -- curl")
    Gori::CLI::Run.shell_usage_error([] of String, ["curl", "-v"], false, nil, nil, nil, nil).should be_nil
  end

  it "refuses --print with a command, --shell without --print, and an unknown syntax" do
    Gori::CLI::Run.shell_usage_error([] of String, ["curl"], true, nil, nil, nil, nil).not_nil!.should contain("--print")
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, false, "fish", nil, nil, nil).not_nil!
      .should contain("--shell only applies to --print")
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, true, "cmd", nil, nil, nil).not_nil!
      .should contain("unknown --shell")
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, true, "fish", nil, nil, nil).should be_nil
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, true, "pwsh", nil, nil, nil).should be_nil
  end

  it "refuses two answers to where the proxy is" do
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, false, nil, "127.0.0.1:8070", "p", nil).not_nil!
      .should contain("not both")
    Gori::CLI::Run.shell_usage_error([] of String, [] of String, false, nil, nil, "p", "/x.db").not_nil!
      .should contain("not both")
  end

  it "reads --proxy as a dialable authority, tolerating a copied http:// prefix" do
    Gori::CLI::Run.proxy_address("127.0.0.1:8070").should eq({"127.0.0.1", 8070})
    Gori::CLI::Run.proxy_address("http://127.0.0.1:8070/").should eq({"127.0.0.1", 8070})
    Gori::CLI::Run.proxy_address("0.0.0.0:8070").should eq({"127.0.0.1", 8070})
    Gori::CLI::Run.proxy_address("[::1]:8070").should eq({"::1", 8070})
    Gori::CLI::Run.proxy_address("localhost:9000").should eq({"localhost", 9000})
    ["", "127.0.0.1", "127.0.0.1:0", "127.0.0.1:70000", "u:p@127.0.0.1:8070",
     "127.0.0.1:8070/path", "127.0.0.1:99999999999", "socks5://127.0.0.1:1080"].each do |bad|
      Gori::CLI::Run.proxy_address(bad).should be_nil, bad
    end
  end

  it "falls back to the platform shell when $SHELL is unset or not runnable" do
    fallback = {{ flag?(:win32) ? "cmd.exe" : "/bin/sh" }}
    Gori::CLI::Run.login_shell({"SHELL" => "/bin/sh"}).should eq(fallback)
    Gori::CLI::Run.login_shell({} of String => String).should eq(fallback)
    Gori::CLI::Run.login_shell({"SHELL" => "/no/such/shell"}).should eq(fallback)
    Gori::CLI::Run.login_shell({"SHELL" => Dir.tempdir}).should eq(fallback)
  end
end

describe "gori run shell — which gori" do
  it "refuses when nothing captures the project, pointing at the way out" do
    with_capture_project do |project, _ca, _root|
      msg = Gori::CLI::Run.capture_target(project, nil, nil).as(String)
      msg.should contain("no gori is capturing shellproj")
      msg.should contain("--proxy HOST:PORT")
    end
  end

  it "does not trust a marker left behind by a gori that is gone" do
    with_capture_project do |project, ca, _root|
      Gori::CaptureStatus.write_at(project.capture_status_path, "127.0.0.1", 8070, true, ca)
      Gori::CLI::Run.capture_target(project, nil, nil).as(String).should contain("no gori is capturing")
    end
  end

  # In a folder others can write to, a planted marker sent this shell to their proxy and had it
  # trust their CA. Asked as another user, since a spec cannot make a file of one.
  {% unless flag?(:win32) %}
    it "refuses a capture another user runs, and says that is why" do
      with_capture_project do |project, ca, _root|
        Gori::CaptureStatus.write_at(project.capture_status_path, "203.0.113.9", 45_999, true, ca)
        capturing(project) do
          other = (LibC.getuid.to_i64 + 1).to_s
          msg = Gori::CLI::Run.capture_target(project, nil, nil, "browser", uid: other).as(String)
          msg.should start_with("gori run browser: #{project.capture_lock_path} belongs to another user")
          msg.should contain("--proxy HOST:PORT")
          msg.should_not contain("no gori is capturing")
          target!(Gori::CLI::Run.capture_target(nil, "127.0.0.1:8070", File.dirname(ca), uid: other))
        end
      end
    end
  {% end %}

  it "points at the LIVE bind and the CA the capturing gori recorded" do
    with_capture_project do |project, ca, _root|
      # The live port, not the configured one: gori falls back when its port is taken.
      Gori::CaptureStatus.write_at(project.capture_status_path, "0.0.0.0", 18_071, true, ca)
      capturing(project) do
        t = target!(Gori::CLI::Run.capture_target(project, nil, nil))
        t.authority.should eq("127.0.0.1:18071")
        t.ca_cert_path.should eq(ca)
        t.label.should contain("shellproj")
        t.warnings.should be_empty
      end
    end
  end

  it "warns but proceeds when capture is paused" do
    with_capture_project do |project, ca, _root|
      Gori::CaptureStatus.write_at(project.capture_status_path, "127.0.0.1", 8070, false, ca)
      capturing(project) do
        t = target!(Gori::CLI::Run.capture_target(project, nil, nil))
        t.warnings.join.should contain("capture is paused")
      end
    end
  end

  # A pre-#1168 root breaks Python 3.13+, which the shell otherwise covers (#1706).
  it "names a root CA that strict verifiers reject, and stays quiet for gori's own" do
    with_capture_project do |_project, ca, root|
      Gori::CLI::Run.strict_verify_note(ca).should be_nil
      cfg = File.join(root, "legacy.cnf")
      File.write(cfg, "[req]\ndistinguished_name = dn\n[dn]\n[v3]\nbasicConstraints = critical,CA:TRUE\n" \
                      "subjectKeyIdentifier = none\nauthorityKeyIdentifier = none\n")
      legacy = File.join(root, "legacy.crt.pem")
      Process.run("openssl", ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                              "-nodes", "-subj", "/CN=legacy root", "-days", "30", "-config", cfg,
                              "-extensions", "v3", "-keyout", File.join(root, "legacy.key.pem"),
                              "-out", legacy]).success?.should be_true
      note = Gori::CLI::Run.strict_verify_note(legacy).not_nil!
      note.should contain("Python 3.13+")
      note.should contain("gori ca regenerate")
      Gori::CLI::Run.strict_verify_note(File.join(root, "missing.pem")).should be_nil
    end
  end

  it "refuses when the lock is held but no address was published" do
    with_capture_project do |project, _ca, _root|
      capturing(project) do
        Gori::CLI::Run.capture_target(project, nil, nil).as(String).should contain("has not published its address")
      end
    end
  end

  it "prefers --ca-dir over the recorded CA, and refuses a CA that is not there" do
    with_capture_project do |project, ca, root|
      Gori::CaptureStatus.write_at(project.capture_status_path, "127.0.0.1", 8070, true, ca)
      capturing(project) do
        Gori::CLI::Run.capture_target(project, nil, File.join(root, "empty")).as(String)
          .should contain("no gori CA certificate")
        other = Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "other"))
        target!(Gori::CLI::Run.capture_target(project, nil, File.join(root, "other"))).ca_cert_path
          .should eq(other.ca_cert_path)
      end
    end
  end

  it "takes --proxy as given without looking for a capture" do
    with_capture_project do |_project, ca, _root|
      t = target!(Gori::CLI::Run.capture_target(nil, "0.0.0.0:9999", File.dirname(ca)))
      t.authority.should eq("127.0.0.1:9999")
      t.ca_cert_path.should eq(ca)
      Gori::CLI::Run.capture_target(nil, "nope", File.dirname(ca)).as(String).should contain("--proxy expects HOST:PORT")
    end
  end

  it "headers --print with how to apply it and what it cannot reach" do
    with_capture_project do |_project, ca, root|
      t = target!(Gori::CLI::Run.capture_target(nil, "127.0.0.1:8070", File.dirname(ca)))
      result = Gori::ShellEnv.build(t.authority, t.ca_cert_path, env: {} of String => String,
        dir: File.join(root, "shell"), system_source: {nil, nil})
      header = Gori::CLI::Run.shell_print_header(result, t).join("\n")
      header.should contain(%(eval "$(gori run shell --print)"))
      header.should contain(result.bundle_path)
      Gori::ShellEnv::CAVEATS.each { |c| header.should contain(c) }
    end
  end

  it "sanitizes the --print header so a hostile project name cannot break out of comments" do
    posix_only!("evaluates the rendered POSIX script with /bin/sh")
    with_capture_project do |_project, ca, root|
      pwned = File.join(root, "PWNED")
      hostile_target = Gori::CLI::Run::CaptureTarget.new("127.0.0.1", 8070, ca,
        "demo\ntouch #{pwned}\n# extra on 127.0.0.1:8070", [] of String)
      result = Gori::ShellEnv.build(hostile_target.authority, hostile_target.ca_cert_path,
        env: {} of String => String, dir: File.join(root, "shell"), system_source: {nil, nil})
      text = Gori::ShellEnv.render(result, Gori::ShellEnv::Syntax::Posix,
        header: Gori::CLI::Run.shell_print_header(result, hostile_target))

      # When evaluated by /bin/sh, no commands outside of comments must run
      Process.run("/bin/sh", ["-c", "cd #{root} && eval \"$0\"", text])
      File.exists?(pwned).should be_false
    end
  end
end

describe "gori run shell --print --format json and --client" do
  it "refuses json without --print, json with --shell, and a client tag outside the charset" do
    Gori::CLI::Run.shell_host_flags_error(false, :json, nil, nil).not_nil!.should contain("--format json applies to --print")
    Gori::CLI::Run.shell_host_flags_error(true, :json, "fish", nil).not_nil!.should contain("--shell does not apply")
    Gori::CLI::Run.shell_host_flags_error(true, :text, nil, "bad tag").not_nil!.should contain("is not a client tag")
    Gori::CLI::Run.shell_host_flags_error(true, :json, nil, "agent-1").should be_nil
    Gori::CLI::Run.shell_host_flags_error(false, :text, nil, "agent-1").should be_nil
  end

  it "prints the same facts as the export lines, in stable fields" do
    with_capture_project do |_project, ca, root|
      target = Gori::CLI::Run::CaptureTarget.new("127.0.0.1", 8070, ca, "demo on 127.0.0.1:8070", ["a warning"])
      result = Gori::ShellEnv.build(target.authority, ca, env: {} of String => String,
        dir: File.join(root, "shell"), system_source: {nil, nil}, client_tag: "agent-1")
      doc = JSON.parse(Gori::CLI::Run.shell_print_json(result, target, "agent-1"))
      doc.as_h.keys.should eq(%w[proxy proxy_address client_tag ca_cert ca_bundle set unset notes not_covered capture])
      doc["proxy"].as_s.should eq("http://agent-1:x@127.0.0.1:8070")
      doc["proxy_address"].as_s.should eq("127.0.0.1:8070")
      doc["client_tag"].as_s.should eq("agent-1")
      doc["ca_bundle"].as_s.should eq(result.bundle_path)
      set = doc["set"].as_h
      set["HTTPS_PROXY"].as_s.should eq("http://agent-1:x@127.0.0.1:8070")
      set["SSL_CERT_FILE"].as_s.should eq(result.bundle_path)
      doc["unset"].as_a.map(&.as_s).should contain("NO_PROXY")
      # Every variable the export lines would touch is in exactly one of the two.
      (set.keys + doc["unset"].as_a.map(&.as_s)).sort!.should eq(result.vars.map(&.[0]).sort!)
      doc["notes"].as_a.map(&.as_s).should contain("a warning")
      doc["not_covered"].as_a.map(&.as_s).should eq(Gori::ShellEnv::CAVEATS)
      JSON.parse(Gori::CLI::Run.shell_print_json(result, target, nil))["client_tag"].raw.should be_nil
    end
  end

  it "leaves the terminal's own variables, an upstream proxy password among them, out of set" do
    with_capture_project do |_project, ca, root|
      target = Gori::CLI::Run::CaptureTarget.new("127.0.0.1", 8070, ca, "demo on 127.0.0.1:8070", [] of String)
      env = {"HTTPS_PROXY" => "http://corpuser:corppw@corp.example:3128", "NO_PROXY" => "internal.example"}
      result = Gori::ShellEnv.build(target.authority, ca, env: env, dir: File.join(root, "shell"), system_source: {nil, nil})
      result.vars.any? { |(k, _)| k.starts_with?(Gori::ShellEnv::ORIG_PREFIX) }.should be_true # the export lines keep them
      text = Gori::CLI::Run.shell_print_json(result, target, nil)
      text.should_not contain("corppw")
      JSON.parse(text)["set"].as_h.keys.none?(&.starts_with?(Gori::ShellEnv::ORIG_PREFIX)).should be_true
    end
  end
end
