require "compress/gzip"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "api_docs_active"

private OPENAPI = %({"openapi":"3.0.1","info":{"title":"Shop","version":"1"},"paths":{"/orders":{"get":{}}}})
private SWAGGER = %({"swagger":"2.0","info":{"title":"Shop"},"paths":{"/orders":{}}})
private INDEX   = "<!doctype html><html><body><div id=app>Acme shop loading</div></body></html>"
private JSON_CT = "Content-Type: application/json\r\n"

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

private def gzip(s : String) : String
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io) { |gz| gz << s }
  String.new(io.to_slice)
end

# Serves `hits` by path and a plain 404 for everything else.
private def origin_with(hits : Hash(String, {String, String, String}))
  ProbeSimOrigin.new(->(req : String) {
    hits[path_of(req)]? || {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}
  })
end

private def page_flow(store, method = "GET", target = "/shop", host = "acme.test")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target, host: host,
    req_headers: "Cookie: sid=abc123\r\nAuthorization: Bearer opaque-token\r\nUser-Agent: Mozilla/5.0\r\n")
end

private MISSING = {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}

private def accept_of(req : String) : String
  req.split("\r\n").find(&.downcase.starts_with?("accept:")).try(&.partition(':')[2].strip) || "*/*"
end

# Spring MVC content negotiation for a handler declared `produces = "application/json"`, how
# springdoc maps /v3/api-docs: 406 unless a range in Accept admits it.
private def springdoc
  ProbeSimOrigin.new(->(req : String) {
    if path_of(req) != "/v3/api-docs"
      MISSING
    elsif accept_of(req).split(',').map(&.partition(';')[0].strip.downcase).any? { |r| {"*/*", "application/*", "application/json"}.includes?(r) }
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

private def run(store, origin) : Array(Gori::Probe::Detection)
  probe_run_only(ID, page_flow(store), origin)
end

describe A::ApiDocsActive do
  rule = A::ApiDocsActive.new

  describe "fires" do
    it "on an OpenAPI 3 spec, folded into the passive api_docs_exposed row" do
      with_store do |store|
        origin = origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI}})
        dets = run(store, origin)
        dets.size.should eq(1)
        d = dets.first
        d.code.should eq("api_docs_exposed")
        d.evidence.should eq("OpenAPI/Swagger specification")
        d.severity.should eq(Gori::Store::Severity::Low)
        d.url.should eq("https://acme.test/openapi.json")
        origin.wire.size.should eq(9)
        path_of(origin.wire.first).should match(/\A\/gori-[0-9a-f]{16}\.json\z/)
        origin.wire.each do |w|
          w.should start_with("GET ")
          w.should_not contain("Cookie")
          w.should_not contain("Authorization")
        end
      end
    end

    it "on a Swagger 2 spec served with a charset parameter" do
      with_store do |store|
        dets = run(store, origin_with({"/swagger.json" => {"200 OK", "Content-Type: application/json; charset=utf-8\r\n", SWAGGER}}))
        dets.map(&.url).should eq(["https://acme.test/swagger.json"])
      end
    end

    it "on a vendor JSON type and on a spec labelled text/plain" do
      with_store do |store|
        dets = run(store, origin_with({
          "/v3/api-docs"  => {"200 OK", "Content-Type: application/vnd.oai.openapi+json;version=3.0\r\n", OPENAPI},
          "/openapi.json" => {"200 OK", "Content-Type: text/plain\r\n", OPENAPI},
        }))
        dets.map(&.url).sort!.should eq(["https://acme.test/openapi.json", "https://acme.test/v3/api-docs"])
      end
    end

    it "on a springfox Swagger 2 spec at /v2/api-docs" do
      with_store do |store|
        dets = run(store, origin_with({"/v2/api-docs" => {"200 OK", JSON_CT, SWAGGER}}))
        dets.map(&.url).should eq(["https://acme.test/v2/api-docs"])
      end
    end

    it "seeded by a POST-only capture, still as anonymous GETs" do
      with_store do |store|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/graphql",
          req_headers: "Content-Type: application/json\r\nCookie: sid=abc123\r\n", req_body: %({"query":"{ me { id } }"}))
        origin = origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI}})
        probe_run_only(ID, flow, origin).size.should eq(1)
        origin.wire.each do |w|
          w.should start_with("GET ")
          w.should end_with("\r\n\r\n")
          w.should_not contain("Cookie")
          w.should_not contain("Content-Type")
        end
        rule.dedup_key(flow).should eq(rule.dedup_key(page_flow(store)))
      end
    end

    # The origin is asked once, by whichever capture reaches the scan first.
    it "whatever Accept the seeding capture carried (an EventSource stream, a vendor type)" do
      with_store do |store|
        {"*/*", "text/event-stream", "application/vnd.api+json", "application/vnd.acme.v2+json", "text/xml",
         "application/x-protobuf", "text/vnd.turbo-stream.html, text/html, application/xhtml+xml"}.each do |accept|
          origin = springdoc
          probe_run_only(ID, seeded_by(store, accept), origin).size.should eq(1), accept
          origin.wire.each { |w| accept_of(w).should eq("*/*") }
        end
      end
    end

    # A static swagger.json written by `File.WriteAllText(path, json, Encoding.UTF8)` or Windows
    # PowerShell's `Out-File -Encoding utf8` starts with EF BB BF; the passive check reads it too.
    it "on a spec file saved with a UTF-8 byte order mark" do
      with_store do |store|
        bom = "\xEF\xBB\xBF" + OPENAPI
        seen = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          target: "/swagger/v1/swagger.json", content_type: "application/json", body: bom)
        Gori::Probe::Passive.analyze(seen).map(&.code).should contain("api_docs_exposed")
        run(store, origin_with({"/swagger/v1/swagger.json" => {"200 OK", JSON_CT, bom}})).size.should eq(1)
      end
    end

    it "on a gzip-encoded spec" do
      with_store do |store|
        dets = run(store, origin_with({"/swagger/v1/swagger.json" => {"200 OK", "#{JSON_CT}Content-Encoding: gzip\r\n", gzip(OPENAPI)}}))
        dets.map(&.url).should eq(["https://acme.test/swagger/v1/swagger.json"])
      end
    end

    it "on a spec far past BODY_CAP whose sorted keys put components ahead of openapi" do
      with_store do |store|
        schemas = (1..4000).map { |i| %("Model#{i}":{"type":"object","description":"#{"x" * 60}"}) }.join(',')
        big = %({"components":{"schemas":{#{schemas}}},"info":{"title":"Shop"},"openapi":"3.0.3","paths":{"/a":{}}})
        big.bytesize.should be > 300 * 1024
        run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, big}})).size.should eq(1)
      end
    end
  end

  describe "refuses" do
    it "a catch-all single-page app that answers 200 for every path" do
      with_store do |store|
        spa = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/html\r\n", INDEX} })
        run(store, spa).should be_empty
      end
    end

    it "every hit when the random-path control answers with a spec too" do
      with_store do |store|
        everywhere = ProbeSimOrigin.new(->(_req : String) { {"200 OK", JSON_CT, OPENAPI} })
        run(store, everywhere).should be_empty
      end
    end

    it "JSON that only mentions openapi or swagger, or carries the keys with the wrong shape" do
      with_store do |store|
        {
          %({"error":"swagger is disabled","docs":"see the openapi page"}),
          %({"openapi":{"enabled":true},"paths":{}}),
          %({"swagger":"2.0","paths":["/a"]}),
          %({"openapi":"3.0.0","info":{}}),
          %({"openapi":"1.0","paths":{}}),
          %({"data":{"openapi":"3.0.0","paths":{"/a":{}}}}),
          %([{"openapi":"3.0.0","paths":{}}]),
        }.each do |body|
          run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, body}})).should be_empty, body
        end
      end
    end

    it "an HTML page that embeds a spec" do
      with_store do |store|
        page = "<html><script>const spec = #{OPENAPI};</script></html>"
        run(store, origin_with({"/openapi.json" => {"200 OK", "Content-Type: text/html\r\n", page}})).should be_empty
      end
    end

    it "a redirect to a login page and a spec behind a 401" do
      with_store do |store|
        run(store, origin_with({
          "/openapi.json" => {"302 Found", "Location: /login\r\n#{JSON_CT}", OPENAPI},
          "/swagger.json" => {"401 Unauthorized", JSON_CT, SWAGGER},
        })).should be_empty
      end
    end

    it "a 200 whose JSON stops partway" do
      with_store do |store|
        run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI[0, OPENAPI.size - 9]}})).should be_empty
      end
    end

    it "hostile nesting without raising" do
      with_store do |store|
        {"[" * 2_000_000, %({"a":) * 100_000 + "1" + "}" * 100_000, %({"openapi":"3.0.0","paths":#{"[" * 600}#{"]" * 600}})}.each do |body|
          run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, body}})).should be_empty
        end
      end
    end

    # A real spec has a handful of top-level fields; a hostile 7 MiB answer of escaped keys used to
    # cost ~590 MiB of allocation, and the control and all five paths are read.
    it "a top level wider than any spec, without allocating many times the answer's size" do
      with_store do |store|
        body = "{" + (%("\\u0061":1,) * 700_000) + %("b":1})
        origin = ProbeSimOrigin.new(->(req : String) { path_of(req) == "/openapi.json" ? {"200 OK", JSON_CT, body} : MISSING })
        flow = seeded_by(store, "*/*")
        before = GC.stats.total_bytes
        probe_run_only(ID, flow, origin).should be_empty
        allocated = GC.stats.total_bytes - before
        allocated.should be < 16_u64 * body.bytesize, "allocated #{allocated // (1024 * 1024)} MiB for a #{body.bytesize // (1024 * 1024)} MiB answer"
        wide = "{" + (1..65).map { |i| %("x-#{i}":1,) }.join + %("openapi":"3.0.0","paths":{}})
        run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, wide}})).should be_empty
        narrow = "{" + (1..60).map { |i| %("x-#{i}":1,) }.join + %("openapi":"3.0.0","paths":{}})
        run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, narrow}})).size.should eq(1)
      end
    end

    it "a second row for a spec the passive rule already reported" do
      with_store do |store|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n",
          target: "/openapi.json", content_type: "application/json", body: OPENAPI)
        passive = Gori::Probe::Passive.analyze(detail).select(&.code.==("api_docs_exposed"))
        passive.size.should eq(1)
        store.upsert_probe_issues(passive)
        store.upsert_probe_issues(run(store, origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI}})))
        rows = store.probe_issues.select(&.code.==("api_docs_exposed"))
        rows.size.should eq(1)
        rows.first.affected.should eq(["https://acme.test/openapi.json"])
      end
    end

    it "a malformed or obfuscated capture" do
      with_store do |store|
        bad = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a b")
        rule.plan(bad).should be_nil
        rule.dedup_key(bad).should be_nil
        obf = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Transfer-Encoding : chunked\r\n")
        Gori::Proxy::Codec::Http1.obfuscated_header?(obf.request_head).should be_true
        rule.plan(obf).should be_nil
        rule.dedup_key(obf).should be_nil
        String.new(rule.plan(page_flow(store, method: "HEAD")).not_nil!.followups.first).should start_with("GET /openapi.json HTTP/1.1\r\n")
      end
    end
  end

  it "sends nothing after a control that is a spec itself" do
    with_store do |store|
      everywhere = ProbeSimOrigin.new(->(_req : String) { {"200 OK", JSON_CT, OPENAPI} })
      run(store, everywhere).should be_empty
      everywhere.wire.size.should eq(1)
    end
  end

  it "probes each origin once, with a dedup key equal to the plan's" do
    with_store do |store|
      a = page_flow(store, target: "/shop?x=1")
      key = rule.dedup_key(a).not_nil!
      key.should eq("#{ID}|https://acme.test:443")
      key.should eq(rule.plan(a).not_nil!.dedup_key)
      seen = Set(String).new
      probe_run_only(ID, a, origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI}}), seen: seen).size.should eq(1)
      again = origin_with({"/openapi.json" => {"200 OK", JSON_CT, OPENAPI}})
      probe_run_only(ID, page_flow(store, target: "/cart"), again, seen: seen).should be_empty
      again.wire.should be_empty
      rule.dedup_key(page_flow(store, host: "api.acme.test")).should_not eq(key)
      rule.requests_per_flow.should eq(1..9)
    end
  end
end
