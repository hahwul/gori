require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, resp_headers : String = "", host : String = "acme.test") : Gori::Store::FlowDetail
  head = "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1", head: head.to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  resp_head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n#{resp_headers}\r\n"
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: resp_head.to_slice, body: "ok".to_slice,
    reason: "OK", content_type: "text/plain", duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

private def leaks(store, resp_headers : String, host : String = "acme.test") : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, resp_headers, host)).select { |d| d.code == "internal_host_leak" }
end

describe Gori::Probe::Passive::InternalHostLeak do
  it "flags a private IP in a response header" do
    with_store do |store|
      found = leaks(store, "X-Backend-Server: 10.2.0.7\r\n")
      found.size.should eq(1)
      found[0].severity.should eq(Gori::Store::Severity::Low)
      found[0].category.should eq(Gori::Probe::Category::INFOLEAK)
      found[0].evidence.should eq("X-Backend-Server: 10.2.0.7")
    end
  end

  # Testing an intranet app at `portal.acme.corp`: its own redirects and its cookie scope name the
  # host the operator is already browsing, which discloses nothing. A sibling still does.
  it "does not report the flow's own host or a parent domain of it" do
    with_store do |store|
      own = "Location: https://portal.acme.corp/sso/login\r\nSet-Cookie: sid=x; Domain=acme.corp; Secure\r\n"
      leaks(store, own, host: "portal.acme.corp").should be_empty
      leaks(store, "Location: http://10.20.0.15/login\r\n", host: "10.20.0.15").should be_empty
      leaks(store, "X-Backend: app-03.acme.corp\r\n", host: "portal.acme.corp")[0].evidence
        .should eq("X-Backend: app-03.acme.corp")
      leaks(store, "Location: https://portal.acme.corp/go?to=https://db01.acme.corp/\r\n", host: "portal.acme.corp")[0]
        .evidence.should eq("Location: db01.acme.corp")
    end
  end

  it "flags an internal-only hostname" do
    with_store do |store|
      leaks(store, "Via: 1.1 cache01.internal\r\n")[0].evidence.should eq("Via: cache01.internal")
      leaks(store, "X-Served-By: web03.corp\r\n").size.should eq(1)
      leaks(store, "Location: http://app01.local/next\r\n").size.should eq(1)
    end
  end

  it "flags a redirect to a host by a name without a dot, and an Exchange server's name" do
    with_store do |store|
      leaks(store, "Location: http://backend:8080/app/login\r\n").map(&.evidence).should eq(["Location: backend"])
      leaks(store, "Refresh: 0; url=http://app01/x\r\n").map(&.evidence).should eq(["Refresh: app01"])
      Time.measure { leaks(store, "Refresh:#{" " * 60_000}x\r\n").should be_empty }.should be < 200.milliseconds
      leaks(store, "X-FEServer: EX01\r\n").map(&.evidence).should eq(["X-FEServer: EX01"])
      {"Location: http://localhost:3000/\r\n", "Location: /backend/login\r\n", "Location: https://acme.test/x\r\n", "Location: https://acme.test/?next=http://backend/\r\n",
       "X-Note: http://backend/\r\n"}.each { |head| {head, leaks(store, head).size}.should eq({head, 0}) }
      leaks(store, "Location: https://intranet/x\r\n", host: "intranet").should be_empty
    end
  end

  it "does not read a public name that merely starts with an internal label" do
    with_store do |store|
      # `\\b` would be satisfied by the hyphen here; the rule uses (?![\\w.-]) instead.
      leaks(store, "X-Served-By: api.internal-tools.example.com\r\n").should be_empty
      leaks(store, "X-Served-By: x.corp.example.com\r\n").should be_empty
      leaks(store, "Server: localhost-proxy\r\n").should be_empty
    end
  end

  it "leaves public addresses and version strings alone" do
    with_store do |store|
      leaks(store, "X-Served-By: 203.0.113.9\r\nServer: nginx/1.10.1.2\r\n").should be_empty
      # Loopback is excluded upstream in BodyLeaks.private_ip and stays excluded here.
      leaks(store, "X-Debug: 127.0.0.1\r\n").should be_empty
    end
  end

  it "reports each distinct header once, capped per response" do
    with_store do |store|
      found = leaks(store, "Via: 1.1 10.0.0.1\r\nX-A: 10.0.0.2\r\nX-B: 10.0.0.3\r\nX-C: 10.0.0.4\r\n")
      found.size.should eq(3)
      found.map(&.evidence).should eq(["Via: 10.0.0.1", "X-A: 10.0.0.2", "X-B: 10.0.0.3"])
    end
  end

  it "does not report gori's own X-Gori-* marker lines" do
    with_store do |store|
      leaks(store, "X-Gori-Discover: 192.168.1.5\r\n").should be_empty
    end
  end

  it "does not report client-identifying forwarding headers" do
    with_store do |store|
      leaks(store, "X-Forwarded-For: 10.0.0.9\r\n").should be_empty
      leaks(store, "X-Real-IP: 192.168.1.4\r\n").should be_empty
      leaks(store, "Forwarded: for=10.1.1.1\r\n").should be_empty
      # A neighbour header on the same response is still a leak.
      leaks(store, "X-Forwarded-For: 10.0.0.9\r\nX-Backend-Server: web03.corp\r\n").size.should eq(1)
    end
  end

  it "leaves a version, the client's own address, a file name and a network's name alone" do
    with_store do |store|
      ["X-App-Version: 10.2.1.15", "X-Build-Number: 10.4.2.118", "Server: WebLogic/10.3.6.0",
       "X-Remote-Addr: 10.8.0.6", "X-Envoy-External-Address: 10.8.0.6", "Fastly-Client-IP: 10.8.0.6",
       %(Content-Disposition: attachment; filename="settings.local"),
       "Content-Security-Policy: frame-ancestors http://10.0.0.0/8"].each do |line|
        leaks(store, "#{line}\r\n").should be_empty, line
      end
      leaks(store, "Server: web01.corp\r\n").map(&.evidence).should eq(["Server: web01.corp"])
    end
  end

  it "decodes the backend in a BIG-IP persistence cookie" do
    with_store do |store|
      leaks(store, "Set-Cookie: BIGipServerweb=1677787402.20480.0000; path=/\r\n").map(&.evidence)
        .should eq(["Set-Cookie: 10.1.1.100:80 (BIG-IP cookie)"])
      leaks(store, "Set-Cookie: BIGipServerweb=rd1o00000000000000000000ffffc0a80a14o8080; path=/\r\n").map(&.evidence)
        .should eq(["Set-Cookie: 192.168.10.20:8080 (BIG-IP cookie)"])
      # A public address, a number no address has, and an encrypted cookie.
      leaks(store, "Set-Cookie: BIGipServerweb=134744072.20480.0000\r\n").should be_empty
      leaks(store, "Set-Cookie: BIGipServerweb=9999999999.20480.0000\r\n").should be_empty
      leaks(store, "Set-Cookie: BIGipServerweb=!7Kx2f1Zq==\r\n").should be_empty
    end
  end

  it "takes four numbers for a version only where one stands" do
    with_store do |store|
      {"X-Build-Host: 10.0.1.5"                => "X-Build-Host: 10.0.1.5",
       "X-Rebuild-From: http://10.2.3.4:8080/" => "X-Rebuild-From: 10.2.3.4",
       "Server: 10.1.2.3"                      => "Server: 10.1.2.3",
       "Server: web01 (10.0.1.5)"              => "Server: 10.0.1.5"}.each do |header, evidence|
        leaks(store, "#{header}\r\n").map(&.evidence).should eq([evidence]), header
      end
      {"Server: WebLogic/10.3.6.0", "X-Powered-By: WebLogic Server 10.3.6.0", "X-App-Version: 10.4.2.1"}.each do |header|
        leaks(store, "#{header}\r\n").should be_empty, header
      end
    end
  end

  it "reads a zone of a policy, and an EC2 name without a suffix" do
    with_store do |store|
      {"Content-Security-Policy: default-src 'self' https://*.corp.acme.internal" => "Content-Security-Policy: corp.acme.internal",
       "X-Served-By: ip-10-0-12-34"                                               => "X-Served-By: ip-10-0-12-34",
       "Location: http://ip-10-0-1-2:8080/login"                                  => "Location: ip-10-0-1-2",
       "Via: 1.1 ip-172-31-4-9 (squid)"                                           => "Via: ip-172-31-4-9",
       "X-Served-By: ip-10-0-12-34.ec2.internal"                                  => "X-Served-By: ip-10-0-12-34.ec2.internal"}.each do |header, evidence|
        leaks(store, "#{header}\r\n").map(&.evidence).should eq([evidence]), header
      end
      ["X-Served-By: ip-52-10-12-34", "X-Served-By: ip-172-40-4-9", "X-Tag: ship-10-0-12-34", "X-Tag: ip-10-0-12-34-56",
       "Location: https://www.example.com/blog/ip-192-168-0-1/", "Link: </ip-192-168-1-1/>; rel=\"canonical\""].each do |header|
        leaks(store, "#{header}\r\n").should be_empty, header
      end
      # The zone the operator is already in.
      leaks(store, "Content-Security-Policy: default-src *.acme.corp\r\n", host: "portal.acme.corp").should be_empty
    end
  end

  it "reads a header of a hundred thousand labels" do
    long = "a." * 100_000
    Gori::Probe::Passive::InternalHostLeak.internal_host.matches?(long).should be_false
    Gori::Probe::Passive::InternalHostLeak.internal_host.matches?("#{long}corp").should be_true
  end

  it "takes the release in a header, and the client's own address, for no host" do
    with_store do |store|
      {"X-Generator: Sitecore 10.2.0.3", "X-App-Release: 10.2.0.3", "X-Api-Ver: 10.2.0.3", "X-Request-IP: 10.0.0.7"}
        .each { |header| leaks(store, "#{header}\r\n").should be_empty, header }
      {"X-Server: 10.2.0.3", "X-Generator: 10.2.0.3"}.each { |header| leaks(store, "#{header}\r\n").size.should eq(1), header }
    end
  end

  it "leaves out a host that the request named, and reads one in an escaped address" do
    with_store do |store|
      found = ->(target : String, sent : String, line : String) { probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\n#{line}\r\n\r\n", status: 302, target: target, req_headers: sent, body: "").count(&.code.==("internal_host_leak")) }
      sso = "Location: https://sso.acme.test/authorize?redirect_uri=https%3A%2F%2F"
      found.call("/", "", "#{sso}cms.corp.internal%2Fcb").should eq(1)
      found.call("/login?next=https%3A%2F%2Fcms.corp.internal%2Fcb", "", "#{sso}cms.corp.internal%2Fcb").should eq(0)
      found.call("/", "Origin: http://192.168.0.10:3000\r\n", "Access-Control-Allow-Origin: http://192.168.0.10:3000").should eq(0)
      found.call("/", "Origin: https://acme.test\r\n", "Access-Control-Allow-Origin: http://192.168.0.10:3000").should eq(1)
      probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\n#{sso}app.corp.local%2Fcb\r\n\r\n", status: 302, host: "app.corp.local", body: "")
        .select(&.code.==("internal_host_leak")).should be_empty
    end
  end

  it "asks for a name without a dot as a host, and goes on behind one that the request named" do
    with_store do |store|
      found = ->(target : String, sent : String, line : String) { probe_analyze(store, resp_head: "HTTP/1.1 301 Moved\r\n#{line}\r\n\r\n", status: 301, target: target, req_headers: sent, body: "").select(&.code.==("internal_host_leak")).map(&.evidence) }
      found.call("/api/v1/users", "", "Location: http://api:3000/api/v1/users/").should eq(["Location: api"])
      found.call("/orders", "Referer: https://acme.test/backend/orders\r\n", "Location: http://backend:8080/x").should eq(["Location: backend"])
      found.call("/go?u=http%3A%2F%2Fbackend%3A8080%2Fx", "", "Location: http://backend:8080/x").should be_empty
      policy = "Content-Security-Policy: frame-ancestors https://portal.corp.local"
      found.call("/w", "Referer: https://portal.corp.local/x\r\n", policy).should be_empty
      found.call("/w", "Referer: https://portal.corp.local/x\r\n", "#{policy} https://admin.corp.local").should eq(["Content-Security-Policy: admin.corp.local"])
      # Thousands of them are not looked up one by one.
      many = (0...3_000).join(' ') { |i| "h#{i}.corp.local" }
      Time.measure { found.call("/?q=#{many.gsub(' ', '+')}", "", "X-Hosts: #{many}") }.should be < 200.milliseconds
    end
  end
end
