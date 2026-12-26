require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private def go_flow(store, target : String, location : String)
  probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: #{location}\r\n\r\n", target: target, status: 302)
end

private def redirecting(name : String, &to : String -> String) : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    value = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])[name]
    {"302 Found", "Location: #{to.call(value)}\r\n", ""}
  })
end

describe A::OpenRedirect do
  it "asks the parameter that holds the path or the URL, not a word or a host that equals it" do
    with_store do |store|
      { {"/login?tab=home&next=/home", "/home", "next"},
       {"/login?tab=home&next=/home", "https://acme.test/home", "next"},
       {"/login?client=app.example.com&to=https://app.example.com/cb", "https://app.example.com/cb", "to"},
       {"/login?shop=acme.test&next=/cart", "https://acme.test/cart", "next"},
       {"/login?tab=home&x=1", "/home", "tab"},
      }.each do |target, location, name|
        A::OpenRedirect.new.plan(go_flow(store, target, location)).not_nil!.params.map(&.name).should eq([name]), target
      end
    end
  end

  # What `new URL(next, origin)` builds looks the same as `origin + next`.
  it "asks behind a slash and a backslash too when the Location names the own origin" do
    with_store do |store|
      resolved = redirecting("next") do |v|
        local = v.starts_with?('/') && !v.starts_with?("//")
        local && v[1]? == '\\' ? "https://#{v[2..]}/" : "https://acme.test/home"
      end
      dets = probe_run_only("open_redirect", go_flow(store, "/login?next=/home", "https://acme.test/home"), resolved)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (backslash)"])
      resolved.wire.size.should eq(3)
    end
  end

  # `"https://acme.test" + next`: only what turns the prefix into a user name leaves the host.
  it "leaves an origin the application wrote in front of the value" do
    with_store do |store|
      flow = go_flow(store, "/login?next=/home", "https://acme.test/home")
      origin = redirecting("next") { |v| "https://acme.test#{v}" }
      dets = probe_run_only("open_redirect", flow, origin)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (userinfo)"])
      origin.wire.size.should eq(4)
      slash = redirecting("next") { |v| "https://acme.test/#{v.lchop('/')}" }
      probe_run_only("open_redirect", flow, slash).should be_empty
      other = go_flow(store, "/login?next=/home", "/home")
      String.new(A::OpenRedirect.new.plan(other).not_nil!.followups[2]).should start_with("GET /login?next=////gori-redir-probe.example ")
    end
  end

  # `urlsplit(next).netloc`, `URI(next).host` and `new URI(next).getHost()`, which find no host behind
  # four slashes, and refuse a backslash.
  it "asks behind four slashes where the application writes the path as it is" do
    with_store do |store|
      flow = go_flow(store, "/login?next=/home", "/home")
      hostless = redirecting("next") { |v| v.starts_with?("////") || !(v.includes?("//") || v.includes?('\\')) ? v : "/" }
      dets = probe_run_only("open_redirect", flow, hostless)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (four slashes)"])
      hostless.wire.size.should eq(4)
      strict = redirecting("next") { |v| v.matches?(/\A\/(?![\/\\])/) ? v : "/" }
      probe_run_only("open_redirect", flow, strict).should be_empty
    end
  end

  it "asks a file name for a URL, though it is spelled like a host" do
    with_store do |store|
      {"home.php", "/home.php"}.each do |location|
        origin = redirecting("url") { |v| v }
        probe_run_only("open_redirect", go_flow(store, "/go?url=home.php", location), origin).size.should eq(1), location
        origin.wire[0].should start_with("GET /go?url=https%3A%2F%2Fgori-redir-probe.example")
      end
    end
  end

  it "asks a parameter that holds a bare host for the probe host" do
    with_store do |store|
      flow = go_flow(store, "/out?to=example.com", "https://example.com/")
      any = redirecting("to") { |v| "https://#{v}/" }
      probe_run_only("open_redirect", flow, any).map(&.evidence).should eq(["param `to` redirected to gori-redir-probe.example"])
      any.wire.size.should eq(1)
      prefix = redirecting("to") { |v| v.starts_with?("example.com") ? "https://#{v}/" : "/" }
      probe_run_only("open_redirect", flow, prefix).map(&.evidence)
        .should eq(["param `to` redirected to example.com.gori-redir-example.com (look-alike)"])
      listed = redirecting("to") { |v| v == "example.com" ? "https://example.com/" : "/" }
      probe_run_only("open_redirect", flow, listed).should be_empty
      listed.wire.size.should eq(3)
    end
  end

  # `…gori-redir-acme.test.acme.test` is a host of the target's own.
  it "leaves a look-alike the application put its own domain behind" do
    with_store do |store|
      flow = go_flow(store, "/out?next=https://acme.test/x", "https://acme.test/x")
      own = redirecting("next") { |v| "https://#{v.split("//").last.partition('/')[0]}.acme.test/" }
      probe_run_only("open_redirect", flow, own).should be_empty
    end
  end

  it "asks about the home page when the name says where to go and the Location is nothing else" do
    with_store do |store|
      any = redirecting("next") { |v| v }
      probe_run_only("open_redirect", go_flow(store, "/login?lang=en&next=%2F", "/"), any).size.should eq(1)
      rule = A::OpenRedirect.new
      { {"/login?path=/", "/"}, {"/login?next=/", "/home"} }.each do |target, location|
        rule.plan(go_flow(store, target, location)).should be_nil, target
      end
      # One that accounts for more of the Location still wins.
      rule.plan(go_flow(store, "/login?next=/&to=/", "/")).not_nil!.params.map(&.name).should eq(["next"])
    end
  end
end
