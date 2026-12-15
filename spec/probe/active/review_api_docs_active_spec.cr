require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Adversarial review of `api_docs_active` at d8a3d4a30. Every example here FAILS on that
# commit; each name states the realistic server behind it.

private ID      = "api_docs_active"
private OPENAPI = %({"openapi":"3.0.1","info":{"title":"Shop","version":"1"},"paths":{"/orders":{"get":{}}}})
private JSON_CT = "Content-Type: application/json\r\n"
private MISSING = {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

private def accept_of(req : String) : String
  req.split("\r\n").find(&.downcase.starts_with?("accept:")).try(&.partition(':')[2].strip) || "*/*"
end

# Spring MVC content negotiation for a handler declared `produces = "application/json"`, which
# is how springdoc maps /v3/api-docs (springfox /v2/api-docs adds hal+json): 406 unless a range
# in Accept admits it.
private def json_acceptable?(accept : String) : Bool
  accept.split(',').map(&.partition(';')[0].strip.downcase).any? do |range|
    range == "*/*" || range == "application/*" || range == "application/json"
  end
end

private def springdoc
  ProbeSimOrigin.new(->(req : String) {
    if path_of(req) != "/v3/api-docs"
      MISSING
    elsif json_acceptable?(accept_of(req))
      {"200 OK", JSON_CT, OPENAPI}
    else
      {"406 Not Acceptable", "", ""}
    end
  })
end

private def seeded_by(store, accept : String)
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api/orders",
    req_headers: "Accept: #{accept}\r\nUser-Agent: Mozilla/5.0\r\n")
end

describe "review: api_docs_active" do
  describe "robustness" do
    # Bounded by the 8 MiB read ceiling, but one such answer cost about 590 MiB of allocation and
    # 0.6 s on the single scheduler thread when measured; the control and all five paths are
    # parsed, so an origin can serve six.
    it "reads a 7 MiB answer of escaped keys without allocating many times its size" do
      with_store do |store|
        body = "{" + (%("\\u0061":1,) * 700_000) + %("b":1})
        origin = ProbeSimOrigin.new(->(req : String) { path_of(req) == "/openapi.json" ? {"200 OK", JSON_CT, body} : MISSING })
        flow = seeded_by(store, "*/*")
        before = GC.stats.total_bytes
        probe_run_only(ID, flow, origin)
        allocated = GC.stats.total_bytes - before
        allocated.should be < 16_u64 * body.bytesize, "allocated #{allocated // (1024 * 1024)} MiB for a #{body.bytesize // (1024 * 1024)} MiB answer"
      end
    end
  end

  describe "false negatives: the seeding capture's Accept rides on all six requests" do
    # The origin is asked once, by whichever capture reaches the scan first, and the dedup key
    # then closes it for good.
    it "springdoc /v3/api-docs when the origin's first capture is an EventSource stream" do
      with_store do |store|
        probe_run_only(ID, seeded_by(store, "*/*"), springdoc).size.should eq(1) # control
        probe_run_only(ID, seeded_by(store, "text/event-stream"), springdoc).size.should eq(1)
      end
    end

    it "springdoc /v3/api-docs when the origin's first capture asks for a vendor media type" do
      with_store do |store|
        {"application/vnd.api+json", "application/vnd.acme.v2+json", "text/xml", "application/x-protobuf",
         "text/vnd.turbo-stream.html, text/html, application/xhtml+xml"}.each do |accept|
          probe_run_only(ID, seeded_by(store, accept), springdoc).size.should eq(1), accept
        end
      end
    end
  end

  describe "false negatives: a real spec the document check refuses" do
    # A static swagger.json written by `File.WriteAllText(path, json, Encoding.UTF8)` or Windows
    # PowerShell's `Out-File -Encoding utf8` starts with EF BB BF. `fetch().json()` and Swagger
    # UI strip it, so nobody notices; the passive `api_docs_exposed` check reports the same bytes.
    it "a spec file saved with a UTF-8 byte order mark" do
      with_store do |store|
        bom = "\xEF\xBB\xBF" + OPENAPI
        seen = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          target: "/swagger/v1/swagger.json", content_type: "application/json", body: bom)
        Gori::Probe::Passive.analyze(seen).map(&.code).should contain("api_docs_exposed")

        origin = ProbeSimOrigin.new(->(req : String) {
          path_of(req) == "/swagger/v1/swagger.json" ? {"200 OK", JSON_CT, bom} : MISSING
        })
        probe_run_only(ID, seeded_by(store, "*/*"), origin).size.should eq(1)
      end
    end
  end
end
