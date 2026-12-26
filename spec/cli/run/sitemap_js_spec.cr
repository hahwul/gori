require "../../spec_helper"
require "json"

# `gori run sitemap js` and `gori run sitemap --js-refs` — the CLI glue over `Gori::JsRefs`
# (the engine is spec/js_refs_spec.cr). Pinned here: what the builders print, that captured
# bytes cannot reach the terminal raw, and that `js` is a reserved verb on the tree.

private alias SJ = Gori::JsRefs

private def sj_ep(path : String, *, host = "shop.test", requested : Bool? = false, flows = 1,
                  comment = false, templated = false, base = SJ::Base::Page,
                  literal : String? = nil) : SJ::Endpoint
  SJ::Endpoint.new("https", host, 443, path, path, flows, requested, comment, templated, base,
    7_i64, 120, 3, literal || path, "https://shop.test/app.js")
end

describe "gori run sitemap js — text" do
  it "groups by origin with where each reference was read" do
    out = Gori::CLI::Run.sitemap_js_text([
      sj_ep("/api/admin", flows: 2),
      sj_ep("/api/users/{expr}", templated: true, base: SJ::Base::Guessed, literal: "/api/users/{expr}"),
      sj_ep("/v1/me", host: "api.shop.test", requested: true, comment: true),
    ])
    lines = out.lines
    lines[0].should eq("https://shop.test")
    lines[1].should match(/^  \/api\/admin\s+2 flows  #7:3  "\/api\/admin"$/)
    lines[2].should match(/\[templated, base: guessed\]$/)
    lines[4].should eq("https://api.shop.test")
    lines[5].should match(/requested .* \[comment\]$/)
  end

  it "neutralises control bytes in a literal and a host" do
    out = Gori::CLI::Run.sitemap_js_text([sj_ep("/a", host: "h\e[31m.test", literal: "/a\e]0;x\a")])
    out.should_not contain('\e')
    out.should_not contain('\a')
  end
end

describe "gori run sitemap js — json" do
  it "emits one object per endpoint with provenance and flags" do
    arr = JSON.parse(Gori::CLI::Run.sitemap_js_json([sj_ep("/api/x", templated: true)])).as_a
    arr.size.should eq(1)
    o = arr[0]
    o["url"].should eq("https://shop.test/api/x")
    o["requested"].should be_false
    o["templated"].should be_true
    o["base"].should eq("page")
    o["flow_id"].should eq(7)
    o["offset"].should eq(120)
    o["line"].should eq(3)
    o["source_url"].should eq("https://shop.test/app.js")
  end

  it "says requested is unknown as null" do
    JSON.parse(Gori::CLI::Run.sitemap_js_json([sj_ep("/x", requested: nil)])).as_a[0]["requested"].raw.should be_nil
  end
end

module Gori::CLI::Run
  def self.sitemap_js_in_scope_list_for_spec(store : Gori::Store) : Gori::JsRefs::ListReport
    o = SitemapJsArgs.new
    o.in_scope = true
    sitemap_js_list(store, o)
  end

  def self.sitemap_js_unpack_for_spec(store : Gori::Store, id : Int64) : Nil
    o = SitemapJsArgs.new
    o.unpack = id
    o.allow_unscoped = true
    path = store.@db.scalar("SELECT file FROM pragma_database_list WHERE name = 'main'").as(String)
    sitemap_js_unpack(store, Gori::Project.new("spec", path), o)
  end
end

describe "gori run sitemap js --unpack" do
  it "does not take another origin's map under --allow-unscoped" do
    server = TCPServer.new("127.0.0.1", 0)
    hits = 0
    spawn do
      while conn = server.accept?
        hits += 1
        conn.close
      end
    end
    with_store do |store|
      Gori::Scope.load(store).add("include", "host", "shop.test")
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "shop.test", port: 443, method: "GET", target: "/app.js",
        http_version: "HTTP/1.1", head: "GET /app.js HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n".to_slice,
        body: "//# sourceMappingURL=http://127.0.0.1:#{server.local_address.port}/a.map\n".to_slice,
        content_type: "application/javascript"))
      store.flush
      Gori::CLI::Run.sitemap_js_unpack_for_spec(store, id)
      hits.should eq(0)
    end
  ensure
    server.try(&.close)
  end

  it "names another origin's host in the summary" do
    report = Gori::Sourcemap::Report.new([] of Gori::Store::JsRef, "r", Gori::Sourcemap::Origin::Fetched,
      1, false, false, false, nil, "cdn.test")
    Gori::CLI::Run.sitemap_js_unpack_summary(7_i64, report).should start_with("--unpack #7: fetched source map from cdn.test, ")
  end
end

describe "gori run sitemap js — --in-scope without scope rules" do
  # It returned nil there and `--format json` printed nothing, not the array it promises.
  it "is an empty list, so json still prints []" do
    with_store do |store|
      report = Gori::CLI::Run.sitemap_js_in_scope_list_for_spec(store)
      report.endpoints.should be_empty
      Gori::CLI::Run.sitemap_js_json(report.endpoints).strip.should eq("[]")
    end
  end
end

describe "gori run sitemap js — notes" do
  it "names an unscanned project, hidden hosts and an unverifiable traffic check" do
    notes = Gori::CLI::Run.sitemap_js_notes(SJ::ListReport.new([] of SJ::Endpoint, 3, true, 0, false))
    notes.any?(&.includes?("pass --scan")).should be_true
    notes.any?(&.includes?("3 reference(s) to hosts gori never captured")).should be_true
    notes.any?(&.includes?("could not be checked against traffic")).should be_true
    Gori::CLI::Run.sitemap_js_notes(SJ::ListReport.new([] of SJ::Endpoint, 0, false, 4, false)).should be_empty
  end

  it "summarises a scan with every cap that cut it" do
    r = SJ::ScanReport.new(3, 10, 4, 1, 1, 2, 0, false)
    s = Gori::CLI::Run.sitemap_js_scan_summary(r)
    s.should contain("scanned 3 responses")
    s.should contain("4 new endpoints")
    s.should contain("1 body read only to 2 MiB")
    s.should contain("2 refused (CR/LF)")
  end
end

describe "gori run sitemap --js-refs — tree output" do
  it "marks a referenced node and an unrequested one, and keeps the host's path count traffic-only" do
    hosts = Gori::Sitemap.build([{"shop.test", "GET", "/api/users"}])
    Gori::Sitemap.attach_js_refs!(hosts, [
      Gori::Store::JsRefNode.new("https", "shop.test", 443, "/api/users", 2),
      Gori::Store::JsRefNode.new("https", "shop.test", 443, "/api/admin", 1),
    ]) { false }
    hosts.each { |h| h.endpoints = Gori::Sitemap.endpoint_count(h) }
    text = Gori::CLI::Output.sitemap_text(hosts)
    text.should contain("shop.test  (1 path)")
    text.should contain("users  [GET]  (js: 2 flows)")
    text.should contain("admin  (js: 1 flow, never requested)")
    json = JSON.parse(Gori::CLI::Output.sitemap_json(hosts)).as_a
    api = json[0]["children"][0]
    admin = api["children"].as_a.find! { |c| c["label"] == "admin" }
    admin["unrequested"].should be_true
    admin["js_refs"].should eq(1)
    admin["methods"]?.should be_nil
    # The flat listing stays traffic-only: an unrequested path carries no method.
    Gori::CLI::Output.sitemap_paths(hosts).should_not contain("admin")
  end
end

describe "gori run sitemap --routes — tree output" do
  it "marks a page no request fetched, and keeps the count and the flat listing traffic-only" do
    hosts = Gori::Sitemap.build([Gori::Store::SitemapOriginEntry.new("https", "spa.test", 443, "GET", "/app")])
    Gori::Sitemap.attach_page_routes!(hosts, [Gori::PageRoutes::Route.new("https", "spa.test", 443, "/app/users", 9_i64)])
    hosts.each { |h| h.endpoints = Gori::Sitemap.endpoint_count(h) }
    text = Gori::CLI::Output.sitemap_text(hosts)
    text.should contain("spa.test  (1 path)")
    text.should contain("users  (route: no request fetched it)")
    users = JSON.parse(Gori::CLI::Output.sitemap_json(hosts))[0]["children"][0]["children"][0]
    users["route"].should eq(JSON.parse(%({"url":"https://spa.test/app/users","flow_id":9})))
    users["unrequested"].should be_true
    users["methods"]?.should be_nil
    Gori::CLI::Output.sitemap_paths(hosts).should_not contain("users")
  end
end

describe "gori run sitemap --routes — a fold" do
  it "says how many of its values are pages no request fetched" do
    entry = ->(target : String) { Gori::Store::SitemapOriginEntry.new("https", "spa.test", 443, "GET", target) }
    route = ->(path : String) { Gori::PageRoutes::Route.new("https", "spa.test", 443, path, 9_i64) }
    ids = (1..3).map { |i| "6f9619ff-8b86-4d01-b42d-00cf4fc964f#{i}" }
    hosts = Gori::Sitemap.build([entry.call("/orders/#{ids[0]}")])
    Gori::Sitemap.attach_page_routes!(hosts,
      [route.call("/orders/#{ids[1]}"), route.call("/users/#{ids[0]}"), route.call("/users/#{ids[1]}")])
    hosts.each { |h| Gori::Sitemap.fold_templates!(h) }
    lines = Gori::CLI::Output.sitemap_text(hosts).lines.select(&.includes?("{uuid}"))
    lines.map(&.gsub(/^[^{]*/, "")).should eq([
      "{uuid}  (2 values)  [GET]  (1 route: no request fetched it)",
      "{uuid}  (2 values)  (2 routes: no request fetched them)",
    ])
  end
end

describe "gori run sitemap — the js verb" do
  # Same reason as the params verb: `sitemap --project x js` must not become a QL term.
  it "is on the tree's reserved-verb list" do
    src = File.read(File.join(__DIR__, "../../../src/gori/cli/run/sitemap.cr"))
    src.should match(/reserved_query_verb_error\(positional, "sitemap", \[[^\]]*"js"[^\]]*\]/)
  end
end

# The JSON rows are for scripts: a JSON string carries NBSP/ZWSP/bidi safely, so the captured
# value goes out as-is — never `term_safe`'s terminal badges. Invalid UTF-8 is still scrubbed.
describe "gori run sitemap js — json keeps hidden Unicode" do
  it "emits host, path, target and url without badges" do
    ep = SJ::Endpoint.new("https", "a\u{a0}.test", 443, "/x\u{200b}y", "/x\u{200b}y?q", 1, false, false,
      false, SJ::Base::Page, 7_i64, 120, 3, "/x\u{200b}y", "https://a\u{a0}.test/\u202Eapp.js")
    doc = Gori::CLI::Run.sitemap_js_json([ep])
    doc.should_not contain("⟨")
    row = JSON.parse(doc).as_a[0]
    row["host"].as_s.should eq("a\u{a0}.test")
    row["path"].as_s.should eq("/x\u{200b}y")
    row["target"].as_s.should eq("/x\u{200b}y?q")
    row["source_url"].as_s.should eq("https://a\u{a0}.test/\u202Eapp.js")
  end

  it "still scrubs invalid UTF-8 so the document parses" do
    doc = Gori::CLI::Run.sitemap_js_json([sj_ep(String.new(Bytes[0x2f, 0xff]))])
    doc.valid_encoding?.should be_true
    JSON.parse(doc).as_a[0]["path"].as_s.should eq("/\u{fffd}")
  end
end
