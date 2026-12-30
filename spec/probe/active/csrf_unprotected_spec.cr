require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private UNSAFE    = A::Options.new(allow_unsafe: true)
private JSON_TYPE = "Content-Type: application/json\r\n"
private FORM      = "Content-Type: application/x-www-form-urlencoded\r\n"
private LOGIN     = {"401 Unauthorized", JSON_TYPE, %({"error":"login"})}
private OK        = {"200 OK", JSON_TYPE, %({"ok":true})}
private MEDIUM    = Gori::Store::Severity::Medium
private LOW       = Gori::Store::Severity::Low

private def flow(store, target, body, type, headers, answer, method = "POST") : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 #{answer[0]}\r\n#{answer[1]}\r\n", status: answer[0].to_i(strict: false), target: target, method: method,
    body: answer[2], req_body: body, req_headers: "Accept: */*\r\nOrigin: https://acme.test\r\n#{headers}#{type}Content-Length: #{body.bytesize}\r\n")
end

private def run(target = "/api/nickname", body = %({"nickname":"kim"}), type = JSON_TYPE, headers = "Cookie: sid=s3ss10n\r\n", answer = OK, opts = UNSAFE,
                method = "POST", &server : String -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits = [] of Gori::Probe::Detection
  origin = ProbeSimOrigin.new(->(req : String) { req.includes?("sid=s3ss10n") ? server.call(req) : LOGIN })
  with_store { |store| hits = probe_run_only("csrf_unprotected", flow(store, target, body, type, headers, answer, method), origin, opts) }
  {hits, origin.wire}
end

private def sent?(**options) : Bool
  !run(**options) { OK }[1].empty?
end

describe A::CsrfUnprotected do
  it "flags JSON that is taken as text from another site" do
    hits, sent = run { OK }
    hits.map { |hit| {hit.code, hit.severity, hit.evidence} }
      .should eq([{"csrf_unprotected", LOW, "no token, body as text/plain: 200 as captured (check that it changes something)"}])
    sent.size.should eq(2)
    sent[0].should contain("Content-Type: text/plain;charset=UTF-8")
    sent[0].should contain("Origin: https://gori-csrf-probe.example")
    sent[0].should end_with(%({"nickname":"kim"}))
    sent[1].should_not contain("sid=")
  end

  it "flags a form, higher where its name or its answer speaks for a change" do
    form = {type: FORM, body: "to=lee&amount=5"}
    done = {"302 Found", "Location: /done\r\n", ""}
    run(**form, target: "/wallet", answer: done) { done }[0].map { |hit| {hit.severity, hit.evidence} }
      .should eq([{MEDIUM, "no token: 302 as captured (check that it changes something)"}])
    run(**form, target: "/wallet/transfer") { OK }[0].map(&.severity).should eq([MEDIUM])
    run(**form, target: "/api/updateEmail") { OK }[0].map(&.severity).should eq([MEDIUM])
    run(**form, target: "/wallet") { OK }[0].map(&.severity).should eq([LOW])
    page = {"200 OK", "Content-Type: text/html\r\n", "<p>Thanks</p>"}
    run(**form, target: "/wallet/transfer", answer: page) { page }[0].map(&.severity).should eq([LOW])
  end

  it "is Low for a read, and for text whose arrival nothing shows" do
    form, mine = {type: FORM, body: "fields=all"}, {"200 OK", JSON_TYPE, %({"id":7,"email":"kim@shop.test"})}
    run(**form, target: "/api/user/profile", answer: mine) { mine }[0].map(&.severity).should eq([LOW])
    run(**form, target: "/api/user/profile") { OK }[0].map(&.severity).should eq([MEDIUM])
    run(target: "/api/updateNickname") { OK }[0].map(&.severity).should eq([LOW])
    told = {"200 OK", JSON_TYPE, %({"ok":true,"nickname":"kim"})}
    run(target: "/api/updateNickname", answer: told) { told }[0].map(&.severity).should eq([MEDIUM])
  end

  it "asks nothing where a token may go by a name of its own" do
    ["save-account-details-nonce=5f3a9c21be", "formhash=8f1e02ac", "formToken=Zq8Rt2Lm5Xv9Kp3W", "tk=Zq8Rt2Lm5Xv9%2FKp3W%3D"].each do |field|
      sent?(type: FORM, body: "name=kim&#{field}", headers: "Cookie: sid=s3ss10n; tk=Zq8Rt2Lm5Xv9%2FKp3W%3D\r\n").should be_false
    end
    sent?(target: "/cpsess4821903374/mail/addpop").should be_false
    sent?(type: FORM, body: "name=kim&tokens=12").should be_true
  end

  it "tells what sets a limit from what asks for a page" do
    {"/account/transfer-limit" => "limit=5000", "/account/settings" => "limit=5000", "/wp-admin/admin.php?page=my-plugin" => "color=red", "/cms/save" => "page=about"}
      .each { |target, body| sent?(type: FORM, target: target, body: body).should be_true }
    {"/api/orders" => "page=2", "/api/account/orders" => "limit=20", "/api/updates/orders" => "offset=0&limit=20", "/api/items" => "cursor=abc"}
      .each { |target, body| sent?(type: FORM, target: target, body: body).should be_false }
  end

  it "takes data for a read where the name may be a thing" do
    list = {"200 OK", JSON_TYPE, %({"code":0,"data":{"list":[{"id":1}],"total":1}})}
    {"/api/user/followList" => "uid=7", "/api/article/shareCount" => "uid=7", "/api/transfer/history" => "page=1&size=20"}.each do |target, body|
      sent?(type: FORM, target: target, body: body, answer: list).should be_false
      sent?(type: FORM, target: target, body: body).should be_true
    end
    {"/api/deleteList", "/api/update-list"}.each { |target| sent?(target: target, answer: list).should be_true }
  end

  it "is Medium for an answer that only says how it went" do
    [%({"success":true,"redirect":"/account"}), %({"saved":true}), %({"updated":1}), %({"success":true,"data":{"message":"Saved"}}), %({"retCode":0,"retMsg":"ok"}), %({"success":true,"id":7})].each do |said|
      answer = {"200 OK", JSON_TYPE, said}
      run(type: FORM, body: "city=Seoul", target: "/account/settings", answer: answer) { answer }[0].map(&.severity).should eq([MEDIUM])
    end
    [%({"result":{"list":[{"id":1}]}}), %({"balance":100}), %([{"id":1}])].each do |said|
      answer = {"200 OK", JSON_TYPE, said}
      run(type: FORM, body: "city=Seoul", target: "/account/settings", answer: answer) { answer }[0].map(&.severity).should eq([LOW])
    end
    told = {"200 OK", JSON_TYPE, %q({"ok":true,"nickname":"\uae40\ucca0\uc218"})}
    run(target: "/api/updateNickname", body: %({"nickname":"김철수"}), answer: told) { told }[0].map(&.severity).should eq([MEDIUM])
  end

  it "takes no field for a token that another site has as well" do
    cookies = "Cookie: sid=s3ss10n; tz=Europe/Berlin; mail=kim2024@shop4.test; uid=10023456\r\n"
    ["timezone=Europe%2FBerlin", "email=kim2024%40shop4.test", "uid=10023456", "deviceToken=abcdefgh12345678", "platform_key=androidphone"].each do |field|
      sent?(type: FORM, target: "/account/settings", body: "name=kim&#{field}", headers: cookies).should be_true
    end
  end

  it "goes by what a name does first" do
    %w[/api/deleteList /api/addToWishList /api/saveSearch /api/clear-logs /api/check-in].each { |target| sent?(target: target).should be_true }
    %w[/api/getDeletedItems /api/check-email /api/userSearch /api/list-updates].each { |target| sent?(target: target).should be_false }
  end

  it "leaves a server that looks at the origin, the type or a header of the site" do
    refused = {"403 Forbidden", JSON_TYPE, %({"error":"no"})}
    run { |req| req.includes?("Origin: https://gori") ? refused : OK }[0].should be_empty
    run { |req| req.includes?("text/plain") ? refused : OK }[0].should be_empty
    run(headers: "X-Requested-With: XMLHttpRequest\r\nCookie: sid=s3ss10n\r\n") { |req| req.includes?("X-Requested-With") ? OK : refused }[0].should be_empty
  end

  it "leaves what anybody may do" do
    origin = ProbeSimOrigin.new(->(_req : String) { OK })
    with_store do |store|
      detail = flow(store, "/api/nickname", %({"nickname":"kim"}), JSON_TYPE, "Cookie: sid=s3ss10n\r\n", OK)
      probe_run_only("csrf_unprotected", detail, origin, UNSAFE).should be_empty
    end
  end

  it "sends nothing for a request that reads" do
    ["/api/users/search", "/api/getUsers", "/Home/GetUsers", "/api/userSearch", "/api/email/validate", "/api/orders/list", "/log"].each do |target|
      {target, sent?(target: target)}.should eq({target, false})
    end
    sent?(body: %({"name":"kim","page":2})).should be_false
    sent?(type: FORM, body: "action=get_users&id=1", target: "/ajax").should be_false
  end

  it "sends one whose path has such a word beside what it does" do
    ["/cart/check-out", "/lists/7/delete", "/search/saved/remove", "/getting-started", "/blog/posts"].each do |target|
      {target, sent?(target: target)}.should eq({target, true})
    end
  end

  it "leaves the request with a token to csrf_token_unchecked, and those another site cannot send" do
    sent?(body: %({"csrf_token":"Zq8Rt2Lm5Xv9Kp3W","nickname":"kim"})).should be_false
    sent?(headers: "X-CSRF-Token: Zq8Rt2Lm5Xv9Kp3W\r\nCookie: sid=s3ss10n\r\n").should be_false
    sent?(headers: "Authorization: Bearer abc\r\nCookie: sid=s3ss10n\r\n").should be_false
    sent?(headers: "").should be_false
    sent?(method: "PUT").should be_false
    sent?(target: "/logout").should be_false
    sent?(opts: A::Options::DEFAULT).should be_false
  end
end
