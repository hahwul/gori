require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private alias R = A::NextjsMiddlewareBypass
private ID = "nextjs_middleware_bypass"

private TO_LOGIN  = "Location: https://acme.test/login?next=%2Fdashboard\r\n"
private DASHBOARD = "<html><body><h1>Dashboard</h1><p>balance 1234</p><table>#{"<tr><td>row</td></tr>" * 20}</table></body></html>"
private DENIED    = "<html><body><h1>401</h1><p>Authentication required.</p></body></html>"
private SIGN_IN   = %(<html><body><form method="post"><input name="user"><input type="password" name="pw"></form></body></html>)

private def subrequest(req : String) : String?
  req.lines.find(&.downcase.starts_with?("x-middleware-subrequest:")).try(&.partition(':')[2].strip)
end

private NOT_FOUND = {"404 Not Found", "", "<h1>404</h1><p>This page could not be found.</p>"}

private def known_path?(req : String) : Bool
  req.starts_with?("GET /dashboard ")
end

# A 14.x/15.x middleware: skipped when its name occurs five times in the header, else refuses.
private def vulnerable(refuse = {"307 Temporary Redirect", TO_LOGIN, ""}, name = "middleware")
  ProbeSimOrigin.new(->(req : String) {
    v = subrequest(req) || ""
    skipped = v.split(':').count(name) >= 5
    known = {"200 OK", "Content-Type: text/html\r\n", DASHBOARD}
    skipped ? (known_path?(req) ? known : NOT_FOUND) : refuse
  })
end

private def always(status : String, headers : String, body : String)
  ProbeSimOrigin.new(->(_req : String) { {status, headers, body} })
end

private def flow(store, *, status = 307, resp_headers = TO_LOGIN, method = "GET", target = "/dashboard",
                 req_headers = "Cookie: theme=dark\r\n")
  probe_capture_flow(store, "HTTP/1.1 #{status} X\r\n#{resp_headers}\r\n", target: target, status: status,
    method: method, content_type: "text/html", req_headers: req_headers)
end

private def run(origin, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, flow(store, **kw), origin) }
  out
end

describe R do
  describe "fires on" do
    # A page without a trace of Next.js, whose site has a page for what it does not know.
    it "a page whose layout outweighs what tells it from the one for unknown paths" do
      layout = "<nav>#{(1..300).map { |i| "<a href=/c/#{i}>word#{i % 37} of #{i % 11}</a>" }.join}</nav>"
      o = ProbeSimOrigin.new(->(req : String) {
        skipped = (subrequest(req) || "").split(':').count("middleware") >= 5
        said = known_path?(req) ? "<h1>Dashboard</h1><td>balance</td>" : "<h1>Page not found</h1>"
        skipped ? {"200 OK", "", layout + said} : {"307 Temporary Redirect", TO_LOGIN, ""}
      })
      run(o).size.should eq(1)
    end

    # A counter for each path, which is 0 for one that nobody asked for.
    it "a page that a number tells from the one for unknown paths" do
      ["", "\uFEFF", ")]}',\n"].each do |prefix|
        o = ProbeSimOrigin.new(->(req : String) {
          skipped = (subrequest(req) || "").split(':').count("middleware") >= 5
          skipped ? {"200 OK", "", %(#{prefix}{"views":#{known_path?(req) ? 912 : 0}})} : {"307 Temporary Redirect", TO_LOGIN, ""}
        })
        run(o).size.should eq(1), prefix.inspect
      end
    end

    it "a sign-in redirect the probe header skips while a random value does not" do
      o = vulnerable
      dets = run(o, req_headers: "X-Middleware-Subrequest: stale\r\nCookie: theme=dark\r\n")
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq("nextjs_middleware_bypass")
      d.severity.should eq(Gori::Store::Severity::High)
      d.category.should eq(Gori::Probe::Category::ACTIVE)
      o.wire.size.should eq(6)
      o.wire.first(5).map(&.lines.first).uniq!.should eq(["GET /dashboard HTTP/1.1"])
      o.wire[5].should start_with("GET /dashboard-gori-nx HTTP/1.1\r\n")
      subrequest(o.wire[5]).should eq(R::VALUE)
      subrequest(o.wire[0]).should eq(R::VALUE)
      subrequest(o.wire[1]).should be_nil
      subrequest(o.wire[2]).not_nil!.should match(/\Agori[0-9a-f]{16}\z/)
      o.wire[3..4].should eq([o.wire[0], o.wire[2]])
      o.wire.each { |r| r.scan(/x-middleware-subrequest:/i).size.should be <= 1 }
      o.wire.each(&.should(contain("Cookie: theme=dark")))
    end

    it "the middleware under src/ and the pre-14 name test" do
      run(vulnerable(name: "src/middleware")).size.should eq(1)
      includes = ProbeSimOrigin.new(->(req : String) {
        skipped = (subrequest(req) || "").split(':').includes?("pages/_middleware")
        skipped ? (known_path?(req) ? {"200 OK", "", DASHBOARD} : NOT_FOUND) : {"307 X", TO_LOGIN, ""}
      })
      run(includes).size.should eq(1)
    end

    it "a 401 and a 403 refusal" do
      deny = {"401 Unauthorized", "Content-Type: text/html\r\n", DENIED}
      run(vulnerable(deny), status: 401, resp_headers: "").size.should eq(1)
      run(vulnerable({"403 Forbidden", "", DENIED}), status: 403, resp_headers: "").size.should eq(1)
    end

    it "a redirect that carries the request's own path back in its query" do
      to_gate = "Location: /?redirect=%2Fdashboard\r\n"
      run(vulnerable({"302 Found", to_gate, ""}), status: 302, resp_headers: to_gate).size.should eq(1)
    end
  end

  # An edge that takes the header for an attack serves its own page, whatever the path is.
  it "asks for a path the site does not have, unless the page is one of Next.js" do
    edge = ->(page : String, headers : String) {
      ProbeSimOrigin.new(->(req : String) { subrequest(req) == R::VALUE ? {"200 OK", headers, page} : {"307 X", TO_LOGIN, ""} })
    }
    blocked = edge.call("<h1>Request blocked</h1><p>Incident 1234</p>", "")
    run(blocked).should be_empty
    blocked.wire.size.should eq(6)
    # A catch-all route of the application answers any path as well.
    chunk = %(<script src="/_next/static/chunks/main.js"></script><h1>Dashboard</h1>)
    { {chunk, ""}, {DASHBOARD, "X-Powered-By: Next.js\r\n"} }.each do |page, headers|
      own = edge.call(page, headers)
      run(own).size.should eq(1)
      own.wire.size.should eq(5)
    end
  end

  describe "refuses" do
    it "a site any unknown header flips" do
      o = ProbeSimOrigin.new(->(req : String) { subrequest(req) ? {"200 OK", "", DASHBOARD} : {"307 X", TO_LOGIN, ""} })
      run(o).should be_empty
      o.wire.size.should eq(3)
    end

    # Two backends in turn, one of which lets anyone in.
    it "a pool with one backend that serves the page to anyone" do
      n = 0
      o = ProbeSimOrigin.new(->(_req : String) {
        n += 1
        n.in?(2, 3) ? {"307 Temporary Redirect", TO_LOGIN, ""} : {"200 OK", "Content-Type: text/html\r\n", DASHBOARD}
      })
      run(o).should be_empty
      o.wire.size.should eq(5)
    end

    it "a refusal that clears on its own, before the probe or right after it" do
      {1, 2}.each do |refused|
        sent = 0
        o = ProbeSimOrigin.new(->(_req : String) {
          sent += 1
          sent <= refused ? {"307 Temporary Redirect", TO_LOGIN, ""} : {"200 OK", "Content-Type: text/html\r\n", DASHBOARD}
        })
        run(o).should be_empty
        o.wire.size.should eq(1)
      end
    end

    it "an endpoint whose live answer no longer reproduces the capture, sending nothing more" do
      open = always("200 OK", "", DASHBOARD)
      run(open).should be_empty
      open.wire.size.should eq(2)
      {always("307 X", "Location: /home\r\n", ""), always("404 Not Found", "", "")}.each do |o|
        run(o).should be_empty
        o.wire.size.should eq(1)
      end
      o = always("404 Not Found", "", "")
      run(o, status: 401, resp_headers: "").should be_empty
      o.wire.size.should eq(1)
    end

    it "a patched server that ignores the header, without sending the control" do
      o = always("307 X", TO_LOGIN, "")
      run(o).should be_empty
      o.wire.size.should eq(1)
    end

    it "a 2xx that is the refusal page again, or a sign-in page served in place" do
      soft = ProbeSimOrigin.new(->(req : String) { subrequest(req) == R::VALUE ? {"200 OK", "", DENIED} : {"401 X", "", DENIED} })
      run(soft, status: 401, resp_headers: "").should be_empty
      in_place = ProbeSimOrigin.new(->(req : String) { subrequest(req) == R::VALUE ? {"200 OK", "", SIGN_IN} : {"307 X", TO_LOGIN, ""} })
      run(in_place).should be_empty
    end

    it "a page for every path that prints the one asked for" do
      {"<h1>There is nothing at %s</h1>", %({"asked":"%s","views":3})}.each do |page|
        o = ProbeSimOrigin.new(->(req : String) {
          skipped = (subrequest(req) || "").split(':').count("middleware") >= 5
          skipped ? {"200 OK", "", page.sub("%s", req.split(' ', 3)[1])} : {"307 Temporary Redirect", TO_LOGIN, ""}
        })
        run(o, target: "/admin/users").should be_empty
      end
    end

    it "a probe answered 404 or 5xx" do
      {"404 Not Found", "500 Internal Server Error", "502 Bad Gateway"}.each do |status|
        o = ProbeSimOrigin.new(->(req : String) { subrequest(req) == R::VALUE ? {status, "", "x"} : {"307 X", TO_LOGIN, ""} })
        run(o).should be_empty
        o.wire.size.should eq(1)
      end
    end
  end

  describe "judging the answers directly" do
    res = ->(status : String, headers : String, body : String, incomplete : Bool) do
      Gori::Repeater::Result.new("HTTP/1.1 #{status}\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n".to_slice,
        body.to_slice, nil, 1_i64, nil, incomplete)
    end
    refused = res.call("307 X", TO_LOGIN, "", false)
    served = res.call("200 OK", "", DASHBOARD, false)

    it "fires only when the baseline and the later control were both refused and the probe is whole" do
      rule = R.new
      with_store do |store|
        detail = flow(store)
        plan = rule.plan(detail).not_nil!
        missing = res.call(NOT_FOUND[0], "", NOT_FOUND[2], false)
        rule.detections_all(plan, [served, refused, refused, served, refused, missing], detail).size.should eq(1)
        rule.detections_all(plan, [served, refused, refused, served, refused, served], detail).should be_empty
        rule.detections_all(plan, [served, refused, refused, served, refused], detail).should be_empty
        rule.detections_all(plan, [served, refused, refused], detail).should be_empty
        rule.detections_all(plan, [served, refused, refused, refused, refused, missing], detail).should be_empty
        rule.detections_all(plan, [served, refused, served, served, refused, missing], detail).should be_empty
        rule.detections_all(plan, [served, res.call("200 OK", "", "<p>home</p>", false), refused, served, refused, missing], detail).should be_empty
        rule.detections_all(plan, [res.call("200 OK", "", DASHBOARD, true), refused, refused, served, refused, missing], detail).should be_empty
        rule.detections_all(plan, [served, refused], detail).should be_empty
      end
    end
  end

  describe "plans nothing for" do
    it "a redirect that is not to a sign-in page, a POST or HEAD, and a served page" do
      o = vulnerable
      run(o, resp_headers: "Location: /new-home\r\n").should be_empty
      run(o, status: 301, resp_headers: "Location: /dashboard/\r\n").should be_empty
      run(o, status: 302, resp_headers: "Location: /en/dashboard\r\n").should be_empty
      run(o, status: 302, resp_headers: "Location: /?next=%2F\r\n", target: "/").should be_empty
      run(o, method: "POST").should be_empty
      run(o, method: "HEAD").should be_empty
      run(o, status: 200, resp_headers: "").should be_empty
      run(o, status: 404, resp_headers: "").should be_empty
      run(o, status: 302, resp_headers: "").should be_empty
      o.wire.should be_empty
    end
  end

  describe ".refusal?" do
    it "reads a sign-in path segment, an absolute Location and the request path in the query" do
      {"/login", "/account/login?x=1", "https://idp.example/oauth2/authorize?client_id=a", "/users/sign_in",
       "/signin.aspx", "//acme.test/sso#frag", "/api/auth/session",
       "/unauthorized", "/errors/403", "/access-denied?from=x", "/forbidden.html"}.each do |loc|
        R.refusal?(302, loc, "/dashboard").should_not be_nil, loc
      end
      R.refusal?(302, "/gate?return_to=https%3A%2F%2Facme.test%2Fdashboard%3Ftab%3D2", "/dashboard").should eq({302, "/gate"})
      R.refusal?(307, "https://acme.test/login?next=%2Fdashboard", "/dashboard").should eq({307, "/login"})
      R.refusal?(401, nil, "/x").should eq({401, nil})
    end

    it "refuses look-alike segments and other statuses" do
      {"/", "/blog/login-tips-2024", "/rooms/4031", "/author/jane", "/sessionstorage", "/catalog", "/home?next=%2Fother"}.each do |loc|
        R.refusal?(302, loc, "/dashboard").should be_nil, loc
      end
      R.refusal?(200, "/login", "/x").should be_nil
      R.refusal?(404, nil, "/x").should be_nil
      R.refusal?(304, "/login", "/x").should be_nil
      R.refusal?(nil, nil, "/x").should be_nil
    end
  end

  it "probes an endpoint once and keys the plan as dedup_key does" do
    rule = R.new
    with_store do |store|
      a = flow(store)
      b = flow(store, req_headers: "Cookie: theme=light\r\n")
      rule.dedup_key(a).should eq(rule.plan(a).try(&.dedup_key))
      rule.dedup_key(a).should eq(rule.dedup_key(b))
      seen = Set(String).new
      o = always("307 X", TO_LOGIN, "")
      [a, b].each { |f| probe_run_only(ID, f, o, seen: seen) }
      o.wire.size.should eq(1)
    end
    rule.requests_per_flow.should eq(1..6)
  end
end
