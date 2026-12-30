require "../../spec_helper"
require "../../support/probe_harness"
require "base64"

# The answers below are dated 2026-12-28 10:00 UTC.
private NOW = Time.utc(2026, 12, 28, 10).to_unix

private def token(claims : String, exp : Int64? = NOW - 3 * 86_400) : String
  part = ->(text : String) { Base64.urlsafe_encode(text, padding: false) }
  claims = claims.rchop('}') + %(,"exp":#{exp}}) if exp
  "#{part.call(%({"alg":"RS256","typ":"JWT"}))}.#{part.call(claims)}.#{part.call("s" * 48)}"
end

private ANN = %({"sub":"user-81f0c2","email":"ann@acme.test"})

private def expired(store, jwt : String, *, target = "/api/me", answer = %({"id":"user-81f0c2","name":"Ann"}), headers = "", resp = "",
                    status = 200, carrier = "Authorization: Bearer ", req_body : String? = nil, type = "application/json")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nDate: Mon, 28 Dec 2026 10:00:00 GMT\r\nContent-Type: #{type}\r\n#{resp}\r\n",
    status: status, content_type: type, body: answer, target: target, req_headers: "#{carrier}#{jwt}\r\n#{headers}", req_body: req_body)
  probe_check(Gori::Probe::Passive::JwtExpiredAccepted.new, detail).map { |d| {d.severity, d.evidence} }
end

private def seen(text : String)
  [{Gori::Store::Severity::Medium, text}]
end

describe Gori::Probe::Passive::JwtExpiredAccepted do
  it "does not judge a saved Repeater tab by the time it is scanned" do
    old = token(ANN, (Time.utc - 47.hours).to_unix)
    check = ->(date : String, sent_at : Time?) do
      record = Gori::Store::RepeaterRecord.new(1_i64, "https://acme.test", "GET /api/me HTTP/1.1\nHost: acme.test\nAuthorization: Bearer #{old}\n\n".to_slice,
        false, true, nil, 0, "HTTP/1.1 200 OK\r\n#{date}Content-Type: application/json\r\n\r\n".to_slice, %({"id":"user-81f0c2"}).to_slice, nil, 1_i64, nil, nil)
      probe_check(Gori::Probe::Passive::JwtExpiredAccepted.new, Gori::Probe.detail_from_repeater(record, sent_at: sent_at).not_nil!).size
    end
    check.call("", nil).should eq(0)
    check.call("Date: #{HTTP.format_time(Time.utc - 48.hours)}\r\n", nil).should eq(0)
    check.call("Date: #{HTTP.format_time(Time.utc)}\r\n", nil).should eq(1)
    check.call("", Time.utc).should eq(1)
  end

  it "reads the user beside a session's id, and no tenant's" do
    with_store do |store|
      expired(store, token(%({"sub":"7"})), target: "/api/session", answer: %({"id":"s1","user":{"id":7}})).size.should eq(1)
      expired(store, token(%({"sub":"1"})), target: "/api/tenants/current", answer: %({"id":1,"name":"Acme"})).should be_empty
    end
  end

  it "does not find a small id in a version or a weight of the request" do
    chrome = "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/143.0.0.0\r\nAccept-Language: en;q=0.9\r\nPriority: u=1, i\r\nDNT: 1\r\n"
    with_store do |store|
      {1, 5, 9, 10, 15, 143, 537}.each do |id|
        expired(store, token(%({"sub":"#{id}","email":"ann@acme.test"})), answer: %({"id":#{id},"email":"ann@acme.test"}), headers: chrome).size.should eq(1), id.to_s
      end
      expired(store, token(%({"username":"admin"})), answer: %({"username":"admin"}), headers: "Referer: https://acme.test/admin/x\r\n").size.should eq(1)
      expired(store, token(%({"sub":"7"})), answer: %({"id":7}), headers: "X-User-Id: 7\r\n").should be_empty
      expired(store, token(%({"sub":"7"})), answer: %({"id":7}), headers: "Cookie: a=b; uid=7\r\n").should be_empty
    end
  end

  it "leaves an answer that renews the token, asks to sign in, or says no alone" do
    with_store do |store|
      {"Authorization: Bearer ", "X-New-Token: "}.each do |header|
        expired(store, token(ANN), resp: "#{header}#{token(ANN, NOW + 600)}\r\n").should be_empty, header
      end
      expired(store, token(ANN), answer: %({"success":false,"message":"Please log in again","email":"ann@acme.test"})).should be_empty
      form = %(<h1>Welcome back</h1><form><input name=email value="ann@acme.test"><input type=password name=password></form>)
      expired(store, token(ANN), answer: form, type: "text/html").should be_empty
    end
  end

  it "tells the caller's own record from an author's or one asked for by id" do
    with_store do |store|
      expired(store, token(%({"sub":"1"})), target: "/api/v1/issues/3", answer: %({"id":3,"title":"Bug","user":{"id":1,"login":"ann"}})).should be_empty
      id = "5f8d0d55b54764421b7156d9"
      expired(store, token(%({"sub":"#{id}","username":"ann.smith42"})), target: "/api/users/#{id}", answer: %({"id":"#{id}","username":"ann.smith42"})).should be_empty
      {"/api/user", "/api/auth/user", "/api/users/current", "/api/auth/user-profile", "/api/user/details", "/api/getUser"}.each do |target|
        expired(store, token(%({"iss":"https://acme.test/api/login","sub":"1"})), target: target, answer: %({"id":1,"name":"Ann"})).size.should eq(1), target
      end
    end
  end

  it "stays quick on a page, a cookie and a header made of short tokens" do
    with_store do |store|
      many = "eyJa.b.c " * 7000
      started = Time.instant
      expired(store, token(ANN), answer: %({"email":"ann@acme.test","x":"#{many}"}), resp: "Set-Cookie: a=#{many}\r\n", req_body: %({"x":"#{many}"})).size.should eq(1)
      (Time.instant - started).should be < 500.milliseconds
    end
  end

  it "does not take public data for the caller's" do
    one = ->(claims : String, target : String, answer : String) { {claims, target, answer} }
    with_store do |store|
      {one.call(%({"sub":"1"}), "/api/products", %({"items":[{"id":1,"name":"Shirt"},{"id":2}]})),
       one.call(%({"sub":7}), "/api/articles/x", %({"id":7,"title":"Hello"})),
       one.call(%({"sub":7}), "/api/articles/x", %({"id":99,"user_id":7})),
       one.call(%({"username":"administrator"}), "/", %({"text":"Please contact your administrator."})),
       one.call(%({"username":"customer"}), "/", %({"text":"customer service"})),
       one.call(%({"sub":"user-81f0c2"}), "/", %({"id":"superuser-81f0c23"}))}.each do |(claims, target, answer)|
        expired(store, token(claims), target: target, answer: answer).should be_empty, answer
      end
      expired(store, token(%({"sub":7})), answer: %({"id":7,"name":"Ann"})).size.should eq(1)
      expired(store, token(%({"sub":"ann"})), target: "/api/x", answer: %({"data":{"user":{"login":"ann"}}})).size.should eq(1)
    end
  end

  it "reads the claims of Node and .NET, and Spring's answer" do
    with_store do |store|
      [%({"id":"5f8d0a1b2c3d"}), %({"user":{"id":"5f8d0a1b2c3d"}}), %({"http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier":"5f8d0a1b2c3d"})].each do |claims|
        expired(store, token(claims), answer: %({"id":"5f8d0a1b2c3d"})).size.should eq(1), claims
      end
      expired(store, token(ANN), answer: %({"username":"ann@acme.test","accountNonExpired":true,"error":""})).size.should eq(1)
      same = token(ANN)
      expired(store, same, answer: %({"email":"ann@acme.test","token":"#{same}"})).size.should eq(1)
      expired(store, token(ANN), resp: "Set-Cookie: XSRF-TOKEN=eyJpdiI6IkFCQ0QiLCJ2YWx1ZSI6IiJ9\r\n").size.should eq(1)
    end
  end

  it "sees a credential in the query, the body and the other headers" do
    with_store do |store|
      expired(store, token(ANN), target: "/api/login", req_body: %({"x":1})).should be_empty
      expired(store, token(ANN), req_body: %({"email":"a","password":"hunter22"})).should be_empty
      expired(store, token(ANN), target: "/api/me?api_key=8d1f0c2b7a6e5d4c").should be_empty
      expired(store, token(ANN), target: "/api/me?x=#{token(ANN, NOW + 600)}").should be_empty
      expired(store, token(ANN), req_body: %({"x":"#{token(ANN, NOW + 600)}"})).should be_empty
      expired(store, token(%({"sub":"user-81f0c2"})), headers: "X-User-Id: user-81f0c2\r\n").should be_empty
      expired(store, token(%({"sub":"user-81f0c2"})), headers: "Referer: https://acme.test/u/user-81f0c2\r\n").should be_empty
    end
  end

  it "stays quick on many claims and a long body" do
    with_store do |store|
      claims = "{" + {"sub", "id", "email", "upn", "userId", "uid", "username", "login", "nameid", "user_name"}.map_with_index { |name, i| %("#{name}":"b#{i}b#{i}b#{i}b#{i}") }.join(',') + "}"
      words = (0..9).join(' ') { |i| "b#{i}b#{i}b#{i}b#{i}" }
      started = Time.instant
      expired(store, token(claims), answer: %({"x":"#{words}"}), req_body: "#{words} " + "b " * 30_000 + "%20").should be_empty
      (Time.instant - started).should be < 500.milliseconds
    end
  end

  it "flags an expired token answered with its own user" do
    with_store do |store|
      expired(store, token(ANN)).should eq(seen("Authorization: expired 3 days before"))
      expired(store, token(ANN, NOW - 1800), answer: %({"mail":"ann@acme.test"})).should eq(seen("Authorization: expired 30 minutes before"))
      expired(store, token(ANN), carrier: "Cookie: access_token=").should eq(seen("Cookie access_token: expired 3 days before"))
      expired(store, token(ANN), carrier: "X-Access-Token: ").should eq(seen("x-access-token: expired 3 days before"))
      expired(store, token(%({"sub":"42"})), answer: %({"user":{"id":42,"name":"Ann"}})).should eq(seen("Authorization: expired 3 days before"))
    end
  end

  it "needs the answer to show that the token was read" do
    with_store do |store|
      expired(store, token(ANN), answer: %({"items":[]})).should be_empty
      expired(store, token(%({"sub":"42"})), answer: %({"total":42,"items":[{"price":42}]})).should be_empty
      expired(store, token(%({"sub":"42"})), target: "/api/users/42", answer: %({"id":42})).should be_empty
      expired(store, token(ANN), target: "/api/users?email=ann%40acme.test", answer: %({"email":"ann@acme.test"})).should be_empty
    end
  end

  it "leaves a token that is still good, or a few minutes past, alone" do
    with_store do |store|
      expired(store, token(ANN, NOW + 60)).should be_empty
      expired(store, token(ANN, NOW - 300)).should be_empty
      expired(store, token(ANN, nil)).should be_empty
      expired(store, token(ANN, (NOW - 86_400) * 1000)).should be_empty
    end
  end

  it "leaves a request that something else signed in alone" do
    with_store do |store|
      expired(store, token(ANN), headers: "Cookie: PHPSESSID=8d1f0c2b7a6e5d4c3b2a\r\n").should be_empty
      expired(store, token(ANN), headers: "X-Api-Key: 8d1f0c2b7a6e5d4c3b2a\r\n").should be_empty
      expired(store, token(ANN), headers: "Cookie: id_token=#{token(ANN, NOW + 600)}\r\n").should be_empty
      expired(store, token(ANN), headers: "Cookie: theme=dark; XSRF-TOKEN=abc\r\n").size.should eq(1)
    end
  end

  it "leaves refreshes, refusals and cached copies alone" do
    with_store do |store|
      expired(store, token(ANN), target: "/auth/refresh").should be_empty
      expired(store, token(ANN), answer: %({"id":"user-81f0c2","jwt":"#{token(ANN, NOW + 600)}"})).should be_empty
      expired(store, token(ANN), resp: "Set-Cookie: t=#{token(ANN, NOW + 600)}\r\n").should be_empty
      expired(store, token(ANN), answer: %({"error":"token expired","sub":"user-81f0c2"})).should be_empty
      expired(store, token(ANN), status: 401).should be_empty
      expired(store, token(ANN), resp: "X-Cache: HIT\r\nAge: 30\r\n").should be_empty
    end
  end
end
