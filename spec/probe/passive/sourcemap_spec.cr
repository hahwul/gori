require "../../spec_helper"
require "../../support/probe_harness"
require "compress/gzip"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, resp_head : String = "HTTP/1.1 200 OK\r\n\r\n", *,
                         host = "acme.test", target = "/app.js", status = 200,
                         content_type : String? = "application/javascript",
                         body : Bytes? = nil) : Gori::Store::FlowDetail
  head = "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: resp_head.to_slice, body: body,
    reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

private def maps(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select { |d| d.code == "sourcemap_exposed" }
end

private def gzip(s : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(s))
  io.to_slice
end

describe Gori::Probe::Passive::SourceMap do
  it "takes the map itself for proof" do
    low = Gori::Store::Severity::Low
    map = %({"version":3,"file":"app.js","mappings":"AAAA","sources":["webpack:///./src/a.js"]})
    with_store do |store|
      {"/static/app.js.map" => "app.js.map", "/static/app.min.map?v=1" => "app.min.map"}.each do |target, name|
        maps(store, target: target, content_type: "application/json", body: map.to_slice).map { |d| {d.severity, d.evidence} }.should eq([{low, name}])
      end
      maps(store, target: "/app.js.map", content_type: "application/octet-stream", body: ")]}'\n#{map}".to_slice).size.should eq(1)
      # A library's, a stylesheet's, a map of another kind, an error, and the same text under another name.
      ["/js/jquery-3.6.0.min.map", "/js/bootstrap.min.js.map", "/css/app.css.map", "/api/app.json"]
        .each { |target| maps(store, target: target, content_type: "application/json", body: map.to_slice).should be_empty, target }
      maps(store, target: "/css/app.map", content_type: "application/json", body: %({"version":3,"sources":["../a.scss"],"names":[]}).to_slice).should be_empty
      maps(store, target: "/loader.js.map", content_type: "application/json", body: %({"version":3,"sources":[],"names":[],"mappings":""}).to_slice).should be_empty
      # An indexed map, whose own list or first section is empty, and one that opens with the stylesheets.
      list = %("sources":["webpack:///src/App.module.css","webpack:///src/App.tsx"])
      [%({"version":3,"sources":[],"sections":[{"offset":{"line":0,"column":0},"map":{"version":3,#{list}}}]}),
       %({"version":3,"sections":[{"map":{"version":3,"sources":[]}},{"map":{"version":3,#{list}}}]}), %({"version":3,#{list}})].each do |body|
        maps(store, target: "/_next/static/chunks/1a2b.js.map", content_type: "application/json", body: body.to_slice).size.should eq(1), body
      end
      maps(store, target: "/css/app.map", content_type: "application/json", body: %({"version":3,"sources":["a.scss", "b.scss?1f"]}).to_slice).should be_empty
      maps(store, target: "/world.map", content_type: "application/json", body: %({"version":3,"tiles":[]}).to_slice).should be_empty
      maps(store, target: "/app.js.map", resp_head: "HTTP/1.1 404 Not Found\r\n\r\n", content_type: "application/json", status: 404, body: map.to_slice).should be_empty
    end
  end

  # style-loader's and css-loader's run-time code, as a bundler inlines it.
  it "does not read code that builds a source map comment as an embedded map" do
    with_store do |store|
      minified = %q(n+="\n/*# sourceMappingURL=data:application/json;base64,".concat(btoa(x)," */");)
      template = %q(css += `\n/*# sourceMappingURL=data:application/json;base64,${btoa(x)} */`;)
      maps(store, body: minified.to_slice).should be_empty
      maps(store, body: template.to_slice).should be_empty
      # …nor does it hide the bundle's own reference.
      maps(store, body: "#{minified}\n//# sourceMappingURL=main.3f2a.js.map".to_slice).map(&.evidence)
        .should eq(["main.3f2a.js.map"])
      maps(store, body: "x\n//# sourceMappingURL=data:application/json;base64,eyJ2ZXJzaW9uIjozfQ==".to_slice)
        .map(&.evidence).should eq(["inline data: URI"])
    end
  end

  it "flags a sourceMappingURL comment in a JS bundle" do
    with_store do |store|
      dets = maps(store, body: "console.log(1)\n//# sourceMappingURL=app.9f2.js.map\n".to_slice)
      dets.size.should eq(1)
      dets[0].severity.should eq(Gori::Store::Severity::Info)
      dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
      dets[0].evidence.should eq("app.9f2.js.map")
    end
  end

  it "leaves the map of a public library alone" do
    with_store do |store|
      body = "x\n//# sourceMappingURL=a.map\n".to_slice
      ["/js/bootstrap.bundle.min.js", "/js/jquery-3.7.1.min.js?v=2", "/js/purify.min.js", "/js/vue.global.prod.js", "/js/chart.umd.js", "/js/jquery-3.4.1.55e7cbb9ba48.js", "/js/d3.v7.min.js",
       "/js/jquery-3.7.1.min.f9c7afd05729.js", "/js/jquery-3.7.1-#{"0f" * 32}.js"]
        .each { |target| {target, maps(store, target: target, body: body).size}.should eq({target, 0}) }
      ["/js/app.js", "/js/jquery.checkout.js", "/js/reactor.js", "/js/vue-shop.min.js", "/js/chart.js", "/js/vue.8ab412cd.js", "/js/bootstrap.4f2a9c1b.js", "/js/bootstrap.min.8ab412cd.js", "/js/jquery#{".1" * 24}_.js"]
        .each { |target| {target, maps(store, target: target, body: body).size}.should eq({target, 1}) }
    end
  end

  it "leaves the map of a package on the host that publishes it" do
    with_store do |store|
      body = "x\n//# sourceMappingURL=a.map\n".to_slice
      maps(store, host: "cdn.jsdelivr.net", target: "/npm/@acme/widget@4.1.4/dist/widget.js", body: body).should be_empty
      maps(store, host: "www.gstatic.com", target: "/firebasejs/9.1.0/firebase-app.js", body: body).should be_empty
      maps(store, host: "www.gstatic.com", target: "/acme/app.js", body: body).size.should eq(1)
      maps(store, host: "cdn.acme.test", target: "/npm/widget.js", body: body).size.should eq(1)
      maps(store, target: "/js/socket.io.min.js", body: body).should be_empty
    end
  end

  it "flags the legacy //@ and block-comment forms" do
    with_store do |store|
      maps(store, body: "x\n//@ sourceMappingURL=a.map\n".to_slice).size.should eq(1)
      maps(store, body: "x\n/*# sourceMappingURL=b.map */\n".to_slice).size.should eq(1)
    end
  end

  it "rates an inline data: source map Low (the sources are already in this response)" do
    with_store do |store|
      body = "x\n//# sourceMappingURL=data:application/json;base64,eyJ2ZXJzaW9uIjozfQ==\n"
      dets = maps(store, body: body.to_slice)
      dets[0].severity.should eq(Gori::Store::Severity::Low)
      dets[0].evidence.should eq("inline data: URI")
    end
  end

  it "flags the SourceMap / X-SourceMap response headers" do
    with_store do |store|
      head = "HTTP/1.1 200 OK\r\nSourceMap: /static/app.js.map\r\n\r\n"
      maps(store, resp_head: head).first.evidence.should eq("/static/app.js.map")
      head = "HTTP/1.1 200 OK\r\nX-SourceMap: /static/legacy.js.map\r\n\r\n"
      maps(store, resp_head: head).first.evidence.should eq("/static/legacy.js.map")
    end
  end

  it "ignores a JS bundle with no source map, and an HTML page that mentions one" do
    with_store do |store|
      maps(store, body: "console.log(1)\n".to_slice).should be_empty
      maps(store, target: "/", content_type: "text/html",
        body: "<p>add //# sourceMappingURL=x.map to your build</p>".to_slice).should be_empty
    end
  end

  it "finds the comment past the shared body prefix cap (end of a large bundle)" do
    with_store do |store|
      cap = Gori::Probe::Passive::Context::CLIENT_BODY_CAP
      body = ("x" * (cap + 32 * 1024)) + "\n//# sourceMappingURL=main.js.map\n"
      maps(store, body: body.to_slice).first.evidence.should eq("main.js.map")
    end
  end

  it "finds it past the cap in a gzip-encoded bundle" do
    with_store do |store|
      # Compresses to a few KiB, so the STORED body is tiny while the inflated one runs past
      # the prefix cap — exactly the case a raw-size heuristic would miss.
      cap = Gori::Probe::Passive::Context::CLIENT_BODY_CAP
      filler = String.build { |io| (cap + 32 * 1024).times { |i| io << ('a'.ord + i % 26).chr } }
      head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n"
      body = gzip("#{filler}\n//# sourceMappingURL=gz.js.map\n")
      maps(store, resp_head: head, body: body).first.evidence.should eq("gz.js.map")
    end
  end

  it "takes the reference the bundler appended, not one in a string or a template" do
    with_store do |store|
      maps(store, body: %q(code += "\n//# sourceMappingURL=index.js.map\n"; out = `//# sourceMappingURL=${file}.map`;).to_slice).should be_empty
      maps(store, body: %q(s.push('//# sourceMappingURL=foo.js.map');).to_slice).should be_empty
      found = maps(store, body: "x='//# sourceMappingURL=lib.js.map';\n//# sourceMappingURL=lib.js.map\nf()\n//# sourceMappingURL=app.4f2a.js.map?v=$1".to_slice)
      found.map(&.evidence).should eq(["app.4f2a.js.map?v=$1"])
      maps(store, body: "/*# sourceMappingURL=app.js.map */".to_slice).map(&.evidence).should eq(["app.js.map"])
      inline = "//# sourceMappingURL=data:application/json;base64,eyJ2ZXJzaW9uIjozfQ=="
      maps(store, body: inline.to_slice).map(&.evidence).should eq(["inline data: URI"])
    end
  end

  it "survives a reference with no end, and a run of them" do
    with_store do |store|
      maps(store, body: "//# sourceMappingURL=#{"a" * 60_000}\"".to_slice).should be_empty
      {"//#sourceMappingURL=a", "//#sourceMappingURL=$a", "//#sourceMappingURL=data:a"}.each do |piece|
        Time.measure { Gori::Probe::Passive::SourceMap.comment(piece * 10_000 + "\"").should be_nil }.total_seconds.should be < 3.0
      end
    end
  end

  # What a loader appends to a file it did not write.
  it "passes over an inline map of no source" do
    with_store do |store|
      empty = %({"version":3,"sources":[],"names":[],"mappings":"","file":"x.js"})
      map = ->(json : String) { "x\n//# sourceMappingURL=data:application/json;base64,#{Base64.strict_encode(json)}".to_slice }
      maps(store, body: map.call(empty)).should be_empty
      maps(store, body: "x\n//# sourceMappingURL=data:application/json,#{URI.encode_path(empty)}".to_slice).should be_empty
      maps(store, body: map.call(%({"version":3,"sources":["a.ts"],"names":[],"mappings":"AAAA"}))).size.should eq(1)
      maps(store, body: map.call(%({"version":3,"sources":[],"names":["sections"],"mappings":""}))).should be_empty
      maps(store, body: map.call(%({"version":3,"sections":[{"map":{"version":3,"sources":[],"mappings":""}},{"url":"b.js.map"}]}))).size.should eq(1)
      maps(store, body: map.call(%({"version":3,"sources":["a.ts"],"sourcesContent":["let a"],"mappings":""}))).size.should eq(1)
      maps(store, body: map.call(%({"version": 3, "sources": ["a.ts"], "sourcesContent": ["let a"], "mappings": ""}))).size.should eq(1)
    end
  end

  it "passes over an inline map of a source with no name and no text" do
    with_store do |store|
      map = ->(json : String) { "x\n//# sourceMappingURL=data:application/json;base64,#{Base64.strict_encode(json)}".to_slice }
      maps(store, body: map.call(%({"version":3,"sources":[""],"sourcesContent":[" "],"mappings":"AAAA","names":[]}))).should be_empty
      maps(store, body: map.call(%({"version":3,"sources":[""],"sourcesContent":["let a"],"mappings":"AAAA"}))).size.should eq(1)
      maps(store, body: map.call(%({"version":3,"sources":[""],"mappings":"AAAA"}))).size.should eq(1)
      maps(store, body: map.call(%({"version":3,"sources":["","a.ts"],"sourcesContent":[" "," "],"mappings":"AAAA"}))).size.should eq(1)
    end
  end

  it "reads a map that opens on the name of its file" do
    with_store do |store|
      maps(store, target: "/app.js.map", content_type: "application/json", body: %({"file":"app.js","version":3,"sources":["../src/a.ts"],"mappings":"AAAA"}).to_slice).size.should eq(1)
      maps(store, target: "/app.js.map", content_type: "application/json", body: %({"file":"app.js","format":3,"sources":["a.ts"]}).to_slice).should be_empty
    end
  end

  it "knows the maps of Parcel and of dart2js, and a reference that points nowhere" do
    with_store do |store|
      found = ->(target : String, type : String, body : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, target: target, body: body).count(&.code.==("sourcemap_exposed")) }
      found.call("/a.js.map", "application/json", %({"mappings":"AAAA,SAAS","sources":["src/a.ts"],"sourcesContent":["x"],"names":[],"version":3})).should eq(1)
      found.call("/a.js.map", "application/json", %({"version":3,"engine":"v2","file":"a.js","sourceRoot":"","sources":["a.dart"],"names":[],"mappings":"A"})).should eq(1)
      found.call("/a.map", "application/json", %({"mappings":{"a":1},"sources":["x"]})).should eq(0)
      {"a.js.map" => 1, "/dev/null" => 0, "undefined" => 0, "null" => 0}.each { |name, count| found.call("/a.js", "application/javascript", "var a=1;\n//# sourceMappingURL=#{name}").should eq(count), name }
    end
  end
end
