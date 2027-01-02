require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID     = "csrf_token_unchecked"
private UNSAFE = A::Options.new(allow_unsafe: true)
private TOKEN  = "Zq8Rt2Lm5Xv9Kp3W"
private COOKIE = "Cookie: sid=s3ss10n\r\n"
private FORM   = "Content-Type: application/x-www-form-urlencoded\r\n"
private DONE   = {"302 Found", "Location: /settings\r\n", ""}
private NOPE   = {"403 Forbidden", "", "Forbidden"}
private LOGIN  = {"302 Found", "Location: /login\r\n", ""}

private def flow(store, body : String? = "csrf_token=#{TOKEN}&email=a%40b.test", *, headers = COOKIE, type = FORM, method = "POST",
                 target = "/settings/email", answer = DONE) : Gori::Store::FlowDetail
  status = answer[0].to_i(strict: false)
  probe_capture_flow(store, "HTTP/1.1 #{answer[0]}\r\n#{answer[1]}Content-Type: text/html\r\n\r\n", status: status, target: target,
    method: method, body: answer[2], req_body: body,
    req_headers: "User-Agent: Mozilla/5.0\r\nAccept: */*\r\nOrigin: https://acme.test\r\nX-Requested-With: XMLHttpRequest\r\n" \
                 "#{headers}#{type if body}Content-Length: #{body.try(&.bytesize) || 0}\r\n")
end

# A server that asks for a session, then lets `checks` judge the request.
private def server(answer = DONE, &checks : String -> Bool) : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) { !req.includes?("Cookie: sid=") ? LOGIN : checks.call(req) ? answer : NOPE })
end

private def run(origin, body : String? = "csrf_token=#{TOKEN}&email=a%40b.test", opts = UNSAFE, **options) : Array(Gori::Probe::Detection)
  found = [] of Gori::Probe::Detection
  with_store { |store| found = probe_run_only(ID, flow(store, body, **options), origin, opts) }
  found
end

private def sent_token(req : String) : String?
  req.partition("\r\n\r\n")[2][/(?:^|&)csrf_token=([^&]*)/, 1]?
end

describe A::CsrfTokenUnchecked do
  it "flags a server that takes the request without the token" do
    origin = server { |req| sent_token(req).in?(nil, TOKEN) }
    hits = run(origin)
    hits.map { |d| {d.code, d.severity, d.evidence} }
      .should eq([{ID, Gori::Store::Severity::Medium, "csrf_token left out: 302 as captured (check that it took effect)"}])
    origin.wire.size.should eq(2)
    forged, control = origin.wire
    head, _, body = forged.partition("\r\n\r\n")
    body.should eq("email=a%40b.test")
    head.should contain("Content-Length: #{body.bytesize}")
    head.should contain("Cookie: sid=s3ss10n")
    head.should contain("Origin: https://gori-csrf-probe.example\r\nReferer: https://gori-csrf-probe.example/\r\nSec-Fetch-Site: cross-site")
    head.should contain("Accept: */*")
    {"acme.test\r\nX", "X-Requested-With", "Origin: https://acme.test"}.each { |text| head.should_not contain(text) }
    control.should_not contain("Cookie")
    control.partition("\r\n\r\n")[2].should eq(body)
  end

  it "flags a server that only asks for some token" do
    origin = server { |req| !sent_token(req).nil? }
    run(origin).map(&.evidence).should eq(["csrf_token changed: 302 as captured (check that it took effect)"])
    origin.wire.size.should eq(3)
    other = sent_token(origin.wire[1]).not_nil!
    other.should_not eq(TOKEN)
    other.size.should eq(TOKEN.size)
    origin.wire[2].should_not contain("Cookie")
  end

  it "leaves a server that compares it, after the two tries" do
    origin = server { |req| sent_token(req) == TOKEN }
    run(origin).should be_empty
    origin.wire.size.should eq(2)
  end

  it "leaves a server that looks at the origin instead" do
    run(server { |req| !req.includes?("Origin: https://gori") }).should be_empty
    run(server { |req| !req.includes?("Sec-Fetch-Site: cross-site") }).should be_empty
    run(server(&.includes?("X-Requested-With"))).should be_empty
  end

  it "leaves an action anybody may ask for, and one whose control got no answer" do
    run(ProbeSimOrigin.new(->(_req : String) { DONE })).should be_empty
    run(ProbeSimOrigin.new(->(req : String) { req.includes?("Cookie") ? DONE : {"503 Service Unavailable", "", "busy"} })).should be_empty
  end

  it "leaves a refusal that looks like the captured answer" do
    page = ->(line : String) { {"200 OK", "Content-Type: text/html\r\n", "<h1>Settings</h1><p>#{line}</p>#{"<p>row</p>" * 40}"} }
    run(server(page.call("Your changes are kept.")) { true }, answer: page.call("Saved.")).should be_empty
    run(server(page.call("Your session has expired, try again.")) { true }, answer: page.call("Your session has expired, try again.")).should be_empty
    run(server({"200 OK", "", %({"error":"Invalid CSRF token"})}) { true }, answer: {"200 OK", "", %({"error":"Invalid CSRF token"})}).should be_empty
    run(server({"302 Found", "Location: /settings\r\nSet-Cookie: flash=error; Path=/\r\n", ""}) { true }).should be_empty
    run(server({"302 Found", "Location: /settings?error=1\r\n", ""}) { true }).should be_empty
    run(server(page.call("Saved.")) { true }, answer: page.call("Saved.")).map { |d| {d.severity, d.evidence} }
      .should eq([{Gori::Store::Severity::Low, "csrf_token left out: 200 as captured (check that it took effect)"}])
  end

  it "leaves out a token sent as a header, and sends JSON as text" do
    json = "Content-Type: application/json\r\n"
    origin = server({"200 OK", "", %({"ok":true})}) { |req| req.includes?(%("email":"a")) }
    run(origin, %({"email":"a"}), type: json, headers: "#{COOKIE}X-CSRF-Token: #{TOKEN}\r\n", answer: {"200 OK", "", %({"ok":true})})
      .map(&.evidence).should eq(["X-CSRF-Token left out: 200 as captured (check that it took effect)"])
    origin.wire.size.should eq(2)
    origin.wire[0].should contain("Content-Type: text/plain;charset=UTF-8")
    origin.wire[0].should_not contain("X-CSRF-Token")

    strict = server({"200 OK", "", %({"ok":true})}) { |req| req.includes?("application/json") }
    run(strict, %({"email":"a"}), type: json, headers: "#{COOKIE}X-CSRF-Token: #{TOKEN}\r\n", answer: {"200 OK", "", %({"ok":true})}).should be_empty
  end

  it "leaves out a token in JSON, a multipart part and the query" do
    origin = server { true }
    run(origin, %({"_token":"#{TOKEN}","email":"a"}), type: "Content-Type: application/json\r\n").size.should eq(1)
    origin.wire[0].partition("\r\n\r\n")[2].should eq(%({"email":"a"}))

    origin = server { true }
    parts = "--b\r\nContent-Disposition: form-data; name=\"authenticity_token\"\r\n\r\n#{TOKEN}\r\n--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b--\r\n"
    run(origin, parts, type: "Content-Type: multipart/form-data; boundary=b\r\n").size.should eq(1)
    origin.wire[0].should end_with("\r\n\r\n--b\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--b--\r\n")
    origin.wire[0].should contain("Content-Type: multipart/form-data; boundary=b")

    origin = server { true }
    run(origin, "a=1", target: "/settings?x=1&csrf=#{TOKEN}&y").size.should eq(1)
    origin.wire[0].should start_with("POST /settings?x=1&y HTTP/1.1")
  end

  it "sends another token of the same alphabet, whatever the token" do
    {"Zq8Rt2Lm5Xv3Kp3W", "7f3e2b1c8d", "ffffffff", "ABCDEFFF", "99999999", "zzzzZZZZ", "abcdefgh", "a-b_c.d/e+f=="}.each do |token|
      other = A::CsrfTokenUnchecked.another(token)
      other.size.should eq(token.size)
      token.each_char.zip(other.each_char).each { |a, b| (a == b).should eq(!a.ascii_alphanumeric?), "#{token} #{other}" }
      other.should match(/\A[0-9a-f]+\z/i) if token.matches?(/\A[0-9a-f]+\z/i)
    end
  end

  # The server compares the token and says so in the captured status.
  it "tells a refusal by a number, a redirect or a cookie" do
    json = "Content-Type: application/json\r\n"
    [
      { {"200 OK", json, %({"code":0,"data":null})}, {"200 OK", json, %({"code":403,"data":null})} },
      { {"200 OK", json, %({"errcode":0,"result":{}})}, {"200 OK", json, %({"errcode":40014,"result":{}})} },
      { {"200 OK", json, %({"code":"00000"})}, {"200 OK", json, %({"code":"A0340"})} },
      { {"200 OK", json, %({"rows":[{"updated":1}]})}, {"200 OK", json, %({"rows":[{"updated":0}]})} },
      { {"200 OK", "", "1"}, {"200 OK", "", "0"} },
      { {"200 OK", "", "2000"}, {"200 OK", "", "4003"} },
      { {"200 OK", json, %({"message":"Updated 1 rows"})}, {"200 OK", json, %({"message":"Updated 0 rows"})} },
      { {"200 OK", json, %({"code":"BIZ-00000-UPDATED"})}, {"200 OK", json, %({"code":"BIZ-40301-INVALID"})} },
      { {"200 OK", json, ")]}',\n{\"code\":0}"}, {"200 OK", json, ")]}',\n{\"code\":403}"} },
      { {"200 OK", json, %(for (;;);{"error":0})}, {"200 OK", json, %(for (;;);{"error":135})} },
      { {"200 OK", json, %({"id":4211})}, {"200 OK", json, %({"id":0})} },
      { {"200 OK", json, %({"errorId":0,"csrf_ok":1})}, {"200 OK", json, %({"errorId":3,"csrf_ok":0})} },
      { {"200 OK", "HX-Trigger: saved\r\n", ""}, {"200 OK", "HX-Trigger: refused\r\n", ""} },
      { {"302 Found", "Location: /result?resultCode=0000\r\n", ""}, {"302 Found", "Location: /result?resultCode=9001\r\n", ""} },
      { {"302 Found", "Location: /s\r\nSet-Cookie: flash=Saved\r\n", ""}, {"302 Found", "Location: /s\r\n", ""} },
      { {"302 Found", "Location: /s\r\nSet-Cookie: msg=saved\r\n", ""}, {"302 Found", "Location: /s\r\nSet-Cookie: msg=csrf\r\n", ""} },
      { {"200 OK", "", "<p>1 rows updated</p>"}, {"200 OK", "", "<p>0 rows updated</p>"} },
      { {"200 OK", "", "<script>location.href='/profile?msg=1'</script>"}, {"200 OK", "", "<script>location.href='/profile?msg=2'</script>"} },
      { {"302 Found", "Location: /settings?msg=saved\r\n", ""}, {"302 Found", "Location: /settings?msg=error\r\n", ""} },
      { {"302 Found", "Location: /settings?ok=1\r\n", ""}, {"302 Found", "Location: /settings?ok=0\r\n", ""} },
      { {"302 Found", "Location: /settings#saved\r\n", ""}, {"302 Found", "Location: /settings#error\r\n", ""} },
      { {"302 Found", "Location: /s\r\nSet-Cookie: flash=success\r\n", ""}, {"302 Found", "Location: /s\r\nSet-Cookie: flash=error\r\n", ""} },
      { {"302 Found", "Location: /s\r\nSet-Cookie: sid=n3w\r\n", ""}, {"302 Found", "Location: /s\r\nSet-Cookie: sid=; Max-Age=0\r\n", ""} },
      { {"302 Found", "Location: /s\r\nSet-Cookie: sid=n3w\r\n", ""}, {"302 Found", "Location: /s\r\nSet-Cookie: sid=x; Expires=Thu, 01 Jan 1970 00:00:00 GMT\r\n", ""} },
      { {"200 OK", "", "<p>#{"a" * 300_000}</p>Saved"}, {"200 OK", "", "<p>#{"a" * 300_000}</p>Refused"} },
    ].each do |(done, refused)|
      origin = ProbeSimOrigin.new(->(req : String) { !req.includes?("Cookie: sid=") ? LOGIN : sent_token(req) == TOKEN ? done : refused })
      run(origin, answer: done).should be_empty, "#{done[1]}#{done[2][0, 80]}"
    end
  end

  it "takes an answer that differs in an id, a time or a cookie of the edge" do
    json = "Content-Type: application/json\r\n"
    [
      { {"200 OK", json, %({"ok":true,"id":41,"savedAt":17,"next_token":"Zk3mQ8vR1x"})}, {"200 OK", json, %({"ok":true,"id":42,"savedAt":18,"next_token":"p7Tn4WcY9e"})} },
      { {"302 Found", "Location: /posts/57\r\n", ""}, {"302 Found", "Location: /posts/58\r\n", ""} },
      { {"302 Found", "Location: /post?id=57\r\n", ""}, {"302 Found", "Location: /post?id=58\r\n", ""} },
      { {"200 OK", json, %({"trace":"4c1f2a80-b6f1-41f1-9a3b-0242ac120002"})}, {"200 OK", json, %({"trace":"5d1f2a80-b6f1-41f1-9a3b-0242ac120003"})} },
      { {"302 Found", "Location: /orders/10421\r\n", ""}, {"302 Found", "Location: /orders/10422\r\n", ""} },
      { {"302 Found", "Location: /o?s=4c1f2a80-b6f1-41f1-9a3b-0242ac120002\r\n", ""}, {"302 Found", "Location: /o?s=5d1f2a80-b6f1-41f1-9a3b-0242ac120003\r\n", ""} },
      {DONE, {"302 Found", "Location: /settings\r\nSet-Cookie: __cf_bm=abc; Path=/\r\n", ""}},
      { {"302 Found", "Location: /s\r\nSet-Cookie: sid=n3w\r\n", ""}, {"302 Found", "Location: /s\r\nSet-Cookie: sid=n4w\r\n", ""} },
      { {"200 OK", "", "<p>Saved at 10:31:07 on 2026-12-28</p>"}, {"200 OK", "", "<p>Saved at 10:32:55 on 2026-12-28</p>"} },
    ].each { |(captured, now)| run(server(now) { true }, answer: captured).size.should eq(1), captured.to_s }
  end

  it "asks nothing of a request that failed" do
    [%({"success":false,"message":"taken"}), %({"status":"error"}), %({"errors":[{"field":"email"}]}), %({"ok":0}), "Your session has expired"].each do |body|
      origin = server({"200 OK", "", body}) { true }
      run(origin, answer: {"200 OK", "", body}).should be_empty
      origin.wire.should be_empty, body
    end
    run(server({"200 OK", "", %({"status":0,"error":null})}) { true }, answer: {"200 OK", "", %({"status":0,"error":null})}).size.should eq(1)
  end

  it "leaves a public page that greets its user, and keeps the cookies of the edge in the control" do
    page = ->(who : String) { {"200 OK", "Content-Type: text/html\r\n", "<p>#{who}</p>#{(1..80).map { |i| "<li>#{%w[lamp chair table sofa][i % 4]} number#{i} in stock</li>" }.join}"} }
    run(ProbeSimOrigin.new(->(req : String) { page.call(req.includes?("sid=") ? "Hello Bob" : "Log in") }), answer: page.call("Hello Bob")).should be_empty

    walled = ProbeSimOrigin.new(->(req : String) { req.includes?("cf_clearance=ok") ? DONE : NOPE })
    run(walled, headers: "Cookie: cf_clearance=ok; sid=s3ss10n\r\n").should be_empty
    walled.wire[1].should contain("Cookie: cf_clearance=ok\r\n")
  end

  it "never sends a sign-out" do
    with_store do |store|
      rule = A::CsrfTokenUnchecked.new
      form = "csrf_token=#{TOKEN}"
      [
        flow(store, target: "/log%6fut"), flow(store, target: "/account/log-out"), flow(store, target: "/doLogout"), flow(store, target: "/session/destroy"),
        flow(store, target: "/connect/endsession"), flow(store, target: "/auth/revoke"),
        flow(store, "_method=delete&#{form}", target: "/session"), flow(store, "action=logout&#{form}", target: "/index.php"),
        flow(store, "signout=1&#{form}", target: "/index.php"), flow(store, form, target: "/index.php?do=sign_out"),
      ].each { |detail| rule.plan(detail, UNSAFE).should be_nil, detail.row.target }
      ["/catalog-offers", "/design-office/rooms", "/blog-official/post", "/x?return=/logout"].each { |target| rule.plan(flow(store, target: target), UNSAFE).should_not be_nil, target }
    end
  end

  it "asks nothing where a token that no other site has would stay" do
    with_store do |store|
      rule = A::CsrfTokenUnchecked.new
      json = "Content-Type: application/json\r\n"
      header = "#{COOKIE}X-CSRF-Token: #{TOKEN}\r\n"
      rule.plan(flow(store, "csrf_token=#{TOKEN}&__VIEWSTATE=#{TOKEN}"), UNSAFE).should be_nil
      rule.plan(flow(store, %({"data":{"_token":"#{TOKEN}"}}), type: json, headers: header), UNSAFE).should be_nil
      rule.plan(flow(store, "state=#{TOKEN}&v=1", headers: header), UNSAFE).should be_nil
      rule.plan(flow(store, %({"csrf_token":1234567890}), type: json, headers: header), UNSAFE).should be_nil
      {"payment[token]", "user[token]", "opts[security]", "token"}.each { |name| rule.plan(flow(store, "#{name}=#{TOKEN}&v=1"), UNSAFE).should be_nil, name }
      rule.plan(flow(store, "csrf_token=#{TOKEN}&action=%BC%F6%C1%A4"), UNSAFE).should_not be_nil
      plan = rule.plan(flow(store, "_wpnonce=#{TOKEN}&nonce=#{TOKEN}&v=1"), UNSAFE).should_not be_nil
      String.new(plan.request).should end_with("\r\n\r\nv=1")
      plan = rule.plan(flow(store, "data%5B_Token%5D%5Bkey%5D=#{TOKEN}&securitytoken=#{TOKEN}&v=1"), UNSAFE).should_not be_nil
      String.new(plan.request).should end_with("\r\n\r\nv=1")
    end
  end

  it "asks nothing where there is no token, no session or another credential" do
    with_store do |store|
      rule = A::CsrfTokenUnchecked.new
      flows = [
        flow(store, "email=a"), flow(store, "csrf_token=1&email=a"), flow(store, "nonce=#{TOKEN}"), flow(store, "__VIEWSTATE=#{TOKEN}"),
        flow(store, headers: ""), flow(store, headers: "Cookie: _ga=GA1.2.3\r\n"), flow(store, headers: "Cookie: csrftoken=#{TOKEN}\r\n"),
        flow(store, headers: "#{COOKIE}Authorization: Bearer #{TOKEN}\r\n"), flow(store, method: "PUT"), flow(store, nil, method: "GET", target: "/x?csrf=#{TOKEN}"),
        flow(store, target: "/logout"), flow(store, target: "/users/sign_out"), flow(store, answer: NOPE), flow(store, target: "/graphql"),
        flow(store, %({"a":{"_token":"#{TOKEN}"}}), type: "Content-Type: application/json\r\n"),
      ]
      flows.each { |detail| rule.plan(detail, UNSAFE).should be_nil, String.new(detail.request_head) }
      rule.plan(flow(store)).should be_nil
    end
  end

  it "has one key for a form, whatever its values" do
    with_store do |store|
      rule = A::CsrfTokenUnchecked.new
      key = rule.dedup_key(flow(store, target: "/users/7/email"), UNSAFE).should_not be_nil
      rule.plan(flow(store, target: "/users/7/email"), UNSAFE).not_nil!.dedup_key.should eq(key)
      rule.dedup_key(flow(store, "csrf_token=#{TOKEN.reverse}&email=c", target: "/users/8/email"), UNSAFE).should eq(key)
      rule.dedup_key(flow(store, "csrf_token=#{TOKEN}&name=c", target: "/users/8/email"), UNSAFE).should_not eq(key)
      first, second = {"save_a", "save_b"}.map { |name| rule.dedup_key(flow(store, "csrf_token=#{TOKEN}&action=#{name}", target: "/ajax.php"), UNSAFE) }
      first.should_not eq(second)
    end
  end

  it "leaves a request that no other site can write, or that renews a token" do
    take = server { true }
    {"csrf_token=#{TOKEN}&current_password=hunter2secret&email=a%40b.test", "csrf_token=#{TOKEN}&password=hunter2secret", "csrf_token=#{TOKEN}&pin=4711&amount=5"}.each do |body|
      run(take, body).should be_empty, body
    end
    {"/auth/refresh", "/auth/renew", "/api/token/renew", "/api/refresh-token", "/api/access-token/refresh", "/api/tokens/refresh", "/sessions/renew"}.each { |target| run(take, target: target).should be_empty, target }
    take.wire.should be_empty
    # What is renewed there is no token of a sign-in.
    {"/settings/tokens/refresh", "/sessions/5/renew", "/training-sessions/renew", "/login/history/refresh", "/auth/certs/renew"}.each { |target| run(take, target: target).size.should eq(1), target }
    # A sign-up, a new password with the old one unasked, and a switch called `pin`.
    {"csrf_token=#{TOKEN}&email=a%40b.test&password=hunter2secret", "csrf_token=#{TOKEN}&new_password=hunter2secret", "csrf_token=#{TOKEN}&pin=1&note=7",
    # That of a mail server, of an archive and of a shop.
     "csrf_token=#{TOKEN}&smtp_password=hunter2secret&tls=1", "csrf_token=#{TOKEN}&port=25&password=hunter2secret", "csrf_token=#{TOKEN}&pg_pwd=hunter2secret&shop=1"}.each do |body|
      run(take, body).size.should eq(1), body
    end
  end

  it "leaves a form that another site sent, and not a script of one" do
    take = server { true }
    run(take, headers: "#{COOKIE}Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\n").should be_empty
    take.wire.should be_empty
    run(take, headers: "#{COOKIE}Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\n").size.should eq(1)
    run(take, headers: "#{COOKIE}Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: navigate\r\n").size.should eq(1)
  end
end
