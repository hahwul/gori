require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "exposed_files_active"

private GIT_CONFIG = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n[remote \"origin\"]\n\turl = git@example.test:acme/shop.git\n"
private DOTENV     = "APP_ENV=production\nDB_PASSWORD=hunter2-not-real\nREDIS_HOST=cache\n"
private INDEX      = "<!doctype html><html><body><div id=app>Acme shop loading</div></body></html>"

private SERVER_STATUS = "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 3.2 Final//EN\">\n<html><head>\n<title>Apache Status</title>\n</head><body>\n<h1>Apache Server Status for acme.test (via 10.0.0.5)</h1>\n"
private METRICS       = "# HELP up Whether the target is up.\n# TYPE up gauge\nup 1\n"
private ACTUATOR      = %({"_links":{"self":{"href":"https://acme.test/actuator","templated":false},"health":{"href":"https://acme.test/actuator/health","templated":false},"env":{"href":"https://acme.test/actuator/env","templated":false}}})
private PPROF         = "<html>\n<head>\n<title>/debug/pprof/</title>\n</head>\n<body>\n<a href=\"goroutine?debug=2\">full goroutine stack dump</a>\n</body>\n</html>"

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

private def leaky_origin
  ProbeSimOrigin.new(->(req : String) {
    case path_of(req)
    when "/.git/config" then {"200 OK", "Content-Type: text/plain\r\n", GIT_CONFIG}
    when "/.env"        then {"200 OK", "Content-Type: application/octet-stream\r\n", DOTENV}
    when "/.DS_Store"   then {"200 OK", "", "\u0000\u0000\u0000\u0001Bud1\u0000\u0000\u0010\u0000"}
    else                     {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}
    end
  })
end

private def page_flow(store, method = "GET", target = "/shop", port_host = "acme.test")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target, host: port_host,
    req_headers: "Cookie: sid=abc123\r\nAuthorization: Bearer opaque-token\r\nIf-None-Match: \"x1\"\r\nUser-Agent: Mozilla/5.0\r\n")
end

describe A::ExposedFiles do
  rule = A::ExposedFiles.new

  it "confirms each leftover file by its own signature and folds into exposed_config" do
    with_store do |store|
      origin = leaky_origin
      dets = probe_run_only(ID, page_flow(store), origin)
      dets.map(&.evidence).should eq([".git/config", ".env file", ".DS_Store"])
      dets.map(&.code).uniq!.should eq(["exposed_config"])
      dets.map(&.category).uniq!.should eq([Gori::Probe::Category::INFOLEAK])
      dets.first.url.should eq("https://acme.test/.git/config")
      dets.first.severity.should eq(Gori::Store::Severity::High)
      dets.last.severity.should eq(Gori::Store::Severity::Low)
      origin.wire.size.should eq(11)
      path_of(origin.wire.first).should match(/\A\/gori-[0-9a-f]{16}\.txt\z/)
      origin.wire.each do |w|
        w.should start_with("GET ")
        w.should_not contain("Cookie")
        w.should_not contain("Authorization")
        w.should_not contain("If-None-Match")
        w.should contain("User-Agent: Mozilla/5.0")
      end
    end
  end

  it "drops every hit on an origin whose random-path control already carries a signature" do
    with_store do |store|
      everywhere = ProbeSimOrigin.new(->(req : String) {
        extra = path_of(req).starts_with?("/gori-") ? "" : "Mirror of the deployment tree, kept for support staff review only."
        {"200 OK", "Content-Type: text/plain\r\n", GIT_CONFIG + DOTENV + extra}
      })
      probe_run_only(ID, page_flow(store), everywhere).should be_empty
    end
  end

  it "stays silent on a catch-all single-page app" do
    with_store do |store|
      spa = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/html\r\n", INDEX} })
      probe_run_only(ID, page_flow(store), spa).should be_empty
    end
  end

  it "does not count a served HTML page or an error page as the file" do
    with_store do |store|
      docs = ProbeSimOrigin.new(->(req : String) {
        case path_of(req)
        when "/.env"        then {"200 OK", "Content-Type: text/html\r\n", DOTENV}
        when "/.git/config" then {"403 Forbidden", "Content-Type: text/plain\r\n", GIT_CONFIG}
        else                     {"404 Not Found", "", "nope"}
        end
      })
      probe_run_only(ID, page_flow(store), docs).should be_empty
    end
  end

  it "is seeded by any well-formed capture, and always sends a bodiless anonymous GET" do
    with_store do |store|
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/graphql",
        req_headers: "Content-Type: application/json\r\nAccept: text/event-stream\r\nCookie: sid=abc123\r\n",
        req_body: %({"query":"{ me { id } }"}))
      rule.dedup_key(post).should eq(rule.dedup_key(page_flow(store)))
      origin = leaky_origin
      probe_run_only(ID, post, origin).size.should eq(3)
      origin.wire.each do |w|
        w.should start_with("GET ")
        w.should end_with("Accept: */*\r\n\r\n")
        w.should_not contain("Content-Type")
        w.should_not contain("Cookie")
        w.should_not contain("event-stream")
      end
      plan = rule.plan(page_flow(store, method: "HEAD")).not_nil!
      String.new(plan.followups.first).should start_with("GET /.git/config HTTP/1.1\r\n")
      obf = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Transfer-Encoding : chunked\r\n")
      rule.plan(obf).should be_nil
      rule.dedup_key(obf).should be_nil
    end
  end

  it "confirms each operations endpoint by its format and folds it into ops_endpoint_exposed" do
    with_store do |store|
      ops = ProbeSimOrigin.new(->(req : String) {
        case path_of(req)
        when "/server-status" then {"200 OK", "Content-Type: text/html; charset=ISO-8859-1\r\n", SERVER_STATUS}
        when "/metrics"       then {"200 OK", "Content-Type: text/plain; version=0.0.4; charset=utf-8\r\n", METRICS}
        when "/actuator"      then {"200 OK", "Content-Type: application/vnd.spring-boot.actuator.v3+json\r\n", ACTUATOR}
        when "/debug/pprof/"  then {"200 OK", "Content-Type: text/html; charset=utf-8\r\n", PPROF}
        else                       {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}
        end
      })
      dets = probe_run_only(ID, page_flow(store), ops)
      dets.map(&.evidence).should eq(["Apache server-status", "Prometheus metrics", "Spring Boot Actuator index", "Go pprof index"])
      dets.map(&.code).uniq!.should eq(["ops_endpoint_exposed"])
      dets.map(&.severity).should eq([Gori::Store::Severity::Medium, Gori::Store::Severity::Low, Gori::Store::Severity::Medium, Gori::Store::Severity::Medium])
      dets[1].url.should eq("https://acme.test/metrics")
      ops.wire.map { |w| path_of(w) }.should_not contain("/actuator/heapdump")
    end
  end

  it "does not take a page that only resembles an operations endpoint" do
    with_store do |store|
      lookalike = ProbeSimOrigin.new(->(req : String) {
        case path_of(req)
        when "/metrics"      then {"200 OK", "Content-Type: text/plain; charset=utf-8\r\n", METRICS}
        when "/actuator"     then {"200 OK", "Content-Type: application/hal+json\r\n", %({"_links":{"self":{"href":"https://acme.test/actuator"},"health":{"href":"https://acme.test/actuator/health"}}})}
        when "/debug/pprof/" then {"200 OK", "Content-Type: text/html\r\n", INDEX}
        else                      {"404 Not Found", "", "nope"}
        end
      })
      probe_run_only(ID, page_flow(store), lookalike).should be_empty
    end
  end

  it "drops every hit on an origin that answers any path with metrics" do
    with_store do |store|
      metrics = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/plain; version=0.0.4\r\n", METRICS} })
      probe_run_only(ID, page_flow(store), metrics).should be_empty
    end
  end

  it "probes each origin once" do
    with_store do |store|
      a = page_flow(store, target: "/shop?x=1")
      key = rule.dedup_key(a).not_nil!
      key.should eq("#{ID}|https://acme.test:443")
      key.should eq(rule.plan(a).not_nil!.dedup_key)
      seen = Set(String).new
      probe_run_only(ID, a, leaky_origin, seen: seen).size.should eq(3)
      again = leaky_origin
      probe_run_only(ID, page_flow(store, target: "/cart"), again, seen: seen).should be_empty
      again.wire.should be_empty
      rule.dedup_key(page_flow(store, port_host: "api.acme.test")).should_not eq(key)
    end
  end
end
