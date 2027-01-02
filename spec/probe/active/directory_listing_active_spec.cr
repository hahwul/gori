require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "directory_listing_active"

private INDEX = "<html><head><title>Index of /static/js/</title></head><body><h1>Index of /static/js/</h1><hr><pre>" \
                "<a href=\"../\">../</a>\n<a href=\"app.js\">app.js</a>   01-Dec-2026 10:00   512\n</pre><hr></body></html>"

private def asset_flow(store, target = "/static/js/app.js?v=3", type = "text/javascript", status = 200)
  probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{type}\r\n\r\n", target: target, content_type: type,
    body: "x", status: status, req_headers: "Cookie: s=1\r\n")
end

private def asked_path(rule, flow) : String?
  plan = rule.plan(flow)
  rule.dedup_key(flow).should eq(plan.try(&.dedup_key))
  plan.try { |found| String.new(found.request).lines.first.split(' ')[1] }
end

describe A::DirectoryListingActive do
  rule = A::DirectoryListingActive.new

  it "finds the index of an asset's directory with one anonymous request" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) { req.starts_with?("GET /static/js/ ") ? {"200 OK", "Content-Type: text/html\r\n", INDEX} : {"404 Not Found", "", ""} })
      dets = probe_run_only(ID, asset_flow(store), origin)
      dets.map(&.code).should eq(["directory_listing"])
      dets.first.url.should eq("https://acme.test/static/js/")
      dets.first.severity.should eq(Gori::Store::Severity::Low)
      origin.wire.size.should eq(1)
      origin.wire[0].should_not contain("Cookie")
    end
  end

  it "asks about a file that the browser had already" do
    with_store do |store|
      asked_path(rule, asset_flow(store, status: 304)).should eq("/static/js/")
      # A 304 says no type, so the name has to.
      bare = ->(target : String) { probe_capture_flow(store, "HTTP/1.1 304 Not Modified\r\n\r\n", target: target, content_type: nil, status: 304) }
      asked_path(rule, bare.call("/static/js/app.js")).should eq("/static/js/")
      {"/uploads/a.ttf", "/uploads/a.dwg", "/uploads/a.heic"}.each { |target| asked_path(rule, bare.call(target)).should eq("/uploads/"), target }
      {"/users/john.smith", "/domains/acme.com", "/api/files/a.heic", "/pkg/react/18.2.0"}.each { |target| asked_path(rule, bare.call(target)).should be_nil, target }
      asked_path(rule, asset_flow(store, status: 404)).should be_nil
    end
  end

  it "does not flag a refusal, a page of the site or a list of files that an application draws" do
    with_store do |store|
      [{"403 Forbidden", "Content-Type: text/html\r\n", INDEX}, {"200 OK", "Content-Type: text/html\r\n", "<title>Acme</title><p>home</p>"},
       {"200 OK", "Content-Type: text/html\r\n", "<title>Files</title><ul><li><a href=a.pdf>a.pdf</a></ul>"}].each do |answer|
        probe_run_only(ID, asset_flow(store), ProbeSimOrigin.new(->(_req : String) { answer })).should be_empty
      end
    end
  end

  it "asks for the directory above ids and shards, three deep at most, and never the root" do
    with_store do |store|
      {"/static/js/app.js" => "/static/js/", "/a-b/cc-d/eee-f/ggg-h/x.png" => "/a-b/cc-d/eee-f/", "/uploads/2026/12/a.pdf" => "/uploads/",
       "/media/3f/a1/x.jpg" => "/media/", "/wp-content/uploads/a.pdf" => "/wp-content/uploads/", "/assets/css/a.css" => "/assets/css/",
       "/products/lamp-17/1.jpg" => "/products/", "/media/9f86d081/x.jpg" => "/media/", "/avatars/user17/me.png" => "/avatars/",
       "/lib/jquery3/a.js" => "/lib/jquery3/", "/app.js" => nil, "/users/list" => nil,
       "/ca/brochures/a.pdf" => "/ca/brochures/", "/images2/a.png" => "/images2/", "/bootstrap5/fonts/a.woff2" => "/bootstrap5/fonts/",
       "/jquery-3.6.0/a.png" => "/jquery-3.6.0/", "/2fa/qr.png" => "/2fa/", "/My%20Files/a.pdf" => "/My%20Files/", "/ab/cd/x.jpg" => nil,
       "/products/red-desk-lamp/1.jpg" => "/products/", "/Xk29aQpw/a.jpg" => nil, "/3f/a.png" => nil}.each do |target, dir|
        asked_path(rule, asset_flow(store, target)).should eq(dir), target
      end
      asked_path(rule, asset_flow(store, status: 404)).should be_nil
      asked_path(rule, asset_flow(store, "/users/a.smith", "application/json")).should be_nil
    end
  end
end
