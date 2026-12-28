require "../spec_helper"
require "../support/probe_harness"
require "../support/probe_sim_origin"

describe "Gori::Probe::Active::CorsReflection" do
  probe = Gori::Probe::Active::CorsReflection.new

  it "only probes CORS endpoints (response carried ACAO) with a safe method" do
    with_store do |store|
      # No ACAO on the captured response → nothing to probe.
      plain = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api", content_type: nil)
      probe.plan(plain).should be_nil
      # A POST is never probed even if it does CORS.
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://a.test\r\n\r\n",
        target: "/api", method: "POST", content_type: nil)
      probe.plan(post).should be_nil
      # A GET whose response did CORS → a probe is built.
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://a.test\r\n\r\n",
        target: "/api", content_type: nil)
      probe.plan(cors).should_not be_nil
    end
  end

  it "sends a single synthetic Origin header (replacing any the browser sent)" do
    with_store do |store|
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n\r\n",
        target: "/api", req_headers: "Origin: https://real.test\r\n", content_type: nil)
      plan = probe.plan(cors).not_nil!
      text = String.new(plan.request)
      text.scan(/Origin:/i).size.should eq(1) # exactly one Origin header
      text.should contain("Origin: #{Gori::Probe::Active::CorsReflection::PROBE_ORIGIN}")
      text.should_not contain("https://real.test") # the browser's Origin was dropped
    end
  end

  it "sends an ORIGIN-FORM request line even for an absolute-form (forward-proxy) CORS flow" do
    with_store do |store|
      # Plaintext forward-proxy CORS flow is captured absolute-form; the probe goes DIRECT to the
      # origin, so its request line must be origin-form or some origins reject it (false negative).
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n\r\n",
        scheme: "http", host: "target.com", target: "http://target.com/api?x=1", content_type: nil)
      plan = probe.plan(cors).not_nil!
      line = String.new(plan.request).each_line.first
      line.should start_with("GET /api?x=1 ")
      line.should_not contain("http://target.com")
    end
  end

  it "flags High only when the probe origin is reflected WITH credentials" do
    with_store do |store|
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n\r\n",
        target: "/api", content_type: nil)
      plan = probe.plan(cors).not_nil!
      origin = Gori::Probe::Active::CorsReflection::PROBE_ORIGIN

      reflected = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\n" \
        "Access-Control-Allow-Credentials: true\r\n\r\n".to_slice, "{}".to_slice, nil, 1_i64)
      dets = probe.detections(plan, reflected, cors)
      dets.size.should eq(1)
      dets.first.code.should eq("cors_arbitrary_origin")
      dets.first.severity.should eq(Gori::Store::Severity::High)

      # Reflected but NO credentials → not exploitable → not flagged.
      no_creds = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, no_creds, cors).should be_empty

      # A correctly-behaving allowlist rejects the probe origin (echoes its own) → not flagged.
      allowlisted = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n" \
        "Access-Control-Allow-Credentials: true\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, allowlisted, cors).should be_empty

      # A wildcard is handled by the passive check, not proven here.
      wildcard = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, wildcard, cors).should be_empty
    end
  end

  it "does not flag a reflection the browser rejects because a second ACAO rides along" do
    with_store do |store|
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n\r\n",
        target: "/api", content_type: nil)
      plan = probe.plan(cors).not_nil!
      origin = Gori::Probe::Active::CorsReflection::PROBE_ORIGIN

      # A CDN adds `*` and the app adds the echoed origin: the browser sees two values and fails
      # the CORS check, so nothing is readable cross-origin.
      doubled = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Origin: #{origin}\r\n" \
        "Access-Control-Allow-Credentials: true\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, doubled, cors).should be_empty
    end
  end

  it "does not flag a reflection whose Allow-Credentials is not the exact byte string `true`" do
    with_store do |store|
      cors = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://real.test\r\n\r\n",
        target: "/api", content_type: nil)
      plan = probe.plan(cors).not_nil!
      origin = Gori::Probe::Active::CorsReflection::PROBE_ORIGIN

      # Fetch compares Allow-Credentials to the byte string `true`; `TRUE` does not unlock credentials.
      upper = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{origin}\r\n" \
        "Access-Control-Allow-Credentials: TRUE\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, upper, cors).should be_empty
    end
  end
end

describe "Gori::Probe::Active::ForbiddenBypass" do
  probe = Gori::Probe::Active::ForbiddenBypass.new

  it "only probes originally-denied (401/403) responses with a safe method" do
    with_store do |store|
      # A normally-served endpoint has no gate to bypass.
      ok = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin", status: 200, content_type: nil)
      probe.plan(ok).should be_nil
      # 404/5xx are not access-control denials.
      missing = probe_capture_flow(store, "HTTP/1.1 404 Not Found\r\n\r\n", target: "/admin", status: 404, content_type: nil)
      probe.plan(missing).should be_nil
      # A denied GET/HEAD → a probe is built.
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      probe.plan(forbidden).should_not be_nil
      unauth = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/admin", status: 401, content_type: nil)
      probe.plan(unauth).should_not be_nil
      # A POST is never probed (no auto state mutation) even when denied…
      post = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403,
        method: "POST", content_type: nil)
      probe.plan(post).should be_nil
      # …unless the caller opts into unsafe methods (manual per-flow scan / AGGRESSIVE mode).
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      probe.plan(post, unsafe).should_not be_nil
      probe.dedup_key(post, unsafe).should eq(probe.plan(post, unsafe).try(&.dedup_key))
    end
  end

  it "uses the wider bypass-header set under aggressive opts, in as many requests" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      base = String.new(probe.plan(forbidden).not_nil!.request)
      aggr = String.new(probe.plan(forbidden, Gori::Probe::Active::Options.new(aggressive: true)).not_nil!.request)
      # The extra headers appear only in the aggressive probe; the base set is present in both.
      Gori::Probe::Active::ForbiddenBypass::BYPASS_HEADERS_EXTRA.each do |name|
        base.should_not contain("\r\n#{name}: ")
        aggr.scan("\r\n#{name}: 127.0.0.1").size.should eq(1), "expected exactly one #{name} (aggressive)"
      end
      # A wider header SET, not more probes.
      probe.plan(forbidden, Gori::Probe::Active::Options.new(aggressive: true)).not_nil!.followups.size.should eq(5)
    end
  end

  it "inserts the full IP-spoof header set once each, dropping any the browser sent" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403,
        req_headers: "X-Forwarded-For: 9.9.9.9\r\n", content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      text = String.new(plan.request)
      Gori::Probe::Active::ForbiddenBypass::BYPASS_HEADERS.each do |name|
        # Anchor to the CRLF + exact value so a shorter name (Client-IP) isn't counted inside a
        # longer one (X-Client-IP).
        text.scan("\r\n#{name}: 127.0.0.1").size.should eq(1), "expected exactly one #{name}"
      end
      text.should_not contain("9.9.9.9") # the browser's original X-Forwarded-For was replaced
      text.scan("\r\nForwarded: for=127.0.0.1\r\n").size.should eq(1)
    end
  end

  it "sends an ORIGIN-FORM request line even for an absolute-form (forward-proxy) flow" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", scheme: "http", host: "target.com",
        target: "http://target.com/admin?x=1", status: 403, content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      line = String.new(plan.request).each_line.first
      line.should start_with("GET /admin?x=1 ")
      line.should_not contain("http://target.com")
    end
  end

  it "dedup_key distinguishes ACTIVE from AGGRESSIVE so the wider header set is not suppressed" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      base_key = probe.dedup_key(forbidden, Gori::Probe::Active::Options::DEFAULT).not_nil!
      aggr_opts = Gori::Probe::Active::Options.new(allow_unsafe: true, aggressive: true)
      aggr_key = probe.dedup_key(forbidden, aggr_opts).not_nil!
      base_key.should_not eq(aggr_key)
      base_key.should contain("|base")
      aggr_key.should contain("|aggr")
      # plan and dedup_key stay identical for each mode.
      probe.plan(forbidden).not_nil!.dedup_key.should eq(base_key)
      probe.plan(forbidden, aggr_opts).not_nil!.dedup_key.should eq(aggr_key)
    end
  end

  it "flags a possible bypass (Medium) only when the probe flips to 2xx and the control still denies" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      ok = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      denied = Gori::Repeater::Result.new("HTTP/1.1 403 Forbidden\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)

      missing = Gori::Repeater::Result.new("HTTP/1.1 404 Not Found\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      dets = probe.detections_all(plan, [ok, denied, ok, denied, missing], forbidden)
      dets.size.should eq(1)
      dets.first.code.should eq("forbidden_bypass")
      # A few requests can't rule out disagreeing backends → Medium "possible", not High.
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.not_nil!.should contain("control without the headers still 403")

      # One pair alone, or one that did not repeat, is what a limiter gives by itself.
      probe.detections_all(plan, [ok, denied], forbidden).should be_empty
      probe.detections_all(plan, [ok, denied, denied, denied, missing], forbidden).should be_empty
      probe.detections_all(plan, [ok, denied, ok, ok, missing], forbidden).should be_empty

      # Still denied WITH the headers → the gate held → not flagged.
      probe.detections_all(plan, [denied, denied], forbidden).should be_empty
      # A redirect (e.g. to login) is ambiguous → not flagged.
      redirect = Gori::Repeater::Result.new("HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections_all(plan, [redirect, denied], forbidden).should be_empty
      # A send failure never flags.
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan, [errored, denied], forbidden).should be_empty
    end
  end

  # The control leg is the point of the rule: a 403 that had already cleared on its own answers
  # 2xx WITHOUT the spoofed headers too, and must not be reported as a header-driven bypass.
  it "does not flag when the control also succeeds (the gate simply opened)" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403, content_type: nil)
      plan = probe.plan(forbidden).not_nil!
      ok = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections_all(plan, [ok, ok], forbidden).should be_empty
      # A missing or errored control is no attribution either — never fall back to the captured status.
      probe.detections_all(plan, [ok], forbidden).should be_empty
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan, [ok, errored], forbidden).should be_empty
    end
  end

  # A firewall that challenges odd client-IP headers with a 200 page, and a tenant picked by
  # X-Forwarded-Host, answer every path that way.
  it "does not flag the page the headers bring on a path that does not exist" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin?tab=2", status: 403)
      spoofed = ->(req : String) { req.includes?("X-Forwarded-For: 127.0.0.1") }
      challenge = ProbeSimOrigin.new(->(req : String) {
        path = req.split(' ')[1]
        # One rule for `/admin*`, so only a path elsewhere shows that the site is open.
        return path.starts_with?("/admin") ? {"403 Forbidden", "", "denied"} : {"404 Not Found", "", "no"} unless spoofed.call(req)
        {"200 OK", "", "<title>Checking your browser</title><p>One moment, then on to #{path.partition('?')[0]}</p>"}
      })
      probe_run_only("forbidden_bypass", forbidden, challenge).should be_empty
      challenge.wire.size.should eq(6)
      challenge.wire[4].should start_with("GET /admin-gori-nx?tab=2 ")
      challenge.wire[5].should start_with("GET /gori-nx?tab=2 ")
      spoofed.call(challenge.wire[5]).should be_false

      # The same shell for every path, which names the gated one in its links.
      shell = %(<html><head><title>Admin console</title><script src="/admin/app.js"></script></head>) +
              %(<body><nav><a href="/admin/users">users</a><a href="/admin/logs">logs</a></nav><div id="admin"></div></body></html>)
      tenant = ProbeSimOrigin.new(->(req : String) {
        return {"200 OK", "", shell} if spoofed.call(req)
        req.starts_with?("GET /admin") ? {"403 Forbidden", "", "denied"} : {"200 OK", "", "<h1>Shop</h1>"}
      })
      probe_run_only("forbidden_bypass", forbidden, tenant).should be_empty
      # An internal application behind an address list: nothing on it answers without the headers.
      internal = ProbeSimOrigin.new(->(req : String) { spoofed.call(req) ? {"200 OK", "", shell} : {"403 Forbidden", "", "denied"} })
      hit = probe_run_only("forbidden_bypass", forbidden, internal)
      # A firewall over the whole site can answer odd headers with its challenge just like that.
      hit.map(&.severity).should eq([Gori::Store::Severity::Low])
      hit.first.evidence.not_nil!.should contain("one page for every path")
      internal.wire.size.should eq(6)

      trusting = ProbeSimOrigin.new(->(req : String) {
        return {"404 Not Found", "", "no such page"} unless req.starts_with?("GET /admin?")
        spoofed.call(req) ? {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} : {"403 Forbidden", "", "denied"}
      })
      probe_run_only("forbidden_bypass", forbidden, trusting).size.should eq(1)
      trusting.wire.size.should eq(5)
    end
  end

  # The two legs must differ in exactly one thing: our forged values. Both drop whatever the
  # browser sent, so a difference can never come from the browser's own X-Forwarded-For.
  it "builds a control that is the same request WITHOUT the spoofed headers" do
    with_store do |store|
      forbidden = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403,
        req_headers: "X-Forwarded-For: 9.9.9.9\r\n", content_type: nil)
      control = String.new(probe.plan(forbidden).not_nil!.followups.first)
      control.should start_with("GET /admin ")
      control.should_not contain("127.0.0.1") # none of our forged values
      control.should_not contain("9.9.9.9")   # nor the browser's own, dropped on both legs
    end
  end

  it "dedup_key equals plan.dedup_key across denied/allowed/method/absolute-form flows" do
    with_store do |store|
      cases = [
        {target: "/admin", method: "GET", status: 403},                 # denied GET
        {target: "/admin?id=1", method: "GET", status: 403},            # denied GET + query (stripped in key)
        {target: "/admin", method: "HEAD", status: 401},                # denied HEAD is safe
        {target: "/admin", method: "GET", status: 200},                 # allowed → nil
        {target: "/admin", method: "GET", status: 404},                 # not a denial → nil
        {target: "/admin", method: "POST", status: 403},                # unsafe method → nil
        {target: "http://t.example/admin", method: "GET", status: 403}, # absolute-form
        {target: "/has space", method: "GET", status: 403},             # malformed start-line → nil
      ]
      cases.each do |c|
        d = probe_capture_flow(store, "HTTP/1.1 #{c[:status]} X\r\n\r\n", scheme: "http", host: "t.example",
          target: c[:target], method: c[:method], status: c[:status], content_type: nil)
        probe.dedup_key(d).should eq(probe.plan(d).try(&.dedup_key)), "forbidden_bypass #{c[:target]} #{c[:method]} #{c[:status]}"
      end
    end
  end
end

describe "Gori::Probe::Active::NextjsActionNoAuth" do
  probe = Gori::Probe::Active::NextjsActionNoAuth.new
  aid = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2" # a 40-hex server-action id
  unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
  # A privileged-looking payload that reads like a successful action result, not a rejection.
  priv = %({"user":"alice","email":"alice@corp.test","role":"admin","balance":42000})
  # Raw request-header lines for a server-action invocation carrying a session cookie.
  action_headers = "Next-Action: #{aid}\r\nCookie: session=secret\r\nContent-Type: text/x-component\r\n"

  # Build a captured server-action POST (SUCCEEDED with credentials by default). A proc, not a
  # def — Crystal has no method definitions inside a spec block; this closes over capture_flow.
  action_flow = ->(store : Gori::Store, headers : String, status : Int32, body : String) do
    probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\n\r\n", target: "/dashboard", status: status,
      method: "POST", req_headers: headers, req_body: %(["x"]),
      body: body, content_type: "text/x-component")
  end

  it "only probes a credentialed, successful server-action invocation" do
    with_store do |store|
      # A POST server action is unsafe → not probed automatically…
      flow = action_flow.call(store, action_headers, 200, priv)
      probe.plan(flow).should be_nil
      # …but IS probed when the caller opts into unsafe methods (manual scan / AGGRESSIVE).
      probe.plan(flow, unsafe).should_not be_nil
      probe.dedup_key(flow, unsafe).should eq(probe.plan(flow, unsafe).try(&.dedup_key))

      # No Next-Action header → not a server-action invocation → nil.
      not_action = action_flow.call(store, "Cookie: session=secret\r\n", 200, priv)
      probe.plan(not_action, unsafe).should be_nil

      # No credential to strip → nothing to prove → nil.
      no_creds = action_flow.call(store, "Next-Action: #{aid}\r\n", 200, priv)
      probe.plan(no_creds, unsafe).should be_nil

      # Analytics and edge cookies are not a credential: a public contact form carries them too.
      visitor = action_flow.call(store, "Next-Action: #{aid}\r\nCookie: _ga=GA1.1.1; __cf_bm=abc\r\n", 200, priv)
      probe.plan(visitor, unsafe).should be_nil
      probe.dedup_key(visitor, unsafe).should be_nil

      # The authenticated call itself failed → a matching failure without creds isn't a finding → nil.
      failed = action_flow.call(store, action_headers, 500, priv)
      probe.plan(failed, unsafe).should be_nil
    end
  end

  # A sign-out or a toggle answers this to everyone.
  it "does not take an action that returned nothing for one that gave something away" do
    with_store do |store|
      build = %(0:{"a":"$@1","f":"","b":"k3Jx"}\n)
      { { %(1:"$undefined"\n), 0 }, {"1:null\n", 0}, { %(1:{"items":[1,2]}\n), 1 }, {"1:true\n", 1} }.each do |row, found|
        flow = action_flow.call(store, action_headers, 200, build + row)
        plan = probe.plan(flow, unsafe).not_nil!
        same = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, (build + row).to_slice, nil, 1_i64)
        probe.detections(plan, same, flow).size.should eq(found), row
      end
    end
  end

  it "strips Cookie / Authorization but keeps Next-Action and the body" do
    with_store do |store|
      headers = "Next-Action: #{aid}\r\nCookie: session=secret\r\nAuthorization: Bearer tok\r\nContent-Type: text/x-component\r\n"
      flow = action_flow.call(store, headers, 200, priv)
      text = String.new(probe.plan(flow, unsafe).not_nil!.request)
      text.downcase.should_not contain("\r\ncookie:")
      text.downcase.should_not contain("\r\nauthorization:")
      text.should contain("Next-Action: #{aid}")
      text.should contain(%(["x"]))                               # body preserved
      probe.plan(flow, unsafe).not_nil!.followups.should be_empty # single request
    end
  end

  # RFC 7230 §3.2.4 obs-fold: a line beginning with SP/HTAB continues the header above it.
  # Testing lines independently dropped the `Cookie:` line and kept its continuation, which
  # then reads as a header line of its own — a head gori forged, sent to the origin as the
  # control request the entire finding rests on.
  it "drops an obs-folded credential header's continuation lines with it" do
    with_store do |store|
      headers = "Next-Action: #{aid}\r\nCookie: session=secret;\r\n more=alsosecret\r\nAccept: */*\r\n"
      flow = action_flow.call(store, headers, 200, priv)
      text = String.new(probe.plan(flow, unsafe).not_nil!.request)
      text.downcase.should_not contain("cookie:")
      text.should_not contain("alsosecret") # the folded continuation went with its header
      text.should contain("Next-Action: #{aid}")
      text.should contain("Accept: */*") # the header after the fold survives
    end
  end

  it "keeps an obs-folded NON-credential header whole" do
    with_store do |store|
      headers = "Next-Action: #{aid}\r\nCookie: session=secret\r\nX-Trace: one;\r\n\ttwo\r\nAccept: */*\r\n"
      flow = action_flow.call(store, headers, 200, priv)
      text = String.new(probe.plan(flow, unsafe).not_nil!.request)
      text.downcase.should_not contain("cookie:")
      text.should contain("X-Trace: one;")
      text.should contain("two") # its continuation is not collateral damage
    end
  end

  it "flags a possible missing-authorization (Medium) when the stripped request still returns a comparable 2xx" do
    with_store do |store|
      flow = action_flow.call(store, action_headers, 200, priv)
      plan = probe.plan(flow, unsafe).not_nil!

      # Credential-less re-send STILL returns the privileged payload → possible bypass.
      bypassed = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      dets = probe.detections(plan, bypassed, flow)
      dets.size.should eq(1)
      dets.first.code.should eq("nextjs_action_no_auth")
      dets.first.category.should eq(Gori::Probe::Category::ACTIVE)
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.not_nil!.should contain(aid[0, 8]) # short action id in the evidence
    end
  end

  # The refusal in the action's own result, with the row Next.js sends for every action.
  it "does not flag another result than the one the session got" do
    with_store do |store|
      row = %(0:{"a":"$@1","f":"","b":"Xk29"}\n)
      flow = ->(result : String) {
        probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/x-component\r\n\r\n", method: "POST", target: "/post/12",
          content_type: "text/x-component", body: row + result, req_headers: "Next-Action: 7f3a9c0011223344\r\nCookie: session=8f3a0c1b2d\r\n")
      }
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      answer = ->(result : String) { ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/x-component\r\n", row + result} }) }
      done = flow.call(%(1:{"success":true,"message":"Comment added"}\n))
      [%(1:{"success":false,"message":"You must be logged in"}\n), %(1:{"error":"Your session has expired"}\n), "1:null\n", ""].each do |result|
        probe_run_only("nextjs_action_no_auth", done, answer.call(result), opts: unsafe).should be_empty
      end
      # The same result, with another id in it.
      users = flow.call(%(1:{"users":[{"id":1,"email":"ada@example.com"}],"at":1700000000}\n))
      same = answer.call(%(1:{"users":[{"id":1,"email":"ada@example.com"}],"at":1700000931}\n))
      probe_run_only("nextjs_action_no_auth", users, same, opts: unsafe).size.should eq(1)
    end
  end

  # Next.js names its own `forbidden` boundary in the rows of a page that refuses nobody.
  it "reads past a refusal word that the signed-in answer has as well" do
    with_store do |store|
      rows = %(0:{"a":"$@1","f":["",{"forbidden":"$undefined","unauthorized":"$undefined"}]}\n) +
             %(1:{"users":[{"id":1,"email":"ada@example.com"}]}\n)
      flow = action_flow.call(store, action_headers, 200, rows)
      plan = probe.plan(flow, unsafe).not_nil!
      same = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, rows.to_slice, nil, 1_i64)
      probe.detections(plan, same, flow).size.should eq(1)
    end
  end

  it "does not flag when the control held or the response isn't clearly privileged" do
    with_store do |store|
      flow = action_flow.call(store, action_headers, 200, priv)
      plan = probe.plan(flow, unsafe).not_nil!

      # 401 without creds → the gate held.
      denied = Gori::Repeater::Result.new("HTTP/1.1 401 Unauthorized\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, denied, flow).should be_empty
      # 302 → login is not 2xx.
      redirect = Gori::Repeater::Result.new("HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, redirect, flow).should be_empty
      # A 200 whose body is an in-band "unauthorized" notice → not a bypass.
      inband = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, %({"error":"Unauthorized"}).to_slice, nil, 1_i64)
      probe.detections(plan, inband, flow).should be_empty
      # An empty 200 (no payload returned to the anonymous client).
      empty = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections(plan, empty, flow).should be_empty
      # A trimmed stub far smaller than the authenticated baseline.
      stub = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "ok".to_slice, nil, 1_i64)
      probe.detections(plan, stub, flow).should be_empty
      # A 2xx that bounced the anonymous caller to login in-band (Next.js redirect() header) → control held.
      to_login = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nX-Action-Redirect: /login\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      probe.detections(plan, to_login, flow).should be_empty
      # …same via a plain Location to an auth route on a 2xx.
      loc_login = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nLocation: /auth/signin\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      probe.detections(plan, loc_login, flow).should be_empty
      # A truncated (incomplete) probe response is untrusted → never flags, even if it looks privileged.
      partial = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64, nil, true)
      probe.detections(plan, partial, flow).should be_empty
      # A send failure never flags.
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections(plan, errored, flow).should be_empty
    end
  end

  # `Http1.parse_headers` builds a header VALUE with a bare `String.new`, so a non-UTF-8 byte in a
  # probe response's Location made `LOGIN_PATH.matches?` raise. That raise was caught by
  # `detections`' method-level rescue, which returns NO detections — so the whole rule went silent
  # on that host rather than crashing. Both directions are pinned: the suppression still works, and
  # a genuine bypass is still reported.
  it "still judges a redirect target carrying a non-UTF-8 byte" do
    with_store do |store|
      flow = action_flow.call(store, action_headers, 200, priv)
      plan = probe.plan(flow, unsafe).not_nil!

      # An auth route with a stray byte → control still held, still suppressed.
      bad_login = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nLocation: /auth/\xFFx\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      probe.detections(plan, bad_login, flow).should be_empty

      # A non-auth Location with a stray byte → nothing suppresses, the bypass is reported.
      # This is the case that produced no detection at all before the scrub.
      bad_other = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nLocation: /assets/\xFF.bin\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      dets = probe.detections(plan, bad_other, flow)
      dets.size.should eq(1)
      dets.first.code.should eq("nextjs_action_no_auth")
    end
  end

  it "does not flag when the authenticated baseline had no body to compare against" do
    with_store do |store|
      # An empty-bodied 200 (or a 204) authenticated action: there is no privileged payload to
      # match, so an arbitrary non-empty credential-less response must not produce a finding.
      flow = action_flow.call(store, action_headers, 200, "")
      plan = probe.plan(flow, unsafe).not_nil!
      answered = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, priv.to_slice, nil, 1_i64)
      probe.detections(plan, answered, flow).should be_empty
    end
  end

  it "dedup_key equals plan.dedup_key across gating cases (per-opts)" do
    with_store do |store|
      cases = [
        {headers: action_headers, status: 200, method: "POST"},                                       # credentialed success
        {headers: action_headers, status: 200, method: "GET"},                                        # rare GET action
        {headers: "Next-Action: #{aid}\r\n", status: 200, method: "POST"},                            # no creds → nil
        {headers: "Cookie: s=1\r\n", status: 200, method: "POST"},                                    # no Next-Action → nil
        {headers: action_headers, status: 500, method: "POST"},                                       # not 2xx → nil
        {headers: "Next-Action: #{aid}\r\nAuthorization: Bearer t\r\n", status: 204, method: "POST"}, # bearer + 2xx
      ]
      cases.each do |c|
        d = probe_capture_flow(store, "HTTP/1.1 #{c[:status]} X\r\n\r\n", scheme: "http", host: "t.example",
          target: "/dashboard", method: c[:method], status: c[:status],
          req_headers: c[:headers], req_body: %(["x"]), content_type: nil)
        probe.dedup_key(d, unsafe).should eq(probe.plan(d, unsafe).try(&.dedup_key)),
          "nextjs_action_no_auth #{c[:method]} #{c[:status]}"
      end
    end
  end
end

describe "Gori::Probe::Active::NginxAliasTraversal" do
  probe = Gori::Probe::Active::NginxAliasTraversal.new

  it "only probes a 2xx non-HTML GET whose path is /<seg>/<more>" do
    with_store do |store|
      # The classic case: a static asset under a leading location segment.
      css = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/static/main.css",
        status: 200, content_type: "text/css")
      probe.plan(css).should_not be_nil

      # HTML baseline is skipped (a SPA catch-all would byte-match the traversal probe with no bug).
      html = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/app/index",
        status: 200, content_type: "text/html")
      probe.plan(html).should be_nil
      # A media-type parameter mentioning HTML does not turn a JSON resource into an HTML fallback.
      profiled_json = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/api/items",
        status: 200, content_type: "application/json; profile=text/html")
      probe.plan(profiled_json).should_not be_nil
      # A non-2xx resource has nothing to re-fetch.
      missing = probe_capture_flow(store, "HTTP/1.1 404 Not Found\r\n\r\n", target: "/static/x.js",
        status: 404, content_type: "application/javascript")
      probe.plan(missing).should be_nil
      # Single-segment / directory paths have no resource under a location to fold `..` after.
      root = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/favicon.ico",
        status: 200, content_type: "image/x-icon")
      probe.plan(root).should be_nil
      dir = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/static/",
        status: 200, content_type: "text/css")
      probe.plan(dir).should be_nil
      # HEAD is excluded — the confirmation compares bodies and HEAD returns none.
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/static/main.css",
        status: 200, method: "HEAD", content_type: "text/css")
      probe.plan(head).should be_nil
    end
  end

  # nginx puts both on every file it reads from an alias; an API answer has neither.
  it "asks only about an answer that carries a file's date or tag" do
    with_store do |store|
      plan = ->(headers : String) {
        probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{headers}\r\n", target: "/api/items/7", content_type: "application/json"))
      }
      plan.call("Content-Type: application/json\r\n").should be_nil
      plan.call("Last-Modified: Wed, 01 Oct 2025 10:00:00 GMT\r\n").should_not be_nil
      plan.call("etag: W/\"5f-1\"\r\n").should_not be_nil
    end
  end

  it "folds `..` after the leading segment, keeping the query, and stays origin-form" do
    with_store do |store|
      css = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/static/js/app.js?v=3",
        status: 200, content_type: "application/javascript")
      plan = probe.plan(css).not_nil!
      String.new(plan.request).each_line.first.should start_with("GET /static../static/js/app.js?v=3 ")

      # A forward-proxy absolute-form flow is normalized to origin-form before the fold.
      abs = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", scheme: "http", host: "t.example",
        target: "http://t.example/assets/style.css", status: 200, content_type: "text/css")
      line = String.new(probe.plan(abs).not_nil!.request).each_line.first
      line.should start_with("GET /assets../assets/style.css ")
      line.should_not contain("http://t.example")
    end
  end

  # The fold has to land on the `location` prefix EXACTLY, so a one-segment guess only ever
  # tested `location /static`. Against `location /assets/js` the single probe asked a question the
  # server was always going to answer 404 to — a question never asked, not a clean result.
  it "also probes the two-segment location boundary as a follow-up" do
    with_store do |store|
      deep = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/assets/js/app.js?v=3",
        status: 200, content_type: "application/javascript")
      plan = probe.plan(deep).not_nil!
      String.new(plan.request).each_line.first.should start_with("GET /assets../assets/js/app.js?v=3 ")
      plan.followups.map { |r| String.new(r).each_line.first.split(' ')[1] }.should eq([
        "/assets/js../assets/js/app.js?v=3", "/assets..", "/assets/js..",
        # The controls for a match, at the deepest boundary.
        "/assets/js..gorinx/assets/js/app.js?v=3", "/assets/js..gorinx",
      ])

      # Two segments only: `/static/main.css` has nothing UNDER a two-segment prefix, so the
      # deeper legs are not built.
      shallow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/static/main.css",
        status: 200, content_type: "text/css")
      probe.plan(shallow).not_nil!.followups.map { |r| String.new(r).each_line.first }
        .should eq(["GET /static.. HTTP/1.1", "GET /static..gorinx/static/main.css HTTP/1.1", "GET /static..gorinx HTTP/1.1"])
      # …and a trailing-slash directory under two segments likewise has no resource to re-fetch.
      dir = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: "/assets/js/",
        status: 200, content_type: "application/javascript")
      probe.plan(dir).not_nil!.followups.size.should eq(3)

      probe.requests_per_flow.should eq(2..6)
    end
  end

  it "confirms on EITHER leg, naming the boundary that matched" do
    with_store do |store|
      deep = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\nContent-Type: application/javascript\r\n\r\n",
        target: "/assets/js/app.js", status: 200, content_type: "application/javascript", body: "var a=1;")
      plan = probe.plan(deep).not_nil!
      same = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\n\r\n".to_slice, "var a=1;".to_slice, nil, 1_i64)
      miss = Gori::Repeater::Result.new(
        "HTTP/1.1 404 Not Found\r\n\r\n".to_slice, "nope".to_slice, nil, 1_i64)

      # Only the DEEPER boundary is the real one: the first leg 404s, the follow-up matches.
      dets = probe.detections_all(plan, [miss, same, miss, miss, miss], deep)
      dets.size.should eq(1)
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.first.evidence.not_nil!.should contain("/assets/js../assets/js/app.js")

      # The outer boundary matching names the outer target instead, and reports once either way.
      outer = probe.detections_all(plan, [same, same, miss, miss, miss], deep)
      outer.size.should eq(1)
      outer.first.evidence.not_nil!.should contain("/assets../assets/js/app.js")

      # Neither leg matching is a clean result, and a match without a control answer is not one.
      probe.detections_all(plan, [miss, miss, miss, miss, miss], deep).should be_empty
      probe.detections_all(plan, [same, same, miss, miss], deep).should be_empty
    end
  end

  it "flags High only when the folded path returns byte-identical content" do
    with_store do |store|
      css = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\nContent-Type: text/css\r\n\r\n",
        target: "/static/main.css", status: 200, content_type: "text/css", body: "body{color:red}")
      plan = probe.plan(css).not_nil!

      # Vulnerable: the same file comes back through the fold → confirmed.
      hit = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nContent-Type: text/css\r\n\r\n".to_slice, "body{color:red}".to_slice, nil, 1_i64)
      not_found = Gori::Repeater::Result.new(
        "HTTP/1.1 404 Not Found\r\n\r\n".to_slice, "nope".to_slice, nil, 1_i64)
      dets = probe.detections_all(plan, [hit, not_found, not_found], css)
      dets.size.should eq(1)
      dets.first.code.should eq("nginx_alias_traversal")
      dets.first.severity.should eq(Gori::Store::Severity::High)

      # Not vulnerable: the folded path 404s → not flagged.
      probe.detections_all(plan, [not_found, not_found, not_found], css).should be_empty
      # A 200 with a DIFFERENT body (e.g. a catch-all page) is not the same resource → not flagged.
      other = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\n\r\n".to_slice, "something else".to_slice, nil, 1_i64)
      probe.detections_all(plan, [other, not_found, not_found], css).should be_empty
      # A send failure never flags.
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan, [errored, not_found, not_found], css).should be_empty
      # Nor does a control that was never answered, or that a limiter or an outage answered.
      probe.detections_all(plan, [hit, not_found, errored], css).should be_empty
      {"429 Too Many Requests", "503 Service Unavailable", "500 Oops"}.each do |status|
        cut = Gori::Repeater::Result.new("HTTP/1.1 #{status}\r\n\r\n".to_slice, "busy".to_slice, nil, 1_i64)
        probe.detections_all(plan, [hit, not_found, cut], css).should be_empty
      end
    end
  end

  # A host that gives every path the same non-HTML answer matches any fold.
  {"image/gif" => "GIF89a-pixel", "application/json" => %({"status":"ok"})}.each do |type, answer|
    it "refuses a host that answers every path with one #{type}" do
      with_store do |store|
        origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: #{type}\r\n", answer} })
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\nContent-Type: #{type}\r\n\r\n",
          target: "/t/a/pixel", status: 200, content_type: type, body: answer)
        probe_run_only("nginx_alias_traversal", flow, origin).should be_empty
        origin.wire.size.should eq(5)
      end
    end
  end

  # `location /static { alias /srv/app/static/; }`: the prefix is swapped as text, then the path
  # is resolved.
  it "still confirms a real alias, and sends no control when nothing matched" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\nContent-Type: text/css\r\n\r\n",
        target: "/static/css/main.css", status: 200, content_type: "text/css", body: "body{color:red}")
      serve = ->(prefix : String) {
        ProbeSimOrigin.new(->(req : String) {
          path = req.split(' ')[1]
          file = path.starts_with?(prefix) ? Path.posix("/srv/app/static/" + path[prefix.size..]).normalize.to_s : ""
          file == "/srv/app/static/css/main.css" ? {"200 OK", "Content-Type: text/css\r\n", "body{color:red}"} : {"404 Not Found", "", "nope"}
        })
      }
      vulnerable = serve.call("/static")
      probe_run_only("nginx_alias_traversal", flow, vulnerable).map(&.code).should eq(["nginx_alias_traversal"])
      # `error_page 404` answered with the app shell, or a redirect home.
      { {"200 OK", "", "<html><div id=root></div></html>"}, {"302 Found", "Location: /\r\n", ""} }.each do |fallback|
        soft = ProbeSimOrigin.new(->(req : String) {
          answer = vulnerable.send(req.to_slice)
          String.new(answer.head).includes?(" 404 ") ? fallback : {"200 OK", "Content-Type: text/css\r\n", "body{color:red}"}
        })
        probe_run_only("nginx_alias_traversal", flow, soft).size.should eq(1), fallback[0]
      end
      vulnerable = serve.call("/static")
      probe_run_only("nginx_alias_traversal", flow, vulnerable).size.should eq(1)
      vulnerable.wire.size.should eq(5)
      fixed = serve.call("/static/")
      probe_run_only("nginx_alias_traversal", flow, fixed).should be_empty
      fixed.wire.size.should eq(4)
    end
  end

  # `location /static { alias /srv/app/staticfiles/; }`: no fold can name the file, and
  # `/static..` is a directory all the same.
  it "reads nginx redirecting `/static..` as a directory, against a name that does not exist" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\nContent-Type: text/css\r\n\r\n",
        target: "/static/css/main.css", status: 200, content_type: "text/css", body: "body{color:red}")
      serve = ->(server : String, redirects : Proc(String, Bool)) {
        ProbeSimOrigin.new(->(req : String) {
          path = req.split(' ')[1]
          if redirects.call(path)
            {"301 Moved Permanently", "Location: https://acme.test#{path}/\r\n", "<hr><center>#{server}</center>"}
          else
            {"404 Not Found", "", "nope"}
          end
        })
      }
      parent = ->(path : String) { path == "/static.." }
      hit = probe_run_only("nginx_alias_traversal", flow, serve.call("nginx/1.24.0", parent))
      hit.map { |d| {d.severity, d.evidence} }.should eq([
        {Gori::Store::Severity::High, "/static.. redirected to /static../ as a directory: `location` prefix lacks a trailing slash (nothing was read)"},
      ])
      # A Windows server drops the dots, and a rewrite that appends a slash does it to any name.
      probe_run_only("nginx_alias_traversal", flow, serve.call("Apache", parent)).should be_empty
      any = ->(path : String) { !path.ends_with?('/') }
      probe_run_only("nginx_alias_traversal", flow, serve.call("nginx", any)).should be_empty
    end
  end

  it "asks a directory once per file extension" do
    with_store do |store|
      key = ->(target : String) { probe.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", target: target, content_type: "text/css")) }
      key.call("/static/css/a.css").should eq(key.call("/static/css/vendor/b.css"))
      key.call("/static/css/a.css").should_not eq(key.call("/static/css/a.woff2"))
      key.call("/static/css/a.css").should_not eq(key.call("/static/img/a.css"))
    end
  end

  it "dedup_key equals plan.dedup_key across eligible/ineligible flows" do
    with_store do |store|
      cases = [
        {target: "/static/main.css", method: "GET", status: 200, ct: "text/css"},        # eligible
        {target: "/static/main.css?v=1", method: "GET", status: 200, ct: "text/css"},    # query stripped in key
        {target: "/a/b/c.js", method: "GET", status: 200, ct: "application/javascript"}, # deep path
        {target: "/static/main.css", method: "GET", status: 200, ct: "text/html"},       # HTML → nil
        {target: "/static/main.css", method: "GET", status: 404, ct: "text/css"},        # non-2xx → nil
        {target: "/static/main.css", method: "HEAD", status: 200, ct: "text/css"},       # HEAD → nil
        {target: "/favicon.ico", method: "GET", status: 200, ct: "image/x-icon"},        # single segment → nil
        {target: "/has space", method: "GET", status: 200, ct: "text/css"},              # malformed → nil
      ]
      cases.each do |c|
        d = probe_capture_flow(store, "HTTP/1.1 #{c[:status]} X\r\nETag: \"5f-1\"\r\n\r\n", scheme: "http", host: "t.example",
          target: c[:target], method: c[:method], status: c[:status], content_type: c[:ct])
        probe.dedup_key(d).should eq(probe.plan(d).try(&.dedup_key)),
          "nginx_alias_traversal #{c[:target]} #{c[:method]} #{c[:status]} #{c[:ct]}"
      end
    end
  end

  it "widens to non-GET body methods under allow_unsafe, but never HEAD" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", scheme: "http", host: "t.example",
        target: "/static/main.css", method: "POST", status: 200, content_type: "text/css")
      probe.plan(post).should be_nil             # GET-only by default
      probe.plan(post, unsafe).should_not be_nil # body-differential still works on a POST
      probe.dedup_key(post, unsafe).should eq(probe.plan(post, unsafe).try(&.dedup_key))
      # HEAD has no body to diff — excluded even with allow_unsafe.
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nETag: \"5f-1\"\r\n\r\n", scheme: "http", host: "t.example",
        target: "/static/main.css", method: "HEAD", status: 200, content_type: "text/css")
      probe.plan(head, unsafe).should be_nil
    end
  end
end

describe "Gori::Probe::Active::PathNormalizationBypass" do
  probe = Gori::Probe::Active::PathNormalizationBypass.new
  resp = ->(status : Int32) { Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64) }

  it "plans a deterministic set of normalization variants that resolve to the original path" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      plan.params.size.should eq(8)
      # 7 remaining variants, the eight controls, the variants and the canonical path twice more, two controls
      plan.followups.size.should eq(35)
      # The canonical control follows the variants and asks for the path verbatim; the soft-404
      # control asks for a sibling no trick folds back to it, plain and then behind each trick that
      # changes how the path begins.
      plan.followups[7..14].map { |r| String.new(r).each_line.first }.should eq([
        "GET /admin HTTP/1.1", "GET /admin-gori-nx HTTP/1.1", "GET /x/..;/admin-gori-nx HTTP/1.1",
        "GET /%2e/admin-gori-nx HTTP/1.1", "GET //admin-gori-nx HTTP/1.1", "GET /%61dmin-gori-nx HTTP/1.1",
        "GET /ADMIN-GORI-NX HTTP/1.1", "GET /admin-gori-nx/ HTTP/1.1",
      ])
      plan.followups[15..32].should eq(([plan.request] + plan.followups[0..7]) * 2)
      plan.followups[33..].map { |r| String.new(r).each_line.first }.should eq(["GET /admin-gori-nx HTTP/1.1"] * 2)
      String.new(plan.request).should contain("GET /x/..;/admin ")
      String.new(plan.followups[1]).should contain("GET //admin ")
      String.new(plan.followups[4]).should contain("GET /%61dmin ")
      # `/admin/` is asked for once, in the one spelling that has its own guard.
      String.new(plan.followups[6]).should contain("GET /admin/ ")
      req_all = ([plan.request] + plan.followups).map { |b| String.new(b) }.join
      req_all.should_not contain("/admin// ")
      req_all.should_not contain("/admin/. ")
    end
  end

  it "flags Medium and names the trick when a variant flips to 2xx" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      # Variant index 1 is `leading-encoded-dot`; the last entry is the canonical-path control.
      results = [resp.call(403), resp.call(200)] + Array.new(7) { resp.call(403) }
      unknown = Array.new(7) { resp.call(404) }
      # The variant and the control have to go the same way twice more.
      probe.detections_all(plan, results + unknown, detail).should be_empty
      probe.detections_all(plan, results + unknown + results + Array.new(9) { resp.call(403) }, detail).should be_empty
      dets = probe.detections_all(plan, results + unknown + results + results, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("path_normalization_bypass")
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      dets.first.evidence.not_nil!.should contain("leading-encoded-dot")
      dets.first.evidence.not_nil!.should contain("canonical path still denied")
    end
  end

  # Without the control, a 403 that cleared on its own made EVERY variant look like a bypass.
  it "does not fire when the canonical path is served too (the gate simply opened)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      all_open = Array.new(9) { resp.call(200) }
      probe.detections_all(plan, all_open, detail).should be_empty
      # A missing or errored control is no attribution either.
      probe.detections_all(plan, [resp.call(403), resp.call(200)] + Array.new(6) { resp.call(403) }, detail).should be_empty
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan, [resp.call(403), resp.call(200)] + Array.new(6) { resp.call(403) } + [errored], detail).should be_empty
    end
  end

  # The evidence says "canonical path still denied", so a control that is not 401/403 (a rate
  # limit, an outage, a 404) cannot back it, even when a variant answers 2xx.
  it "does not fire when the control is not an access-control denial" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      results = ->(status : Int32) {
        round = [resp.call(403), resp.call(200)] + Array.new(6) { resp.call(403) } + [resp.call(status)]
        round + Array.new(7) { resp.call(404) } + round + round
      }
      [429, 503, 404, 302].each do |st|
        probe.detections_all(plan, results.call(st), detail).should be_empty
      end
      probe.detections_all(plan, results.call(401), detail).size.should eq(1)
    end
  end

  # nginx `location = /admin { deny all; }` in front of an SPA: `/admin%20` misses the exact ACL
  # and falls through to `try_files … /index.html`, which answers every unknown path with the same
  # 200 shell. The variant "flips" to 2xx while `/admin` stays 403, yet nothing was bypassed.
  it "does not fire when the 2xx variant is the catch-all page an unknown path also gets" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      shell = "<!doctype html><html><head><title>App</title></head><body><div id=\"root\"></div></body></html>"
      spa = ->(status : Int32, body : String) {
        Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
      }
      denied = spa.call(403, "<html><body>403 Forbidden</body></html>")
      results = ->(body : String, unknown : Gori::Repeater::Result) {
        round = Array.new(4) { denied } + [spa.call(200, body)] + Array.new(4) { denied }
        round + [unknown] + Array.new(6) { denied } + round + round
      }
      probe.detections_all(plan, results.call(shell, spa.call(200, shell)), detail).should be_empty

      # The real admin page differs from the shell, so the same flip with a distinct body still fires.
      console = "<html><body>Admin console: 14 users</body></html>"
      probe.detections_all(plan, results.call(console, spa.call(200, shell)), detail).first.evidence.not_nil!.should contain("encoded-space")

      # A limiter in place of the unknown path's page: whether there is a catch-all was not seen.
      probe.detections_all(plan, results.call(console, spa.call(429, "slow down")), detail).should be_empty
    end
  end

  # The shell of an app that sets a CSP nonce or a CSRF token is new on every request.
  it "does not fire when the catch-all page carries generated tokens, or is little but the path" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      pages = {
        ->(_path : String) {
          nonce = Random::Secure.urlsafe_base64(16)
          %(<html><head><meta name="csrf-token" content="#{Random::Secure.urlsafe_base64(64)}"><script nonce="#{nonce}" src="/app.js"></script>) +
          %(<style nonce="#{nonce}">b{}</style></head><body><div id="root"></div></body></html>)
        },
        ->(path : String) { "<h1>Not found</h1><p>Nothing at <code>#{path}</code></p>" },
        ->(path : String) { %({"code":404,"path":"#{path.gsub('/', "\\/")}","timestamp":#{Time.utc.to_unix_ms}}) },
      }
      pages.each do |page|
        origin = ProbeSimOrigin.new(->(req : String) {
          path = req.split(' ')[1]
          path == "/admin" ? {"403 Forbidden", "", "denied"} : {"200 OK", "", page.call(path)}
        })
        probe_run_only("path_normalization_bypass", detail, origin).should be_empty
      end
    end
  end

  # `app.use("/api", auth)` in front of `app.get("*", index.html)`: a trick that changes how the path
  # begins leaves the gated prefix and lands on the shell, while `/api/users-gori-nx` stays behind
  # the gate and cannot show it.
  it "does not fire when a trick only leaves the gated prefix for the catch-all page" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/api/users", status: 401)
      shell = "<!doctype html><html><head><title>App</title></head><body><div id=\"root\"></div></body></html>"
      path = ->(req : String) { req.split(' ')[1] }
      spa = ProbeSimOrigin.new(->(req : String) {
        path.call(req).starts_with?("/api/") ? {"401 Unauthorized", "", "denied"} : {"200 OK", "", shell}
      })
      probe_run_only("path_normalization_bypass", detail, spa).should be_empty
      spa.wire.size.should eq(11)

      # The same layout with a backend that folds the path before routing: a real bypass.
      real = ProbeSimOrigin.new(->(req : String) {
        folded = path.call(req).lchop("/.").lchop("/%2e")
        if path.call(req).starts_with?("/api/")
          {"401 Unauthorized", "", "denied"}
        elsif folded == "/api/users"
          {"200 OK", "", %({"users":["alice","bob"]})}
        elsif folded.starts_with?("/api/")
          {"404 Not Found", "", "no such route"}
        else
          {"200 OK", "", shell}
        end
      })
      hit = probe_run_only("path_normalization_bypass", detail, real)
      hit.size.should eq(1)
      hit.first.evidence.not_nil!.should contain("via leading-encoded-dot;")
    end
  end

  # One backend of three lacks the rule, so any request may be served, and the next one denied.
  it "declines a pool where one backend serves everybody" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      9.times do |start|
        n = start
        pool = ProbeSimOrigin.new(->(req : String) {
          return {"404 Not Found", "", "no such page"} if req.includes?("gori-nx")
          (n += 1) % 3 == 0 ? {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} : {"403 Forbidden", "", "denied"}
        })
        probe_run_only("path_normalization_bypass", detail, pool).should be_empty
      end
      # The bypass itself costs four requests more than its controls.
      real = ProbeSimOrigin.new(->(req : String) {
        return {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} if req.includes?(" /admin%20 ")
        req.includes?("gori-nx") ? {"404 Not Found", "", "no such page"} : {"403 Forbidden", "", "denied"}
      })
      probe_run_only("path_normalization_bypass", detail, real).size.should eq(1)
      real.wire.size.should eq(14)
    end
  end

  # What a limiter answers says nothing about the trick, and takes nothing back.
  it "keeps a trick that worked when a limiter cuts the repeats off" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      {"429 Too Many Requests", "503 Service Unavailable"}.each do |status|
        (11..14).each do |from| # the repeats
          sent = 0
          limited = ProbeSimOrigin.new(->(req : String) {
            return {status, "", "slow down"} if (sent += 1) >= from
            return {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} if req.includes?(" /admin%20 ")
            req.includes?("gori-nx") ? {"404 Not Found", "", "no such page"} : {"403 Forbidden", "", "denied"}
          })
          probe_run_only("path_normalization_bypass", detail, limited).size.should eq(1), "#{status} from #{from}"
        end
      end
    end
  end

  # The first one deletes the user, so a second finds nothing.
  it "does not send a DELETE that worked again" do
    with_store do |store|
      unsafe = Gori::Probe::Active::Options.new(allow_unsafe: true)
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/users/5", status: 403, method: "DELETE")
      deleted = false
      origin = ProbeSimOrigin.new(->(req : String) {
        return {"403 Forbidden", "", "denied"} unless req.starts_with?("DELETE //users/5 ")
        gone, deleted = deleted, true
        gone ? {"404 Not Found", "", "no such user"} : {"200 OK", "", %({"deleted":5})}
      })
      probe_run_only("path_normalization_bypass", detail, origin, opts: unsafe).size.should eq(1)
      origin.wire.count(&.starts_with?("DELETE //users/5 ")).should eq(1)
    end
  end

  # `Welcome` holds the last segment of `/api/me`, and only one of the two pages lost it.
  it "takes the same words out of both pages" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/api/me", status: 401)
      shell = "<html><head><title>Acme</title></head><body><div id=\"root\">Welcome home, some time</div></body></html>"
      spa = ProbeSimOrigin.new(->(req : String) { req.split(' ')[1] == "/api/me" ? {"401 Unauthorized", "", "no"} : {"200 OK", "", shell} })
      probe_run_only("path_normalization_bypass", detail, spa).should be_empty
    end
  end

  # Which of its pages the origin shows is chance, so one round may tell the two paths apart.
  it "asks again where an unknown path is served too" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 401 Unauthorized\r\n\r\n", target: "/admin", status: 401)
      n = 0
      faces = ProbeSimOrigin.new(->(req : String) {
        gated = req.split(' ')[1] == "/admin"
        n += 1 unless gated
        gated ? {"401 Unauthorized", "", "no"} : {"200 OK", "", n <= 7 ? "<h1>Spring sale</h1><p>All shoes at half price</p>" : (n < 15 ? "<h1>New arrivals</h1><p>Coats and hats</p>" : "<h1>Spring sale</h1><p>All shoes at half price</p>")}
      })
      probe_run_only("path_normalization_bypass", detail, faces).should be_empty
      # A gated page that is never the same twice still is no page of an unknown path.
      line = 0
      log = ProbeSimOrigin.new(->(req : String) {
        path = req.split(' ')[1]
        words = (1..40).map { |i| "entry#{(line += 7) * i % 9973}" }.join(' ')
        path == "/admin" ? {"401 Unauthorized", "", "no"} : {"200 OK", "", path == "/admin%20" ? "<h1>Log</h1>#{words}" : "<h1>Nothing here</h1><p>Try the search</p>"}
      })
      probe_run_only("path_normalization_bypass", detail, log).size.should eq(1)
      # The gated page itself comes back again.
      real = ProbeSimOrigin.new(->(req : String) {
        path = req.split(' ')[1]
        path == "/admin" ? {"401 Unauthorized", "", "no"} : {"200 OK", "", path == "/admin%20" ? "<h1>Users</h1><td>alice</td><td>bob</td>" : "<h1>Nothing here</h1><p>Try the search</p>"}
      })
      probe_run_only("path_normalization_bypass", detail, real).size.should eq(1)
    end
  end

  # A page for unknown paths that links to the gated page names it, whichever path was asked for.
  it "does not read a page that links to the gated path as that page" do
    with_store do |store|
      page = %(<html><head><title>Acme</title><base href="/app/"></head><body><nav><a href="/app">Home</a>) +
             %(<a href="/app/orders">Orders</a><a href="/login?next=/app">Sign in</a></nav><h1>Page not found</h1></body></html>)
      {"401 Unauthorized", "403 Forbidden"}.each do |denied|
        detail = probe_capture_flow(store, "HTTP/1.1 #{denied}\r\n\r\n", target: "/app", status: denied.to_i(strict: false))
        [true, false].each do |exact|
          origin = ProbeSimOrigin.new(->(req : String) {
            path = req.split(' ')[1]
            (exact ? path == "/app" : path.starts_with?("/app")) ? {denied, "", "no"} : {"200 OK", "", page}
          })
          probe_run_only("path_normalization_bypass", detail, origin).should be_empty
        end
      end
    end
  end

  # `/orders/5-gori-nx` is order 5 to every parser that reads the leading digits.
  it "asks for a path that no numeric id answers" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/orders/5", status: 403)
      origin = ProbeSimOrigin.new(->(req : String) {
        path = req.split(' ')[1]
        id = path.lchop("/orders/").to_i?(strict: false)
        path == "/orders/5" ? {"403 Forbidden", "", "denied"} : id == 5 ? {"200 OK", "", "Order 5: a desk lamp"} : {"404 Not Found", "", "no"}
      })
      probe_run_only("path_normalization_bypass", detail, origin).size.should eq(1)
      origin.wire.any?(&.includes?("/orders/gori-nx-5")).should be_true
    end
  end

  it "keeps the captured query on the variants and the controls" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin/user?id=7", status: 403)
      needs_id = ProbeSimOrigin.new(->(req : String) {
        path, _, query = req.split(' ', 3)[1].partition('?')
        if path == "/admin/user"
          {"403 Forbidden", "", "denied"}
        elsif path == "/admin/user%20"
          query == "id=7" ? {"200 OK", "", "user seven"} : {"400 Bad Request", "", "id is required"}
        else
          {"404 Not Found", "", "no"}
        end
      })
      probe_run_only("path_normalization_bypass", detail, needs_id).size.should eq(1)
      needs_id.wire.all?(&.includes?("?id=7 HTTP/1.1")).should be_true
      rule = Gori::Probe::Active::PathNormalizationBypass.new
      rule.dedup_key(detail).should eq(rule.plan(detail).not_nil!.dedup_key)
      rule.dedup_key(detail).not_nil!.should_not contain("id=7")
    end
  end

  it "sends no control unless a variant was served, and stops when the gate is open" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      strict = ProbeSimOrigin.new(->(_req : String) { {"403 Forbidden", "", "denied"} })
      probe_run_only("path_normalization_bypass", detail, strict).should be_empty
      strict.wire.size.should eq(8)
      open = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "admin"} })
      probe_run_only("path_normalization_bypass", detail, open).should be_empty
      open.wire.size.should eq(9)
    end
  end

  # A framework not-found page served with 200 prints the path it was asked for, so the variant
  # and the control differ by a few bytes and never by size alone.
  it "does not fire when the catch-all page echoes the requested path" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      page = ->(path : String) {
        body = "<!doctype html><html><head><title>Page not found</title><link rel=\"stylesheet\" href=\"/static/site.css\"></head>" \
               "<body><header><a href=\"/\">Acme Portal</a><nav><a href=\"/products\">Products</a><a href=\"/pricing\">Pricing</a>" \
               "<a href=\"/docs\">Documentation</a><a href=\"/support\">Support</a></nav></header><main><h1>We could not find that page</h1>" \
               "<p>The address <code>#{path}</code> does not match anything on this site. Check the spelling, or go back to the " \
               "<a href=\"/\">home page</a> and use the navigation or the search box to find what you were looking for.</p></main>" \
               "<footer><p>Copyright Acme Corporation. All rights reserved.</p><a href=\"/privacy\">Privacy</a><a href=\"/terms\">Terms</a></footer></body></html>"
        Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
      }
      denied = Gori::Repeater::Result.new("HTTP/1.1 403 Forbidden\r\n\r\n".to_slice, "denied".to_slice, nil, 1_i64)
      results = Array.new(4) { denied } + [page.call("/admin%20")] + Array.new(4) { denied } + [page.call("/admin-gori-nx")]
      probe.detections_all(plan, results, detail).should be_empty
    end
  end

  it "does not fire when every variant stays denied, or a variant is 3xx" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan, Array.new(9) { resp.call(403) }, detail).should be_empty
      redir = [resp.call(302)] + Array.new(8) { resp.call(403) }
      probe.detections_all(plan, redir, detail).should be_empty
    end
  end

  # Each behind a gate that compares the raw path: `merge_slashes`, Express and IIS on the case of a
  # path, and Express, Java and WSGI on its trailing slash.
  it "finds a backend that merges slashes, ignores case, or drops a trailing slash" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      folding = ->(fold : Proc(String, String)) {
        ProbeSimOrigin.new(->(req : String) {
          path = req.split(' ')[1]
          return {"403 Forbidden", "", "denied"} if path == "/admin"
          fold.call(path) == "/admin" ? {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} : {"404 Not Found", "", "no such page"}
        })
      }
      {
        "double-slash"   => ->(path : String) { path.gsub("//", "/") },
        "upper-case"     => ->(path : String) { path.downcase },
        "trailing-slash" => ->(path : String) { path.rchop('/') },
      }.each do |name, fold|
        hit = probe_run_only("path_normalization_bypass", detail, folding.call(fold))
        hit.map(&.evidence).should eq(["403 → 2xx via #{name}; canonical path still denied"])
      end
    end
  end

  # A denied path without a letter or with its slash has fewer tricks than the unknown one next to it.
  it "finds a bypass of a path that ends in a slash or has no letter" do
    with_store do |store|
      ["/admin/", "/12345", "/12345/", "/ADMIN/"].each do |gated|
        detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: gated, status: 403)
        origin = ProbeSimOrigin.new(->(req : String) {
          path = req.split(' ')[1]
          return {"403 Forbidden", "", "denied"} if path.starts_with?(gated)
          real = URI.decode(path).gsub("/./", "/")
          real == gated ? {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"} : {"404 Not Found", "", "no such page"}
        })
        probe_run_only("path_normalization_bypass", detail, origin).map(&.evidence)
          .should eq(["403 → 2xx via leading-encoded-dot, encoded-letter; canonical path still denied"]), gated
      end
    end
  end

  # S3 behind a CDN: every key that is not there is a 403, and `about/` is an object of its own.
  it "takes a trailing slash for another page where an unknown path is refused as well" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/about", status: 403)
      bucket = ProbeSimOrigin.new(->(req : String) {
        req.split(' ')[1] == "/about/" ? {"200 OK", "", "<h1>About us</h1>"} : {"403 Forbidden", "", "<Code>AccessDenied</Code>"}
      })
      probe_run_only("path_normalization_bypass", detail, bucket).should be_empty
    end
  end

  # An expired session sends every page of the site to the sign-in form, so ACTIVE leaves them alone.
  it "asks behind a redirect to sign in under aggressive opts only" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: /login?next=/admin\r\n\r\n", target: "/admin", status: 302)
      moved = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: /admin/home\r\n\r\n", target: "/admin", status: 302)
      aggressive = Gori::Probe::Active::Options.new(aggressive: true)
      probe.plan(detail).should be_nil
      probe.plan(moved, aggressive).should be_nil
      probe.dedup_key(detail, aggressive).should eq(probe.plan(detail, aggressive).not_nil!.dedup_key)
      gated = ->(served : String) {
        ProbeSimOrigin.new(->(req : String) {
          case req.split(' ')[1]
          when "/admin" then {"302 Found", "Location: /login?next=/admin\r\n", ""}
          when served   then {"200 OK", "", "<h1>Users</h1><p>alice, bob</p>"}
          else               {"404 Not Found", "", "no such page"}
          end
        })
      }
      probe_run_only("path_normalization_bypass", detail, gated.call("//admin"), opts: aggressive).map(&.evidence)
        .should eq(["302 → 2xx via double-slash; canonical path still denied"])
      probe_run_only("path_normalization_bypass", detail, gated.call("/other"), opts: aggressive).should be_empty
    end
  end

  # A shop's not-found page answers 200 and shows a few random products.
  it "does not fire where two paths that do not exist get two pages" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      goods = (1..60).map { |i| "item#{('a' + i % 26)}#{('a' + i // 26)}" }
      n = 0
      page = ->(what : String) { "<h1>#{what}</h1><ul>#{(0...12).map { |i| "<li>#{goods[(n * 13 + i * 7) % 60]} #{goods[(n * 29 + i) % 60]}</li>" }.join}</ul>" }
      shop = ProbeSimOrigin.new(->(req : String) {
        n += 1
        req.split(' ')[1] == "/admin" ? {"403 Forbidden", "", "denied"} : {"200 OK", "", page.call("Not here, but look")}
      })
      probe_run_only("path_normalization_bypass", detail, shop).should be_empty
    end
  end

  it "widens the variant set under aggressive opts, with a distinct dedup key" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 Forbidden\r\n\r\n", target: "/admin", status: 403)
      aggr = Gori::Probe::Active::Options.new(aggressive: true)
      wide = probe.plan(detail, aggr).not_nil!
      wide.params.size.should eq(10)
      # All but one variant stay unsent in each repeat.
      (wide.followups.size + 1 - 2 * (wide.params.size - 1)).should be <= probe.requests_per_flow.end
      # The aggressive key must differ so an ACTIVE->AGGRESSIVE re-arm actually sends the extra variant.
      probe.dedup_key(detail, aggr).should_not eq(probe.dedup_key(detail))
    end
  end

  it "gates on a safe method, a 401/403 status, and a non-root, non-degenerate path" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/", status: 403)).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403, method: "POST")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/a/../b", status: 403)).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 401 F\r\n\r\n", target: "/admin", status: 401)).should_not be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/admin", "/admin?x=1", "/a/b/c", "http://acme.test/admin"].each do |t|
        d = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: t, status: 403)
        probe.dedup_key(d).should eq(probe.plan(d).try(&.dedup_key))
      end
      ok = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin")
      probe.dedup_key(ok).should be_nil
      probe.plan(ok).should be_nil
    end
  end
end

describe "Gori::Probe::Active::UrlRewriteBypass" do
  probe = Gori::Probe::Active::UrlRewriteBypass.new
  resp = ->(status : Int32, body : String) do
    Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
  end

  it "plans a `GET /` probe (with rewrite headers) plus a clean control" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      req = String.new(plan.request)
      req.should contain("GET / ")
      req.should contain("X-Original-URL: /admin")
      req.should contain("X-Rewrite-URL: /admin")
      # A control, a second one (root-stability check), then the probe and the control again.
      control, control2, again, *others = plan.followups.map { |f| String.new(f) }
      again.should eq(req)
      others.should eq([control, control, req, control])
      control.should_not contain("X-Original-URL")
      control2.should eq(control)
    end
  end

  it "flags Medium when the probe serves different content than the root control" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      dets = probe.detections_all(plan,
        (0..7).map { |i| i.divisible_by?(3) ? resp.call(200, "ADMINPAGE") : resp.call(404, "nf") }, detail)
      dets.size.should eq(1)
      # A root with two faces showed one of them four times, then the other.
      probe.detections_all(plan,
        (0..7).map { |i| resp.call(200, i.divisible_by?(3) || i == 7 ? "ADMINPAGE" : "HOME") }, detail).should be_empty
      dets.first.code.should eq("url_rewrite_bypass")
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  # The finding rests entirely on "probe differs from root". A root whose body length moves
  # between requests (a varying CSRF token, a timestamp) made EVERY 401/403/404 path differ.
  it "declines when the two root controls disagree (root is not stable enough to diff)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      # Same status, body length jitters by one byte between the two identical root requests.
      probe.detections_all(plan,
        [resp.call(200, "ADMINPAGE"), resp.call(200, "HOME"), resp.call(200, "HOME2")], detail).should be_empty
      # A status that flaps is the same problem.
      probe.detections_all(plan,
        [resp.call(200, "ADMINPAGE"), resp.call(200, "HOME"), resp.call(503, "HOME")], detail).should be_empty
      # A missing or errored second control means the stability question was never answered.
      probe.detections_all(plan, [resp.call(200, "ADMINPAGE"), resp.call(404, "nf")], detail).should be_empty
      errored = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection refused")
      probe.detections_all(plan,
        [resp.call(200, "ADMINPAGE"), resp.call(404, "nf"), errored], detail).should be_empty
    end
  end

  it "does not fire when the header is ignored (probe == root) or stays denied" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403)
      plan = probe.plan(detail).not_nil!
      probe.detections_all(plan,
        [resp.call(200, "HOME"), resp.call(200, "HOME"), resp.call(200, "HOME")], detail).should be_empty
      probe.detections_all(plan,
        [resp.call(403, "denied"), resp.call(200, "HOME"), resp.call(200, "HOME")], detail).should be_empty
    end
  end

  it "gates on a body-comparable method and a 401/403/404 non-root path" do
    with_store do |store|
      probe.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/", status: 403)).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403, method: "HEAD")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin", status: 403, method: "POST")).should be_nil
      probe.plan(probe_capture_flow(store, "HTTP/1.1 404 NF\r\n\r\n", target: "/secret", status: 404)).should_not be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/admin", "/admin?x=1", "/a/b", "http://acme.test/admin"].each do |t|
        d = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: t, status: 403)
        probe.dedup_key(d).should eq(probe.plan(d).try(&.dedup_key))
      end
      ok = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/admin")
      probe.dedup_key(ok).should be_nil
      probe.plan(ok).should be_nil
    end
  end

  # Every refused path of a site gets the same root, which one control is enough for.
  it "knows the root of an origin from the control before" do
    with_store do |store|
      Gori::Probe::Active::UrlRewriteBypass::ROOTS.clear
      flow = ->(target : String, host : String) { probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: target, status: 403, host: host) }
      home = "<h1>Home</h1><p>Welcome to the shop.</p>"
      sent = ->(target : String, host : String, body : String -> String) {
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "", body.call(req)} })
        {probe_run_only("url_rewrite_bypass", flow.call(target, host), origin).size, origin.wire.size}
      }
      ignored = ->(_req : String) { home }
      sent.call("/admin", "acme.test", ignored).should eq({0, 2})
      sent.call("/users", "acme.test", ignored).should eq({0, 1})
      sent.call("/users", "other.test", ignored).should eq({0, 2})
      # A page that is not that root is held against fresh ones.
      routes = ->(req : String) { req.includes?("X-Original-URL") ? "<h1>Users</h1><p>alice, bob</p>" : home }
      sent.call("/panel", "acme.test", routes).should eq({1, 8})
      # And a root that has changed since is learned anew.
      changed = ->(_req : String) { "<h1>Closed</h1><p>Back on Monday, thank you for your patience.</p>" }
      sent.call("/a", "acme.test", changed).should eq({0, 2})
      sent.call("/b", "acme.test", changed).should eq({0, 1})
    end
  end

  # The admin's root is the dashboard, which is what the header opens to everyone else.
  it "does not take the root of one user for that of another" do
    with_store do |store|
      Gori::Probe::Active::UrlRewriteBypass::ROOTS.clear
      dashboard, landing = "<h1>Dashboard</h1><p>14 users, 3 alerts</p>", "<h1>Welcome</h1><p>Please sign in.</p>"
      origin = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", req.includes?("sid=admin") || req.includes?("X-Original-URL: /dashboard") ? dashboard : landing}
      })
      admin = probe_capture_flow(store, "HTTP/1.1 404 N\r\n\r\n", target: "/old", status: 404, req_headers: "Cookie: sid=admin\r\n")
      probe_run_only("url_rewrite_bypass", admin, origin).should be_empty
      anonymous = probe_capture_flow(store, "HTTP/1.1 401 U\r\n\r\n", target: "/dashboard", status: 401)
      probe_run_only("url_rewrite_bypass", anonymous, origin).size.should eq(1)
    end
  end

  # A gateway names the user in a header of its own.
  it "tells users apart by any header that may name one" do
    with_store do |store|
      dashboard, landing = "<h1>Dashboard</h1><p>14 users, 3 alerts</p>", "<h1>Welcome</h1><p>Please sign in.</p>"
      origin = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "", req.includes?(": admin") || req.includes?("X-Original-URL: /dashboard") ? dashboard : landing}
      })
      {"X-Forwarded-User", "X-User", "Remote-User", "X-Account-Id", "X-Tenant", "X-Forwarded-Email"}.each do |name|
        Gori::Probe::Active::UrlRewriteBypass::ROOTS.clear
        admin = probe_capture_flow(store, "HTTP/1.1 404 N\r\n\r\n", target: "/old", status: 404, req_headers: "#{name}: admin\r\n")
        probe_run_only("url_rewrite_bypass", admin, origin).should be_empty, name
        bob = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/dashboard", status: 403, req_headers: "#{name}: bob\r\n")
        probe_run_only("url_rewrite_bypass", bob, origin).size.should eq(1), name
      end
      # The browser's own headers change from page to page.
      Gori::Probe::Active::UrlRewriteBypass::ROOTS.clear
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", landing} })
      {"/a", "/b"}.each do |path|
        flow = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: path, status: 403,
          req_headers: "Referer: https://acme.test#{path}\r\nSec-Fetch-Dest: #{path.lchop}\r\nAccept: text#{path}\r\n")
        probe_run_only("url_rewrite_bypass", flow, plain).should be_empty
      end
      plain.wire.size.should eq(3)
    end
  end

  # ASP.NET reads its own address from X-Original-URL and still routes by the request line.
  it "does not flag a root that only prints the path back" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 403 F\r\n\r\n", target: "/admin?id=1", status: 403)
      origin = ->(routes : Bool) {
        ProbeSimOrigin.new(->(req : String) {
          named = req.match(/X-Original-URL: (\S+)/).try(&.[1])
          body = routes && named ? "<h1>Users</h1><p>alice, bob</p>" : "<h1>Home</h1><p>Welcome to the shop.</p>"
          {"200 OK", "", %(<a href="/login?ReturnUrl=#{URI.encode_www_form(named || "/")}">Sign in</a>#{body})}
        })
      }
      probe_run_only("url_rewrite_bypass", flow, origin.call(false)).should be_empty
      probe_run_only("url_rewrite_bypass", flow, origin.call(true)).size.should eq(1)
    end
  end

  it "compares pages, not their sizes" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 404 Not Found\r\n\r\n", target: "/missing.png", status: 404)
      text = (1..40).map { |i| "word#{('a' + i % 26)}#{('a' + i % 7)}" }.join(' ')
      root = ->(home : Proc(String), other : String?) {
        ProbeSimOrigin.new(->(req : String) { {"200 OK", "", req.includes?("X-Original-URL") && other ? other : home.call} })
      }
      n = 0
      timed = -> { "#{text}<!-- generated in 0.#{"1" * (n += 1)}s --><input name=\"csrf\" value=\"#{Random::Secure.urlsafe_base64(32)}\">" }
      probe_run_only("url_rewrite_bypass", flow, root.call(timed, nil)).should be_empty
      # A gated page of the root's exact size, behind a root that moves.
      probe_run_only("url_rewrite_bypass", flow, root.call(timed, "Admin console: 14 users")).size.should eq(1)
      # Two pages of one site: the layout outweighs what is on them.
      layout = "<nav>#{(1..400).map { |i| "<a href=/c/#{i}>#{text.split(' ')[i % 40]}</a>" }.join}</nav>"
      steady = root.call(-> { "#{layout}<h1>Welcome</h1>" }, "#{layout}<h1>Users</h1><td>alice</td><td>admin</td>")
      probe_run_only("url_rewrite_bypass", flow, steady).size.should eq(1)
      steady.wire.size.should eq(8)
    end
  end
end

describe "Gori::Probe::Active (bypass rules, numeric ids)" do
  # A list page puts hundreds of records in History, and one check guards them all.
  it "asks once for the records of one route" do
    with_store do |store|
      flow = ->(path : String, status : Int32, headers : String) {
        probe_capture_flow(store, "HTTP/1.1 #{status} X\r\n#{headers}\r\n", target: path, status: status, content_type: nil)
      }
      { {"forbidden_bypass", 403, ""}, {"forbidden_method_bypass", 403, ""}, {"path_normalization_bypass", 403, ""},
       {"url_rewrite_bypass", 403, ""}, {"ratelimit_bypass", 429, ""} }.each do |(id, status, headers)|
        rule = Gori::Probe::Active::RULES.find! { |r| r.info.id == id }
        key = ->(path : String) { rule.dedup_key(flow.call(path, status, headers)).not_nil! }
        key.call("/api/users/17/orders").should eq(key.call("/api/users/90210/orders")), id
        key.call("/api/users/17/orders").should_not eq(key.call("/api/users/17/roles")), id
        key.call("/api/users/me").should_not eq(key.call("/api/users/17")), id
        detail = flow.call("/api/users/17", status, headers)
        rule.dedup_key(detail).should eq(rule.plan(detail).not_nil!.dedup_key), id
      end
    end
  end
end
