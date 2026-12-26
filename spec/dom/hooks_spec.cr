require "../support/store"
require "../../src/gori/dom"
require "../support/dom_reports"

private PAGE_HEAD = "GET /p?a=1 HTTP/1.1\r\nHost: app.test\r\nSec-Fetch-Dest: document\r\n" \
                    "Accept-Encoding: gzip, br\r\nIf-None-Match: \"e\"\r\n\r\n"
private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"

private def with_hooks(host : String? = "app.test", & : Gori::Dom::Hooks, Gori::Store ->)
  with_store do |store|
    scope = Gori::Scope.load(store)
    host.try { |h| scope.add("include", "host", h) }
    yield Gori::Dom::Hooks.new(scope, store), store
  end
end

private def page(hooks : Gori::Dom::Hooks, head : String = PAGE_HEAD, host : String = "app.test")
  hooks.page(head.to_slice, "https", host, 443)
end

describe Gori::Dom::Hooks do
  it "stays off until it is turned on, and needs an include rule" do
    with_hooks do |hooks, _|
      hooks.active?.should be_false
      page(hooks).should be_nil
      hooks.enable.should be_true
      page(hooks).should_not be_nil
      hooks.disable
      page(hooks).should be_nil
    end
    with_hooks(nil) do |hooks, _|
      hooks.enable.should be_false
      hooks.on?.should be_false
    end
  end

  it "takes a navigation in scope and asks for a body it can read" do
    with_hooks do |hooks, _|
      hooks.enable
      String.new(page(hooks).not_nil!.request_head(PAGE_HEAD.to_slice)).should eq(
        "GET /p?a=1 HTTP/1.1\r\nHost: app.test\r\nSec-Fetch-Dest: document\r\nAccept-Encoding: identity\r\n\r\n")
      page(hooks, host: "other.test").should be_nil
      page(hooks, PAGE_HEAD.sub("document", "empty")).should be_nil
      page(hooks, PAGE_HEAD.sub("document", "iframe")).should_not be_nil
      page(hooks, PAGE_HEAD.sub("GET", "HEAD")).should be_nil
      page(hooks, PAGE_HEAD.sub("Host: ", "X:\r\n folded\r\nHost: ")).should be_nil
      # Plain http carries no Sec-Fetch-Dest. A navigation and a jQuery `.load()` differ in Accept.
      page(hooks, PAGE_HEAD.sub("Sec-Fetch-Dest: document", "Accept: text/html,application/xhtml+xml,*/*;q=0.8")).should_not be_nil
      page(hooks, PAGE_HEAD.sub("Sec-Fetch-Dest: document", "Accept: text/html, */*; q=0.01")).should be_nil
    end
  end

  # The page is changed on the wire, so a rule that spells the port has to be read as one.
  it "keeps to a rule that names a port" do
    hooked = ->(rules : Array({String, String})) do
      taken = nil
      with_store do |store|
        scope = Gori::Scope.load(store)
        rules.each { |(kind, pattern)| scope.add(kind, "string", pattern) }
        hooks = Gori::Dom::Hooks.new(scope, store)
        hooks.enable
        taken = {443, 8443}.map { |port| !hooks.page(PAGE_HEAD.to_slice, "https", "app.test", port).nil? }
      end
      taken
    end
    hooked.call([{"include", "app.test/"}]).should eq({true, true})
    hooked.call([{"include", "app.test/"}, {"exclude", "app.test:8443/p"}]).should eq({true, false})
    hooked.call([{"include", "https://app.test:8443/"}]).should eq({false, true})
    hooked.call([{"include", "https://app.test:8443/"}, {"exclude", "app.test/p"}]).should eq({false, false})
    # The default port too, which the address a rule is judged on never spells. In an exclude it
    # reads as no port at all, as it does to the Sandbox.
    hooked.call([{"include", "https://app.test:443/"}]).should eq({true, false})
    hooked.call([{"include", "app.test/"}, {"exclude", "https://app.test:443/p"}]).should eq({false, false})
  end

  it "takes an HTML response and says why it left another alone" do
    with_hooks do |hooks, _|
      hooks.enable
      {
        "#{HTML_HEAD}\r\n"                                                  => {true, "with gori's script added"},
        "HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\n\r\n"         => {true, "with gori's script added"},
        "HTTP/1.1 302 Found\r\nContent-Type: text/html\r\n\r\n"             => {false, nil},
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"         => {false, nil},
        "HTTP/1.1 200 OK\r\nContent-Type: application/xhtml+xml\r\n\r\n"    => {false, "it is XHTML"},
        "HTTP/1.1 200 OK\r\nContent-Type: text/html;charset=UTF-16\r\n\r\n" => {false, "it is utf-16"},
        "#{HTML_HEAD}Content-Encoding: gzip\r\n\r\n"                        => {false, "compressed it"},
        "#{HTML_HEAD}Content-Disposition: attachment\r\n\r\n"               => {false, "downloads it"},
        "#{HTML_HEAD}X: a\n b\r\n\r\n"                                      => {false, "malformed"},
      }.each do |head, (taken, note)|
        page = page(hooks).not_nil!
        page.takes?(head.to_slice).should eq(taken), head
        note ? page.note.to_s.should(contain(note)) : page.note.should(be_nil)
      end
    end
  end

  it "allows its script in the policy, turns caching off and adds the script" do
    with_hooks do |hooks, _|
      hooks.enable
      page = page(hooks).not_nil!
      head = "#{HTML_HEAD}Cache-Control: max-age=60\r\nContent-Security-Policy: default-src 'none'\r\n" \
             "Content-Security-Policy-Report-Only: script-src 'self'\r\nContent-Length: 6\r\n\r\n".to_slice
      page.takes?(head).should be_true
      edited = String.new(page.response_head(head))
      edited.should_not contain("max-age")
      edited.should contain("Content-Security-Policy: default-src 'none'; script-src #{hooks.script.csp_hash}; " \
                            "connect-src app.test#{hooks.script.path}\r\n")
      edited.should contain("Report-Only: script-src 'self' #{hooks.script.csp_hash}\r\n")
      edited.should end_with("Content-Length: 6\r\nCache-Control: no-store\r\n\r\n")
      String.new(page.response_body(head, "<head>".to_slice)).should eq("<head>#{hooks.script.tag}")
    end
  end

  it "falls back to 'self' for a host CSP cannot spell" do
    Gori::Dom::Hooks.report_source("[::1]:8443", "/x").should eq("'self'")
    Gori::Dom::Hooks.report_source("a.test; script-src *", "/x").should eq("'self'")
    Gori::Dom::Hooks.report_source("a.test:8443", "/x").should eq("a.test:8443/x")
  end

  it "stores a report from this session, and only that" do
    with_hooks do |hooks, store|
      hooks.enable
      body = %({"e":[{"k":"innerHTML","f":"hash:name","v":"x","u":"https://app.test/p","n":2}]}).to_slice
      stale = "/__gori_dom/#{"0" * 32}"
      hooks.report?(stale).should be_true
      hooks.report?("http://app.test#{hooks.script.path}").should be_true
      hooks.report(stale, "https", "app.test", 443, body)
      hooks.report(hooks.script.path, "https", "other.test", 443, body)
      hooks.report(hooks.script.path, "https", "app.test", 8443, body)
      hooks.report(hooks.script.path, "https", "app.test", 8443, body)
      await_reports(hooks, 2)
      store.dom_event_count(Gori::Dom::Kind::Sink).should eq(1)
      row = store.dom_events(Gori::Dom::Kind::Sink).first
      row.page.should eq("https://app.test:8443/p")
      row.hits.should eq(4)
      hooks.reports.should eq(2)
      hooks.report(hooks.script.path, "https", "app.test", 443, "{".to_slice)
      hooks.report(hooks.script.path, "https", "app.test", 443, body)
      await_reports(hooks, 3)
      hooks.reports.should eq(3)
    end
  end

  it "stores the pages a report shows under the origin it was sent to" do
    with_hooks do |hooks, store|
      hooks.enable
      store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "app.test", port: 8443,
        method: "GET", target: "/app?x=1", http_version: "HTTP/1.1", head: "GET /app?x=1 HTTP/1.1\r\n\r\n".to_slice,
        source: Gori::FlowSource::Kind::Proxy))
      hooks.report(hooks.script.path, "https", "app.test", 8443, %({"d":"/app","r":["/app/users","/app#/orders"]}).to_slice)
      await_reports(hooks, 1)
      store.page_routes[0].map(&.url).should eq(["https://app.test:8443/app#/orders", "https://app.test:8443/app/users"])
      store.dom_event_count(Gori::Dom::Kind::Sink).should eq(0)
    end
  end

  it "stores what it took when the session ends right after" do
    with_hooks do |hooks, store|
      hooks.enable
      5.times { hooks.report(hooks.script.path, "https", "app.test", 443, %({"e":[{"k":"innerHTML","v":"x"}]}).to_slice) }
      store.close
      store.dom_events(Gori::Dom::Kind::Sink).map(&.hits).should eq([5])
    end
  end

  # Over HTTP/2 the caller is the fiber that reads every stream of the connection.
  it "takes reports without waiting for the store, and stores them all in order" do
    with_hooks do |hooks, store|
      hooks.enable
      hooks.report(hooks.script.path, "https", "app.test", 443, %({"e":[{"k":"innerHTML","v":"first"}]}).to_slice)
      store.dom_event_count(Gori::Dom::Kind::Sink).should eq(0) # nothing has run but this fiber
      total = Gori::Dom::Hooks::INBOX * 2                       # more than it holds: the caller waits, nothing is lost
      total.times do |i|
        hooks.report(hooks.script.path, "https", "app.test", 443, %({"e":[{"k":"innerHTML","v":"v#{i}"}]}).to_slice)
      end
      await_reports(hooks, total + 1)
      row = store.dom_events(Gori::Dom::Kind::Sink).first
      {row.hits, row.value}.should eq({total + 1, "v#{total - 1}"})
    end
  end
end
