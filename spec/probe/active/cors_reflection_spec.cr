require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID         = "cors_reflection"
private NULL_ID    = "cors_null_active"
private FOREIGN    = A::CorsReflection::PROBE_ORIGIN
private LOOK_ALIKE = "https://api.acme.com.gori-cors-acme.com"
private CAPTURED   = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.acme.com\r\nVary: Origin\r\n\r\n"
private CREDS      = "Access-Control-Allow-Credentials: true\r\n"
private HIGH       = Gori::Store::Severity::High
private MEDIUM     = Gori::Store::Severity::Medium
private API        = Gori::Fuzz::Origin.new("https", "api.acme.com", 443)

private def header_of(req : String, name : String) : String?
  req.split("\r\n").each do |l|
    n, sep, v = l.partition(':')
    return v.strip if !sep.empty? && n.strip.compare(name, case_insensitive: true) == 0
  end
  nil
end

private def origin_of(req : String) : String
  header_of(req, "Origin") || ""
end

# A server whose allowlist is `allowed`: an allowed origin is echoed with credentials, any other
# gets the fixed `https://app.acme.com`.
private def allowlist(&allowed : String -> Bool) : String -> {String, String, String}
  ->(req : String) {
    o = origin_of(req)
    allowed.call(o) ? {"200 OK", "Access-Control-Allow-Origin: #{o}\r\n#{CREDS}", "{}"} : {"200 OK", "Access-Control-Allow-Origin: https://app.acme.com\r\n#{CREDS}", "{}"}
  }
end

# The same, answering a refused origin with no CORS headers at all (rack-cors,
# django-cors-headers and Express `cors` with a function).
private def silent_allowlist(&allowed : String -> Bool) : String -> {String, String, String}
  ->(req : String) {
    o = origin_of(req)
    allowed.call(o) ? {"200 OK", "Access-Control-Allow-Origin: #{o}\r\nVary: Origin\r\n#{CREDS}", "{}"} : {"200 OK", "Vary: Origin\r\n", "{}"}
  }
end

private def answer(status : String, headers : String) : String -> {String, String, String}
  ->(_req : String) { {status, headers, "{}"} }
end

private def echo(status : String, extra : String) : String -> {String, String, String}
  ->(req : String) { {status, "Access-Control-Allow-Origin: #{origin_of(req)}\r\n#{extra}", "{}"} }
end

private def cors_flow(store, resp = CAPTURED, host = "api.acme.com")
  probe_capture_flow(store, resp, host: host, target: "/api/me?x=1", content_type: "application/json")
end

# An API whose capture was driven from a front end on another host: the request carried that
# `Origin` and the captured response echoed it.
private def front_end_flow(store, front : String, host = "api.acme.com")
  captured = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: #{front}\r\nVary: Origin\r\n#{CREDS}\r\n"
  probe_capture_flow(store, captured, host: host, target: "/api/me", content_type: "application/json",
    req_headers: "Origin: #{front}\r\nCookie: sid=abc\r\n", body: "{}")
end

# {name, server, code or nil, severity, requests sent}.
private ROWS = [
  # fires
  {"echoes any origin with credentials", echo("200 OK", CREDS), "cors_arbitrary_origin", HIGH, 1},
  {"a prefix allowlist", allowlist(&.starts_with?("https://api.acme.com")), "cors_lookalike_origin", HIGH, 2},
  {"a substring allowlist", allowlist(&.includes?("acme.com")), "cors_lookalike_origin", HIGH, 2},
  {"an undotted suffix allowlist", allowlist(&.ends_with?("acme.com")), "cors_lookalike_origin", HIGH, 2},
  {"an empty 204 without exposed headers", ->(req : String) { {"204 No Content", "Access-Control-Allow-Origin: #{origin_of(req)}\r\n#{CREDS}", ""} }, nil, nil, 1},
  {"an empty 204 exposing a sensitive header", ->(req : String) {
    {"204 No Content", "Access-Control-Allow-Origin: #{origin_of(req)}\r\n#{CREDS}Access-Control-Expose-Headers: X-Account\r\n", ""}
  }, "cors_arbitrary_origin", HIGH, 1},
  {"a 401 that echoes with credentials (policy shown, read not observed)", echo("401 Unauthorized", CREDS), "cors_arbitrary_origin", MEDIUM, 1},
  {"a 500 that echoes with credentials", echo("500 Internal Server Error", CREDS), "cors_arbitrary_origin", MEDIUM, 1},
  {"a 403 echo of the look-alike only", ->(req : String) {
    o = origin_of(req)
    o.includes?("acme.com") ? {"403 Forbidden", "Access-Control-Allow-Origin: #{o}\r\n#{CREDS}", "{}"} : {"403 Forbidden", "", "{}"}
  }, "cors_lookalike_origin", MEDIUM, 2},
  # refuses
  {"an exact allowlist", allowlist(&.==("https://app.acme.com")), nil, nil, 2},
  {"a dotted suffix allowlist", allowlist(&.ends_with?(".acme.com")), nil, nil, 2},
  {"an echo of any origin without credentials (stops at once)", echo("200 OK", ""), nil, nil, 1},
  {"ACAO * with credentials (stops at once)", answer("200 OK", "Access-Control-Allow-Origin: *\r\n#{CREDS}"), nil, nil, 1},
  {"a fixed origin other than the one sent", answer("200 OK", "Access-Control-Allow-Origin: https://partner.example\r\n#{CREDS}"), nil, nil, 2},
  {"an echo in another case", ->(req : String) { {"200 OK", "Access-Control-Allow-Origin: #{origin_of(req).upcase}\r\n#{CREDS}", "{}"} }, nil, nil, 2},
  {"Vary: Origin but never an ACAO", answer("200 OK", "Vary: Origin\r\n#{CREDS}"), nil, nil, 2},
  {"a redirect that echoes with credentials", echo("302 Found", "Location: /login\r\n#{CREDS}"), nil, nil, 2},
  {"two ACAO fields", echo("200 OK", "Access-Control-Allow-Origin: *\r\n#{CREDS}"), nil, nil, 2},
  {"Allow-Credentials: TRUE (no credentials, so it stops)", echo("200 OK", "Access-Control-Allow-Credentials: TRUE\r\n"), nil, nil, 1},
  {"a 401 echo without credentials (stops at once)", echo("401 Unauthorized", ""), nil, nil, 1},
]

# {name, server, fires?} for the once-per-host null leg.
private NULL_ROWS = [
  {"the null origin trusted with credentials", allowlist(&.==("null")), true},
  {"null allowed only without credentials", ->(req : String) {
    origin_of(req) == "null" ? {"200 OK", "Access-Control-Allow-Origin: null\r\n", "{}"} : {"200 OK", "", "{}"}
  }, false},
  {"an exact allowlist", allowlist(&.==("https://app.acme.com")), false},
  {"ACAO *", answer("200 OK", "Access-Control-Allow-Origin: *\r\n#{CREDS}"), false},
]

describe A::CorsReflection do
  rule = A::CorsReflection.new

  ROWS.each do |name, handler, code, severity, sent|
    it "#{code ? "fires" : "refuses"}: #{name}, after #{sent} request(s)" do
      with_store do |store|
        origin = ProbeSimOrigin.new(handler, API)
        dets = probe_run_only(ID, cors_flow(store), origin)
        dets.map(&.code).should eq(code ? [code] : [] of String)
        dets.map(&.severity).should eq(severity ? [severity] : [] of Gori::Store::Severity)
        origin.wire.size.should eq(sent)
        origin.wire.map { |w| origin_of(w) }.should eq([FOREIGN, LOOK_ALIKE].first(sent))
      end
    end
  end

  it "fires: a server that reflects any origin when the capture was a conditional GET answered 304" do
    with_store do |store|
      captured = "HTTP/1.1 304 Not Modified\r\nVary: Origin\r\nETag: W/\"2-vyGp6\"\r\n\r\n"
      d = probe_capture_flow(store, captured, host: "api.acme.com", target: "/api/me", status: 304, content_type: nil,
        req_headers: "Cookie: sid=abc\r\nIf-None-Match: W/\"2-vyGp6\"\r\nIf-Modified-Since: Tue, 15 Dec 2026 10:00:00 GMT\r\n")
      # Express answers a conditional GET 304 with the cors middleware's headers still on.
      express = ->(req : String) {
        cors = "Access-Control-Allow-Origin: #{origin_of(req)}\r\nVary: Origin\r\n#{CREDS}"
        header_of(req, "If-None-Match") || header_of(req, "If-Modified-Since") ? {"304 Not Modified", cors, ""} : {"200 OK", cors, "{\"email\":\"a@b\"}"}
      }
      origin = ProbeSimOrigin.new(express, API)
      probe_run_only(ID, d, origin).map(&.code).should eq(["cors_arbitrary_origin"])
      origin.wire.size.should eq(1)
      header_of(origin.wire[0], "Cookie").should eq("sid=abc")
    end
  end

  describe "builds the look-alike around the front-end origin the capture shows the server trusts" do
    it "fires: a prefix allowlist on the front end" do
      with_store do |store|
        origin = ProbeSimOrigin.new(silent_allowlist(&.starts_with?("https://app.acme.com")), API)
        probe_run_only(ID, front_end_flow(store, "https://app.acme.com"), origin).map(&.code).should eq(["cors_lookalike_origin"])
        origin.wire.map { |w| origin_of(w) }.should eq([FOREIGN, "https://app.acme.com.gori-cors-acme.com"])
      end
    end

    it "fires: an undotted suffix allowlist on a front end under another base domain than the API" do
      with_store do |store|
        origin = ProbeSimOrigin.new(silent_allowlist(&.ends_with?("acme.com")),
          Gori::Fuzz::Origin.new("https", "api.acmeapis.net", 443))
        dets = probe_run_only(ID, front_end_flow(store, "https://www.acme.com", "api.acmeapis.net"), origin)
        dets.map(&.code).should eq(["cors_lookalike_origin"])
        dets.first.evidence.should eq("allowlist matched an origin that only contains www.acme.com: https://www.acme.com.gori-cors-acme.com")
      end
    end

    it "keeps the front end's port" do
      with_store do |store|
        plan = rule.plan(front_end_flow(store, "http://app.acme.com:8080")).not_nil!
        plan.params.map(&.canary).should eq([FOREIGN, "http://app.acme.com.gori-cors-acme.com:8080"])
      end
    end

    it "uses the target when the captured response did not echo the request's Origin" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nVary: Origin\r\n\r\n", host: "api.acme.com", target: "/api/me",
          content_type: "application/json", req_headers: "Origin: https://evil.test\r\n")
        rule.plan(d).not_nil!.params.map(&.canary).should eq([FOREIGN, LOOK_ALIKE])
      end
    end
  end

  describe "keeps the look-alike confirmation apart from the passive echo of the trusted origin" do
    it "records it under its own code beside the passive row" do
      with_store do |store|
        d = front_end_flow(store, "https://app.acme.com")
        store.upsert_probe_issues(Gori::Probe::Passive.analyze(d).select(&.code.==("cors_reflected_origin")))
        origin = ProbeSimOrigin.new(silent_allowlist(&.ends_with?("acme.com")), API)
        store.upsert_probe_issues(probe_run_only(ID, d, origin))
        codes = store.probe_issues.select(&.category.==("cors")).map(&.code).sort!
        codes.should eq(["cors_lookalike_origin", "cors_reflected_origin"])
        store.probe_issues.find(&.code.==("cors_lookalike_origin")).not_nil!.evidence.to_s.should contain("gori-cors")
      end
    end

    it "still records it after the passive echo was deleted as noise" do
      with_store do |store|
        d = front_end_flow(store, "https://app.acme.com")
        store.upsert_probe_issues(Gori::Probe::Passive.analyze(d).select(&.code.==("cors_reflected_origin")))
        store.delete_probe_issue(store.probe_issues.find(&.code.==("cors_reflected_origin")).not_nil!.id)
        origin = ProbeSimOrigin.new(silent_allowlist(&.ends_with?("acme.com")), API)
        store.upsert_probe_issues(probe_run_only(ID, d, origin))
        store.probe_issues.select(&.category.==("cors")).map(&.code).should eq(["cors_lookalike_origin"])
      end
    end
  end

  it "says that a 4xx echo did not show the authenticated response" do
    with_store do |store|
      dets = probe_run_only(ID, cors_flow(store), ProbeSimOrigin.new(echo("401 Unauthorized", CREDS), API))
      dets.first.evidence.should eq(
        "any origin trusted: a foreign probe origin was echoed (on an HTTP 401 answer: the authenticated response was not observed)")
    end
  end

  # The policy of an endpoint that takes only writes shows nowhere but in its preflights.
  it "asks a captured preflight for a write, and leaves one that does not grant the method" do
    with_store do |store|
      flow = ->(method : String) {
        probe_capture_flow(store, "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: https://app.acme.com\r\n#{CREDS}\r\n",
          method: "OPTIONS", status: 204, host: "api.acme.com", target: "/api/transfer", content_type: nil,
          req_headers: "Origin: https://app.acme.com\r\nAccess-Control-Request-Method: #{method}\r\n", body: nil)
      }
      reflecting = ProbeSimOrigin.new(->(req : String) {
        {"204 No Content", "Access-Control-Allow-Origin: #{origin_of(req)}\r\nAccess-Control-Allow-Methods: GET, PUT\r\n#{CREDS}", ""}
      }, API)
      {"POST" => 1, "PUT" => 1, "DELETE" => 0, "GET" => 0}.each do |method, hits|
        dets = probe_run_only(ID, flow.call(method), reflecting)
        dets.size.should eq(hits), method
        dets.each(&.severity.should(eq(Gori::Store::Severity::Medium)))
      end
    end
  end

  it "skips the look-alike leg for an IPv6 host, which no name can embed" do
    with_store do |store|
      v6 = rule.plan(cors_flow(store, host: "[::1]")).not_nil!
      v6.params.map(&.canary).should eq([FOREIGN])
      v6.followups.should be_empty
    end
  end

  it "builds one Origin per leg, drops the validators and keeps dedup_key equal to the plan's" do
    with_store do |store|
      d = probe_capture_flow(store, CAPTURED, host: "api.acme.com", target: "/api/me?x=1", content_type: "application/json",
        req_headers: "If-None-Match: \"abc\"\r\nIf-Modified-Since: Tue, 15 Dec 2026 10:00:00 GMT\r\nIf-Match: \"x\"\r\n")
      plan = rule.plan(d).not_nil!
      reqs = ([plan.request] + plan.followups).map { |r| String.new(r) }
      reqs.map(&.scan(/^Origin:/im).size).should eq([1, 1])
      reqs.each do |r|
        header_of(r, "If-None-Match").should be_nil
        header_of(r, "If-Modified-Since").should be_nil
        header_of(r, "If-Match").should eq("\"x\"")
      end
      rule.dedup_key(d).should eq(plan.dedup_key)
      rule.requests_per_flow.should eq(1..2)
    end
  end

  it "stops after a failed send" do
    with_store do |store|
      plan = rule.plan(cors_flow(store)).not_nil!
      failed = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connect refused")
      rule.stop_after?(plan, [failed]).should be_true
    end
  end
end

describe A::CorsNullOrigin do
  rule = A::CorsNullOrigin.new

  NULL_ROWS.each do |name, handler, fires|
    it "#{fires ? "fires" : "refuses"}: #{name}" do
      with_store do |store|
        origin = ProbeSimOrigin.new(handler, API)
        dets = probe_run_only(NULL_ID, cors_flow(store), origin)
        origin.wire.map { |w| origin_of(w) }.should eq(["null"])
        if fires
          dets.map { |d| {d.code, d.severity, d.title, d.evidence} }.should eq([
            {"cors_null_origin", HIGH, "CORS allows the null origin", "null origin trusted with credentials"},
          ])
        else
          dets.should be_empty
        end
      end
    end
  end

  it "does not let a redirecting capture spend the host's one probe" do
    with_store do |store|
      seen = Set(String).new
      trusts_null = allowlist(&.==("null"))
      origin = ProbeSimOrigin.new(->(req : String) {
        req.starts_with?("GET / ") ? {"302 Found", "Vary: Origin\r\nLocation: /login\r\n", ""} : trusts_null.call(req)
      }, API)
      landing = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nVary: Origin\r\nLocation: /login\r\n\r\n",
        host: "api.acme.com", target: "/", status: 302, content_type: nil)
      rule.plan(landing).should be_nil
      rule.dedup_key(landing).should be_nil
      A::CorsReflection.new.plan(landing).should be_nil
      probe_run_only(NULL_ID, landing, origin, seen: seen).should be_empty
      probe_run_only(NULL_ID, cors_flow(store), origin, seen: seen).map(&.code).should eq(["cors_null_origin"])
      origin.wire.size.should eq(1)
    end
  end

  it "sends once per host, whatever the path" do
    with_store do |store|
      seen = Set(String).new
      origin = ProbeSimOrigin.new(allowlist(&.==("https://app.acme.com")), API)
      ["/api/me", "/api/orders", "/v2/cart?x=1"].each do |target|
        d = probe_capture_flow(store, CAPTURED, host: "api.acme.com", target: target, content_type: "application/json")
        probe_run_only(NULL_ID, d, origin, seen: seen)
        rule.dedup_key(d).should eq(rule.plan(d).try(&.dedup_key))
      end
      origin.wire.size.should eq(1)
      rule.requests_per_flow.should eq(1..1)
    end
  end

  it "asks once for paths that differ in an id" do
    with_store do |store|
      key = ->(target : String) {
        A::CorsReflection.new.dedup_key(probe_capture_flow(store, CAPTURED, host: "api.acme.com", target: target, content_type: "application/json"))
      }
      one = key.call("/v1/orders/42/items").should_not be_nil
      key.call("/v1/orders/43/items").should eq(one)
      uuid = key.call("/v1/users/7c9e6679-7425-40de-944b-e07fc1f90ae7")
      key.call("/v1/users/0f8fad5b-d9cb-469f-a165-70867728950e").should eq(uuid)
      key.call("/v1/users/settings").should_not eq(uuid)
    end
  end

  it "does not plan an endpoint that does no CORS" do
    with_store do |store|
      rule.plan(cors_flow(store, "HTTP/1.1 200 OK\r\n\r\n")).should be_nil
    end
  end

  # A CDN gives every font, image and stylesheet `*`, or echoes the origin, and none holds a secret.
  it "leaves a public static file alone, and a script written for the signed-in user not" do
    with_store do |store|
      file = ->(target : String, type : String, cookie : String) {
        rule.dedup_key(probe_capture_flow(store, CAPTURED, host: "api.acme.com", target: target, content_type: type, req_headers: cookie))
      }
      session = "Cookie: session=8f3a0c1b2d4e5f60\r\n"
      file.call("/f/inter.woff2", "font/woff2", "").should be_nil
      file.call("/a.css", "text/css", session).should be_nil
      file.call("/a.js", "application/javascript", "Cookie: _ga=GA1.1.2\r\n").should be_nil
      file.call("/me.js", "application/javascript", session).should_not be_nil
      file.call("/api/me", "application/json", "").should_not be_nil
    end
  end

  # `*` with an Origin in the request is the endpoint's whole answer.
  it "asks nothing of an endpoint that gave a real origin a *" do
    with_store do |store|
      star = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
      rule.plan(probe_capture_flow(store, star, req_headers: "Origin: https://app.acme.com\r\n")).should be_nil
      rule.plan(probe_capture_flow(store, star)).should_not be_nil
    end
  end

  it "does not spend the host's null probe on an endpoint that answers every origin with *" do
    rule = Gori::Probe::Active::CorsNullOrigin.new
    with_store do |store|
      star = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
      asked = probe_capture_flow(store, star, req_headers: "Origin: https://app.acme.com\r\n")
      rule.plan(asked).should be_nil
      rule.dedup_key(asked).should be_nil
      # Without an Origin in the capture, `*` may be only the default answer.
      rule.plan(probe_capture_flow(store, star)).should_not be_nil
    end
  end

  # nginx drops `Access-Control-Allow-Origin $http_origin` when no Origin came. Starlette with
  # `allow_origins=["*"]` and credentials adds nothing at all, and echoes to a cookie.
  it "probes an endpoint that shows only the other CORS headers, and one private JSON answer per origin" do
    with_store do |store|
      reflect = ->(req : String) {
        origin = req[/^Origin: (\S+)/m, 1]?
        {"200 OK", origin ? "Access-Control-Allow-Origin: #{origin}\r\nAccess-Control-Allow-Credentials: true\r\n" : "", %({"id":7})}
      }
      json = ->(headers : String, target : String, cookie : String) {
        probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n#{headers}\r\n", target: target,
          content_type: "application/json", req_headers: cookie)
      }
      sibling = json.call("Access-Control-Allow-Methods: GET\r\n", "/api/me", "")
      probe_run_only("cors_reflection", sibling, ProbeSimOrigin.new(reflect)).map(&.code).should eq(["cors_arbitrary_origin"])

      session = "Cookie: session=8f3a0c1b2d4e5f60\r\n"
      seen = Set(String).new
      first = ProbeSimOrigin.new(reflect)
      probe_run_only("cors_reflection", json.call("", "/api/me", session), first, seen: seen).size.should eq(1)
      again = ProbeSimOrigin.new(reflect)
      probe_run_only("cors_reflection", json.call("", "/api/orders", session), again, seen: seen).should be_empty
      again.wire.should be_empty
      # Neither an anonymous answer nor the host's one null probe is spent on it.
      rule = Gori::Probe::Active::CorsReflection.new
      rule.plan(json.call("", "/api/me", "Cookie: _ga=GA1.1.2\r\n")).should be_nil
      Gori::Probe::Active::CorsNullOrigin.new.dedup_key(json.call("", "/api/me", session)).should be_nil
    end
  end
end
