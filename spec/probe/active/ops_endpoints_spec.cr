require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "ops_endpoints_active"

private METRICS  = "# HELP up Whether the target is up.\n# TYPE up gauge\nup 1\n"
private ACTUATOR = %({"_links":{"self":{"href":"https://acme.test/actuator","templated":false},) +
                   %("health":{"href":"https://acme.test/actuator/health","templated":false},) +
                   %("env":{"href":"https://acme.test/actuator/env","templated":false}}})
private PPROF = "<html>\n<head>\n<title>/debug/pprof/</title>\n</head>\n<body>\n<a href=\"goroutine?debug=2\">full goroutine stack dump</a>\n</body>\n</html>"
private INDEX = "<!doctype html><html><body><div id=app>Acme shop loading</div></body></html>"

private def path_of(req : String) : String
  req.lines.first.split(' ')[1]
end

private def ops_origin
  ProbeSimOrigin.new(->(req : String) {
    case path_of(req)
    when "/metrics"      then {"200 OK", "Content-Type: text/plain; version=0.0.4; charset=utf-8\r\n", METRICS}
    when "/actuator"     then {"200 OK", "Content-Type: application/vnd.spring-boot.actuator.v3+json\r\n", ACTUATOR}
    when "/debug/pprof/" then {"200 OK", "Content-Type: text/html; charset=utf-8\r\n", PPROF}
    else                      {"404 Not Found", "Content-Type: text/html\r\n", "<h1>Not Found</h1>"}
    end
  })
end

private def page_flow(store, method = "GET", target = "/shop", host = "acme.test")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: method, target: target, host: host,
    req_headers: "Cookie: sid=abc123\r\nAuthorization: Bearer opaque-token\r\nUser-Agent: Mozilla/5.0\r\n")
end

describe A::OpsEndpoints do
  rule = A::OpsEndpoints.new

  it "confirms each endpoint by its format and folds into ops_endpoint_exposed" do
    with_store do |store|
      origin = ops_origin
      dets = probe_run_only(ID, page_flow(store), origin)
      dets.map { |d| {d.evidence, d.severity, d.url} }.should eq([
        {"Prometheus metrics", Gori::Store::Severity::Low, "https://acme.test/metrics"},
        {"Spring Boot Actuator index", Gori::Store::Severity::Medium, "https://acme.test/actuator"},
        {"Go pprof index", Gori::Store::Severity::Medium, "https://acme.test/debug/pprof/"},
      ])
      dets.map(&.code).uniq!.should eq(["ops_endpoint_exposed"])
      dets.map(&.category).uniq!.should eq([Gori::Probe::Category::INFOLEAK])
      rule.requests_per_flow.should eq(1..4)
      origin.wire.size.should eq(4)
      path_of(origin.wire.first).should match(/\A\/gori-[0-9a-f]{16}\.txt\z/)
      origin.wire.map { |w| path_of(w) }[1..].should eq(["/metrics", "/actuator", "/debug/pprof/"])
      origin.wire.each do |w|
        w.should start_with("GET ")
        w.should_not contain("Cookie")
        w.should_not contain("Authorization")
      end
    end
  end

  it "rates an actuator index that adds only prometheus as the metrics page" do
    with_store do |store|
      base = "https://acme.test/actuator"
      body = %({"_links":{"self":{"href":"#{base}","templated":false},"health":{"href":"#{base}/health","templated":false},) +
             %("prometheus":{"href":"#{base}/prometheus","templated":false}}})
      origin = ProbeSimOrigin.new(->(req : String) {
        path_of(req) == "/actuator" ? {"200 OK", "Content-Type: application/vnd.spring-boot.actuator.v3+json\r\n", body} : {"404 Not Found", "", "nope"}
      })
      probe_run_only(ID, page_flow(store), origin).map { |d| {d.evidence, d.severity} }.should eq([
        {"Spring Boot Actuator index", Gori::Store::Severity::Low},
      ])
    end
  end

  it "does not take a page that only resembles an operations endpoint" do
    with_store do |store|
      lookalike = ProbeSimOrigin.new(->(req : String) {
        case path_of(req)
        when "/metrics"      then {"200 OK", "Content-Type: text/plain; charset=utf-8\r\n", "# Metrics\nuptime 1\n"}
        when "/actuator"     then {"200 OK", "Content-Type: application/hal+json\r\n", %({"_links":{"self":{"href":"https://acme.test/actuator"},"health":{"href":"https://acme.test/actuator/health"}}})}
        when "/debug/pprof/" then {"200 OK", "Content-Type: text/html\r\n", INDEX}
        else                      {"404 Not Found", "", "nope"}
        end
      })
      probe_run_only(ID, page_flow(store), lookalike).should be_empty
    end
  end

  # An application that prints the page itself seldom sets the exposition type.
  it "reads metrics by their format, whatever type they come with" do
    with_store do |store|
      {"text/plain; charset=utf-8", "text/html; charset=utf-8"}.each do |type|
        origin = ProbeSimOrigin.new(->(req : String) {
          path_of(req) == "/metrics" ? {"200 OK", "Content-Type: #{type}\r\n", METRICS} : {"404 Not Found", "", "nope"}
        })
        probe_run_only(ID, page_flow(store), origin).map(&.evidence).should eq(["Prometheus metrics"]), type
      end
    end
  end

  it "does not count an endpoint answered with an error status" do
    with_store do |store|
      denied = ProbeSimOrigin.new(->(req : String) {
        path_of(req) == "/metrics" ? {"403 Forbidden", "Content-Type: text/plain; version=0.0.4\r\n", METRICS} : {"404 Not Found", "", "nope"}
      })
      probe_run_only(ID, page_flow(store), denied).should be_empty
    end
  end

  it "drops every hit on an origin that answers any path with metrics" do
    with_store do |store|
      metrics = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/plain; version=0.0.4\r\n", METRICS} })
      probe_run_only(ID, page_flow(store), metrics).should be_empty
    end
  end

  it "stays silent on a catch-all single-page app" do
    with_store do |store|
      spa = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/html\r\n", INDEX} })
      probe_run_only(ID, page_flow(store), spa).should be_empty
    end
  end

  it "is seeded by any well-formed capture, and probes each origin once" do
    with_store do |store|
      a = page_flow(store, target: "/shop?x=1")
      key = rule.dedup_key(a).not_nil!
      key.should eq("#{ID}|https://acme.test:443")
      key.should eq(rule.plan(a).not_nil!.dedup_key)
      key.should_not eq(A::ExposedFiles.new.dedup_key(a))
      rule.dedup_key(page_flow(store, method: "POST")).should eq(key)
      seen = Set(String).new
      probe_run_only(ID, a, ops_origin, seen: seen).size.should eq(3)
      again = ops_origin
      probe_run_only(ID, page_flow(store, target: "/cart"), again, seen: seen).should be_empty
      again.wire.should be_empty
      rule.dedup_key(page_flow(store, host: "api.acme.test")).should_not eq(key)
      obf = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", req_headers: "Transfer-Encoding : chunked\r\n")
      rule.plan(obf).should be_nil
    end
  end
end
