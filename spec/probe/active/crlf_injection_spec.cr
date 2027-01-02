require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private def moved_flow(store, target : String, location : String, status = 301, method = "GET")
  probe_capture_flow(store, "HTTP/1.1 #{status} Moved\r\nLocation: #{location}\r\n\r\n", target: target, status: status, method: method)
end

# nginx's `return 301 https://$host$uri;`, where `$uri` is the decoded path.
private def nginx : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    path = URI.decode(req.lines.first.split(' ')[1])
    {"301 Moved Permanently", "Location: https://acme.test#{path}\r\n", ""}
  })
end

describe A::CrlfInjection do
  rule = A::CrlfInjection.new

  it "asks through the path of a redirect that repeats it" do
    with_store do |store|
      origin = nginx
      dets = probe_run_only("crlf_injection", moved_flow(store, "/shop/lamps", "https://acme.test/shop/lamps"), origin)
      dets.map(&.evidence).should eq(["URL path"])
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.first.title.should contain("via URL path")
      origin.wire.size.should eq(1)
      origin.wire[0].should start_with("GET /shop/lamps%0d%0aGori-Probe:%20gq")
      # `$request_uri`, which stays encoded.
      safe = ProbeSimOrigin.new(->(req : String) {
        {"301 Moved Permanently", "Location: https://acme.test#{req.lines.first.split(' ')[1]}\r\n", ""}
      })
      probe_run_only("crlf_injection", moved_flow(store, "/shop/lamps", "https://acme.test/shop/lamps"), safe).should be_empty
    end
  end

  it "sees a header behind an LF alone, and one that a front end wrote in lower case" do
    with_store do |store|
      flow = moved_flow(store, "/go?to=/home", "/home", status: 302)
      answer = ->(change : String -> String) {
        ProbeSimOrigin.new(->(req : String) {
          to = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["to"]
          {"302 Found", "Location: #{change.call(to)}\r\n", ""}
        })
      }
      {"no CR"      => ->(v : String) { v.delete('\r') },
       "lower case" => ->(v : String) { v.sub("Gori-Probe:", "gori-probe:") },
      }.each { |name, change| probe_run_only("crlf_injection", flow, answer.call(change)).size.should eq(1), name }
      {"neither" => ->(v : String) { v.delete("\r\n") }, "a space" => ->(v : String) { v.gsub(/[\r\n]+/, " ") }}
        .each { |name, change| probe_run_only("crlf_injection", flow, answer.call(change)).should be_empty, name }
    end
  end

  it "asks once per top-level directory and redirect host" do
    with_store do |store|
      seen = Set(String).new
      origin = nginx
      %w[/a /b /].each do |path|
        probe_run_only("crlf_injection", moved_flow(store, path, "https://acme.test#{path}"), origin, seen: seen)
      end
      origin.wire.size.should eq(1)
      probe_run_only("crlf_injection", moved_flow(store, "/d", "https://www.acme.test/d"), origin, seen: seen)
      origin.wire.size.should eq(2)
      %w[/shop/a /shop/b/c].each do |path|
        probe_run_only("crlf_injection", moved_flow(store, path, "https://acme.test#{path}"), origin, seen: seen)
      end
      origin.wire.size.should eq(3)
    end
  end

  it "leaves any other redirect's path alone" do
    with_store do |store|
      {
        {"/a", "https://acme.test/a/b", "GET"}, # a directory of its own
        {"/a", "/login", "GET"}, {"/a", "/a/", "GET"}, {"/a", "https://acme.test/x/a", "GET"},
        {"/a", "https:/a", "GET"}, {"/a", "https://acme.test/a", "POST"},
      }.each do |target, location, method|
        flow = moved_flow(store, target, location, method: method)
        rule.plan(flow).should be_nil, "#{method} #{target} → #{location}"
        rule.dedup_key(flow).should be_nil
      end
      flow = moved_flow(store, "/a", "https://acme.test/a")
      rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
      # With a parameter that goes elsewhere, the parameter is asked.
      flow = moved_flow(store, "/a?x=lamp", "https://acme.test/b?x=lamp")
      String.new(rule.plan(flow).not_nil!.request).should start_with("GET /a?x=lamp%0d%0a")
    end
  end

  # A sign-in that hands the page to return to on to another host.
  it "asks the parameter too where a redirect repeats path and query" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        to = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["next"]
        {"302 Found", "Location: https://accounts.acme.test/login?next=#{to}\r\n", ""}
      })
      flow = moved_flow(store, "/login?next=/home", "https://accounts.acme.test/login?next=/home")
      probe_run_only("crlf_injection", flow, origin).map(&.title).should eq(["CRLF header injection (response split via parameter)"])
      rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key)
    end
  end

  # Every page of a site that moves to another scheme or host.
  it "asks the path once per directory, whatever the parameters" do
    with_store do |store|
      A.forget_origins
      origin = ProbeSimOrigin.new(->(req : String) { {"301 Moved Permanently", "Location: https://www.acme.test#{req.lines.first.split(' ')[1]}\r\n", ""} })
      {"/shop/a?x=lamp", "/shop/b?y=lamp", "/shop/c?z=lamp"}.each { |target| probe_run_only("crlf_injection", moved_flow(store, target, "https://www.acme.test#{target}"), origin, remember: true).should be_empty }
      origin.wire.size.should eq(4)
      origin.wire.count(&.matches?(/\AGET [^? ]*%0d/)).should eq(1)
    end
  end

  # `return 301 https://$host$uri?$args;`, and the same without the arguments.
  it "asks through the path where the redirect keeps the query or drops it" do
    with_store do |store|
      {"/a?x=lamp", "/a"}.each do |to|
        origin = ProbeSimOrigin.new(->(req : String) {
          path, _, query = req.lines.first.split(' ')[1].partition('?')
          {"301 Moved Permanently", "Location: https://acme.test#{URI.decode(path)}#{"?#{query}" if to.includes?('?')}\r\n", ""}
        })
        probe_run_only("crlf_injection", moved_flow(store, "/a?x=lamp", "https://acme.test#{to}"), origin).map(&.evidence).should eq(["URL path"]), to
        origin.wire.size.should eq(2)
        origin.wire[1].should match(/\AGET \/a%0d%0aGori-Probe:%20gq\w+\?x=lamp /)
      end
    end
  end
end
