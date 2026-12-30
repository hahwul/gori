require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private JSON_TYPE = "Content-Type: application/json\r\n"
private PAGE      = "Content-Type: text/html; charset=utf-8\r\n"
private SCRIPT    = "Accept: application/json\r\nX-Requested-With: XMLHttpRequest\r\nCookie: sid=s3ss10n\r\n"

private def run(target = "/api/search?q=lamp", headers = SCRIPT, type = "application/json", req_body : String? = nil, &server : String, String -> {String, String, String}) : {Array(Gori::Probe::Detection), Array(String)}
  hits = [] of Gori::Probe::Detection
  origin = ProbeSimOrigin.new(->(req : String) do
    server.call(req, URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["q"]? || "")
  end)
  with_store do |store|
    detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", target: target, content_type: type,
      body: %({"q":"lamp"}), req_headers: headers, req_body: req_body)
    hits = probe_run_only("reflected_navigation", detail, origin)
  end
  {hits, origin.wire}
end

private def json?(req : String) : Bool
  req.includes?("Accept: application/json")
end

describe Gori::Probe::Active::ReflectedNavigation do
  it "flags an API that sends a browser its JSON as a page" do
    hits, sent = run { |req, q| {"200 OK", json?(req) ? JSON_TYPE : PAGE, {q: q}.to_json} }
    hits.map { |hit| {hit.code, hit.severity, hit.evidence} }
      .should eq([{"reflected_navigation", Gori::Store::Severity::Medium, "q (query, '<> survived)"}])
    sent.size.should eq(1)
    sent[0].should contain("Accept: text/html,")
    sent[0].should contain("Sec-Fetch-Mode: navigate")
    sent[0].should contain("Cookie: sid=s3ss10n")
    sent[0].should_not contain("X-Requested-With")
  end

  it "flags a browsable API that prints the value unencoded, and leaves one that encodes it" do
    run { |_, q| {"400 Bad Request", PAGE, "<pre>#{q} is no valid choice</pre>"} }[0].size.should eq(1)
    run { |_, q| {"200 OK", PAGE, "<pre>#{HTML.escape({q: q}.to_json)}</pre>"} }[0].should be_empty
  end

  it "leaves an API that answers everybody with JSON" do
    hits, sent = run { |_, q| {"200 OK", JSON_TYPE, {q: q}.to_json} }
    hits.should be_empty
    sent.size.should eq(1)
  end

  it "leaves a page that a browser saves" do
    run { |_, q| {"200 OK", PAGE + "Content-Disposition: attachment; filename=a.html\r\n", "<p>#{q}</p>"} }[0].should be_empty
  end

  it "sends no body along, and asks nothing about a parameter in it" do
    body = %({"q":"lamp"})
    typed = "#{SCRIPT}Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n"
    _, sent = run(headers: typed, req_body: body) { |_, _| {"200 OK", PAGE, ""} }
    sent.size.should be >= 1
    sent.each(&.should(end_with("\r\n\r\n")))
    run("/api/search", headers: typed, req_body: body) { |_, _| {"200 OK", PAGE, ""} }[1].should be_empty
  end

  it "leaves a page that does not print the value" do
    run { |_, _| {"200 OK", PAGE, "<html><div id=root></div></html>"} }[0].should be_empty
  end

  it "asks nothing where a link cannot get the answer, or got it already" do
    echo = ->(_req : String, q : String) { {"200 OK", PAGE, q} }
    run(headers: "Authorization: Bearer abc.def\r\n", &echo)[1].should be_empty
    run(headers: "Accept: text/html,*/*\r\n", &echo)[1].should be_empty
    run(type: "text/html", &echo)[1].should be_empty
    run("/api/search", &echo)[1].should be_empty
  end
end
