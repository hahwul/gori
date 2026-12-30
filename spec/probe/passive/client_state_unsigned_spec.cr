require "../../spec_helper"
require "../../support/probe_harness"
require "base64"

private LOW    = Gori::Store::Severity::Low
private MEDIUM = Gori::Store::Severity::Medium

private def b64(text : String) : String
  Base64.strict_encode(text)
end

private def enc(text : String) : String
  URI.encode_www_form(text, space_to_plus: false)
end

private def state(store, cookies : String, set : String? = nil)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n#{set ? "Set-Cookie: #{set}\r\n" : ""}\r\n",
    req_headers: cookies.empty? ? "" : "Cookie: #{cookies}\r\n")
  probe_check(Gori::Probe::Passive::ClientStateUnsigned.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::ClientStateUnsigned do
  it "does not take a visitor who came back for a role" do
    with_store do |store|
      {"new", "returning", "Visitor"}.each { |kind| state(store, "app_state=#{enc(%({"userType":"#{kind}","visits":3}))}").should be_empty, kind }
      state(store, "app_state=#{enc(%({"userType":"member"}))}").should eq([{MEDIUM, "app_state (userType)"}])
    end
  end

  it "takes a user in a widget's own state for nothing without a right" do
    with_store do |store|
      {"subscribe_popup" => %({"email":"a@b.test","shown":true}), "push_state" => %({"userId":7,"asked":true}), "device_info" => %({"uid":123456789,"os":"mac"}),
       "user" => %({"name":"","phone":"","userType":0})}.each { |name, json| state(store, "#{name}=#{enc(json)}").should be_empty, name }
    end
  end

  it "leaves what an admin typed into a filter alone, and knows a user by a random uid" do
    with_store do |store|
      {"filters" => %({"role":"admin","username":"ann"}), "user_table_filters" => %({"role":["admin","staff"],"username":"kim"}),
       "users_filter" => %({"role":"admin","email":"ann@"}), "grid" => %({"userId":120,"role":80,"email":200})}.each do |name, json|
        state(store, "#{name}=#{enc(json)}").should be_empty, name
      end
      state(store, "s=#{enc(%({"uid":"Xk29dkf02LmQ7sPq","role":2}))}").should eq([{MEDIUM, "s (role)"}])
    end
  end

  it "reads a user's state under the name of a widget, and a role that is a number" do
    with_store do |store|
      {"subscription" => [%({"user_id":42,"isPremium":false}), "isPremium/user_id"], "chat_user" => [%({"userId":7,"role":"admin"}), "role/userId"],
       "a" => [%({"name":"Ann","role":1}), "role"], "b" => [%({"phone":"010","userType":2}), "userType"], "c" => [%({"uuid":"x","userRole":3}), "userRole"],
       "d" => [%({"userId":7,"permissions":255}), "permissions/userId"]}.each do |name, (json, held)|
        state(store, "#{name}=#{enc(json)}").should eq([{MEDIUM, "#{name} (#{held})"}]), name
      end
      state(store, "_hp2_props.123=#{enc(%({"role":"admin"}))}").should be_empty
    end
  end

  it "reads the cookie as Python and Tomcat quote it" do
    with_store do |store|
      [%q("{\"id\": 7\054 \"role\": \"member\"}"), %q("{\"id\":7,\"role\":\"member\"}"), %("#{b64(%({"id": 7, "role": "admin"}))}"),
       "%7B%22id%22%3A+7%2C+%22role%22%3A+%22member%22%7D"].each do |value|
        state(store, "prefs=#{value}").should eq([{MEDIUM, "prefs (role)"}]), value
      end
    end
  end

  it "does not let a wrapper, an empty token, a client id or other cookies hide a role" do
    with_store do |store|
      state(store, "s=#{enc(%({"session":{"userId":7,"role":"admin"}}))}").should eq([{MEDIUM, "s (role/userId)"}])
      state(store, "s=#{enc(%({"session":{"userId":7}}))}").should eq([{LOW, "s (userId)"}])
      state(store, "s=#{enc(%({"role":"admin","token":null}))}").should eq([{MEDIUM, "s (role)"}])
      state(store, "s=#{enc(%({"userId":7,"role":"admin","deviceId":"x"}))}").should eq([{MEDIUM, "s (role)"}])
      state(store, "s=#{enc(%({"id":7,"role":1}))}").should eq([{MEDIUM, "s (role)"}])
      state(store, (0..9).map { |i| "c#{i}=#{enc(%({"n":#{i},"x":1}))}; " }.join + "s=#{enc(%({"role":"admin"}))}").should eq([{MEDIUM, "s (role)"}])
      state(store, "s=#{enc(%({"theme":"dark"}))}", "s=#{enc(%({"role":"admin"}))}").should eq([{MEDIUM, "s (role)"}])
    end
  end

  it "sees a signature wherever it stands" do
    json = %({"id":7,"role":"member"})
    with_store do |store|
      state(store, "session.sig=abcdefgh", "session=#{b64(json)}").should be_empty
      state(store, "user_hmac=abcdefgh; user=#{b64(json)}").should be_empty
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Cookie: session.sig=abc\r\nCookie: session=#{b64(json)}\r\n")
      probe_check(Gori::Probe::Passive::ClientStateUnsigned.new, detail).should be_empty
    end
  end

  it "leaves the state of tables, prompts and newsletters alone" do
    with_store do |store|
      {"push" => %({"permission":"default","dismissed":true}), "x1" => %({"permission":"denied","seen":1}), "x2" => %({"email":"asc","role":"desc"}),
       "x3" => %({"role":120,"email":200}), "users_table_filters" => %({"role":"editor","page":1}), "x4" => %({"permissions":true,"roles":false}),
       "ajs_group_properties" => %({"role":"trial"}), "borlabs-cookie" => %({"consents":{},"uid":"7"}), "x5" => %({"uid":"3f0a-77","open":true}),
       "newsletter" => %({"email":"a@b.c","done":1})}.each { |name, json| state(store, "#{name}=#{enc(json)}").should be_empty, name }
    end
  end

  it "stays quick on a header of nothing" do
    with_store do |store|
      started = Time.instant
      {";", "=", "a;", "x={\";", "x=eyJ;"}.each { |piece| state(store, piece * (64_000 // piece.size)) }
      (Time.instant - started).should be < 1.second
    end
  end

  it "flags a role in a cookie, however the JSON is written" do
    json = %({"id":7,"role":"member"})
    with_store do |store|
      {json, enc(json), "j%3A#{enc(json)}", b64(json), b64(json).tr("+/", "-_").rstrip('='), enc(b64(json)), b64(enc(json)), b64(%({ "role": "member" }))}.each do |value|
        state(store, "theme=dark; prefs=#{value}").should eq([{MEDIUM, "prefs (role)"}]), value
      end
      state(store, "", "prefs=#{enc(json)}; Path=/; HttpOnly").should eq([{MEDIUM, "prefs (role)"}])
      state(store, "u=#{enc(%({"user":{"user_id":7,"isAdmin":false}}))}").should eq([{MEDIUM, "u (isAdmin/user_id)"}])
      state(store, "u=#{enc(%({"permissions":["read"]}))}").should eq([{MEDIUM, "u (permissions)"}])
    end
  end

  it "rates a user without a role Low, and one beside a token too" do
    with_store do |store|
      state(store, "me=#{enc(%({"userId":42,"name":"Ann"}))}").should eq([{LOW, "me (userId)"}])
      state(store, "me=#{enc(%({"role":"admin","token":"abcdef0123"}))}").should eq([{LOW, "me (role)"}])
      state(store, "me=#{enc(%({"userId":42,"token":"abcdef0123"}))}").should be_empty
    end
  end

  it "leaves a signed one alone" do
    json = %({"id":7,"role":"member"})
    with_store do |store|
      state(store, "session=#{b64(json)}; session.sig=abcdefghijklmnop").should be_empty
      state(store, "session=#{b64(json).rstrip('=')}.aGVsbG8.c2lnbmF0dXJl").should be_empty
      state(store, "session=#{b64(json)}--0123456789abcdef0123456789abcdef01234567").should be_empty
      state(store, "session=s%3Aj%3A#{enc(json)}.c2lnbmF0dXJl").should be_empty
      state(store, "session=#{b64(%({"iv":"QUJDREVGR0hJSktM","value":"b","mac":"0123456789abcdef","role":"x"}))}").should be_empty
      state(store, "session=#{PROBE_JWT}").should be_empty
    end
  end

  it "leaves what trackers, consent and display settings keep alone" do
    with_store do |store|
      {"mp_abc_mixpanel=#{enc(%({"distinct_id":"x","user_id":"7"}))}", "amplitude_id_abc=#{b64(%({"deviceId":"x","userId":"7"}))}",
       "track=#{enc(%({"distinct_id":"x","user_id":"7"}))}", "cookie_consent=#{enc(%({"permissions":["analytics"]}))}",
       "x=#{enc(%({"permissions":{"analytics":true}}))}", "x=#{enc(%({"role":""}))}", "x=#{enc(%({"userId":null}))}", "x=#{enc(%({"userId":"guest"}))}",
       "cart=#{enc(%({"id":7,"items":[1,2]}))}", "x=%7Bnot json role%7D", "x=#{"eyJ" * 20}", "x={}", "x=%7B%7B%7B%7B%7B%7B%7B"}.each do |cookies|
        state(store, cookies).should be_empty, cookies
      end
    end
  end

  it "finds the user in a store that the page keeps whole" do
    with_store do |store|
      user = %({"id":7,"email":"ann@acme.test","role":"member"})
      {
        "auth-storage" => %({"state":{"user":#{user},"isAuthenticated":true},"version":0}), "vuex" => %({"auth":{"user":#{user}}}),
        "persist" => %({"state":{"auth":{"user":#{user}}}}),
      }.each { |name, json| state(store, "#{name}=#{enc(json)}").should eq([{MEDIUM, "#{name} (role/email)"}]), name }
      # Somebody else, as deep.
      state(store, "vuex=#{enc(%({"page":{"seller":{"id":7,"role":"member"}}}))}").should be_empty
    end
  end

  it "reads a role that is an object" do
    with_store do |store|
      state(store, "user=#{enc(%({"id":7,"name":"Ann","role":{"id":2,"name":"member"}}))}").should eq([{MEDIUM, "user (role)"}])
      state(store, "user=#{enc(%({"id":7,"name":"Ann","role":{"id":2,"aria":"button"}}))}").should be_empty
    end
  end

  it "asks who has the role, and does not take a visitor's id for a user's" do
    with_store do |store|
      [%({"role":"Marketing","companySize":"11-50"}), %({"role":"engineer","location":"seoul"})]
        .each { |json| state(store, "hint=#{enc(json)}").should eq([{LOW, "hint (role)"}]), json }
      state(store, "hint=#{enc(%({"id":7,"role":"engineer"}))}").should eq([{MEDIUM, "hint (role)"}])
      [%({"role":"guest","id":null}), %({"userType":"guest","loggedIn":false})].each { |json| state(store, "dl=#{enc(json)}").should be_empty, json }
      visitor = enc(%({"user_id":"18f1a2b3-c4d5-6e7f-8a9b-0c1d2e3f4a5b","created":"2026-12-01T10:00:00Z"}))
      state(store, "sdk=#{visitor}").should be_empty
      state(store, "sdk=#{visitor}; PHPSESSID=8d1f0c2b7a6e5d4c3b2a19").should eq([{LOW, "sdk (user_id)"}])
      state(store, "sdk=#{enc(%({"user_id":"18f1a2b3-c4d5-6e7f-8a9b-0c1d2e3f4a5b","name":"Ann"}))}").should eq([{LOW, "sdk (user_id)"}])
    end
  end

  it "keeps a flag, a level and a right that is no word a visitor would write" do
    with_store do |store|
      {
        %({"isAdmin":"true","theme":"dark"}) => "isAdmin", %({"userLevel":"9","theme":"dark"}) => "userLevel", %({"role":"2","lang":"ko"}) => "role",
        %({"role":"관리자"}) => "role", %({"permissions":"orders.read"}) => "permissions", %({"permissions":"read:all"}) => "permissions",
      }.each { |json, key| {json, state(store, "p=#{enc(json)}")}.should eq({json, [{MEDIUM, "p (#{key})"}]}) }
      # The role of a widget, whose id is the widget's.
      state(store, "ui=#{enc(%({"id":"modal-3","role":{"type":"dialog"}}))}").should eq([{LOW, "ui (role)"}])
    end
  end

  it "takes the session that an answer opens for somebody who signed in" do
    with_store do |store|
      visitor = enc(%({"userId":"18f1a2b3-c4d5-6e7f-8a9b-0c1d2e3f4a5b","lang":"en"}))
      state(store, "a=1", "user=#{visitor}; Path=/").should be_empty
      state(store, "a=1", "user=#{visitor}; Path=/\r\nSet-Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a19; Path=/").should eq([{LOW, "user (userId)"}])
    end
  end
end
