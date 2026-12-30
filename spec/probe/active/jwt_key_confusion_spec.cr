require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"
require "../../support/jose_jwks"

private alias A = Gori::Probe::Active
private alias Jwt = Gori::Jwt
private ID      = "jwt_key_confusion"
private ACCOUNT = "<h1>Account</h1><p>Signed in as alice. Orders: notebook, pencil case, desk lamp.</p>"
private GUEST   = "<h1>Welcome</h1><p>Please sign in to see your orders and saved addresses here.</p>"
private REFUSED = {"401 Unauthorized", "", "unauthorized"}
private SERVED  = {"200 OK", "", ACCOUNT}
private MISSING = {"404 Not Found", "", "not found"}
private PEM     = Jwt::Asym.public_spki_pem(JoseKeys::RSA_PUB)
private SECRET  = "k3y-of-this-spec"

private def rs256(claims = %({"sub":"7"})) : String
  Jwt.encode(%({"typ":"JWT","kid":"RS256"}), claims, "RS256", JoseKeys::RSA)
end

private def hs256(kid : String? = "main") : String
  Jwt.encode(kid ? {typ: "JWT", kid: kid}.to_json : %({"typ":"JWT"}), %({"sub":"7"}), "HS256", SECRET)
end

private def token_in(req : String) : String?
  req[/Authorization: Bearer (\S+)/, 1]? || req[/session=([^;\r\n]+)/, 1]?
end

# Whether `token` verifies with the key that `key` has for its header.
private def verifies?(token : String, &key : JSON::Any -> String?) : Bool
  header = JSON.parse(Base64.decode_string(token.split('.')[0]))
  secret = key.call(header) || return false
  Jwt.verify(token, secret).verified
rescue Jwt::ForgeError
  false
end

private alias Answer = {String, String, String}

# An API that publishes `paths` and hands a token to `check`; a true one is served.
private def api(paths = {"/.well-known/jwks.json" => JoseJwks.set("RS256")}, refused = REFUSED, &check : String -> Bool)
  ProbeSimOrigin.new(->(req : String) { published(req, paths) || (token_in(req).try { |t| check.call(t) } ? SERVED : refused) })
end

# An origin that publishes the RSA key and gives every other request to `page`.
private def site(&page : String -> Answer)
  ProbeSimOrigin.new(->(req : String) { published(req, {"/.well-known/jwks.json" => JoseJwks.set("RS256")}) || page.call(req) })
end

private def published(req : String, paths : Hash(String, String)) : Answer?
  path = req.split(' ')[1]
  if body = paths[path]?
    {"200 OK", "Content-Type: application/json\r\n", body}
  elsif path.includes?("/.well-known/")
    MISSING
  end
end

# Takes the algorithm from the token and hands `pem` to whichever verifier that is.
private def confused(pem = PEM)
  ->(token : String) { verifies?(token) { pem } }
end

private def flow(store, token, target = "/account", method = "GET", status = 200, host = "acme.test")
  probe_capture_flow(store, "HTTP/1.1 #{status} X\r\n\r\n", method: method, host: host, target: target, status: status,
    req_headers: "Authorization: Bearer #{token}\r\n")
end

private def run(origin, token = rs256, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, flow(store, token, **kw), origin) }
  out
end

describe A::JwtKeyConfusion do
  rule = A::JwtKeyConfusion.new

  it "flags a server that takes an HS256 token under its own public key" do
    origin = api(&confused)
    d = run(origin).first
    d.code.should eq(ID)
    d.severity.should eq(Gori::Store::Severity::High)
    d.evidence.should eq("Authorization bearer: HS256 with the public key of /.well-known/jwks.json accepted; a random key → 401")
    d.leg.should eq(3)
    String.new(d.proof.not_nil!.request).should contain("Bearer #{token_in(origin.wire[1])}")
    # The key set, two spellings of the key, the control, the captured request twice, the token again and
    # two more controls.
    origin.wire.size.should eq(9)
    origin.wire[0].should_not contain("Authorization") # the lookup is anonymous
  end

  it "flags one that holds the key without its last newline" do
    d = run(api(&confused(PEM.chomp))).first
    d.leg.should eq(4)
  end

  {"ES256", "EdDSA"}.each do |alg|
    it "does so for an #{alg} key" do
      token = Jwt.encode(%({"typ":"JWT"}), %({"sub":"7"}), alg, JoseJwks::PRIVATE[alg])
      paths = {"/.well-known/jwks.json" => JoseJwks.set("RS256", alg)}
      run(api(paths, &confused(Jwt::Asym.public_spki_pem(JoseJwks::PEMS[alg]))), token).size.should eq(1)
    end
  end

  it "finds the key through the OpenID configuration of the issuer on the same origin" do
    paths = {
      "/realms/shop/.well-known/openid-configuration" => %({"jwks_uri":"https://acme.test/realms/shop/certs"}),
      "/realms/shop/certs"                            => JoseJwks.set("ES256", "RS256"),
    }
    origin = api(paths, &confused)
    d = run(origin, rs256(%({"iss":"https://acme.test/realms/shop/","sub":"7"}))).first
    d.evidence.to_s.should contain("the public key of /realms/shop/certs")
    d.leg.should eq(3)
  end

  it "asks no other host for the key, and nothing with bytes that would break the request line" do
    {"https://keys.evil.test/jwks", "https://acme.test:8443/jwks", "https://acme.test/jwks HTTP/1.1\\r\\nX: y", "/jwks", "", "javascript:1"}.each do |url|
      origin = api({"/.well-known/openid-configuration" => %({"jwks_uri":"#{url}"})}, &confused)
      run(origin).should be_empty
      origin.wire.size.should eq(2)
    end
  end

  it "spends two requests on an origin that publishes no key, and none on another company's token" do
    origin = api({} of String => String, &confused)
    run(origin).should be_empty
    origin.wire.size.should eq(2)
    foreign = api(&confused)
    public_issuer = rs256(%({"iss":"https://tenant.idp.example/","sub":"7"}))
    {"shop.example", "contest.example", "10.example"}.each { |host| run(foreign, public_issuer, host: host).should be_empty }
    foreign.wire.should be_empty
    {
      "https://login.shop.example/", "http://localhost:3000", "http://keycloak:8080/realms/shop", "http://auth.prod.svc.cluster.local",
      "http://10.0.0.5/", "http://[::1]:8080/", "http://auth.localhost:8080", "http://auth.lan./", "acme",
    }.each do |iss|
      run(api(&confused), rs256({iss: iss, sub: "7"}.to_json), host: "shop.example").size.should eq(1)
    end
    # An application under test in a local network, with the tokens of its public issuer.
    {"localhost", "127.0.0.1", "10.1.0.5", "::1", "webapp", "acme.internal"}.each do |host|
      run(api(&confused), public_issuer, host: host).size.should eq(1)
    end
  end

  it "forges nothing with a key the token does not verify with" do
    origin = api({"/.well-known/jwks.json" => JoseJwks.set("ES256")}, &confused)
    run(origin).should be_empty
    origin.wire.size.should eq(2)
  end

  it "flags a kid that reads the key from an empty file" do
    origin = api { |t| verifies?(t) { |h| h["kid"].as_s.ends_with?("/dev/null") ? "" : SECRET } }
    d = run(origin, hs256).first
    d.evidence.should eq("Authorization bearer: kid=/dev/null with an empty key accepted; a random key → 401")
    d.leg.should eq(0)
    origin.wire.size.should eq(7)
  end

  it "asks one request of a server that knows its keys, and none for a token without a kid" do
    origin = api { |t| verifies?(t) { |h| h["kid"].as_s == "main" ? SECRET : nil } }
    run(origin, hs256).should be_empty
    origin.wire.size.should eq(1)
    origin = api { |t| verifies?(t) { SECRET } }
    run(origin, hs256(nil)).should be_empty
    origin.wire.should be_empty
  end

  it "stays silent on a server that pins the algorithm" do
    origin = api { |t| Jwt.token_alg(t) == "RS256" && verifies?(t) { PEM } }
    run(origin).should be_empty
    origin.wire.size.should eq(3)
  end

  it "leaves a server that checks no signature, and a page open to all, to the other rule" do
    run(api { true }).should be_empty
    run(api { true }, hs256).should be_empty
    run(api(refused: SERVED) { false }).should be_empty
  end

  it "tells a refusal by its page, also where the page changes a little" do
    n = 0
    run(api(refused: {"200 OK", "", GUEST}, &confused)).size.should eq(1)
    run(api(refused: {"200 OK", "", GUEST}, &confused(PEM.chomp))).first.leg.should eq(4)
    run(api(refused: {"500 Internal Server Error", "", "JsonWebTokenError"}, &confused)).size.should eq(1)
    # A page open to all that prints the token it was sent.
    echo = site { |req| {"200 OK", "", "#{ACCOUNT}<p>#{token_in(req)}</p>"} }
    run(echo).should be_empty
    # A public page with a block drawn at random.
    random = site do
      n += 1
      {"200 OK", "", "#{ACCOUNT}<aside>#{["tea and biscuits", "a red bicycle", "garden chairs", "winter coats"][n % 4]}</aside>"}
    end
    run(random).should be_empty
  end

  it "takes nothing from one bad node of several behind a public page" do
    {404, 500}.each do |status|
      (2..6).each do |nodes|
        nodes.times do |bad|
          n = -1
          origin = site { (n += 1) % nodes == bad ? {"#{status} X", "", "oops"} : SERVED }
          run(origin).should be_empty
        end
      end
    end
  end

  it "takes nothing from a limiter, a failing origin or a server that replaced the cookie" do
    n = 0
    limited = api { |t| (n += 1) < 4 && confused.call(t) }
    run(limited).should be_empty
    n = 0
    control_only = site { (n += 1).in?(3, 7, 8) ? {"429 Too Many Requests", "", "slow down"} : SERVED }
    run(control_only).should be_empty
    token = rs256
    reissue = site do |req|
      if token_in(req) == token
        SERVED
      else
        confused.call(token_in(req).to_s) ? {"200 OK", "Set-Cookie: session=new\r\n", ACCOUNT} : REFUSED
      end
    end
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/account", req_headers: "Cookie: session=#{token}\r\n")
      probe_run_only(ID, detail, reissue).should be_empty
    end
  end

  # Every resource of an API would ask for the key set again.
  it "remembers an origin that publishes no key" do
    with_store do |store|
      token = rs256
      origin = api({} of String => String, &confused)
      A::JwtKeyConfusion::KEYLESS.clear
      {"/api/users", "/api/orders", "/api/items"}.each do |target|
        probe_run_only(ID, flow(store, token, target), origin, remember: true).should be_empty
      end
      origin.wire.size.should eq(2)
      # An outage is no answer to it, and a key set that is there is asked for each time.
      A::JwtKeyConfusion::KEYLESS.clear
      down = ProbeSimOrigin.new(->(_req : String) { {"503 Service Unavailable", "", "later"} })
      probe_run_only(ID, flow(store, token, "/api/users"), down, remember: true).should be_empty
      probe_run_only(ID, flow(store, token, "/api/users"), api(&confused), remember: true).size.should eq(1)
    end
  end

  it "asks once per resource" do
    with_store do |store|
      token = hs256
      key = ->(target : String) { rule.dedup_key(flow(store, token, target)) }
      key.call("/api/v1/users/7").should eq(key.call("/api/v2/users/8/orders?x=1"))
      key.call("/api/v1/users/7").should_not eq(key.call("/api/v1/orders/7"))
      key.call("/api/config").should_not eq(key.call("/api/users"))
      key.call("/").should_not be_nil
      {token, rs256}.each do |t|
        f = flow(store, t, "/api/v1/users/7")
        rule.dedup_key(f).should eq(rule.plan(f).not_nil!.dedup_key)
      end
      rule.dedup_key(flow(store, token, "/a", "POST")).should be_nil
      rule.dedup_key(flow(store, token, "/a", "HEAD")).should be_nil
      # A refused capture does not use up the resource, and a token that is the forgery is not forged.
      {401, 404, 302}.each { |status| rule.dedup_key(flow(store, token, "/a", status: status)).should be_nil }
      rule.dedup_key(flow(store, token, "/a", status: 304)).should_not be_nil
      forged = flow(store, hs256("../../../../../../dev/null"), "/a")
      rule.dedup_key(forged).should eq(rule.plan(forged).try(&.dedup_key))
    end
    rule.requests_per_flow.should eq(1..11)
  end
end
