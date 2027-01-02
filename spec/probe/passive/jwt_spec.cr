require "../../spec_helper"
require "../../support/probe_harness"
require "base64"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, resp_head : String = "HTTP/1.1 200 OK\r\n\r\n", *,
                         scheme = "https", host = "acme.test", target = "/", status = 200,
                         content_type : String? = "text/html", body : String? = nil,
                         method = "GET", req_headers = "") : Gori::Store::FlowDetail
  head = String.build do |io|
    io << method << " " << target << " HTTP/1.1\r\nHost: " << host << "\r\n" << req_headers << "\r\n"
  end
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: scheme, host: host, port: scheme == "https" ? 443 : 80,
    method: method, target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: resp_head.to_slice, body: body.try(&.to_slice),
    reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# Only the JWT rule's detections.
private def jwt(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select(&.code.starts_with?("jwt_"))
end

private def codes(dets) : Array(String)
  dets.map(&.code)
end

# Build a token from raw header/payload JSON (unpadded base64url, as on the wire).
private def token(header : String, payload : String, sig : String = "c2ln") : String
  b64 = ->(s : String) { Base64.urlsafe_encode(s, padding: false) }
  "#{b64.call(header)}.#{b64.call(payload)}.#{sig}"
end

describe Gori::Probe::Passive::JwtWeaknesses do
  it "reads a token from the header applications use instead of Authorization" do
    with_store do |store|
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      ["x-access-token", "X-Auth-Token", "auth-token", "X-Authorization"].each do |name|
        dets = jwt(store, req_headers: "#{name}: #{tok}\r\n")
        dets.map(&.evidence).should eq(["#{name.downcase}: alg=none"])
      end
      weak = token(%({"alg":"XX99"}), %({"sub":"1","exp":9999999999}))
      jwt(store, req_headers: "X-Trace: #{weak}\r\n").should be_empty
    end
  end

  # NextAuth splits a long encrypted session over `….0`, `….1`: the first piece has the JWE header
  # and not the five segments.
  it "does not call a piece of an encrypted cookie weakly signed" do
    with_store do |store|
      header = Base64.urlsafe_encode(%({"alg":"dir","enc":"A256CBC-HS512"}), padding: false)
      jwt(store, req_headers: "Cookie: __Secure-authjs.session-token.0=#{header}..aXY.Y2lwaGVy\r\n").should be_empty
      odd = token(%({"alg":"XX99"}), %({"sub":"1","exp":9999999999}))
      codes(jwt(store, req_headers: "Cookie: a=#{odd}\r\n")).should contain("jwt_weak_alg")
    end
  end

  it "flags alg:none in a Bearer token (signature stripped)" do
    with_store do |store|
      tok = token(%({"alg":"none","typ":"JWT"}), %({"sub":"1","exp":9999999999}), "")
      dets = jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")
      codes(dets).should contain("jwt_alg_none")
      d = dets.find { |x| x.code == "jwt_alg_none" }.not_nil!
      d.severity.should eq(Gori::Store::Severity::High)
      d.category.should eq(Gori::Probe::Category::HEADERS)
      d.evidence.should eq("Authorization: alg=none")
    end
  end

  # #1169: one number past Int64 failed `JSON.parse`, so the header read as "not an object" and
  # EVERY check was skipped — an attacker-addable field that switched off the High finding.
  it "still flags alg:none when the header carries a number past Int64" do
    with_store do |store|
      tok = token(%({"alg":"none","n":18446744073709551615}), %({"sub":"1","exp":9999999999}), "")
      codes(jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")).should contain("jwt_alg_none")
    end
  end

  it "still reads the claims beside a u64 id, and an oversized exp still counts as an exp" do
    with_store do |store|
      tok = token(%({"alg":"HS256"}), %({"uid":18446744073709551615,"exp":18446744073709551615}))
      codes(jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")).should_not contain("jwt_no_expiry")
      tok = token(%({"alg":"HS256"}), %({"uid":18446744073709551615}))
      codes(jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")).should contain("jwt_no_expiry")
    end
  end

  it "flags alg:none case-insensitively" do
    with_store do |store|
      tok = token(%({"alg":"NoNe"}), %({"sub":"1","exp":9999999999}), "")
      codes(jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")).should contain("jwt_alg_none")
    end
  end

  it "does not flag a standard HS256 token with an exp and no sensitive claims" do
    with_store do |store|
      tok = token(%({"alg":"HS256","typ":"JWT"}), %({"sub":"1","exp":9999999999}))
      jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n").should be_empty
    end
  end

  it "flags a non-standard algorithm, sanitizing the alg for evidence" do
    with_store do |store|
      tok = token(%({"alg":"HS1<script>"}), %({"sub":"1","exp":9999999999}))
      dets = jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")
      d = dets.find { |x| x.code == "jwt_weak_alg" }.not_nil!
      d.severity.should eq(Gori::Store::Severity::Low)
      d.evidence.should eq("Authorization: alg=HS1script")
    end
  end

  it "flags a token with no exp claim" do
    with_store do |store|
      tok = token(%({"alg":"RS256"}), %({"sub":"1"}))
      dets = jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")
      d = dets.find { |x| x.code == "jwt_no_expiry" }.not_nil!
      d.severity.should eq(Gori::Store::Severity::Low)
      d.evidence.should eq("Authorization")
    end
  end

  it "reports sensitive claim NAMES only, never their values" do
    with_store do |store|
      tok = token(%({"alg":"HS256"}),
        %({"sub":"1","exp":9999999999,"role":"admin","email":"ceo@acme.test"}))
      dets = jwt(store, req_headers: "Authorization: Bearer #{tok}\r\n")
      d = dets.find { |x| x.code == "jwt_sensitive_claims" }.not_nil!
      d.severity.should eq(Gori::Store::Severity::Info)
      d.category.should eq(Gori::Probe::Category::INFOLEAK)
      d.evidence.should eq("role, email")
      dets.each(&.evidence.to_s.should_not(contain("ceo@acme.test")))
      dets.each(&.evidence.to_s.should_not(contain(tok)))
    end
  end

  it "decodes a token carried in a request Cookie and names the cookie" do
    with_store do |store|
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      dets = jwt(store, req_headers: "Cookie: theme=dark; session=#{tok}\r\n")
      dets.find { |x| x.code == "jwt_alg_none" }.not_nil!.evidence.should eq("Cookie session: alg=none")
    end
  end

  it "decodes a token issued in a response Set-Cookie" do
    with_store do |store|
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      head = "HTTP/1.1 200 OK\r\nSet-Cookie: auth=#{tok}; Path=/; HttpOnly\r\n\r\n"
      dets = jwt(store, resp_head: head)
      dets.find { |x| x.code == "jwt_alg_none" }.not_nil!.evidence.should eq("Set-Cookie auth: alg=none")
    end
  end

  it "ignores a non-JWT dotted value and an undecodable header" do
    with_store do |store|
      jwt(store, req_headers: "Authorization: Bearer abc.def.ghi\r\n").should be_empty
      jwt(store, req_headers: "Cookie: sid=eyJnot-base64!!.xx.yy\r\n").should be_empty
    end
  end

  it "does not raise on a header carrying invalid UTF-8" do
    with_store do |store|
      # \xff is not valid UTF-8; the scan must scrub rather than let PCRE raise.
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      dets = jwt(store, req_headers: "Cookie: junk=\xff; sid=#{tok}\r\n")
      codes(dets).should contain("jwt_alg_none")
    end
  end

  # Keycloak keeps the login in progress in a session cookie whose token carries no `exp`.
  it "names a claim .NET calls by a URL, and takes `expires_in` for an expiry" do
    with_store do |store|
      net = token(%({"alg":"HS256"}), %({"http://schemas.microsoft.com/ws/2008/06/identity/claims/role":"Admin",) +
                                      %("http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress":"a@b.test","exp":9999999999}))
      jwt(store, req_headers: "Authorization: Bearer #{net}\r\n").map(&.evidence).should eq(["role, emailaddress"])
      keycloak = token(%({"alg":"RS256"}), %({"realm_access":{"roles":["admin"]},"exp":9999999999}))
      jwt(store, req_headers: "Authorization: Bearer #{keycloak}\r\n").map(&.evidence).should eq(["realm_access"])
      adobe = ->(claims : String) { codes(jwt(store, req_headers: "Authorization: Bearer #{token(%({"alg":"RS256","x5u":"ims_na1-key-at-1.cer"}), claims)}\r\n")) }
      adobe.call(%({"created_at":"1767060000000","expires_in":"86400000"})).should be_empty
      adobe.call(%({"created_at":"1767060000000"})).should eq(["jwt_no_expiry"])
    end
  end

  it "does not ask KC_RESTART for an expiry" do
    with_store do |store|
      tok = token(%({"alg":"HS256"}), %({"cid":"app","ptc":"openid-connect"}))
      codes(jwt(store, resp_head: "HTTP/1.1 200 OK\r\nSet-Cookie: KC_RESTART=#{tok}; Path=/realms/acme/; HttpOnly\r\n\r\n")).should be_empty
      codes(jwt(store, req_headers: "Cookie: KC_RESTART=#{tok}\r\n")).should be_empty
      codes(jwt(store, req_headers: "Cookie: MY_KC_RESTART=#{tok}\r\n")).should eq(["jwt_no_expiry"])
      none = token(%({"alg":"none"}), %({"cid":"app"}), "")
      codes(jwt(store, req_headers: "Cookie: KC_RESTART=#{none}\r\n")).should eq(["jwt_alg_none"])
    end
  end

  it "finds an unsigned token under any header, in the URL and in the JSON of a login" do
    with_store do |store|
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      found = ->(dets : Array(Gori::Probe::Detection)) { dets.select(&.code.==("jwt_alg_none")).map { |d| {d.severity.label, d.evidence} } }
      found.call(jwt(store, req_headers: "X-Trace: #{tok}\r\n")).should eq([{"high", "X-Trace: alg=none"}])
      found.call(jwt(store, resp_head: "HTTP/1.1 200 OK\r\nX-Auth: #{tok}\r\n\r\n")).should eq([{"high", "X-Auth: alg=none"}])
      found.call(jwt(store, target: "/a?t=#{tok}")).should eq([{"high", "URL: alg=none"}])
      found.call(jwt(store, content_type: "application/json", body: %({"access_token":"#{tok}"}))).should eq([{"high", "response body: alg=none"}])
      # A guide prints one, and a signed token is another matter.
      found.call(jwt(store, body: "<p>#{tok}</p>")).should be_empty
      found.call(jwt(store, content_type: "application/json", body: %({"access_token":"#{token(%({"alg":"HS256"}), %({"sub":"1"}))}"}))).should be_empty
    end
  end

  it "rates the unsigned token of a visitor who is nobody Low" do
    with_store do |store|
      rate = ->(claims : String) { jwt(store, req_headers: "Authorization: Bearer #{token(%({"alg":"none"}), claims, "")}\r\n").find!(&.code.==("jwt_alg_none")).severity.label }
      [%({"sub":"","anon":true,"exp":"1"}), %({"anonymous":true}), %({"sub":"","aud":"web"})].each { |claims| {claims, rate.call(claims)}.should eq({claims, "low"}) }
      [%({"sub":"5"}), %({"id":5}), %({"user":"alice"}), %({"sub":"","role":"admin"}), %({"anon":true,"user_id":7}), %({})]
        .each { |claims| {claims, rate.call(claims)}.should eq({claims, "high"}) }
    end
  end

  it "reads an expiry that says never, and the claims of frameworks" do
    with_store do |store|
      found = ->(claims : String) { codes(jwt(store, req_headers: "Authorization: Bearer #{token(%({"alg":"RS256"}), claims)}\r\n")) }
      [%({"sub":"1","exp":0}), %({"sub":"1","exp":null})].each { |claims| found.call(claims).should eq(["jwt_no_expiry"]) }
      found.call(%({"iss":"netlify","site_id":"a","account_id":"b"})).should be_empty
      [%({"is_superuser":true,"exp":9999999999}), %({"userRole":"x","exp":9999999999}), %({"phoneNumber":"1","exp":9999999999}),
       %({"cognito:groups":["a"],"exp":9999999999}), %({"https://hasura.io/jwt/claims":{"x":1},"exp":9999999999}),
       %({"user":{"email":"a@b.test"},"exp":9999999999})].each { |claims| {claims, found.call(claims)}.should eq({claims, ["jwt_sensitive_claims"]}) }
    end
  end

  it "rates a right that the token of nobody denies High" do
    with_store do |store|
      rate = ->(claims : String) { jwt(store, req_headers: "Authorization: Bearer #{token(%({"alg":"none"}), claims, "")}\r\n").find!(&.code.==("jwt_alg_none")).severity.label }
      [%({"sub":"","is_admin":false}), %({"anonymous":true,"role":""}), %({"anonymous":true,"plan":"free"}), %({"sub":"","data":{"userId":5}})]
        .each { |claims| {claims, rate.call(claims)}.should eq({claims, "high"}) }
      rate.call(%({"iss":"a","jti":"x","sub":"","anon":true})).should eq("low")
    end
  end

  it "takes an unsigned token in JSON for one only as a value of its own" do
    with_store do |store|
      tok = token(%({"alg":"none"}), %({"sub":"1","exp":9999999999}), "")
      found = ->(json : String) { jwt(store, content_type: "application/json", body: json).any?(&.code.==("jwt_alg_none")) }
      found.call(%({"token":"Bearer #{tok}"})).should be_true
      found.call(%({"content":"An attacker sends #{tok} here"})).should be_false
      found.call(%({"openapi":"3.0.0","paths":{"/a":{"example":"#{tok}"}}})).should be_false
      # A client asks for a login with a request object that nobody has to sign.
      jwt(store, target: "/authorize?client_id=a&request=#{tok}").any?(&.code.==("jwt_alg_none")).should be_false
      probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\nLocation: https://op.test/authorize?client_id=a&request=#{tok}\r\n\r\n", status: 302)
        .any?(&.code.==("jwt_alg_none")).should be_false
      found.call(%({"client_id":"rp","request":"#{tok}"})).should be_false
    end
  end

  it "reads an unsigned token whose claims are not text" do
    with_store do |store|
      token = [%({"alg":"none"}).to_slice, "{\"anon\":true,\"\xff\xfe\":1}".to_slice].join('.') { |part| Base64.urlsafe_encode(part, padding: false) } + "."
      probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Cookie: t=#{token}\r\n", body: "x").map(&.code).should contain("jwt_alg_none")
    end
  end

  it "takes the token of a visitor for one that grants something once it names a right" do
    with_store do |store|
      severity = ->(claims : String) do
        token = [%({"alg":"none"}), claims].join('.') { |part| Base64.urlsafe_encode(part, padding: false) } + "."
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Authorization: Bearer #{token}\r\n", body: "x").find(&.code.==("jwt_alg_none")).try(&.severity)
      end
      severity.call(%({"anon":true,"iss":"web","exp":4000000000})).should eq(Gori::Store::Severity::Low)
      [%({"sub":"","premium":false}), %({"anonymous":true,"entitlements":[]}), %({"anon":true,"data":[{"role":"guest"}]}), %({"anon":true,"features":"a"})]
        .each { |claims| {claims, severity.call(claims)}.should eq({claims, Gori::Store::Severity::High}) }
    end
  end

  it "expects no end of an anti-forgery token or of a sign-in on its way" do
    with_store do |store|
      way = "eyJhbGciOiJIUzI1NiJ9.#{Base64.urlsafe_encode(%({"redirect":"/a","n":"x1"}), padding: false)}.kJ8s9dKq2lPzXc4vBn7mQw1eRt6yUi3o"
      state = ->(name : String, token : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", req_headers: "Cookie: #{name}=#{token}\r\n", body: "x").count(&.code.==("jwt_no_expiry")) }
      {"oauth_state" => 0, "state" => 0, "auth_state" => 0, "session" => 1}.each { |name, count| state.call(name, way).should eq(count), name }
      # One that says who the user is keeps them signed in.
      {"session" => 1, "app_estate" => 1, "XSRF-TOKEN" => 0, "csrf_token" => 0, "auth_state" => 1, String.new(Bytes[0x61, 0xED, 0xA0, 0x80]) => 1}.each do |name, count|
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", req_headers: "Cookie: #{name}=#{PROBE_JWT}\r\n", body: "x").count(&.code.==("jwt_no_expiry")).should eq(count), name
      end
    end
  end

  it "takes the role of a guest for nobody's" do
    with_store do |store|
      found = ->(claims : String) do
        token = "eyJhbGciOiJIUzI1NiJ9.#{Base64.urlsafe_encode(claims, padding: false)}.kJ8s9dKq2lPzXc4vBn7mQw1eRt6yUi3o"
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Cookie: app=#{token}\r\n", body: "x").find(&.code.==("jwt_sensitive_claims")).try(&.evidence)
      end
      # Each claim set, and what the evidence names of it.
      [
        { %({"role":"guest","exp":4000000000}), nil },
        { %({"role":"Anonymous","exp":4000000000}), nil },
        { %({"role":"guest","email":"a@b.test"}), "email" },
        { %({"role":"guest_manager"}), "role" },
        { %({"role":"admin"}), "role" },
      ].each { |(claims, evidence)| {claims, found.call(claims)}.should eq({claims, evidence}) }
    end
  end
end
