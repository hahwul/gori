require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private UNSAFE    = A::Options.new(allow_unsafe: true)
private FORM      = "Content-Type: application/x-www-form-urlencoded\r\n"
private JSON_TYPE = "Content-Type: application/json\r\n"
private DONE      = {"302 Found", "Location: /settings?saved\r\n", ""}
private SHOW      = {"200 OK", "Content-Type: text/html\r\n", "<form><input name=email></form>"}
private LOGIN     = {"302 Found", "Location: /login\r\n", ""}
private TOKEN     = "Zq8Rt2Lm5Xv9Kp3W"
private MEDIUM    = Gori::Store::Severity::Medium

private def run(body = "email=a%40b.test&news=1", type = FORM, target = "/settings", answer = DONE, headers = "X-Requested-With: XMLHttpRequest\r\n",
                opts = UNSAFE, &server : String, URI::Params -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits = [] of Gori::Probe::Detection
  origin = ProbeSimOrigin.new(->(req : String) do
    req.includes?("sid=s3ss10n") ? server.call(req, URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])) : LOGIN
  end)
  with_store do |store|
    detail = probe_capture_flow(store, "HTTP/1.1 #{answer[0]}\r\n#{answer[1]}\r\n", status: answer[0].to_i(strict: false), target: target, method: "POST",
      body: answer[2], req_body: body, req_headers: "User-Agent: Mozilla/5.0\r\nCookie: sid=s3ss10n\r\n#{headers}#{type}Content-Length: #{body.bytesize}\r\n")
    hits = probe_run_only("csrf_as_get", detail, origin, opts)
  end
  {hits, origin.wire}
end

describe A::CsrfAsGet do
  it "flags a handler that reads its fields wherever they are" do
    hits, sent = run { |_, query| query["email"]? ? DONE : SHOW }
    hits.map { |hit| {hit.code, hit.severity, hit.evidence} }
      .should eq([{"csrf_as_get", MEDIUM, "GET with the fields in the query: 302 as captured"}])
    sent.map(&.lines.first).should eq(["GET /settings?email=a%40b.test&news=1 HTTP/1.1", "GET /settings HTTP/1.1", "GET /settings?email=a%40b.test&news=1 HTTP/1.1"])
    sent[0].should contain("Sec-Fetch-Site: cross-site")
    {"Content-Type", "Content-Length", "X-Requested-With"}.each { |name| sent[0].should_not contain(name) }
    sent[0].should end_with("\r\n\r\n")
    sent[2].should_not contain("sid=")
  end

  it "leaves the token out, and says so" do
    hits, sent = run("csrf_token=#{TOKEN}&email=a%40b.test", target: "/settings?tab=1") { |_, query| query["email"]? ? DONE : SHOW }
    hits.map(&.evidence).should eq(["GET with the fields in the query and no csrf_token: 302 as captured"])
    sent[0].lines.first.should eq("GET /settings?tab=1&email=a%40b.test HTTP/1.1")
    sent.any?(&.includes?(TOKEN)).should be_false
  end

  it "leaves out a token under a name of its own, and puts no secret in an address" do
    _, sent = run("bio=hi&save-account-details-nonce=5f3a9c21be") { |_, _| DONE }
    sent[0].lines.first.should eq("GET /settings?bio=hi HTTP/1.1")
    ["user=kim&password=hunter2secret", "new_password=hunter2secret", "cardNumber=4111111111111111", "otp=123456"].each do |body|
      run(body) { |_, _| DONE }[1].should be_empty
    end
    ["to=a%40b.test&cc=&subject=hi", "card[title]=hi&card[list_id]=7", "card_id=7", "pin=1", "invitation_token=abcdefgh12345678"].each do |body|
      run(body) { |_, _| DONE }[1].first.lines.first.should eq("GET /settings?#{body} HTTP/1.1")
    end
  end

  it "asks with the values of a flat JSON body" do
    ok = {"200 OK", JSON_TYPE, %({"ok":true})}
    hits, sent = run(%({"email":"a@b.test","age":30}), type: JSON_TYPE, answer: ok) { |_, query| query["email"]? && query["age"]? == "30" ? ok : SHOW }
    hits.size.should eq(1)
    sent[0].lines.first.should eq("GET /settings?email=a%40b.test&age=30 HTTP/1.1")
    run(%({"user":{"email":"a@b.test"}}), type: JSON_TYPE, answer: ok) { ok }[1].should be_empty
  end

  it "leaves a route that has no GET, or another one" do
    hits, sent = run { {"405 Method Not Allowed", "", ""} }
    hits.should be_empty
    sent.size.should eq(1)
    run { SHOW }[0].should be_empty
    run { |_, query| query["csrf_token"]? ? DONE : SHOW }[0].should be_empty
  end

  it "leaves an answer that every GET gets" do
    hits, sent = run { DONE }
    hits.should be_empty
    sent.size.should eq(2)
  end

  it "leaves what anybody may do" do
    origin = ProbeSimOrigin.new(->(req : String) { req.lines.first.includes?("email=") ? DONE : SHOW })
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\n#{DONE[1]}\r\n", status: 302, target: "/settings", method: "POST", body: "",
        req_body: "email=a", req_headers: "Cookie: sid=s3ss10n\r\n#{FORM}Content-Length: 7\r\n")
      probe_run_only("csrf_as_get", detail, origin, UNSAFE).should be_empty
      origin.wire.size.should eq(3)
    end
  end

  it "sends nothing for a search, a file, a long body, or without unsafe methods" do
    echo = ->(_req : String, _query : URI::Params) { DONE }
    run("q=lamp", target: "/search", &echo)[1].should be_empty
    run("text=#{"a" * 7000}", &echo)[1].should be_empty
    ["text=a b", "text=a\r\nX-Other: 1", "text=a#b"].each { |body| run(body, &echo)[1].should be_empty }
    run(opts: A::Options::DEFAULT, &echo)[1].should be_empty
    file = "--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nhi\r\n--b\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\nx\r\n--b--\r\n"
    run(file, type: "Content-Type: multipart/form-data; boundary=b\r\n", &echo)[1].should be_empty
  end

  it "leaves a GET that only reads, and a value out that may be a token" do
    rows = {"200 OK", JSON_TYPE, %({"rows":[{"id":7,"total":30}]})}
    run("region=asia", target: "/api/report", answer: rows) { |_, query| query["region"]? ? rows : SHOW }[0].should be_empty
    hits, sent = run("email=a%40b.test&verify=#{TOKEN}") { |_, query| query["email"]? ? DONE : SHOW }
    hits.size.should eq(1)
    sent[0].lines.first.should eq("GET /settings?email=a%40b.test HTTP/1.1")
  end
end
