require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private def go_flow(store, target : String, location : String)
  probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: #{location}\r\n\r\n", target: target, status: 302)
end

private def redirecting(name : String, &to : String -> String) : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    value = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])[name]
    {"302 Found", "Location: #{to.call(value)}\r\n", ""}
  })
end

describe A::OpenRedirect do
  it "asks the parameter that holds the path or the URL, not a word or a host that equals it" do
    with_store do |store|
      { {"/login?tab=home&next=/home", "/home", "next"},
       {"/login?tab=home&next=/home", "https://acme.test/home", "next"},
       {"/login?client=app.example.com&to=https://app.example.com/cb", "https://app.example.com/cb", "to"},
       {"/login?shop=acme.test&next=/cart", "https://acme.test/cart", "next"},
       {"/login?tab=home&x=1", "/home", "tab"},
       {"/sso?site=shop.example.org/&redirect=https://shop.example.org/cb", "https://shop.example.org/cb", "redirect"},
       {"/go?ref=shop.example.org/deals&url=https://shop.example.org/deals", "https://shop.example.org/deals", "url"},
       {"/go?ref=shop.example.org&url=shop.example.org/deals", "https://shop.example.org/deals", "url"},
      }.each do |target, location, name|
        A::OpenRedirect.new.plan(go_flow(store, target, location)).not_nil!.params.map(&.name).should eq([name]), target
      end
    end
  end

  # What `new URL(next, origin)` builds looks the same as `origin + next`.
  it "asks behind a slash and a backslash too when the Location names the own origin" do
    with_store do |store|
      resolved = redirecting("next") do |v|
        local = v.starts_with?('/') && !v.starts_with?("//")
        local && v[1]? == '\\' ? "https://#{v[2..]}/" : "https://acme.test/home"
      end
      dets = probe_run_only("open_redirect", go_flow(store, "/login?next=/home", "https://acme.test/home"), resolved)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (backslash)"])
      resolved.wire.size.should eq(3)
    end
  end

  # `"https://acme.test" + next`: only what turns the prefix into a user name leaves the host.
  it "leaves an origin the application wrote in front of the value" do
    with_store do |store|
      flow = go_flow(store, "/login?next=/home", "https://acme.test/home")
      origin = redirecting("next") { |v| "https://acme.test#{v}" }
      dets = probe_run_only("open_redirect", flow, origin)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (userinfo)"])
      origin.wire.size.should eq(4)
      slash = redirecting("next") { |v| "https://acme.test/#{v.lchop('/')}" }
      probe_run_only("open_redirect", flow, slash).should be_empty
      other = go_flow(store, "/login?next=/home", "/home")
      String.new(A::OpenRedirect.new.plan(other).not_nil!.followups[2]).should start_with("GET /login?next=////gori-redir-probe.example ")
    end
  end

  # `urlsplit(next).netloc`, `URI(next).host` and `new URI(next).getHost()`, which find no host behind
  # four slashes, and refuse a backslash.
  it "asks behind four slashes where the application writes the path as it is" do
    with_store do |store|
      flow = go_flow(store, "/login?next=/home", "/home")
      hostless = redirecting("next") { |v| v.starts_with?("////") || !(v.includes?("//") || v.includes?('\\')) ? v : "/" }
      dets = probe_run_only("open_redirect", flow, hostless)
      dets.map(&.evidence).should eq(["param `next` redirected to gori-redir-probe.example (four slashes)"])
      hostless.wire.size.should eq(4)
      strict = redirecting("next") { |v| v.matches?(/\A\/(?![\/\\])/) ? v : "/" }
      probe_run_only("open_redirect", flow, strict).should be_empty
    end
  end

  it "asks a file name for a URL, though it is spelled like a host" do
    with_store do |store|
      {"home.php", "/home.php"}.each do |location|
        origin = redirecting("url") { |v| v }
        probe_run_only("open_redirect", go_flow(store, "/go?url=home.php", location), origin).size.should eq(1), location
        origin.wire[0].should start_with("GET /go?url=https%3A%2F%2Fgori-redir-probe.example")
      end
    end
  end

  it "asks a parameter that holds a bare host for the probe host" do
    with_store do |store|
      flow = go_flow(store, "/out?to=example.com", "https://example.com/")
      any = redirecting("to") { |v| "https://#{v}/" }
      probe_run_only("open_redirect", flow, any).map(&.evidence).should eq(["param `to` redirected to gori-redir-probe.example"])
      any.wire.size.should eq(1)
      prefix = redirecting("to") { |v| v.starts_with?("example.com") ? "https://#{v}/" : "/" }
      probe_run_only("open_redirect", flow, prefix).map(&.evidence)
        .should eq(["param `to` redirected to example.com.gori-redir-example.com (look-alike)"])
      listed = redirecting("to") { |v| v == "example.com" ? "https://example.com/" : "/" }
      probe_run_only("open_redirect", flow, listed).should be_empty
      listed.wire.size.should eq(3)
    end
  end

  # `…gori-redir-acme.test.acme.test` is a host of the target's own.
  it "leaves a look-alike the application put its own domain behind" do
    with_store do |store|
      flow = go_flow(store, "/out?next=https://acme.test/x", "https://acme.test/x")
      own = redirecting("next") { |v| "https://#{v.split("//").last.partition('/')[0]}.acme.test/" }
      probe_run_only("open_redirect", flow, own).should be_empty
    end
  end

  it "asks about the home page when the name says where to go and the Location is nothing else" do
    with_store do |store|
      any = redirecting("next") { |v| v }
      probe_run_only("open_redirect", go_flow(store, "/login?lang=en&next=%2F", "/"), any).size.should eq(1)
      rule = A::OpenRedirect.new
      { {"/login?path=/", "/"}, {"/login?next=/", "/home"} }.each do |target, location|
        rule.plan(go_flow(store, target, location)).should be_nil, target
      end
      # One that accounts for more of the Location still wins.
      rule.plan(go_flow(store, "/login?next=/&to=/", "/")).not_nil!.params.map(&.name).should eq(["next"])
    end
  end

  # "You are being redirected" pages, which answer 200.
  it "follows a page that refreshes to the parameter, by a header or a meta element" do
    with_store do |store|
      html = "Content-Type: text/html\r\n"
      to = "https://app.example.com/cb"
      pages = {
        "header"          => ->(v : String) { {"200 OK", "Refresh: 0; url=#{v}\r\n", "moved"} },
        "header, no url=" => ->(v : String) { {"200 OK", "Refresh: 1;#{v}\r\n", "moved"} },
        "meta"            => ->(v : String) { {"200 OK", html, %(<head><meta charset="utf-8"><meta http-equiv="refresh" content="0;url=#{HTML.escape(v)}"></head>)} },
        "meta, quoted"    => ->(v : String) { {"200 OK", html, %(<META content='.5; URL="#{v}"' HTTP-EQUIV=Refresh />)} },
        "beside a script" => ->(v : String) { {"200 OK", html, %(<script>go()</script><noscript><meta http-equiv="refresh" content="0;url=#{HTML.escape(v)}"></noscript>)} },
      }
      pages.each do |label, page|
        status, headers, body = page.call(to)
        flow = probe_capture_flow(store, "HTTP/1.1 #{status}\r\n#{headers}\r\n", target: "/out?lang=en&next=#{to}", body: body)
        rule = A::OpenRedirect.new
        rule.dedup_key(flow).should eq(rule.plan(flow).not_nil!.dedup_key), label
        answer = ->(allowed : Bool) {
          ProbeSimOrigin.new(->(req : String) {
            value = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["next"]
            page.call(allowed || value.starts_with?("https://app.example.com/") ? value : "/")
          })
        }
        dets = probe_run_only("open_redirect", flow, answer.call(true))
        dets.map { |d| {d.title, d.severity} }.should eq([{"Open redirect (parameter controls the page's refresh)", Gori::Store::Severity::High}]), label
        probe_run_only("open_redirect", flow, answer.call(false)).should be_empty, label
      end
    end
  end

  it "takes no other mention of the address for a refresh" do
    with_store do |store|
      to = "https://app.example.com/cb"
      {
        {"text/html", %(<p>You are leaving us.</p><a href="#{to}">Go on</a>)},
        {"text/html", %(<meta name="refresh" content="0;url=#{to}">)},
        {"text/html", %(<meta property="og:url" content="#{to}"><meta http-equiv="refresh" content="300">)},
        {"text/html", %(<!-- <meta http-equiv="refresh" content="0;url=#{to}"> -->)},
        {"text/html", %(<script>var t = '<meta http-equiv="refresh" content="0;url=#{to}">'</script>)},
        {"text/html", %(<template><p>x</p><meta http-equiv="refresh" content="0;url=#{to}"></template>)},
        {"text/html", %(<textarea><meta http-equiv="refresh" content="0;url=#{to}"></textarea>)},
        {"text/html", %(<xmp><meta http-equiv="refresh" content="0;url=#{to}"></xmp>)},
        {"text/html", %(<iframe src="/ad"><meta http-equiv="refresh" content="0;url=#{to}"></iframe>)},
        {"text/html", %(<pre>&lt;meta http-equiv="refresh" content="0;url=#{to}"&gt;</pre>)},
        {"application/json", %({"html":"<meta http-equiv='refresh' content='0;url=#{to}'>"})},
      }.each do |type, body|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", target: "/out?next=#{to}", body: body, content_type: type)
        A::OpenRedirect.new.plan(flow).should be_nil, body
      end
    end
  end

  it "rates a page that leaves time to read it as Low" do
    with_store do |store|
      flow = go_flow(store, "/out?next=https://acme.test/x", "https://acme.test/x")
      notice = ProbeSimOrigin.new(->(req : String) {
        value = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["next"]
        {"200 OK", "Content-Type: text/html\r\n", %(<p>You are leaving us.</p><meta http-equiv="refresh" content="15;url=#{value}">)}
      })
      det = probe_run_only("open_redirect", flow, notice).first
      det.severity.should eq(Gori::Store::Severity::Low)
      det.evidence.not_nil!.should contain("after 15 s")
    end
  end

  # `/search?q=` in EUC-KR, which is no UTF-8.
  it "reads a query and a page of any bytes" do
    with_store do |store|
      raw = String.new(Bytes[0xB0, 0xA1])
      { {"/search?q=#{raw}&next=https://a.example/x", nil}, {"/go?next=/caf%E9", "/caf%E9"} }.each do |target, location|
        flow = location ? go_flow(store, target, location) : probe_capture_flow(store,
          "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, body: %(#{raw}<meta http-equiv="refresh" content="0;url=https://a.example/x">))
        A::OpenRedirect.new.plan(flow).not_nil!.params.map(&.name).should eq(["next"]), target
      end
    end
  end

  # The gate reads every page with a query while the proxy waits.
  it "reads a page made to hold it up in no time" do
    with_store do |store|
      gap = " " * 32_000
      [%(<meta http-equiv=#{gap}>), %(<meta http-equiv="#{gap}), "<meta#{gap}>", "<meta " * 6000, "<!--" * 8000, "<script" * 5000,
       "<meta http-equiv=refresh#{" content='" * 3000}>", %(<meta http-equiv=refresh content="0#{gap}">), %(<meta http-equiv=refresh content="#{"1" * 30_000}">), "<meta#{" http-equiv=" * 2500}>"].each do |body|
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: "/p?next=a.b", body: "refresh#{body}")
        Time.measure { A::OpenRedirect.new.dedup_key(flow).should be_nil }.should be < 100.milliseconds, body[0, 30]
      end
    end
  end

  # A login host sends its visitor back to the site it belongs to.
  it "knows the parameter behind a Location on another host of the site" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: https://www.acme.test/cart\r\n\r\n", host: "login.acme.test",
        target: "/signin?next=/cart", status: 302)
      A::OpenRedirect.new.plan(flow).not_nil!.params.map(&.name).should eq(["next"])
      # The page moved, and names no parameter.
      moved = probe_capture_flow(store, "HTTP/1.1 301 Moved\r\nLocation: https://www.acme.test/cart\r\n\r\n", host: "acme.test",
        target: "/cart?next=/cart", status: 301)
      A::OpenRedirect.new.plan(moved).should be_nil
    end
  end

  it "takes a host with a port or a path and no scheme for one" do
    with_store do |store|
      {"app.example.com:8443", "app.example.com/cb", "app.example.com:8443/cb"}.each do |to|
        flow = go_flow(store, "/out?to=#{to}", "https://#{to}")
        origin = redirecting("to") { |v| "https://#{v}" }
        probe_run_only("open_redirect", flow, origin).size.should eq(1), to
      end
    end
  end
end
