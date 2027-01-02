require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private PAGE = "Content-Type: text/html\r\n"

private def flow(store, target = "/users/17", *, status = 200, method = "GET", type = "text/html") : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\n\r\n", target: target, status: status, method: method,
    content_type: type, body: "<p>Kim</p>")
end

private def run(target = "/users/17", **options, &page : String -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits, origin = [] of Gori::Probe::Detection, ProbeSimOrigin.new(page)
  with_store { |store| hits = probe_run_only("reflected_path", flow(store, target, **options), origin) }
  {hits, origin.wire.map(&.lines.first)}
end

private def path(req : String) : String
  req.lines.first.split(' ')[1]
end

describe Gori::Probe::Active::ReflectedPath do
  it "flags a not-found page that prints the decoded path" do
    hits, sent = run { |req| {"404 Not Found", PAGE, "<h1>No page #{URI.decode(path(req))}</h1>"} }
    hits.map { |hit| {hit.code, hit.severity, hit.evidence} }
      .should eq([{"reflected_param", Gori::Store::Severity::Medium, "17 (path, \"'<> survived)"}])
    sent.size.should eq(1)
    sent[0].should match(/\AGET \/users\/gq[0-9a-f]{8}%22%27%3C%3E HTTP\/1\.1\z/)
  end

  it "leaves one that prints it as it came, escaped or as JSON" do
    run { |req| {"404 Not Found", PAGE, "<h1>No page #{path(req)}</h1>"} }[0].should be_empty
    run { |req| {"404 Not Found", PAGE, "<h1>No page #{HTML.escape(URI.decode(path(req)))}</h1>"} }[0].should be_empty
    run { |req| {"404 Not Found", "Content-Type: application/json\r\n", {path: URI.decode(path(req))}.to_json} }[0].should be_empty
    run { |req| {"302 Found", "#{PAGE}Location: /login?next=#{path(req)}\r\n", ""} }[0].should be_empty
  end

  # `json_encode`, whose `<\/script>` ends no script.
  it "asks for an end tag behind each id that a script prints" do
    script = ->(req : String, slash : String) {
      user, order = path(req).split('/').values_at(2, 4).map { |segment| URI.decode_www_form(segment).to_json.gsub("/", slash) }
      {"404 Not Found", PAGE, user == %("17") ? "<script>var order = #{order}</script>" : "<script>var user = #{user}</script>"}
    }
    hits, sent = run("/users/17/orders/42") { |req| script.call(req, "\\/") }
    hits.should be_empty
    sent.size.should eq(4)
    run("/users/17/orders/42") { |req| script.call(req, "/") }[0].map(&.severity).should eq([Gori::Store::Severity::Medium])
  end

  it "asks about each of the last two ids by itself" do
    hits, sent = run("/users/17/orders/42") do |req|
      user = path(req).split('/')[2]
      user == "17" ? {"404 Not Found", PAGE, "No order"} : {"404 Not Found", PAGE, "No user #{URI.decode(user)}"}
    end
    hits.map { |hit| {hit.evidence, hit.leg} }.should eq([{"17 (path, \"'<> survived)", 1}])
    sent.map(&.gsub(/gq[0-9a-f]{8}%22%27%3C%3E/, "X")).should eq(["GET /users/17/orders/X HTTP/1.1", "GET /users/X/orders/42 HTTP/1.1"])
  end

  it "asks nothing without an id, for a file or about another method" do
    echo = ->(req : String) { {"200 OK", PAGE, URI.decode(path(req))} }
    run("/users/me", &echo).should eq({[] of Gori::Probe::Detection, [] of String})
    run("/avatars/17.png", &echo)[1].should be_empty
    run("/users/17", method: "HEAD", &echo)[1].should be_empty
    run("/users/17", status: 404, &echo)[1].should be_empty
  end
end
