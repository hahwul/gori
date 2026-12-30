require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private def fm_result(status : String, body : String = "answer of the admin page")
  Gori::Repeater::Result.new("HTTP/1.1 #{status}\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
end

describe Gori::Probe::Active::ForbiddenMethodBypass do
  probe = Gori::Probe::Active::ForbiddenMethodBypass.new

  it "only probes originally-denied (401/403) responses with a safe method" do
    with_store do |store|
      ok = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin", status: 200, content_type: nil)
      probe.plan(ok).should be_nil
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      probe.plan(forbidden).should_not be_nil
      probe.dedup_key(forbidden).should eq(probe.plan(forbidden).try(&.dedup_key))
    end
  end

  it "sends a method case-variant leg by default, plus a control" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      plan.params.map(&.name).should eq(["case"])
      # The case-variant flips the first letter of the method; a case-sensitive ACL misses it.
      String.new(plan.request).each_line.first.should start_with("gET /admin ")
      # The control is the captured request (GET) unchanged; then the leg on an unknown path, twice,
      # and the leg and the control two times more.
      plan.followups.map { |r| String.new(r).each_line.first }.should eq([
        "GET /admin HTTP/1.1", "gET /admin-gori-nx HTTP/1.1", "gET /admin-gori-nx HTTP/1.1",
      ] + ["gET /admin HTTP/1.1", "GET /admin HTTP/1.1"] * 2)
    end
  end

  it "adds alternate verbs and a method-override leg only under allow_unsafe" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      plan = probe.plan(forbidden, Gori::Probe::Active::Options.new(allow_unsafe: true)).not_nil!
      plan.params.map(&.name).should eq(["case", "POST", "PUT", "override"])
      # The override leg carries an allowed wire verb (POST) with the DENIED method in the headers.
      override = String.new(plan.followups[2]) # [POST, PUT, override, control]
      override.each_line.first.should start_with("POST /admin ")
      override.should contain("X-HTTP-Method-Override: GET")
    end
  end

  it "flags the leg that flipped to 2xx only when the control is still denied" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      # [case(200), control(403)], an unknown path that is refused, and both again twice → the case
      # variant bypassed.
      pair = [fm_result("200 OK"), fm_result("403 Forbidden")]
      unknown = [fm_result("404 Not Found"), Gori::Probe::Active::Evidence::UNSENT]
      dets = probe.detections_all(plan, pair + unknown + pair + pair, forbidden)
      dets.size.should eq(1)
      dets.first.code.should eq("forbidden_method_bypass")
      dets.first.evidence.not_nil!.should contain("case")

      # Not once more, or not both times.
      probe.detections_all(plan, pair, forbidden).should be_empty
      probe.detections_all(plan, pair + unknown + pair + [pair[1], pair[1]], forbidden).should be_empty

      # Control served too → gate simply open, not a bypass.
      probe.detections_all(plan, [fm_result("200 OK"), fm_result("200 OK")], forbidden).should be_empty
      # No leg flipped → nothing.
      probe.detections_all(plan, [fm_result("403 Forbidden"), fm_result("403 Forbidden")], forbidden).should be_empty
    end
  end
  # `GET /session` answers 401 to a signed-out client and `POST /session` is the public login.
  it "does not call a served POST the override working, and reports the POST alone as Low" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      denied = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/session", status: 401, content_type: nil)
      login = ProbeSimOrigin.new(->(req : String) {
        req.starts_with?("POST /session ") ? {"200 OK", "", "ok"} : {"401 Unauthorized", "", "denied"}
      })
      hit = probe_run_only("forbidden_method_bypass", denied, login, opts: unsafe)
      hit.map { |d| {d.severity, d.evidence} }.should eq([
        {Gori::Store::Severity::Low, "401 → 2xx via POST; control still denied"},
      ])
      # A backend that honors the header, behind a front end that only denies GET.
      honored = ProbeSimOrigin.new(->(req : String) {
        if req.starts_with?("GET ") || req.starts_with?("gET ")
          {"401 Unauthorized", "", "denied"}
        else
          served = req.includes?("X-HTTP-Method-Override: GET") && req.includes?(" /session ")
          served ? {"200 OK", "", "ok"} : {"405 Method Not Allowed", "", ""}
        end
      })
      hit = probe_run_only("forbidden_method_bypass", denied, honored, opts: unsafe)
      hit.map { |d| {d.severity, d.evidence} }.should eq([
        {Gori::Store::Severity::Medium, "401 → 2xx via override; control still denied"},
      ])
    end
  end

  it "never sends the denied verb itself as the override's wire verb" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403,
        method: "POST", content_type: nil)
      plan = probe.plan(denied, unsafe).not_nil!
      plan.params.map(&.name).should eq(["case", "PUT", "override"])
      override = String.new(plan.followups[1])
      override.should start_with("PUT /admin ")
      override.should contain("X-HTTP-Method-Override: POST")
    end
  end

  # The method is allowed by its exact name, and the REST handler behind it answers with no body.
  it "counts a 204 as served when an unknown path is refused" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/users/5", status: 403,
        method: "DELETE", content_type: nil)
      origin = ProbeSimOrigin.new(->(req : String) {
        method, path, _ = req.split(' ', 3)
        if method.in?("DELETE", "PUT", "POST")
          {"403 Forbidden", "", "denied"}
        else
          # Reads the leading digits of the id.
          path.lchop("/users/").to_i?(strict: false) == 5 ? {"204 No Content", "", ""} : {"404 Not Found", "", "no such user"}
        end
      })
      hit = probe_run_only("forbidden_method_bypass", denied, origin, opts: unsafe)
      hit.map(&.evidence).should eq(["403 → 2xx via case; control still denied"])
    end
  end

  # One backend of three lacks the rule, so any request may be served, and the next one denied.
  it "declines a pool where one backend serves everybody" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      n = -1
      pool = ProbeSimOrigin.new(->(req : String) {
        return {"404 Not Found", "", "no such page"} if req.includes?("gori-nx")
        (n += 1) % 3 == 0 ? {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} : {"403 Forbidden", "", "denied"}
      })
      probe_run_only("forbidden_method_bypass", denied, pool).should be_empty
      pool.wire.size.should eq(4) # the leg, the control, the unknown path, and the leg again: 403
    end
  end

  # What a limiter answers says nothing about the method, and takes nothing back.
  it "keeps a method that worked when a limiter cuts the repeats off" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      (4..7).each do |from|
        sent = 0
        limited = ProbeSimOrigin.new(->(req : String) {
          return {"429 Too Many Requests", "", "slow down"} if (sent += 1) >= from
          return {"404 Not Found", "", "no such page"} if req.includes?("gori-nx")
          req.starts_with?("GET ") ? {"403 Forbidden", "", "denied"} : {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"}
        })
        probe_run_only("forbidden_method_bypass", denied, limited).size.should eq(1), "from #{from}"
      end
    end
  end

  # Any POST gets the shop's front page, which an unknown path asked for as the first leg does not.
  it "asks for an unknown path with the first leg as well, whichever was served" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      shop = ProbeSimOrigin.new(->(req : String) {
        return {"405 Method Not Allowed", "", "no"} if req.starts_with?("POST /admin-gori-nx")
        req.includes?(" /admin ") && !req.starts_with?("POST ") ? {"403 Forbidden", "", "denied"} : {"200 OK", "", "<h1>Shop</h1><p>socks, kettles</p>"}
      })
      probe_run_only("forbidden_method_bypass", denied, shop, opts: unsafe).should be_empty
    end
  end

  # The first one deletes the user, so a second finds nothing.
  it "does not send a DELETE that worked again" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/users/5", status: 403,
        method: "DELETE", content_type: nil)
      users = Set{"5"}
      origin = ProbeSimOrigin.new(->(req : String) {
        method, path, _ = req.split(' ', 3)
        return {"403 Forbidden", "", "denied"} if method.in?("DELETE", "PUT", "POST")
        users.delete(path.lchop("/users/")) ? {"200 OK", "", %({"deleted":5})} : {"404 Not Found", "", "no such user"}
      })
      probe_run_only("forbidden_method_bypass", denied, origin, opts: unsafe).map(&.evidence)
        .should eq(["403 → 2xx via case; control still denied"])
      origin.wire.count(&.starts_with?("dELETE /users/5 ")).should eq(1)
    end
  end

  # The not-found page prints the address, which is all that tells one from the other.
  it "takes the address out of the pages it compares" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      {->(path : String) { "<p>Nothing at #{path}</p>" }, ->(path : String) { %({"code":404,"path":"#{path}"}) }}.each do |page|
        origin = ProbeSimOrigin.new(->(req : String) {
          req.starts_with?("GET ") ? {"403 Forbidden", "", "denied"} : {"200 OK", "", page.call(req.split(' ')[1])}
        })
        probe_run_only("forbidden_method_bypass", denied, origin).should be_empty
      end
    end
  end

  # A PHP `switch` on the method without a default, and an app that serves its shell for any
  # method it does not know.
  it "does not fire on an empty 2xx, or on the page an unknown path gets" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/admin?id=7", status: 401, content_type: nil)
      { {"200 OK", ""}, {"204 No Content", ""}, {"200 OK", "<html><title>App</title><div id=root></div></html>"} }.each do |(status, body)|
        origin = ProbeSimOrigin.new(->(req : String) {
          req.starts_with?("GET ") ? {"401 Unauthorized", "", "denied"} : {status, "", body}
        })
        probe_run_only("forbidden_method_bypass", denied, origin).should be_empty
        served = !body.empty? || status.starts_with?("204")
        origin.wire.size.should eq(served ? 3 : 1)
        origin.wire.last.should start_with("gET /admin-gori-nx?id=7 ") if served
      end
    end
  end

  # `{"error":"method not allowed"}` with a 200, from a handler that switches on the method.
  it "does not fire on an answer that refuses the method in words" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/api/users", status: 401, content_type: nil)
      { %({"error":"Method not allowed"}) => 0, %({"message":"Invalid request method"}) => 0, %({"error":"METHOD_NOT_ALLOWED"}) => 0,
       "Method 'get' is not supported" => 0, %({"users":["alice","bob"]}) => 1, %({"auth_method":"basic","invalid":0}) => 1 }.each do |body, hits|
        origin = ProbeSimOrigin.new(->(req : String) {
          return {"404 Not Found", "", "no route"} unless req.includes?(" /api/users ")
          req.starts_with?("GET ") ? {"401 Unauthorized", "", "denied"} : {"200 OK", "", body}
        })
        probe_run_only("forbidden_method_bypass", denied, origin).size.should eq(hits), body
      end
    end
  end

  # A not-found page made of whatever the shop wants to sell next.
  it "does not fire where one unknown path gets two pages" do
    with_store do |store|
      denied = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      n = -1
      offers = {"wool socks and a green raincoat for children who like puddles", "copper kettles, tea from Assam, four cups without saucers",
                "a used bicycle frame, two tyres and the bell that came with it"}
      shop = ProbeSimOrigin.new(->(req : String) {
        return {"403 Forbidden", "", "denied"} if req.starts_with?("GET ")
        {"200 OK", "", "<h1>#{offers[n = (n + 1) % 3]}</h1>"}
      })
      probe_run_only("forbidden_method_bypass", denied, shop).should be_empty
      shop.wire.size.should eq(4)
    end
  end

  # A page to change a password on, and an override that a handler answers with nothing to say.
  it "takes a page with a password field for one of the application, except behind a POST" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin/users/3", status: 403, body: "denied")
      form = %(<h1>Edit alice</h1><form><input name="mail"><input type="password" name="password"></form>)
      served = ->(verb : String, override : Bool, body : String) {
        ProbeSimOrigin.new(->(req : String) {
          hit = req.starts_with?("#{verb} /admin/users/3 ") && req.includes?("X-HTTP-Method-Override") == override
          hit ? {"200 OK", "Content-Type: text/html\r\n", body} : req.includes?("gori-nx") ? {"404 Not Found", "", "none"} : {"403 Forbidden", "", "denied"}
        })
      }
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      run = ->(origin : ProbeSimOrigin) { probe_run_only("forbidden_method_bypass", forbidden, origin, opts: unsafe).size }
      run.call(served.call("gET", false, form)).should eq(1)
      run.call(served.call("POST", false, form)).should eq(0)
      run.call(served.call("POST", true, "{}")).should eq(1)
      run.call(served.call("gET", false, "{}")).should eq(0)
      # A `POST` that stands for a `GET` gets the page of the `GET`.
      run.call(served.call("POST", true, form)).should eq(1)
      # Also where a `POST` by itself gets the sign-in form.
      sign_in = %(<h1>Sign in</h1><form><input name="user"><input type="password" name="password"><button>Go</button></form>)
      { {form, 1}, {sign_in, 0} }.each do |page, hits|
        both = ProbeSimOrigin.new(->(req : String) {
          next_page = req.includes?("X-HTTP-Method-Override") ? page : sign_in
          known = req.starts_with?("POST /admin/users/3 ")
          known ? {"200 OK", "Content-Type: text/html\r\n", next_page} : req.includes?("gori-nx") ? {"404 Not Found", "", "none"} : {"403 Forbidden", "", "denied"}
        })
        run.call(both).should eq(hits)
      end
      # A form that a captcha and a banner make another one each time is still that form, also where a script
      # puts it together or the page prints the method.
      bare = %(<h1>Sign in</h1><form @submit="e => go(e)"><input id="user"><input type="password" id="pass"><button>Go</button></form>)
      arrow = %(<h1>Sign in</h1><form><input @input="e => f(e)" name="user"><input type="password" name="pass"><button>Go</button></form>)
      echo = sign_in.sub("<button>", %(<input type="hidden" name="_method" value="GET"><button>))
      { {sign_in, sign_in}, {bare, bare}, {arrow, arrow}, {sign_in, echo} }.each do |plain, override|
        sent = 0
        varied = ProbeSimOrigin.new(->(req : String) {
          word = %w[amber birch cedar delta ember fjord grove heron iris jade][(sent += 1) % 10]
          form = req.includes?("X-HTTP-Method-Override") ? override : plain
          form = form.sub("<button>", %(<img src="/captcha/#{word}.png"><p>#{word} is on sale</p><button>))
          known = req.starts_with?("POST /admin/users/3 ")
          known ? {"200 OK", "Content-Type: text/html\r\n", form} : req.includes?("gori-nx") ? {"404 Not Found", "", "none"} : {"403 Forbidden", "", "denied"}
        })
        run.call(varied).should eq(0), override
      end
    end
  end
end
