require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, *, status = 200, content_type : String? = "text/html",
                         body : String) : Gori::Store::FlowDetail
  head = "GET /files/ HTTP/1.1\r\nHost: acme.test\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/files/", http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} OK\r\n\r\n".to_slice,
    body: body.to_slice, reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

private def listing(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select { |d| d.code == "directory_listing" }
end

NGINX_INDEX = <<-HTML
  <html><head><title>Index of /files/</title></head><body>
  <h1>Index of /files/</h1><hr><pre><a href="../">../</a>
  <a href="backup.sql.gz">backup.sql.gz</a>   12-Jul-2026 09:14   4021
  </pre><hr></body></html>
  HTML

APACHE_INDEX = <<-HTML
  <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
  <html><head><title>Index of /files</title></head><body><h1>Index of /files</h1>
  <table><tr><th>Name</th></tr>
  <tr><td><a href="/">Parent Directory</a></td></tr>
  <tr><td><a href=".env.bak">.env.bak</a></td></tr></table>
  <address>Apache/2.4.58 Server at acme.test Port 443</address></body></html>
  HTML

describe Gori::Probe::Passive::DirectoryListing do
  it "flags an nginx autoindex page" do
    with_store do |store|
      dets = listing(store, body: NGINX_INDEX)
      dets.size.should eq(1)
      dets[0].severity.should eq(Gori::Store::Severity::Low)
      dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
    end
  end

  it "flags an Apache mod_autoindex page" do
    with_store do |store|
      listing(store, body: APACHE_INDEX).size.should eq(1)
    end
  end

  it "does not flag prose that merely says index of /" do
    with_store do |store|
      body = "<html><head><title>Index of /docs — our API</title></head>" \
             "<body><p>Below is an index of /docs endpoints.</p></body></html>"
      listing(store, body: body).should be_empty
    end
  end

  it "does not flag an error page that carries the same words" do
    with_store do |store|
      listing(store, status: 403, body: NGINX_INDEX).should be_empty
      listing(store, status: 404, body: APACHE_INDEX).should be_empty
    end
  end

  it "does not flag a non-HTML response" do
    with_store do |store|
      listing(store, content_type: "application/json", body: NGINX_INDEX).should be_empty
    end
  end

  it "flags the index pages of IIS, Python, Tomcat, Jetty and Express" do
    with_store do |store|
      {
        %(<title>acme.test - /files/</title><H1>acme.test - /files/</H1><hr><pre><A HREF="/">[To Parent Directory]</A>),
        "<title>Directory listing for /</title><h1>Directory listing for /</h1>",
        "<title>Directory Listing For [/]</title><h1>Directory Listing For [/]</h1>",
        %(<title>Directory: /files/</title><h1 class="title">Directory: /files/</h1>),
        %(<title>listing directory /files</title><ul id="files" class="view-tiles">),
      }.each { |body| listing(store, body: body).size.should eq(1), body }
      {
        "<title>Directory listing for /r/python</title><p>How do I turn it off?</p>",
        "<title>Go - /home/</title><p>links</p>",
        "<title>Directory: /people</title><h1>People</h1>",
      }.each { |body| listing(store, body: body).should be_empty, body }
    end
  end

  it "flags lighttpd, an IIS root and Go's file server" do
    with_store do |store|
      ["<html><head><title>Index of /</title></head><body><h2>Index of /</h2><table summary=\"Directory Listing\"></table></body></html>",
       "<html><head><title>shop.test - /</title></head><body><H1>shop.test - /</H1><hr><pre> <A HREF=\"/a.txt\">a.txt</A><br></pre><hr></body></html>",
       "<pre>\n<a href=\"backup.zip\">backup.zip</a>\n<a href=\".env\">.env</a>\n</pre>\n",
       "<!doctype html>\n<meta name=\"viewport\" content=\"width=device-width\">\n<pre>\n<a href=\"backup.zip\">backup.zip</a>\n</pre>\n"].each do |body|
        listing(store, body: body).size.should eq(1), body
      end
      ["<title>Docs - /</title><h1>Docs - /</h1><p>Home</p>",
       "<pre>\n<a href=\"/a\">a link</a>\nin the text\n</pre>",
       "<p>Links</p><pre>\n<a href=\"a\">a</a>\n</pre>\n"].each do |body|
        listing(store, body: body).should be_empty, body
      end
    end
  end

  it "flags the index of Vercel's serve" do
    with_store do |store|
      page = %(<!DOCTYPE html><html><head><title>Files within app/dist/</title></head><body><main><header><h1><i>Index of&nbsp;</i>dist/</h1></header>) +
             %(<ul id="files"><li><a href="/dist/backup.zip" class="file zip">backup.zip</a></li></ul></main></body></html>)
      listing(store, body: page).size.should eq(1)
      listing(store, body: %(<html><head><title>Files within a project</title></head><body><ul><li>src</li></ul></body></html>)).should be_empty
    end
  end

  it "reads the listings of ASP.NET Core and of IIS in any language" do
    with_store do |store|
      listed = ->(body : String) { probe_analyze_html(store, body).count(&.code.==("directory_listing")) }
      iis = ->(up : String) { %(<html><head><title>acme.test - /files/</title></head><body><H1>acme.test - /files/</H1><hr>\r\n\r\n<pre><A HREF="/">#{up}</A><br><br> <A HREF="/files/a/">a</A><br></pre><hr></body></html>) }
      listed.call(iis.call("[To Parent Directory]")).should eq(1)
      listed.call(iis.call("[부모 디렉터리로]")).should eq(1)
      listed.call(%(<title>Index of /files/</title><header><h1>Index of <a href="/">/</a><a href="/files">files/</a></h1></header>)).should eq(1)
      listed.call("<title>Go - /home/</title><h1>Go - /home/</h1><hr><pre>code</pre>").should eq(0)
    end
  end
end
