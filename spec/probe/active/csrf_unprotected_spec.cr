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

  # Nothing of what the server needs is left out, whatever it looks like.
  it "keeps an account, an address, a key and a new password that was typed twice" do
    {
      "/transfer"         => "iban=GB29NWBK60161331926819&amount=100",
      "/wallet/withdraw"  => "to=0x52908400098527886E0F7030069857D2E4169EE7&amount=1",
      "/boards/delete"    => "board=V1StGXR8_Z5jdHi6B-myT",
      "/files/delete"     => "key=uploads/2026/ab12cd34/report-7.pdf",
      "/avatar/save"      => "file=1767312000123-123456789.png",
      "/tracking/add"     => "tracking=1Z999AA10123456784",
      "/friends/add"      => "target=5f2b9c8a7d6e4f3a2b1c5f2b9c8a7d6e",
      "/account/password" => "password=secret12&confirm=secret12",
      "/member/password"  => "password=secret12&repassword=secret12",
      "/member/updatePwd" => "userPwd=secret12&userPwdChk=secret12",
      "/share/5/update"   => "password=abc123&expires=7",
      "/address/save"     => "city=Pune&street=MG+Road&pin=411001",
      "/2fa/enable"       => "secret=JBSWY3DPEHPK3PXP4Q5R6S&code=123456",
    }.each do |target, body|
      names = URI::Params.parse(body).map(&.[0])
      hits, _ = run(target: target, type: FORM, body: body) do |req|
        sent = URI::Params.parse(req.partition("\r\n\r\n")[2])
        names.all? { |name| sent[name]?.presence } ? OK : {"422 Unprocessable Content", JSON_TYPE, %({"error":"missing"})}
      end
      {target, hits.map(&.severity)}.should eq({target, [MEDIUM]})
    end
  end

  it "takes names and values that are no UTF-8" do
    run(target: "/a%FF/save", type: FORM, body: "n%FFame=kim&to%E9ken=%FF%FE&x=%C0%CC") { OK }[0].size.should eq(1)
    run(target: "/a\xFF/save", type: FORM, body: "n\xFFame=kim&password\xFF=a\xE9") { OK }[0].size.should eq(1)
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

  it "leaves a request that got the same data again, with nothing of what it sent" do
    form, rows = {type: FORM, body: "region=asia"}, {"200 OK", JSON_TYPE, %({"rows":[{"id":7,"total":30},{"id":8,"total":12}]})}
    run(**form, target: "/api/report", answer: rows) { rows }[0].should be_empty
    # A name that speaks for a change, an answer with what was sent, and one that moved.
    run(**form, target: "/api/report/save", answer: rows) { rows }[0].size.should eq(1)
    told = {"200 OK", JSON_TYPE, %({"id":7,"region":"asia"})}
    run(**form, target: "/api/report", answer: told) { told }[0].size.should eq(1)
    made = {"200 OK", JSON_TYPE, %({"rows":[{"id":7,"total":30},{"id":9,"total":12}]})}
    run(**form, target: "/api/report", answer: rows) { made }[0].size.should eq(1)
    # A page's visitors say nothing about the request.
    counted = {"200 OK", JSON_TYPE, %({"rows":[{"id":7,"total":30},{"id":8,"total":13}]})}
    run(**form, target: "/api/report", answer: rows) { counted }[0].should be_empty
  end

  it "is Low for one that changes something and answers with data, the same each time" do
    cart = %({"items":[{"id":1,"sku":"DESK","qty":2}],"total":4200})
    {
      {"/wp-admin/admin-ajax.php", "action=delete_item&id=5", %({"success":true,"data":{"count":3,"html":"<li>a</li>"}})},
      {"/api/cart", "action=remove&item=12", cart},
      {"/api/coupon/apply", "p=1", cart},
      {"/bbs/insertArticle.do", "t=hi&c=yo", %({"resultCode":"0000","data":{"cnt":1}})},
      {"/member/memberProc.do", "lvl=9", %({"resultCode":"0000","data":{"mbrNm":"kim"}})},
      {"/api/users/5/ban", "x=1", %({"id":5,"name":"lee"})},
      {"/api/messages/mark-read", "ids=5", %({"unread":3})},
      {"/admin/deleteuser.php", "uid=5", %({"rows":[{"n":1}]})},
      {"/admin/user/forbid.html", "uid=5", %({"code":1,"msg":"操作成功","data":"","url":"/admin/user/index.html","wait":3})},
      {"/adm/mbr/mbrProc.do", "mbrNo=5&lvl=9", %({"result":"OK","cnt":1})},
      {"/orders/5/ship", "x=1", %({"icon":"success","title":"Done","text":"Order shipped"})},
      {"/api/users/5", "role=2", %({"id":5,"name":"Kim","role":2})},
      {"/api/orders/5", "state=3", %({"id":5,"data":{"state":3,"sku":"DESK"}})},
      {"/adm/memberDel.do", "no=5", %({"rows":[{"n":1}]})},
      {"/adm/member.do", "mode=D&no=5", %({"rows":[{"n":1}]})},
      {"/api/addresses/12/default", "x=1", %({"addresses":[{"id":12,"default":true}]})},
      {"/api/session/impersonate", "userId=42", %({"user":{"id":42,"name":"Lee"}})},
    }.each do |target, body, answer|
      shown = {"200 OK", JSON_TYPE, answer}
      {target, run(target: target, type: FORM, body: body, answer: shown) { shown }[0].map(&.severity)}.should eq({target, [LOW]})
    end
  end

  it "takes a form with a file in it for a change" do
    shown = {"200 OK", JSON_TYPE, %({"id":7,"photo":"/p/7.png"})}
    form = ->(file : String) { "--x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"#{file}\"\r\nContent-Type: image/png\r\n\r\nABC\r\n--x--\r\n" }
    {"me.png" => [LOW], "" => [] of Gori::Store::Severity}.each do |file, found|
      run(target: "/api/users/me/photo", type: "Content-Type: multipart/form-data; boundary=x\r\n", body: form.call(file), answer: shown) { shown }[0].map(&.severity).should eq(found), file
    end
  end

  it "takes one that counts up what people do for a change" do
    {"/posts/5/thanks" => %({"likeCount":%d}), "/api/gift" => %({"points":%d}), "/api/basket/items" => %({"cartCount":%d})}.each do |target, answer|
      count = 1200
      run(target: target, type: FORM, body: "x=1", answer: {"200 OK", JSON_TYPE, answer % count}) { {"200 OK", JSON_TYPE, answer % (count += 1)} }[0].map(&.severity).should eq([LOW]), target
    end
  end

  # Of a product, a page for editors and a record that a search led to.
  it "is no search where a field is no filter" do
    page = {"200 OK", "Content-Type: text/html\r\n", "<html><body><h1>Shop</h1><p>Saved</p></body></html>"}
    {"name=Lamp&stock=5&keywords=lamp", "slug=about&layout=2&keywords=a,b", "user=5&role=admin&q=kim", "betreff=Hi&nachricht=You&query=a"}.each do |body|
      run(target: "/admin/product.php", type: FORM, body: body, answer: page) { page }[0].size.should eq(1), body
    end
    {"q=lamp&category=5&sort_by=price", "searchKeyword=lamp&searchCnd=1&pageIndex=2"}.each do |body|
      run(target: "/shop/board.php", type: FORM, body: body, answer: page) { page }[0].should be_empty, body
    end
  end

  it "sends the id of a chat along" do
    bodies = [] of String
    run(target: "/api/chat/send", body: %({"session_id":"k3j4h5g6f7d8s9a0q1","message":"hi"})) { |request| bodies << request; {"200 OK", JSON_TYPE, %({"ok":true})} }
    bodies.first.should contain("k3j4h5g6f7d8s9a0q1")
  end

  # The name of a token, and here of the file.
  it "sends the one field of a request along that is about one of many" do
    hash = "hash=da39a3ee5e6b4b0d3255bfef95601890afd80709"
    sent = ->(target : String, body : String) { run(target: target, type: FORM, body: body) { OK }[1].first.includes?(hash) }
    sent.call("/files/delete", hash).should be_true
    sent.call("/account/delete", hash).should be_false
    sent.call("/files/delete", "#{hash}&no=5").should be_false
  end

  it "leaves a read whose numbers move by themselves" do
    {
      {"/api/home/index", %({"lang":"en"}), %({"code":0,"data":{"online":%d,"banners":[{"id":1,"img":"a.png"}]}})},
      {"/api/article/detail", %({"id":7}), %({"id":7,"title":"Hello","views":%d})},
      {"/api/wallet/rate", %({"cur":"KRW"}), %({"cur":"USD","left":%d})},
    }.each do |target, body, answer|
      views = 1200
      run(target: target, body: body, answer: {"200 OK", JSON_TYPE, answer % views}) { {"200 OK", JSON_TYPE, answer % (views += 1)} }[0].should be_empty, target
    end
  end

  # A server that looks at the origin and refuses with the same words but for a number.
  it "leaves a refusal that a number tells from the answer of the capture" do
    go = ->(to : String) { {"302 Found", "Location: #{to}\r\n", ""} }
    say = ->(text : String) { {"200 OK", "Content-Type: text/plain\r\n", text} }
    {
      {go.call("/checkout/step2"), go.call("/checkout/step1")}, {go.call("/booking?execution=e1s2"), go.call("/booking?execution=e1s1")},
      {go.call("/survey?page=3"), go.call("/survey?page=2")}, {go.call("/settings?msg=1"), go.call("/settings?msg=2")},
      {go.call("/settings#11"), go.call("/settings#12")},
      {say.call(%({"resultCd":"M0001"})), say.call(%({"resultCd":"M0002"}))}, {say.call(%({"data":1})), say.call(%({"data":2}))},
      {say.call("result=11"), say.call("result=12")}, {say.call("<r><result>1</result></r>"), say.call("<r><result>2</result></r>")},
      {say.call("Error 1001"), say.call("Error 1002")}, {say.call(%({"remaining":3})), say.call(%({"remaining":2,"error":"x"}))},
    }.each do |taken, refused|
      run(target: "/account/update", type: FORM, body: "nick=kim", answer: taken) { |req| req.includes?("gori") ? refused : taken }[0].should be_empty, refused.to_s
    end
  end

  it "asks about a write that carries the words of a search" do
    page = {"200 OK", "Content-Type: text/html\r\n", "<h1>List</h1><table><tr><td>row</td></tr></table>"}
    {"/bbs/insertArticle.do" => "searchCondition=0&searchKeyword=&nttSj=hi&nttCn=yo", "/articles/5" => "title=Acme&keywords=lamp,desk&body=text",
     "/admin/posts" => "action=delete&ids=5&q=", "/admin/users" => "q=&id=77&state=banned", "/admin/product.php" => "search=&id=77&price=1",
     "/admin/redirects/update" => "search_type=&from=/a&to=/b"}.each do |target, body|
      {target, run(target: target, type: FORM, body: body, answer: page) { page }[0].map(&.severity)}.should eq({target, [LOW]})
    end
  end

  it "reads a flash cookie of any size in linear time" do
    flash = {"302 Found", "Location: /s\r\nSet-Cookie: flash=#{"eyJ" * 20_000}\r\n", ""}
    Time.measure { run(target: "/account/update", type: FORM, body: "nick=kim", answer: flash) { flash } }.should be < 5.seconds
  end

  it "leaves out a value that may be a token by its looks, and keeps the id of a record" do
    hits, sent = run(target: "/wallet/transfer", type: FORM, body: "to=lee&verify=Zq8Rt2Lm5Xv9Kp3W") { OK }
    hits.size.should eq(1)
    sent[0].should end_with("\r\n\r\nto=lee")
    run(target: "/wallet/transfer", type: FORM, body: "to=lee&verify=Zq8Rt2Lm5Xv9Kp3W") { |req| req.includes?("verify=") ? OK : {"403 Forbidden", "", "no"} }[0].should be_empty
    # Joomla has the token for a name.
    run(target: "/wallet/transfer", type: FORM, body: "to=lee&d41d8cd98f00b204e9800998ecf8427e=1") { OK }[1][0].should end_with("\r\n\r\nto=lee")
    {"file_id=Zq8Rt2Lm5Xv9Kp3W", "verify=550e8400-e29b-41d4-a716-446655440000", "verify=pm_1Nq8Rt2Lm5Xv9Kp"}.each do |kept|
      run(target: "/wallet/transfer", type: FORM, body: "to=lee&#{kept}") { OK }[1][0].should end_with("&#{kept}")
    end
  end

  it "asks neither a table nor a search form" do
    sent?(type: FORM, body: "draw=1&start=0&length=10&filter=x").should be_false
    page = {"200 OK", "Content-Type: text/html\r\n", "<h1>Lamps</h1>"}
    sent?(type: FORM, body: "keyword=lamp&kind=3", answer: page).should be_false
    sent?(type: FORM, body: "keyword=&status=3&category=2", answer: page).should be_false
    sent?(type: FORM, body: "keyword=lamp&id=3&status=2", answer: page).should be_false
    sent?(type: FORM, body: "keyword=lamp&kind=3").should be_true
    sent?(type: FORM, body: "keyword=lamp&kind=3", target: "/alerts/save", answer: page).should be_true
  end
end
