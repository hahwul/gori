require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "ssrf_error"

private OK_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def host_in(req : String) : String?
  URI.decode_www_form(req)[/gq[0-9a-f]{8}\.invalid/]?
end

private def fetch_flow(store, target = "/fetch?url=https://cdn.acme.test/a/logo.png?s=1", body = "<p>saved</p>")
  probe_capture_flow(store, OK_HEAD, target: target, body: body)
end

private def answering(message : String -> String)
  ProbeSimOrigin.new(->(req : String) {
    host = host_in(req)
    host ? {"502 Bad Gateway", "Content-Type: text/html\r\n", message.call(host)} : {"200 OK", "Content-Type: text/html\r\n", "<p>saved</p>"}
  })
end

describe A::SsrfError do
  rule = A::SsrfError.new

  {
    "Node"      => ->(h : String) { %({"error":"getaddrinfo ENOTFOUND #{h}"}) },
    "curl"      => ->(h : String) { "cURL error 6: Could not resolve host: #{h}" },
    "PHP"       => ->(h : String) { "file_get_contents(): php_network_getaddresses: getaddrinfo for #{h} failed: Name or service not known" },
    "requests"  => ->(h : String) { "HTTPSConnectionPool(host=&#x27;#{h}&#x27;, port=443): Max retries exceeded with url: /a (Caused by NameResolutionError(&quot;&lt;urllib3.connection.HTTPSConnection object at 0x7f1&gt;: Failed to resolve &#x27;#{h}&#x27; ([Errno -2] Name or service not known)&quot;))" },
    "Java"      => ->(h : String) { "java.net.UnknownHostException: #{h}" },
    "Go"        => ->(h : String) { "Get &#34;https://#{h}/a&#34;: dial tcp: lookup #{h} on 10.0.0.2:53: no such host" },
    "Perl"      => ->(h : String) { "500 Can't connect to #{h}:443 (Bad hostname)" },
    "aiohttp"   => ->(h : String) { "Cannot connect to host #{h}:443 ssl:default [Domain name not found]" },
    "Express"   => ->(h : String) { "{\n  \"code\": \"ENOTFOUND\",\n  \"syscall\": \"getaddrinfo\",\r\n  \"hostname\": \"#{h}\"\n}" },
    "Netty 4.1" => ->(h : String) { "java.io.IOException: failed to resolve '#{h}' after 2 queries" },
    "gRPC"      => ->(h : String) { "DNS resolution failed for #{h}:443: C-ares status is not ARES_SUCCESS qtype=A name=#{h} is_balancer=0: Domain name not found" },
    "Netty"     => ->(h : String) { "io.netty.resolver.dns.DnsNameResolverTimeoutException: Failed to resolve '#{h}' [A(1)] after 2 queries" },
    "Ruby"      => ->(h : String) { "Failed to open TCP connection to #{h}:443 (getaddrinfo: Name or service not known)" },
    "Go, too"   => ->(h : String) { "Get \"https://#{h}/a\": dial tcp: lookup #{h}: i/o timeout" },
    "Go, IPv6"  => ->(h : String) { "dial tcp: lookup #{h} on [fe80::1%eth0]:53: no such host" },
    "Go, full"  => ->(h : String) { "dial tcp: lookup #{h}. on 10.0.0.2:53: no such host" },
    "Go, www"   => ->(h : String) { "dial tcp: lookup www.#{h}: no such host" },
    "Go, quote" => ->(h : String) { %({"error":"lookup \\"#{h}\\": no such host"}) },
    "Spring"    => ->(h : String) { "I/O error on GET request for \"https://#{h}/a\": #{h}" },
    "reqwest"   => ->(h : String) { "error sending request for url (https://#{h}/a)" },
  }.each do |stack, message|
    it "flags the failed lookup of #{stack} with one request" do
      with_store do |store|
        origin = answering(message)
        dets = probe_run_only(ID, fetch_flow(store), origin)
        dets.map(&.code).should eq([ID])
        dets.first.severity.should eq(Gori::Store::Severity::Medium)
        dets.first.evidence.not_nil!.should start_with("url (query): ")
        origin.wire.size.should eq(1)
      end
    end
  end

  it "keeps the scheme, the path and the query of the captured URL" do
    with_store do |store|
      origin = answering(->(_h : String) { "x" })
      probe_run_only(ID, fetch_flow(store), origin)
      URI.decode_www_form(origin.wire[0].lines.first).should match(/url=https:\/\/gq[0-9a-f]{8}\.invalid\/a\/logo\.png\?s=1/)
      probe_run_only(ID, fetch_flow(store, "/ping?webhook_url=https://hooks.acme.test"), origin)
      URI.decode_www_form(origin.wire[-1].lines.first).should match(/webhook_url=https:\/\/gq[0-9a-f]{8}\.invalid\//)
    end
  end

  it "asks about a host without a scheme, with the port and the path that stand behind it" do
    with_store do |store|
      {"/check?host=db.internal:5432"           => "host=%s:5432",
       "/check?host=10.0.0.5:8080"              => "host=%s:8080",
       "/check?host=localhost:3000"             => "host=%s:3000",
       "/preview?url=www.acme.test/blog/3?id=3" => "url=%s/blog/3?id=3",
       "/check?host=db.internal"                => "host=%s",
      }.each do |target, sent|
        origin = answering(->(h : String) { "getaddrinfo ENOTFOUND #{h}" })
        probe_run_only(ID, fetch_flow(store, target), origin).size.should eq(1), target
        URI.decode_www_form(origin.wire[0].lines.first).gsub(/gq[0-9a-f]{8}\.invalid/, "%s").should contain("?#{sent} "), target
      end
      {"/check?host=red desk/lamp", "/check?host=12:30", "/notes?url=a.b c", "/check?name=db.internal:5432"}.each { |target| rule.plan(fetch_flow(store, target)).should be_nil, target }
    end
  end

  it "asks for the captured request again when the message leaves the host out" do
    with_store do |store|
      origin = answering(->(_h : String) { "&lt;urlopen error [Errno -2] Name or service not known&gt;" })
      probe_run_only(ID, fetch_flow(store), origin).map(&.code).should eq([ID])
      origin.wire.size.should eq(2)
      java = answering(->(_h : String) { "java.net.ConnectException caused by java.nio.channels.UnresolvedAddressException" })
      probe_run_only(ID, fetch_flow(store), java).map(&.code).should eq([ID])
      ["Socket error: getaddrinfo: Name or service not known", "Could not resolve hostname", "Couldn&#39;t resolve host name"].each do |words|
        probe_run_only(ID, fetch_flow(store), answering(->(_h : String) { words })).map(&.code).should eq([ID]), words
      end
      # The same message for the captured URL is an outage.
      broken = ProbeSimOrigin.new(->(_req : String) { {"502 Bad Gateway", "", "[Errno -2] Name or service not known"} })
      probe_run_only(ID, fetch_flow(store), broken).should be_empty
      broken.wire.size.should eq(2)
    end
  end

  {
    "the value printed back"               => ->(h : String) { "<input value=\"https://#{h}/a\"><p>saved</p>" },
    "a page that says it is not allowed"   => ->(h : String) { "<p>The host #{h} is not allowed</p>" },
    "a heading over a form with the value" => ->(h : String) { "<h1>Could not resolve host</h1><input value=\"https://#{h}/a\">" },
    "a check of the name's form"           => ->(h : String) { %({"error":"Bad hostname","url":"https://#{h}/a"}) },
    "a heading in the line above"          => ->(h : String) { "Could not resolve host\nhttps://#{h}/a" },
    "a list of machines without it"        => ->(h : String) { %({"error":"no such host","host":"#{h}"}) },
    "a page about looking it up"           => ->(h : String) { "<p>Whois lookup #{h}: not registered</p>" },
    "a general error"                      => ->(_h : String) { "<p>Could not load the image</p>" },
  }.each do |what, message|
    it "does not flag #{what}" do
      with_store do |store|
        origin = answering(message)
        probe_run_only(ID, fetch_flow(store), origin).should be_empty
        origin.wire.size.should eq(1)
      end
    end
  end

  it "does not flag a page that spoke of failed lookups before" do
    with_store do |store|
      flow = fetch_flow(store, body: "<p>getaddrinfo ENOTFOUND old.example</p>")
      probe_run_only(ID, flow, answering(->(h : String) { "getaddrinfo ENOTFOUND #{h}" })).should be_empty
    end
  end

  it "leaves the parameters alone that say where the browser goes next" do
    with_store do |store|
      flow = fetch_flow(store, "/login?return_url=https://acme.test/home")
      rule.dedup_key(flow).should be_nil
      rule.plan(flow).should be_nil
      asked = fetch_flow(store)
      rule.dedup_key(asked).should eq(rule.plan(asked).not_nil!.dedup_key)
    end
  end

  it "does not take an application's own lookup for one of a name server" do
    with_store do |store|
      ["Domain name not found: %s is not in your account", "Failed to resolve &quot;%s&quot; to a site of yours",
       "Failed to resolve 'https://%s/x' to a known project"].each do |message|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: "/f?url=https://a.test/x", body: "<p>ok</p>")
        origin = ProbeSimOrigin.new(->(req : String) {
          host = req.lines.first[/gq[0-9a-f]{8}\.invalid/]? || "a.test"
          {"200 OK", "Content-Type: text/html\r\n", "<p>#{message.gsub("%s") { host }}</p>"}
        })
        probe_run_only("ssrf_error", flow, origin).should be_empty, message
        origin.wire.size.should be >= 1
      end
    end
  end
end
