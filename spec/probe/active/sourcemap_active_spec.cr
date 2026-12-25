require "compress/gzip"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "sourcemap_active"

private MAP     = %({"version":3,"file":"app.js","sources":["webpack:///src/app.ts"],"names":[],"mappings":"AAAA,SAAS"})
private MAP_SRC = %({"version":3,"sources":["src/a.ts"],"sourcesContent":["export const k = 1"],"mappings":"AAAA"})
private JSON_CT = "Content-Type: application/json\r\n"
private SPA     = "<!doctype html><html><body><div id=root></div><script src=/static/js/app.js></script></body></html>"

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

# Serves `body` with `status` for every request, so a refusal can only come from the rule.
private def serving(status : String, body : String, headers = JSON_CT)
  ProbeSimOrigin.new(->(_req : String) { {status, headers, body} })
end

private def js_flow(store, body : String, *, target = "/static/js/app.js", resp_headers = "",
                    method = "GET", status = 200, ct = "application/javascript", req_headers = "")
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n#{resp_headers}\r\n",
    target: target, content_type: ct, body: body, method: method, status: status,
    req_headers: "Cookie: sid=abc123\r\n#{req_headers}")
end

private def run(body : String, origin, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store do |store|
    out = probe_run_only(ID, js_flow(store, body, **kw), origin)
  end
  out
end

private def bundle(ref : String?) : String
  code = "!function(){var a=1;console.log(a)}();"
  ref ? "#{code}\n//# sourceMappingURL=#{ref}\n" : code
end

describe A::SourcemapActive do
  describe "fires" do
    it "on a referenced relative map, resolved against the script" do
      origin = serving("200 OK", MAP)
      dets = run(bundle("app.js.map"), origin)
      origin.wire.map { |r| path_of(r) }.should eq(["/static/js/app.js.map"])
      dets.size.should eq(1)
      d = dets.first
      d.code.should eq("sourcemap_active")
      d.severity.should eq(Gori::Store::Severity::Low)
      d.evidence.should eq("/static/js/app.js.map")
      d.url.should eq("https://acme.test/static/js/app.js.map")
    end

    it "on a referenced absolute same-origin map, query dropped" do
      origin = serving("200 OK", MAP)
      run(bundle("https://acme.test/maps/app.js.map?v=3"), origin).size.should eq(1)
      origin.wire.map { |r| path_of(r) }.should eq(["/maps/app.js.map"])
    end

    it "on a SourceMap header reference" do
      origin = serving("200 OK", MAP)
      run(bundle(nil), origin, resp_headers: "SourceMap: /maps/bundle.map\r\n").size.should eq(1)
      origin.wire.map { |r| path_of(r) }.should eq(["/maps/bundle.map"])
    end

    it "on a guessed <script>.map when the script names none" do
      origin = serving("200 OK", MAP)
      run(bundle(nil), origin, target: "/static/js/app.js?v=9").size.should eq(1)
      origin.wire.map { |r| path_of(r) }.should eq(["/static/js/app.js.map"])
    end

    it "on a reference at the end of a gzip-encoded bundle larger than the shared prefix" do
      big = "var a=1;" * 40_000 + "\n//# sourceMappingURL=main.3f2a.js.map\n"
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << big }
      origin = serving("200 OK", MAP)
      run(String.new(io.to_slice), origin, resp_headers: "Content-Encoding: gzip\r\n").size.should eq(1)
      origin.wire.map { |r| path_of(r) }.should eq(["/static/js/main.3f2a.js.map"])
    end

    it "guesses when the comment sits outside the body's tail (a known miss of the reference)" do
      origin = serving("200 OK", MAP)
      run("//# sourceMappingURL=elsewhere.map\n" + "var a=1;" * 2000, origin).size.should eq(1)
      origin.wire.map { |r| path_of(r) }.should eq(["/static/js/app.js.map"])
    end

    it "on a map behind the XSSI guard, noting embedded sources" do
      origin = serving("200 OK", ")]}'\n" + MAP_SRC)
      run(bundle("app.js.map"), origin).map(&.evidence).should eq(["/static/js/app.js.map (sourcesContent)"])
    end

    it "keeps the session and drops the conditional and range headers" do
      origin = serving("200 OK", MAP)
      run(bundle("app.js.map"), origin, req_headers: "If-None-Match: \"abc\"\r\nIf-Modified-Since: x\r\nRange: bytes=0-9\r\n")
      req = origin.wire.first
      req.should start_with("GET /static/js/app.js.map HTTP/1.1\r\n")
      req.should contain("Cookie: sid=abc123")
      req.downcase.should_not contain("if-none-match")
      req.downcase.should_not contain("if-modified-since")
      req.downcase.should_not contain("range:")
    end
  end

  describe "refuses the response" do
    it "an SPA fallback page, a JSON error, a version-2 map and an empty body" do
      run(bundle("app.js.map"), serving("200 OK", SPA, "Content-Type: text/html\r\n")).should be_empty
      run(bundle("app.js.map"), serving("200 OK", %({"error":"not found","status":404}))).should be_empty
      run(bundle("app.js.map"), serving("200 OK", %({"version":2,"sources":["a.js"],"mappings":"AAAA"}))).should be_empty
      run(bundle("app.js.map"), serving("200 OK", %({"version":30,"sources":["a.js"]}))).should be_empty
      run(bundle("app.js.map"), serving("200 OK", "")).should be_empty
    end

    it "map keys that sit only inside an escaped string" do
      body = %({"error":"bad request","detail":"{\\"version\\":3,\\"sources\\":[]}"})
      run(bundle("app.js.map"), serving("200 OK", body)).should be_empty
    end

    it "a version-3 object without the map keys, and map JSON inside an HTML page" do
      run(bundle("app.js.map"), serving("200 OK", %({"version":3,"error":"no such file"}))).should be_empty
      page = %(<html><script>window.__MAP__ = {"version":3,"sources":["a.ts"],"mappings":"AAAA"}</script></html>)
      run(bundle("app.js.map"), serving("200 OK", page, "Content-Type: text/html\r\n")).should be_empty
      run(bundle("app.js.map"), serving("200 OK", %({"version":3,"detail":"{\\"sources\\":[]}"}))).should be_empty
    end

    it "a map body on any status other than 200" do
      {"206 Partial Content", "301 Moved Permanently", "304 Not Modified", "403 Forbidden",
       "404 Not Found", "500 Internal Server Error"}.each do |status|
        run(bundle("app.js.map"), serving(status, MAP)).should be_empty
      end
    end
  end

  it "judges a 64 KiB hostile prefix in linear time" do
    {"{" + %("version"   ) * 5400, "{" + %("version":) + " " * 65_000, "{" + %("sources") * 7000,
     "{" + %("version":3,) + %("x":"\\"sources\\") * 4000}.each do |body|
      elapsed = Time.measure { A::SourcemapActive.map?(body).should be_false }
      elapsed.total_milliseconds.should be < 20.0
    end
  end

  describe "sends nothing for" do
    it "a data: map, which passive already reports" do
      origin = serving("200 OK", MAP)
      run(bundle("data:application/json;base64,eyJ2ZXJzaW9uIjozfQ=="), origin).should be_empty
      origin.wire.should be_empty
    end

    it "a reference to another host, scheme or port" do
      {"https://cdn.other.test/app.js.map", "//cdn.other.test/app.js.map", "http://acme.test/app.js.map",
       "https://acme.test:8443/app.js.map", "ftp://acme.test/app.js.map"}.each do |ref|
        origin = serving("200 OK", MAP)
        run(bundle(ref), origin).should be_empty
        origin.wire.should be_empty
      end
    end

    it "a reference carrying a bare CR, which would frame a second request line" do
      origin = serving("200 OK", MAP)
      run(bundle(nil), origin, resp_headers: "SourceMap: /maps/a\rGET /x.map\r\n").should be_empty
      origin.wire.should be_empty
    end

    it "a non-GET flow, a non-2xx script, a non-JavaScript response, or a directory path" do
      origin = serving("200 OK", MAP)
      run(bundle("app.js.map"), origin, method: "POST").should be_empty
      run(bundle("app.js.map"), origin, status: 404).should be_empty
      run(bundle("app.js.map"), origin, ct: "text/html").should be_empty
      run(bundle("app.js.map"), origin, ct: "application/json; profile=application/javascript").should be_empty
      run(bundle(nil), origin, target: "/static/js/").should be_empty
      origin.wire.should be_empty
    end
  end

  describe "budget" do
    rule = A::SourcemapActive.new

    it "fetches once per script directory, followed or guessed" do
      with_store do |store|
        a = js_flow(store, bundle(nil), target: "/static/js/a.js")
        b = js_flow(store, bundle(nil), target: "/static/js/b.js")
        c = js_flow(store, bundle(nil), target: "/static/css/c.js")
        v1 = js_flow(store, bundle("main.js.map?v=1"), target: "/static/js/main.js")
        d = js_flow(store, bundle("/maps/d.js.map"), target: "/static/lib/d.js")
        rule.dedup_key(a).should eq(rule.dedup_key(b))
        rule.dedup_key(a).should eq(rule.dedup_key(v1))
        rule.dedup_key(a).should_not eq(rule.dedup_key(c))
        seen = Set(String).new
        origin = serving("404 Not Found", "")
        [a, b, c, v1, d].each { |f| probe_run_only(ID, f, origin, seen: seen) }
        origin.wire.map { |r| path_of(r) }.should eq(["/static/js/a.js.map", "/static/css/c.js.map", "/maps/d.js.map"])
      end
    end

    it "leaves the directory unclaimed when a script's reference is unusable" do
      with_store do |store|
        inline = js_flow(store, bundle("data:application/json;base64,eyJ2ZXJzaW9uIjozfQ=="), target: "/static/js/a.js")
        foreign = js_flow(store, bundle("https://cdn.other.test/b.js.map"), target: "/static/js/b.js")
        good = js_flow(store, bundle("c.js.map"), target: "/static/js/c.js")
        rule.dedup_key(inline).should_not be_nil
        rule.plan(inline).should be_nil
        seen = Set(String).new
        origin = serving("200 OK", MAP)
        dets = [inline, foreign, good].flat_map { |f| probe_run_only(ID, f, origin, seen: seen) }
        origin.wire.map { |r| path_of(r) }.should eq(["/static/js/c.js.map"])
        dets.size.should eq(1)
      end
    end

    it "keys a planned fetch exactly as dedup_key does" do
      with_store do |store|
        {bundle("app.js.map"), bundle(nil), bundle("/maps/x.map?v=2")}.each do |body|
          d = js_flow(store, body)
          rule.dedup_key(d).should eq(rule.plan(d).try(&.dedup_key))
        end
      end
    end

    # The key reads the row, never the body: the reference of a 1 MiB gzip bundle sits at its
    # end, and inflating it per JavaScript flow cost about 1.1 MB.
    it "reads no body for the key" do
      big = "var a=1;" * 131_072 + "\n//# sourceMappingURL=main.js.map\n"
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) { |gz| gz << big }
      with_store do |store|
        d = js_flow(store, String.new(io.to_slice), resp_headers: "Content-Encoding: gzip\r\n")
        rule.dedup_key(d)
        before = GC.stats.total_bytes
        5.times { rule.dedup_key(d).should_not be_nil }
        ((GC.stats.total_bytes - before) // 5).should be < 16_384
      end
    end

    it "costs one request" do
      rule.requests_per_flow.should eq(1..1)
    end
  end

  it "reads a Parcel map, whose version comes after everything else" do
    map = %({"mappings":"#{"AAAA,SAASA,GAAG;" * 20}","sources":["src/index.tsx"]) # cut before `version`
    Gori::Probe::Active::SourcemapActive.map?(map).should be_true
    Gori::Probe::Active::SourcemapActive.map?(%({"mappings":"none"})).should be_false
    Gori::Probe::Active::SourcemapActive.map?(%({"mappings":{"properties":{"id":{"type":"long"}}}})).should be_false
  end

  it "leaves the directory's turn to a script of the application" do
    with_store do |store|
      rule = Gori::Probe::Active::SourcemapActive.new
      %w[jquery.min.js jquery-3.7.1.slim.min.js bootstrap.bundle.min.js react-dom.production.min.js vue.global.prod.js].each do |name|
        rule.dedup_key(js_flow(store, "x", target: "/static/js/#{name}?v=2")).should be_nil, name
      end
      %w[app.js jquery.checkout.js vue-app.js reactions.js chart.js].each do |name|
        rule.dedup_key(js_flow(store, "x", target: "/static/js/#{name}")).should_not be_nil, name
      end
    end
  end
end
