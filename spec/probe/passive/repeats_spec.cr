require "../../spec_helper"
require "../../support/probe_harness"

private alias Passive = Gori::Probe::Passive
private alias Repeats = Gori::Probe::Passive::Repeats

private FILL = "/* #{"a script that is long enough to be kept. " * 220}*/"

private SCRIPT = "#{FILL}\ndocument.body.innerHTML = location.hash;\nvar k = \"#{PROBE_AWS_KEY_ID}\";"

private REQUEST = {
  "Host" => "app.acme.test", "User-Agent" => "Mozilla/5.0", "Sec-Fetch-Site" => "same-origin",
  "Referer" => "https://app.acme.test/one", "Cookie" => "sid=k7Qx2Rv9TzLm4Wp8; _ga=GA1.1.5.7",
}
private RESPONSE = {"Content-Type" => "text/javascript", "Date" => "Tue, 29 Dec 2026 10:00:00 GMT", "Age" => "10"}

private def flow(id : Int64, body = SCRIPT, *, req = {} of String => String, resp = {} of String => String,
                 target = "/app.js", method = "GET", status = 200) : Gori::Store::FlowDetail
  request = "#{method} #{target} HTTP/1.1\r\n#{REQUEST.merge(req).join { |k, v| "#{k}: #{v}\r\n" }}\r\n"
  headers = RESPONSE.merge(resp)
  response = "HTTP/1.1 #{status} OK\r\n#{headers.join { |k, v| "#{k}: #{v}\r\n" }}\r\n"
  row = Gori::Store::FlowRow.new(id, 0_i64, "https", method, "app.acme.test", 443, target, status, body.bytesize.to_i64,
    Gori::Store::FlowState::Complete, content_type: headers["Content-Type"])
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", request.to_slice, nil, response.to_slice, body.to_slice)
end

private def key(detail : Gori::Store::FlowDetail, disabled = Passive::NO_DISABLED) : Repeats::Key?
  Repeats.key(Passive::Context.new(detail), disabled)
end

private def kept?(detail : Gori::Store::FlowDetail) : Bool
  !key(detail).try { |k| Repeats.find(k, Passive::Context.new(detail)) }.nil?
end

describe Gori::Probe::Passive::Repeats do
  it "reports a script that comes again as it did the first time, for the new flow" do
    first = Passive.analyze(flow(1_i64))
    again = flow(2_i64, req: {"Referer" => "https://app.acme.test/two", "Cookie" => "sid=k7Qx2Rv9TzLm4Wp8; _ga=GA1.1.5.9"},
      resp: {"Date" => "Tue, 29 Dec 2026 10:05:00 GMT", "Age" => "310"})
    kept?(again).should be_true
    second = Passive.analyze(again)
    first.map(&.code).should contain("dom_xss")
    first.map(&.code).should contain("secret_in_body")
    second.map(&.copy_with(flow_id: nil)).should eq(first.map(&.copy_with(flow_id: nil)))
    second.map(&.flow_id).uniq!.should eq([2_i64])
  end

  it "takes an exchange for another one when anything a rule reads is different" do
    known = key(flow(1_i64))
    known.should_not be_nil
    {
      flow(2_i64, "#{SCRIPT} "),
      flow(2_i64, target: "/app.js?v=2"),
      flow(2_i64, status: 404),
      flow(2_i64, req: {"Cookie" => "sid=other"}),
      flow(2_i64, req: {"Authorization" => "Bearer x"}),
      flow(2_i64, req: {"Sec-Fetch-Site" => "cross-site"}),
      flow(2_i64, req: {"Origin" => "https://www.acme.test"}),
      flow(2_i64, resp: {"Content-Type" => "text/html"}),
      flow(2_i64, resp: {"Server" => "nginx/1.18.0"}),
      flow(2_i64, resp: {"X-Powered-By" => "Express"}),
    }.each { |other| key(other).should_not eq(known) }
    key(flow(1_i64), Set{"dom_xss"}).should_not eq(known)
    key(flow(2_i64, req: {"Sec-CH-UA" => "x", "Priority" => "u=1"}, resp: {"X-Request-Id" => "7"})).should eq(known)
  end

  it "tells whose page asked where a rule wants to know it" do
    asked = ->(from : String, more : Hash(String, String)) { key(flow(1_i64, req: {"Referer" => from}.merge(more))) }
    none = {} of String => String
    asked.call("https://a.test/x", none).should eq(asked.call("https://a.test/y?z", none))
    asked.call("https://a.test/x", none).should_not eq(asked.call("https://b.test/x", none))
    origin = {"Origin" => "https://a.test"}
    asked.call("https://a.test/x", origin).should eq(asked.call("https://a.test/y?z", origin))
    asked.call("https://a.test/x", origin).should_not eq(asked.call("https://b.test/x", origin))
  end

  it "keeps nothing of a small body, an image, a POST or a socket" do
    key(flow(1_i64, "alert(1)")).should be_nil
    key(flow(1_i64, resp: {"Content-Type" => "image/png"})).should be_nil
    key(flow(1_i64, method: "POST")).should be_nil
  end

  it "scans again what depends on the time or on what was sent before" do
    dated = flow(1_i64, "#{SCRIPT}//dated", resp: {"Set-Cookie" => "sid=k7Qx2Rv9TzLm4Wp8; Expires=Wed, 30 Dec 2026 10:00:00 GMT"})
    Passive.analyze(dated)
    kept?(dated).should be_false
  end

  it "remembers a bounded number of them, and each as it was" do
    ctx = Passive::Context.new(flow(9_i64))
    found = ->(i : Int32) do
      [{3, Gori::Probe::Detection.new("code_#{i}", "client", ctx.host, ctx.url, "Title é #{i}", Gori::Store::Severity::High, nil, 9_i64)},
       {200, Gori::Probe::Detection.new("b", "tech", "other.test", "https://other.test/", "", Gori::Store::Severity::Info, "seen #{i}", 9_i64)}]
    end
    keys = (0..Repeats::KEPT).map { |i| Repeats::Key.new(i.to_u64, 7_u64, 1) }
    keys.each_with_index { |k, i| Repeats.keep(k, found.call(i), ctx) }
    Repeats.find(keys.first, ctx).should be_nil
    Repeats.find(keys[1], ctx).should eq(found.call(1))
    Repeats.keep(Repeats::Key.new(0_u64, 8_u64, 1), found.call(0), ctx) # pushes out the one not asked for longest
    Repeats.find(keys[1], ctx).should eq(found.call(1))
    Repeats.find(keys[2], ctx).should be_nil
    keys[3..].each_with_index { |k, i| Repeats.find(k, ctx).should eq(found.call(i + 3)) }
  end

  it "does not keep more findings than have room" do
    ctx = Passive::Context.new(flow(9_i64))
    long = Gori::Probe::Detection.new("c", "client", ctx.host, ctx.url, "t" * Repeats::SLOT, Gori::Store::Severity::Low, nil, 9_i64)
    key = Repeats::Key.new(1_u64, 9_u64, 1)
    Repeats.keep(key, [{1, long}], ctx)
    Repeats.find(key, ctx).should be_nil
    Repeats.keep(key, Repeats::Findings.new, ctx)
    Repeats.find(key, ctx).should eq(Repeats::Findings.new)
  end

  # A rule that reads a header which `Repeats` does not compare has to be run each time.
  it "runs a rule each time when it reads a header that the key leaves out" do
    reads = Repeats::VOLATILE.reject(&.in?("accept", "referer")).map { |name| /"#{Regex.escape(name)}"/i }
    sources = glob_files(__DIR__, "..", "..", "..", "src", "gori", "probe", "passive", "*.cr").map { |file| File.read(file) }
    checked = 0
    Passive::RULES.each do |rule|
      name = rule.class.name.split("::").last
      text = sources.find(&.matches?(/class #{name} < Rule\b/))
      text.should_not be_nil
      source = text.not_nil!.lines.select(&.matches?(/headers|get\?|get_all|has\?/)).join('\n')
      checked += 1
      next if rule.each_time?
      reads.each { |re| fail "#{name} reads #{re.source}, which Repeats leaves out" if re.matches?(source) }
    end
    checked.should eq(Passive::RULES.size)
  end

  it "reads a token or an object again wherever it stands" do
    unsigned = [%({"alg":"none"}), %({"sub":"42","role":"admin","exp":1893456000})].join('.') { |part| Base64.urlsafe_encode(part, padding: false) } + "."
    {"Cookie" => "_ga=GA1.1.5.7; theme=#{unsigned}", "Referer" => "https://app.acme.test/?t=#{unsigned}"}.each do |name, value|
      Passive.analyze(flow(1_i64))
      Passive.analyze(flow(2_i64, req: {name => value})).map(&.code).should contain("jwt_alg_none"), name
      Passive.analyze(flow(3_i64)).map(&.code).should_not contain("jwt_alg_none"), name
    end
    Passive.analyze(flow(4_i64, req: {"Cookie" => "lang=O:4:\"User\":1:{s:2:\"id\";i:7;}"})).map(&.code).should contain("serialized_object")
  end

  it "tells a cookie apart that holds the state of a user, whatever its name" do
    of = ->(cookie : String) { key(flow(1_i64, req: {"Cookie" => "_ga=#{cookie}"})) }
    of.call(%({"id":7,"role":"member"})).should_not eq(of.call(%({"id":7,"role":"admin"})))
    of.call("%7B%22role%22%3A%22member%22%7D").should_not eq(of.call("%7B%22role%22%3A%22admin%22%7D"))
  end

  it "keeps nothing of a request that a rule changed, and tells an edited one from an edited answer" do
    changed = flow(1_i64)
    changed.client_request = {changed.request_head, nil}
    key(changed).should be_nil
    edited = ->(request : Bool) do
      detail = flow(1_i64)
      row = detail.row
      Gori::Store::FlowDetail.new(
        Gori::Store::FlowRow.new(row.id, row.created_at, row.scheme, row.method, row.host, row.port, row.target, row.status, row.size,
          row.state, content_type: row.content_type, intercept_edited_request: request, intercept_edited_response: true),
        "HTTP/1.1", detail.request_head, nil, detail.response_head, detail.response_body)
    end
    key(edited.call(true)).should_not eq(key(edited.call(false)))
  end

  it "keeps a script that a signed-in user loads, and no page of theirs" do
    token = [%({"alg":"HS256"}), %({"sub":"42","exp":1893456000}), "k7Qx2Rv9TzLm4Wp8k7Qx2Rv9TzLm4Wp8"].join('.') { |part| Base64.urlsafe_encode(part, padding: false) }
    script = flow(1_i64, "#{SCRIPT}//in", req: {"Cookie" => "auth=#{token}"})
    Passive.analyze(script)
    kept?(script).should be_true
    page = flow(2_i64, "<html>#{FILL}</html>", req: {"Cookie" => "auth=#{token}"}, resp: {"Content-Type" => "text/html"}, target: "/account")
    Passive.analyze(page)
    kept?(page).should be_false
  end

  it "keeps nothing of an answer that tells when a signature runs out" do
    sas = "https://acme.blob.core.windows.net/?sv=2024-11-04&ss=b&srt=sco&sp=rwdlac&se=2049-12-31T00:00:00Z&sig=k7Qx2Rv9TzLm4Wp8k7Qx2Rv9TzLm4Wp8k7Qx2Rv9Tz0%3D"
    signed = flow(1_i64, "#{FILL}\nvar u=\"#{sas}\";")
    Passive.analyze(signed).map(&.code).should contain("azure_sas_overbroad")
    kept?(signed).should be_false
  end

  it "tells a tracker's cookie apart that holds what the URL holds" do
    id = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    of = ->(cookie : String) { key(flow(1_i64, target: "/app.js?session_id=#{id}", req: {"Cookie" => "sid=k7Qx2Rv9TzLm4Wp8; _ga=#{cookie}"})) }
    of.call("GA1.1.5.7").should eq(of.call("GA1.1.5.9"))
    of.call(id).should_not eq(of.call("GA1.1.5.7"))
    of.call("rum=1&id=#{id}").should_not eq(of.call("GA1.1.5.7"))
  end

  it "reads a cookie again that Express signed, whatever its name, and no address in a Referer" do
    known = key(flow(1_i64, req: {"Cookie" => "sid=1"}))
    {"theme", "lang", "fpid"}.each do |name|
      key(flow(2_i64, req: {"Cookie" => "sid=1; #{name}=dark"})).should eq(known)
      {"s%3Adark.abc", "s%3adark.abc", %("s%3Adark.abc")}.each { |value| key(flow(2_i64, req: {"Cookie" => "sid=1; #{name}=#{value}"})).should_not eq(known), value }
    end
    page = ->(id : Int64, url : String) { key(flow(id, req: {"Referer" => "https://app.acme.test/go?to=https%3A%2F%2Facme.test%2F#{url}"})) }
    page.call(1_i64, "a").should eq(page.call(2_i64, "b"))
  end
end
