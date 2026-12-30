require "../../spec_helper"
require "../../support/probe_harness"

private NAMES = %w[ann bo cy dee]

private def people(store, target : String, body : String, *, type = "application/json", headers = "", status = 200, host = "acme.test", method = "GET", sent : String? = nil)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\n\r\n", status: status, host: host, content_type: type, body: body,
    target: target, method: method, req_headers: headers, req_body: sent)
  probe_check(Gori::Probe::Passive::PersonalDataAnonymous.new, detail).map(&.evidence)
end

# A list of four, each with a mail address and what the block says.
private def list(& : Int32 -> String) : String
  "[#{NAMES.map_with_index { |name, i| %({"id":#{i},"email":"#{name}@mail#{i}.test",#{yield i}}) }.join(",")}]"
end

describe Gori::Probe::Passive::PersonalDataAnonymous do
  it "flags sign-in data, birth dates, numbers and account flags of several people" do
    with_store do |store|
      people(store, "/api/users", list { |i| %("lastLogin":"2026-12-1#{i}T10:00:00Z") }).should eq(["email with lastLogin"])
      people(store, "/api/users", list { |i| %("last_login_ip":"203.0.113.#{i}") }).should eq(["email with last_login_ip"])
      people(store, "/api/users", list { %("emailVerified":true) }).should eq(["email with emailVerified"])
      people(store, "/api/x", %({"data":{"items":#{list { |i| %("profile":{"birthDate":"199#{i}-02-03"}) }}}})).should eq(["email with birthDate"])
      people(store, "/api/users", list { |i| %("dob":"199#{i}-02-03") }[0..-25]).should eq(["email with dob"])
    end
  end

  it "counts a phone number for customers and reviewers only" do
    with_store do |store|
      phones = list { |i| %("name":"A","phone":"+82-10-1234-567#{i}","address":"1 Main St","total":12,"text":"good") }
      people(store, "/api/orders", phones).should eq(["email with phone address"])
      people(store, "/api/products/5/reviews", %({"reviews":#{phones}})).size.should eq(1)
      people(store, "/api/x", %({"customers":#{phones}})).size.should eq(1)
      {"/api/stores", "/api/agents", "/api/staff", "/api/listings", "/api/members", "/api/events/5/speakers"}.each do |path|
        people(store, path, phones).should be_empty, path
      end
    end
  end

  it "knows whose the fields around a user are" do
    with_store do |store|
      sessions = "[#{NAMES.map_with_index { |name, i| %({"user":{"email":"#{name}@mail#{i}.test"},"ip":"203.0.113.#{i}","userAgent":"Mozilla/5.0","birthDate":"2020-01-0#{i}"}) }.join(",")}]"
      people(store, "/api/debug/sessions", sessions).should eq(["email with ip"])
      people(store, "/api/mirrors", list { |i| %("name":"m","ip":"203.0.113.#{i}") }).should be_empty
      people(store, "/api/dogs", list { |i| %("breed":"Collie","birthDate":"2020-01-0#{i}") }).should be_empty
      people(store, "/api/spam/senders", list { %("blocked":true) }).should be_empty
      people(store, "/api/spam/senders", list { %("isBlocked":false,"is_banned":false) }).should be_empty
      people(store, "/api/hosts", list { |i| %("ip":"203.0.113.#{i}","os":"linux","device":"r640") }).should be_empty
      {"blocked", "isBlocked"}.each { |name| people(store, "/api/users", list { %("#{name}":false) }).size.should eq(1), name }
      people(store, "/api/pets", list { |i| %("pet":{"name":"Rex","birthDate":"2020-01-0#{i}"}) }).should be_empty
      people(store, "/api/puppies", sessions.gsub(/"ip":"[^"]+",/, "")).should be_empty
    end
  end

  it "says nothing of the shops, places and helpers around a customer's records" do
    with_store do |store|
      phones = list { |i| %("phone":"+82-10-1234-567#{i}","address":"1 Main St") }
      {"/api/orders/pickup-points", "/api/booking/practitioners"}.each { |path| people(store, path, phones).should be_empty, path }
      shops = "[#{NAMES.map_with_index { |name, i| %({"text":"good","business":{"email":"#{name}@mail#{i}.test","phone":"+82-10-1234-567#{i}"}}) }.join(",")}]"
      people(store, "/api/reviews/latest", shops).should be_empty
      people(store, "/api/reviews/latest", shops.gsub("business", "reviewer")).size.should eq(1)
      {"/api/orders/recent", "/api/booking/search", "/api/reviews/latest"}.each { |path| people(store, path, phones).should be_empty, path }
      ordered = phones.gsub(%("id"), %("orderNo"))
      {"/api/orders/recent", "/order/getOrderList.do"}.each { |path| people(store, path, ordered).size.should eq(1), path }
    end
  end

  it "tells a customer's order from the place where one orders or books" do
    with_store do |store|
      [%("minOrderAmount":12), %("ticketUrl":"https://acme.test/1"), %("checkIn":"14:00","checkOut":"11:00"), %("totalPrice":120), %("content":"A place"), %("paymentMethods":"cash")].each do |more|
        people(store, "/api/booking/search", list { |i| %("phone":"+82-10-1234-567#{i}",#{more}) }).should be_empty, more
      end
      [%("amount":12), %("ticketNumber":"T-19"), %("checkInDate":"2026-12-01"), %("paymentStatus":"PAID")].each do |more|
        people(store, "/api/bookings", list { |i| %("phone":"+82-10-1234-567#{i}",#{more}) }).size.should eq(1), more
      end
    end
  end

  it "says nothing of politicians, of a forge's users and of zeros" do
    with_store do |store|
      people(store, "/people", list { |i| %("birth_date":"196#{i}-02-03","party":"Independent") }).should be_empty
      people(store, "/api/v1/repos/search", list { %("login_name":"","is_admin":false) }).should be_empty
      people(store, "/api/x", list { %("birthday":"0000-00-00","last_ip":"0.0.0.0","last_login":"0001-01-01T00:00:00Z") }).should be_empty
      people(store, "/api/x", list { |i| %("email_verified_at":"2026-01-0#{i}T00:00:00Z","is_admin":0) }).should eq(["email with email_verified_at is_admin"])
    end
  end

  it "says nothing of people the caller typed in or named, and of a described interface" do
    with_store do |store|
      body = list { |i| %("dob":"199#{i}-02-03") }
      people(store, "/api/checkout/validate", body, method: "POST", headers: "Content-Type: application/json\r\n", sent: body.gsub("ann@", "Ann@")).should be_empty
      people(store, "/api/booking/retrieve", body, method: "POST", headers: "Content-Type: application/json\r\n", sent: %({"pnr":"X7KQ2M","lastName":"Threlfall"})).should be_empty
      people(store, "/api/search", body, method: "POST", headers: "Content-Type: application/json\r\n", sent: %({"page":1})).size.should eq(1)
      people(store, "/v1.json", %({"openapi":"3.1.0","info":{"title":"A"},"paths":{"/u":{"get":{"example":#{body}}}}})).should be_empty
    end
  end

  it "reads the JSON state of a page" do
    with_store do |store|
      state = %({"props":{"reviews":#{list { |i| %("text":"good","phone":"0101234567#{i}") }}}})
      people(store, "/reviews", %(<html><p>x</p><script id="__NEXT_DATA__" type="application/json">#{state}</script></html>), type: "text/html").should eq(["email with phone"])
      people(store, "/reviews", "<html><script>window.__INITIAL_STATE__ = #{state};</script></html>", type: "text/html").size.should eq(1)
      people(store, "/reviews", "<html><pre>#{state}</pre></html>", type: "text/html").should be_empty
    end
  end

  it "says nothing when the request names its caller" do
    with_store do |store|
      body = list { |i| %("dob":"199#{i}-02-03") }
      {"Cookie: sid=9f8a7c6d5e4b3a29\r\n", "Authorization: Bearer 9f8a7c6d5e4b3a29\r\n", "X-Api-Key: 9f8a7c6d5e4b3a29\r\n"}.each { |headers| people(store, "/api/users", body, headers: headers).should be_empty, headers }
      people(store, "/api/users", body, headers: "Cookie: _ga=GA1.1.1.1\r\n").size.should eq(1)
      people(store, "/api/users?access_token=9f8a7c6d5e", body).should be_empty
      people(store, "/share/9f8a7c6d5e4b3a291807/people", body).should be_empty
      people(store, "/member/list.do;jsessionid=8F2C1D9A", body).should be_empty
      {"pnr=X7KQ2M", "apiKey=9f8a7c6d", "viewKey=9f8a7c6d", "auth=9f8a7c6d", "code=9f8a7c6d", "hash=9f8a7c6d", "authorization=9f8a7c6d", "PHPSESSID=9f8a7c6d", "userSig=9f8a7c6d", "signed=9f8a7c6d"}.each { |query| people(store, "/api/people?#{query}", body).should be_empty, query }
      {"keyword=seoul-city", "sortKey=birthday", "author=somebody", "design=compact-list", "preferences=long-list", "hashtag=mountains", "postalCode=SW1A1AA"}.each { |query| people(store, "/api/people?#{query}", body).size.should eq(1), query }
    end
  end

  it "says nothing of names with an address, one person, masks, desks and samples" do
    with_store do |store|
      people(store, "/react", %({"maintainers":#{list { %("name":"a") }}})).should be_empty
      people(store, "/api/users", %([{"email":"ann@mail.test","dob":"1990-02-03"},{"email":"ann@mail.test","dob":"1990-02-03"}])).should be_empty
      people(store, "/api/orders/7", %({"sender":{"email":"ann@mail.test","phone":"0101234567"},"recipient":{"email":"bo@mail.test","phone":"0101234568"}})).should be_empty
      people(store, "/api/users", list { %("dob":null,"lastLogin":"","ip":"") }).should be_empty
      people(store, "/api/users", list { |i| %("dob":"199#{i}-02-03") }.gsub(/mail\d\.test/, "example.com")).should be_empty
      people(store, "/api/users", list { |i| %("dob":"199#{i}-02-03") }.gsub(/\w+@/, "a**@")).should be_empty
      people(store, "/api/users", list { |i| %("dob":"199#{i}-02-03") }.gsub(/\w+@/, "info@")).should be_empty
      people(store, "/users", list { |i| %("dob":"199#{i}-02-03") }, host: "jsonplaceholder.typicode.com").should be_empty
      people(store, "/api/users", list { |i| %("dob":"199#{i}-02-03") }, status: 403).should be_empty
    end
  end

  it "takes a JWT for a login wherever it stands, and leaves out made-up people" do
    with_store do |store|
      body = list { |i| %("birthDate":"199#{i}-02-03") }
      people(store, "/api/users", body, headers: "X-JWT: #{PROBE_JWT}\r\n").should be_empty
      people(store, "/api/users?t=#{PROBE_JWT}", body).should be_empty
      people(store, "/api/users?cursor=#{Base64.urlsafe_encode(%({"users.id":15,"_pointsToNextItems":true}), padding: false)}", body).size.should eq(1)
      {"/demodata/users", "/mock-api/users", "/fake/users", "/testdata/users", "/api/councillors", "/api/lawmakers"}.each { |path| people(store, path, body).should be_empty, path }
      {"/api/persons", "/api/latest/users", "/api/attestation/users"}.each { |path| people(store, path, body).size.should eq(1), path }
      people(store, "/api/users", body, headers: "jwt: null\r\n").size.should eq(1)
      people(store, "/api/users", body, host: "test-api.acme.test").size.should eq(1)
    end
  end
end
