require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID         = "cors_reflection"
private FOREIGN    = A::CorsReflection::PROBE_ORIGIN
private LOOK_ALIKE = "https://api.acme.com.gori-cors-acme.com"
private CAPTURED   = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: https://app.acme.com\r\nVary: Origin\r\n\r\n"
private CREDS      = "Access-Control-Allow-Credentials: true\r\n"

private def origin_of(req : String) : String
  req.split("\r\n").each do |l|
    n, sep, v = l.partition(':')
    return v.strip if !sep.empty? && n.strip.compare("Origin", case_insensitive: true) == 0
  end
  ""
end

# A server whose allowlist is `allowed`: an allowed origin is echoed with credentials, any other
# gets the fixed `https://app.acme.com`.
private def allowlist(&allowed : String -> Bool) : String -> {String, String, String}
  ->(req : String) {
    o = origin_of(req)
    allowed.call(o) ? {"200 OK", "Access-Control-Allow-Origin: #{o}\r\n#{CREDS}", "{}"} : {"200 OK", "Access-Control-Allow-Origin: https://app.acme.com\r\n#{CREDS}", "{}"}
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

# {name, server, code or nil, requests sent}.
private ROWS = [
  # fires
  {"echoes any origin with credentials", echo("200 OK", CREDS), "cors_arbitrary_origin", 1},
  {"a prefix allowlist", allowlist(&.starts_with?("https://api.acme.com")), "cors_reflected_origin", 2},
  {"a substring allowlist", allowlist(&.includes?("acme.com")), "cors_reflected_origin", 2},
  {"an undotted suffix allowlist", allowlist(&.ends_with?("acme.com")), "cors_reflected_origin", 2},
  {"the null origin trusted with credentials", allowlist(&.==("null")), "cors_null_origin", 3},
  {"a 2xx other than 200", ->(req : String) { {"204 No Content", "Access-Control-Allow-Origin: #{origin_of(req)}\r\n#{CREDS}", ""} }, "cors_arbitrary_origin", 1},
  # refuses
  {"an exact allowlist", allowlist(&.==("https://app.acme.com")), nil, 3},
  {"a dotted suffix allowlist", allowlist(&.ends_with?(".acme.com")), nil, 3},
  {"an echo of any origin without credentials (stops at once)", echo("200 OK", ""), nil, 1},
  {"ACAO * with credentials", answer("200 OK", "Access-Control-Allow-Origin: *\r\n#{CREDS}"), nil, 3},
  {"a fixed origin other than the one sent", answer("200 OK", "Access-Control-Allow-Origin: https://partner.example\r\n#{CREDS}"), nil, 3},
  {"an echo in another case", ->(req : String) { {"200 OK", "Access-Control-Allow-Origin: #{origin_of(req).upcase}\r\n#{CREDS}", "{}"} }, nil, 3},
  {"Vary: Origin but never an ACAO", answer("200 OK", "Vary: Origin\r\n#{CREDS}"), nil, 3},
  {"null allowed only without credentials", ->(req : String) {
    origin_of(req) == "null" ? {"200 OK", "Access-Control-Allow-Origin: null\r\n", "{}"} : {"200 OK", "Access-Control-Allow-Origin: https://app.acme.com\r\n#{CREDS}", "{}"}
  }, nil, 3},
  {"a redirect that echoes with credentials", echo("302 Found", "Location: /login\r\n#{CREDS}"), nil, 3},
  {"a 401 that echoes with credentials", echo("401 Unauthorized", CREDS), nil, 3},
  {"a 500 that echoes with credentials", echo("500 Internal Server Error", CREDS), nil, 3},
  {"two ACAO fields", echo("200 OK", "Access-Control-Allow-Origin: *\r\n#{CREDS}"), nil, 3},
  {"Allow-Credentials: TRUE (no credentials, so it stops)", echo("200 OK", "Access-Control-Allow-Credentials: TRUE\r\n"), nil, 1},
]

describe A::CorsReflection do
  rule = A::CorsReflection.new

  ROWS.each do |name, handler, code, sent|
    it "#{code ? "fires" : "refuses"}: #{name}, after #{sent} request(s)" do
      with_store do |store|
        origin = ProbeSimOrigin.new(handler, Gori::Fuzz::Origin.new("https", "api.acme.com", 443))
        dets = probe_run_only(ID, cors_flow(store), origin)
        dets.map(&.code).should eq(code ? [code] : [] of String)
        dets.each(&.severity.should(eq(Gori::Store::Severity::High)))
        origin.wire.size.should eq(sent)
        origin.wire.map { |w| origin_of(w) }.should eq([FOREIGN, LOOK_ALIKE, "null"].first(sent))
      end
    end
  end

  it "says which leg matched in the evidence" do
    with_store do |store|
      by_leg = {
        "cors_arbitrary_origin" => echo("200 OK", CREDS),
        "cors_reflected_origin" => allowlist(&.includes?("acme.com")),
        "cors_null_origin"      => allowlist(&.==("null")),
      }
      evidence = by_leg.transform_values do |handler|
        dets = probe_run_only(ID, cors_flow(store), ProbeSimOrigin.new(handler))
        dets.first.evidence
      end
      evidence["cors_arbitrary_origin"].should eq("any origin trusted: a foreign probe origin was echoed")
      evidence["cors_reflected_origin"].should eq("allowlist matched an origin that only contains the host: #{LOOK_ALIKE}")
      evidence["cors_null_origin"].should eq("null origin trusted with credentials")
    end
  end

  it "skips the look-alike leg for an IPv6 host, which no name can embed" do
    with_store do |store|
      v6 = rule.plan(cors_flow(store, host: "[::1]")).not_nil!
      v6.params.map(&.canary).should eq([FOREIGN, "null"])
      v6.followups.size.should eq(1)
    end
  end

  it "builds one Origin per leg and keeps dedup_key equal to the plan's" do
    with_store do |store|
      d = cors_flow(store)
      plan = rule.plan(d).not_nil!
      ([plan.request] + plan.followups).map { |r| String.new(r).scan(/^Origin:/im).size }.should eq([1, 1, 1])
      rule.dedup_key(d).should eq(plan.dedup_key)
      rule.requests_per_flow.should eq(1..3)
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
