require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "identity_header_bypass"

private CONSOLE = "<h1>Console</h1><p>Signed in as admin. Users, billing, audit log.</p>"

private def denied_flow(store, target = "/console/users", status = 403, location : String? = nil, req_headers = "")
  head = "HTTP/1.1 #{status} X\r\n#{"Location: #{location}\r\n" if location}\r\n"
  probe_capture_flow(store, head, target: target, status: status, body: "denied", req_headers: req_headers)
end

private def origin_reading(header : Regex, denial = {"403 Forbidden", "", "denied"})
  ProbeSimOrigin.new(->(req : String) {
    if !req.includes?(" /console/users ")
      {"404 Not Found", "", "nothing here"}
    else
      header.matches?(req) ? {"200 OK", "Content-Type: text/html\r\n", CONSOLE} : denial
    end
  })
end

describe A::IdentityHeaderBypass do
  rule = A::IdentityHeaderBypass.new

  {/^X-Forwarded-User: admin\r$/m, /^X-WEBAUTH-USER: admin\r$/m,
   /^Cf-Access-Authenticated-User-Email: admin@acme\.test\r$/m}.each do |header|
    it "flags an application that believes #{header.source[1..].partition(':')[0]}" do
      with_store do |store|
        origin = origin_reading(header)
        dets = probe_run_only(ID, denied_flow(store), origin)
        dets.map(&.code).should eq([ID])
        dets.first.severity.should eq(Gori::Store::Severity::High)
        dets.first.evidence.not_nil!.should start_with("403 → 200 with X-Forwarded-User")
        origin.wire.size.should eq(6)
      end
    end
  end

  # nginx drops the names with an underscore, and a WSGI server joins the values of both spellings with a comma.
  it "flags an application that believes X_Remote_User, asked for by itself" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        known = req.includes?(" /console/users ")
        {known ? (req.scan(/^X[-_]Remote[-_]User: ([^\r]+)\r$/m).map(&.[1]).join(',') == "admin" && req.includes?("X_Remote") ? "200 OK" : "403 Forbidden") : "404 Not Found", "", known ? CONSOLE : "nothing here"}
      })
      dets = probe_run_only(ID, denied_flow(store), origin)
      dets.map(&.leg).should eq([1])
      dets.first.evidence.not_nil!.should start_with("403 → 200 with X_Forwarded_User")
      origin.wire.size.should eq(7)
      origin.wire[0].should_not match(/^\w*_/m)
    end
  end

  it "reads a path in another encoding" do
    with_store do |store|
      target = "/admin/\xC0\xDA"
      origin = ProbeSimOrigin.new(->(req : String) {
        known, let = !req.includes?("gori-nx"), req.includes?("X-Forwarded-User: admin") || req.includes?("X-Forwarded-For: 127.0.0.1")
        {known && let ? "200 OK" : (known ? "403 Forbidden" : "404 Not Found"), "", known ? CONSOLE : "nothing here"}
      })
      {ID, "forbidden_bypass"}.each { |id| probe_run_only(id, denied_flow(store, target), origin).map(&.code).should eq([id]) }
    end
  end

  it "counts a redirect to sign in as a refusal, before and in the control" do
    with_store do |store|
      login = {"302 Found", "Location: /login?next=/console/users\r\n", ""}
      flow = denied_flow(store, status: 302, location: "/login?next=/console/users")
      probe_run_only(ID, flow, origin_reading(/^X-Forwarded-User:/m, login)).map(&.code).should eq([ID])
      rule.dedup_key(denied_flow(store, status: 302, location: "/console/users/")).should be_nil
    end
  end

  it "counts a redirect to a sign-in host as a refusal, for the unknown path of the last control as well" do
    with_store do |store|
      ["https://sso.acme.test/?SAMLRequest=abc", "https://login.acme.test/?state=1", "https://fs.acme.test/adfs/ls/?wa=wsignin1.0",
       "https://idp.other.test/x?SAMLRequest=abc"].each do |to|
        rule.dedup_key(denied_flow(store, "/", 302, to)).should_not be_nil, to
      end
      ["https://www.acme.test/", "https://acme.test/authors", "/console/"].each { |to| rule.dedup_key(denied_flow(store, "/console", 302, to)).should be_nil, to }
      # One shell for every path behind Authelia, whose redirect names the path that was asked for.
      shell = ProbeSimOrigin.new(->(req : String) {
        path = req.lines.first.split(' ')[1]
        req.includes?("X-Forwarded-User: admin") ? {"200 OK", "Content-Type: text/html\r\n", "<div id=app></div><script src=/a.js></script>"} : {"302 Found", "Location: https://gate.acme.test/?rd=https://acme.test#{path}\r\n", ""}
      })
      flow = denied_flow(store, status: 302, location: "https://gate.acme.test/?rd=https://acme.test/console/users")
      probe_run_only(ID, flow, shell).map(&.severity).should eq([Gori::Store::Severity::Low])
    end
  end

  it "does not flag a pool of two backends that are served in turn" do
    with_store do |store|
      n = 0
      pool = ProbeSimOrigin.new(->(_req : String) { (n += 1).odd? ? {"200 OK", "Content-Type: text/html\r\n", CONSOLE} : {"403 Forbidden", "", "denied"} })
      probe_run_only(ID, denied_flow(store), pool).should be_empty
      pool.wire.size.should eq(3)
    end
  end

  it "leaves the names with an underscore out for Envoy, which may refuse the request over them" do
    with_store do |store|
      sent = ->(head : String) {
        flow = probe_capture_flow(store, "HTTP/1.1 403 X\r\n#{head}\r\n", target: "/console/users", status: 403, body: "denied")
        plan = rule.plan(flow).not_nil!
        [plan.request, *plan.followups].map { |request| String.new(request) }.join
      }
      sent.call("Server: nginx\r\n").should contain("X_Forwarded_User: admin")
      ["Server: istio-envoy\r\n", "x-envoy-upstream-service-time: 3\r\n"].each { |head| sent.call(head).should_not match(/^\w*_/m) }
    end
  end

  it "costs one request for each spelling where the headers change nothing" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(_req : String) { {"403 Forbidden", "", "denied"} })
      probe_run_only(ID, denied_flow(store), origin).should be_empty
      origin.wire.size.should eq(2)
    end
  end

  it "does not flag a gate that opened by itself, or a sign-in form served with a 200" do
    with_store do |store|
      open = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/html\r\n", CONSOLE} })
      probe_run_only(ID, denied_flow(store), open).should be_empty
      open.wire.size.should eq(2)
      form = ProbeSimOrigin.new(->(req : String) {
        req.includes?("X-Forwarded-User") ? {"200 OK", "Content-Type: text/html\r\n", "<form><input type=password name=p></form>"} : {"403 Forbidden", "", "denied"}
      })
      probe_run_only(ID, denied_flow(store), form).should be_empty
      form.wire.size.should eq(1)
    end
  end

  it "takes the client's own copies out of the control" do
    with_store do |store|
      origin = origin_reading(/^X-Forwarded-User:/m)
      probe_run_only(ID, denied_flow(store, req_headers: "X-Forwarded-User: bob\r\n"), origin).size.should eq(1)
      origin.wire[1].should_not contain("X-Forwarded-User")
      origin.wire[0].should_not contain("bob")
    end
  end

  it "is asked once per section" do
    with_store do |store|
      key = ->(target : String, status : Int32) {
        flow = denied_flow(store, target, status, status == 302 ? "/login" : nil)
        rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
        rule.dedup_key(flow)
      }
      key.call("/api/admin/users/1", 403).should eq(key.call("/api/admin/users/2", 403))
      key.call("/api/admin/users", 403).should_not eq(key.call("/api/orders", 403))
      key.call("/account/orders", 302).should eq(key.call("/account/profile", 302))
      key.call("/account/orders", 302).should_not eq(key.call("/account/orders", 403))
      key.call("/en/account", 302).should_not eq(key.call("/en/console", 302))
      %w[/account/logout /user/sign-out.php /login].each { |target| rule.dedup_key(denied_flow(store, target, 302, "/login")).should be_nil, target }
    end
  end
end
