require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "jwt_signature_not_verified"

private ACCOUNT = "<h1>Account</h1><p>Signed in as alice. Orders: notebook, pencil case, desk lamp.</p>"
private GUEST   = "<h1>Welcome</h1><p>Please sign in to see your orders and saved addresses here.</p>"

private def token_in(req : String) : String?
  req.match(/Authorization: Bearer (\S+)/).try(&.[1]) || req.match(/session=([^;\r\n]+)/).try(&.[1])
end

# Accepts any token whose claims segment is the original one — it never checks the signature.
private def trusting_origin
  ProbeSimOrigin.new(->(req : String) {
    tok = token_in(req)
    if tok && tok.split('.')[1]? == PROBE_JWT.split('.')[1]
      {"200 OK", "", ACCOUNT}
    else
      {"401 Unauthorized", "", "unauthorized"}
    end
  })
end

private def verifying_origin
  ProbeSimOrigin.new(->(req : String) {
    token_in(req) == PROBE_JWT ? {"200 OK", "", ACCOUNT} : {"401 Unauthorized", "", "unauthorized"}
  })
end

private def bearer_flow(store, method = "GET", target = "/account", token = PROBE_JWT)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target,
    req_headers: "Authorization: Bearer #{token}\r\nAccept: text/html\r\n")
end

describe A::JwtSignatureNotVerified do
  rule = A::JwtSignatureNotVerified.new

  it "flags a server that serves a corrupted-signature and an alg:none token like the real one" do
    with_store do |store|
      origin = trusting_origin
      dets = probe_run_only(ID, bearer_flow(store), origin)
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq(ID)
      d.severity.should eq(Gori::Store::Severity::High)
      d.evidence.not_nil!.should contain("corrupted signature and alg=none")
      d.evidence.not_nil!.should contain("401")
      d.evidence.not_nil!.should_not contain(PROBE_JWT.split('.')[1])
      origin.wire.size.should eq(5)
      origin.wire[2].should_not contain("Authorization")
    end
  end

  it "finds the token in a cookie crumb and drops only that crumb for the control" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account",
        req_headers: "Cookie: theme=dark; session=#{PROBE_JWT}\r\n")
      origin = trusting_origin
      dets = probe_run_only(ID, flow, origin)
      dets.size.should eq(1)
      dets.first.evidence.not_nil!.should start_with("cookie session")
      origin.wire[2].should contain("Cookie: theme=dark")
      origin.wire[2].should_not contain("session=")
    end
  end

  it "stays silent on a server that verifies the signature" do
    with_store do |store|
      probe_run_only(ID, bearer_flow(store), verifying_origin).should be_empty
    end
  end

  it "stays silent on a public endpoint, where removing the token changes nothing" do
    with_store do |store|
      public = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", ACCOUNT} })
      probe_run_only(ID, bearer_flow(store), public).should be_empty
    end
  end

  it "stays silent when the control is not an authentication answer" do
    with_store do |store|
      flaky = ProbeSimOrigin.new(->(req : String) {
        token_in(req) ? {"200 OK", "", ACCOUNT} : {"503 Service Unavailable", "", "busy"}
      })
      probe_run_only(ID, bearer_flow(store), flaky).should be_empty
    end
  end

  it "reads a guest page on the baseline status as a rejected control" do
    with_store do |store|
      guest = ProbeSimOrigin.new(->(req : String) {
        token_in(req) ? {"200 OK", "", ACCOUNT} : {"200 OK", "", GUEST}
      })
      probe_run_only(ID, bearer_flow(store), guest).size.should eq(1)
    end
  end

  it "corrupts the first signature character, never the last" do
    with_store do |store|
      plan = rule.plan(bearer_flow(store)).not_nil!
      sent = token_in(String.new(plan.followups[2])).not_nil!
      sig, orig = sent.split('.')[2], PROBE_JWT.split('.')[2]
      sig[0].should_not eq(orig[0])
      sig[1..].should eq(orig[1..])
      token_in(String.new(plan.followups[3])).not_nil!.should end_with(".")
    end
  end

  it "re-sends only GET by default and never HEAD" do
    with_store do |store|
      post = bearer_flow(store, method: "POST")
      rule.dedup_key(post).should be_nil
      rule.plan(post).should be_nil
      rule.plan(post, A::Options.new(allow_unsafe: true)).should_not be_nil
      rule.plan(bearer_flow(store, method: "HEAD"), A::Options.new(allow_unsafe: true)).should be_nil
    end
  end

  it "keys one probe per endpoint and token location, without the token" do
    with_store do |store|
      flow = bearer_flow(store, target: "/account?page=2")
      key = rule.dedup_key(flow).not_nil!
      key.should eq(rule.plan(flow).not_nil!.dedup_key)
      key.should eq("#{ID}|acme.test:443|GET|/account|bearer")
      seen = Set(String).new
      probe_run_only(ID, flow, trusting_origin, seen: seen).size.should eq(1)
      again = trusting_origin
      probe_run_only(ID, bearer_flow(store, target: "/account?page=3"), again, seen: seen).should be_empty
      again.wire.should be_empty
    end
  end

  it "does not plan without a signed, decodable JWT" do
    with_store do |store|
      none = "eyJhbGciOiJub25lIn0.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJlLXg"
      unsigned = PROBE_JWT.split('.')[0, 2].join('.') + "."
      opaque = "eyJub3QganNvbg.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fw"
      [none, unsigned, opaque, "abcdef.ghijkl.mnopqrst"].each do |tok|
        rule.dedup_key(bearer_flow(store, token: tok)).should be_nil
      end
      basic = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Authorization: Basic dXNlcjpwYXNz\r\n")
      rule.plan(basic).should be_nil
      rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n")).should be_nil
    end
  end
end
