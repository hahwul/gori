require "../../spec_helper"
require "../../support/probe_harness"

private alias Ops = Gori::Probe::Passive::OpsEndpoint

private PROM_CT = "text/plain; version=0.0.4; charset=utf-8"
private PROM    = "# HELP go_gc_duration_seconds A summary of the pause duration of garbage collection cycles.\n" \
                  "# TYPE go_gc_duration_seconds summary\n" \
                  "go_gc_duration_seconds{quantile=\"0\"} 2.4291e-05\n" \
                  "go_gc_duration_seconds{quantile=\"1\"} 0.000131\n" \
                  "go_gc_duration_seconds_sum 0.00123\n" \
                  "go_gc_duration_seconds_count 12\n" \
                  "# HELP go_goroutines Number of goroutines that currently exist.\n" \
                  "# TYPE go_goroutines gauge\n" \
                  "go_goroutines 8\n"
private OPENMETRICS = "# TYPE http_requests counter\n# HELP http_requests Requests served.\n" \
                      "http_requests_total{code=\"200\",path=\"/a}b \\\"q\\\"\"} 1027 1700000000\n# EOF\n"
private HISTOGRAM = "# HELP rpc_seconds RPC latency.\n# TYPE rpc_seconds histogram\nrpc_seconds_bucket{le=\"0.1\"} 4\nrpc_seconds_bucket{le=\"+Inf\"} 5\n"
private BIG_PROM  = PROM + (1..3000).map { |i| "go_memstats_series_#{i} #{i}\n" }.join

private PPROF = "<html>\n<head>\n<title>/debug/pprof/</title>\n<style>\n.profile-name{\n\tdisplay:inline-block;\n\twidth:6rem;\n}\n</style>\n" \
                "</head>\n<body>\n/debug/pprof/\n<br>\n<p>Set debug=1 as a query parameter to export in legacy text format</p>\n<br>\n" \
                "Types of profiles available:\n<table>\n<thead><td>Count</td><td>Profile</td></thead>\n" \
                "<tr><td>0</td><td><a href='allocs?debug=1'>allocs</a></td></tr>\n" \
                "<tr><td>8</td><td><a href='goroutine?debug=1'>goroutine</a></td></tr>\n" \
                "</table>\n<a href=\"goroutine?debug=2\">full goroutine stack dump</a>\n<br>\n<p>\nProfile Descriptions:\n<ul>\n</ul>\n</p>\n</body>\n</html>"
private PPROF_BLOG = "<!doctype html><html><head><title>Profiling Go services with /debug/pprof/</title></head><body><article>" \
                     "<p>Open <code>/debug/pprof/</code>; the index ends with a link like " \
                     "<a href=\"goroutine?debug=2\">full goroutine stack dump</a>.</p>" \
                     "<pre>&lt;html&gt;\n&lt;head&gt;\n&lt;title&gt;/debug/pprof/&lt;/title&gt;</pre></article></body></html>"

private EXPVAR = "{\n\"cmdline\": [\"/srv/api\",\"-listen=:8080\"],\n" \
                 "\"memstats\": {\"Alloc\":1234,\"TotalAlloc\":5678,\"BySize\": [{\"Size\":0,\"Mallocs\":0,\"Frees\":0}]}\n}\n"
private EXPVAR_USER = "{\n\"build\": \"abc123\",\n\"cmdline\": [\"/srv/api\"],\n\"memstats\": {\"Alloc\":1},\n\"requests\": 42\n}\n"

private NGINX = "Active connections: 291 \nserver accepts handled requests\n 16630948 16630948 31070465 \nReading: 6 Writing: 179 Waiting: 106 \n"

private FPM = "pool:                 www\nprocess manager:      dynamic\nstart time:           08/Jan/2026:10:00:00 +0000\n" \
              "start since:          1234\naccepted conn:        100\nlisten queue:         0\nmax listen queue:     0\n"
private FPM_JSON = %({"pool":"www","process manager":"ondemand","start time":1767866400,"start since":1234,"accepted conn":100,"listen queue":0})

private APACHE = "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 3.2 Final//EN\">\n<html><head>\n<title>Apache Status</title>\n</head><body>\n" \
                 "<h1>Apache Server Status for acme.test (via 10.0.0.5)</h1>\n\n<dl><dt>Server Version: Apache/2.4.58 (Unix)</dt>\n"

private ACTUATOR_CT = "application/vnd.spring-boot.actuator.v3+json"
private ACTUATOR    = %({"_links":{"self":{"href":"https://acme.test/actuator","templated":false},) +
                      %("health":{"href":"https://acme.test/actuator/health","templated":false},) +
                      %("health-path":{"href":"https://acme.test/actuator/health/{*path}","templated":true},) +
                      %("env":{"href":"https://acme.test/actuator/env","templated":false},) +
                      %("heapdump":{"href":"https://acme.test/actuator/heapdump","templated":false}}})
private ACTUATOR_DEFAULT = %({"_links":{"self":{"href":"https://acme.test/actuator","templated":false},) +
                           %("health":{"href":"https://acme.test/actuator/health","templated":false},) +
                           %("info":{"href":"https://acme.test/actuator/info","templated":false}}})
private HAL = %({"_links":{"self":{"href":"https://acme.test/api/orders/1"},"items":{"href":"https://acme.test/api/orders/1/items"},) +
              %("customer":{"href":"https://acme.test/api/customers/7"}}})
private HAL_LOOKALIKE = %({"_links":{"self":{"href":"https://acme.test/api"},"metrics":{"href":"https://acme.test/reports/metrics"},) +
                        %("env":{"href":"https://acme.test/reports/env"}}})

private def hprof(id_size = 8_u8, lead = "")
  String.new(lead.to_slice + "JAVA PROFILE 1.0.2".to_slice + Bytes[0, 0, 0, 0, id_size, 0, 0, 1, 0x8c, 0xff, 0xfe, 0x01, 0x02, 0xc3, 0x28])
end

# {row, Content-Type, body, status, extra response header lines, expected evidence or nil}
private ROWS = [
  {"Prometheus from a Go client", PROM_CT, PROM, 200, "", "Prometheus metrics"},
  {"Prometheus with the escaping parameter", "text/plain; version=0.0.4; charset=utf-8; escaping=underscores", PROM, 200, "", "Prometheus metrics"},
  {"OpenMetrics with a `}` and escaped quotes inside a label", "application/openmetrics-text; version=1.0.0; charset=utf-8", OPENMETRICS, 200, "", "Prometheus metrics"},
  {"a histogram whose first sample is a _bucket", PROM_CT, HISTOGRAM, 200, "", "Prometheus metrics"},
  {"Prometheus over the body cap", PROM_CT, BIG_PROM, 200, "", "Prometheus metrics"},
  {"Prometheus with CRLF lines", PROM_CT, PROM.gsub("\n", "\r\n"), 200, "", "Prometheus metrics"},
  {"Prometheus carrying a non-UTF-8 label byte", PROM_CT, String.new(PROM.to_slice + "go_info{v=\"\xff\"} 1\n".to_slice), 200, "", "Prometheus metrics"},
  {"Go pprof index", "text/html; charset=utf-8", PPROF, 200, "", "Go pprof index"},
  {"Go expvar", "application/json; charset=utf-8", EXPVAR, 200, "", "Go expvar"},
  {"Go expvar with an app var sorted before cmdline", "application/json; charset=utf-8", EXPVAR_USER, 200, "", "Go expvar"},
  {"nginx stub_status", "text/plain", NGINX, 200, "", "nginx stub_status"},
  {"PHP-FPM status", "text/plain;charset=UTF-8", FPM, 200, "", "PHP-FPM status"},
  {"PHP-FPM status, json form", "application/json", FPM_JSON, 200, "", "PHP-FPM status"},
  {"Apache server-status", "text/html; charset=ISO-8859-1", APACHE, 200, "", "Apache server-status"},
  {"Spring Boot Actuator index listing env and heapdump", ACTUATOR_CT, ACTUATOR, 200, "", "Spring Boot Actuator index"},
  {"Actuator index under plain json, a custom base path", "application/json", ACTUATOR.gsub("/actuator", "/manage"), 200, "", "Spring Boot Actuator index"},
  {"JVM heap dump", "application/octet-stream", hprof, 200, "", "JVM heap dump"},
  {"JVM heap dump with 4-byte identifiers", nil, hprof(4_u8), 200, "", "JVM heap dump"},
  {"JVM heap dump served as an attachment", "application/octet-stream", hprof, 200, "Content-Disposition: attachment; filename=\"heapdump\"\r\n", "JVM heap dump"},

  {"metrics quoted in an HTML <pre>", "text/html", "<html><body><pre>#{PROM}</pre></body></html>", 200, "", nil},
  {"a Prometheus file as a code host's raw view", "text/plain; charset=utf-8", PROM, 200, "", nil},
  {"a Prometheus file as a download", PROM_CT, PROM, 200, "Content-Disposition: attachment; filename=metrics.txt\r\n", nil},
  {"a Prometheus file under a sandbox CSP", PROM_CT, PROM, 200, "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; sandbox\r\n", nil},
  {"a sample of another metric after # TYPE", PROM_CT, "# HELP a A.\n# TYPE a counter\nb 1\n", 200, "", nil},
  {"a non-numeric sample value", PROM_CT, "# TYPE a gauge\na hello\n", 200, "", nil},
  {"a series that is not one of the declared metric's", PROM_CT, "# TYPE a counter\na_other 1\n", 200, "", nil},
  {"a first comment that is neither HELP nor TYPE", PROM_CT, "# generated by a tool\n# TYPE a gauge\na 1\n", 200, "", nil},
  {"an unknown metric type", PROM_CT, "# TYPE a widget\na 1\n", 200, "", nil},
  {"a shell script under a versioned type", PROM_CT, "# HELP me\nrm -rf /tmp/x\n", 200, "", nil},
  {"known miss: Prometheus opening on a sample", PROM_CT, "go_goroutines 8\n# TYPE x gauge\nx 1\n", 200, "", nil},
  {"Prometheus on a 404", PROM_CT, PROM, 404, "", nil},
  {"a blog post about pprof", "text/html", PPROF_BLOG, 200, "", nil},
  {"the pprof opening without its stack-dump link", "text/html", PPROF.sub("goroutine?debug=2", "goroutine?debug=1"), 200, "", nil},
  {"the pprof index as text/plain", "text/plain", PPROF, 200, "", nil},
  {"a 404 page echoing /debug/pprof/", "text/html", "<html><head><title>404</title></head><body>No route for /debug/pprof/</body></html>", 404, "", nil},
  {"the pprof index on a 500", "text/html", PPROF, 500, "", nil},
  {"a HAL resource", "application/hal+json", HAL, 200, "", nil},
  {"a HAL root whose links are named like actuator ids", "application/hal+json", HAL_LOOKALIKE, 200, "", nil},
  {"an actuator-shaped _links next to other members", ACTUATOR_CT, ACTUATOR.rchop("}") + %(,"total":3}), 200, "", nil},
  {"the default actuator index: health and info only", ACTUATOR_CT, ACTUATOR_DEFAULT, 200, "", nil},
  {"known miss: an actuator index listing one endpoint", ACTUATOR_CT, %({"_links":{"self":{"href":"https://acme.test/actuator"},"env":{"href":"https://acme.test/actuator/env"}}}), 200, "", nil},
  {"an actuator index cut short", ACTUATOR_CT, ACTUATOR[0, ACTUATOR.size - 20], 200, "", nil},
  {"expvar without memstats", "application/json", "{\n\"cmdline\": [\"/srv/api\"],\n\"requests\": 4\n}\n", 200, "", nil},
  {"expvar whose cmdline is a string", "application/json", "{\n\"cmdline\": \"/srv/api\",\n\"memstats\": {}\n}\n", 200, "", nil},
  {"known miss: expvar-like JSON in another layout", "application/json", %({"cmdline":["/srv/api"],"memstats":{}}), 200, "", nil},
  {"expvar cut short", "application/json", EXPVAR[0, EXPVAR.size - 10], 200, "", nil},
  {"expvar as HTML", "text/html", EXPVAR, 200, "", nil},
  {"stub_status with trailing text", "text/plain", NGINX + "see https://nginx.org/\n", 200, "", nil},
  {"stub_status missing a line", "text/plain", NGINX.sub("server accepts handled requests\n", ""), 200, "", nil},
  {"stub_status as HTML", "text/html", NGINX, 200, "", nil},
  {"a raw stub_status fixture under a sandbox CSP", "text/plain", NGINX, 200, "Content-Security-Policy: sandbox\r\n", nil},
  {"PHP-FPM with an unknown process manager", "text/plain", FPM.sub("dynamic", "auto"), 200, "", nil},
  {"PHP-FPM status cut after two lines", "text/plain", "pool: www\nprocess manager: static\n", 200, "", nil},
  {"server-status quoted past the first KiB", "text/html", "<html><body>#{"x" * 2048}<title>Apache Status</title><h1>Apache Server Status for x</h1></body></html>", 200, "", nil},
  {"server-status heading without its title", "text/html", APACHE.sub("<title>Apache Status</title>", "<title>Status</title>"), 200, "", nil},
  {"server-status as text/plain", "text/plain", APACHE, 200, "", nil},
  {"heap-dump magic after a leading space", "application/octet-stream", hprof(lead: " "), 200, "", nil},
  {"heap-dump magic with a 2-byte identifier size", "application/octet-stream", hprof(2_u8), 200, "", nil},
  {"prose naming the HPROF header", "text/plain", "JAVA PROFILE 1.0.2 is the header of an HPROF file.\n", 200, "", nil},
  {"a PNG", "image/png", String.new(Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0xff, 0xfe, 0x00]), 200, "", nil},
  {"an empty body", PROM_CT, "", 200, "", nil},
]

private def ops(store, ct : String?, body : String, status = 200, headers = "")
  head = "HTTP/1.1 #{status} X\r\n#{ct ? "Content-Type: #{ct}\r\n" : ""}#{headers}\r\n"
  probe_check(Ops.new, probe_capture_flow(store, head, status: status, content_type: ct, body: body))
end

describe Ops do
  ROWS.each do |(row, ct, body, status, headers, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        dets = ops(store, ct, body, status, headers)
        if expected
          dets.map(&.evidence).should eq([expected])
          dets[0].code.should eq("ops_endpoint_exposed")
          dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
          dets[0].title.should eq(Ops::TITLE)
        else
          dets.should be_empty
        end
      end
    end
  end

  it "rates a heap dump above pprof and expvar, and those above a metrics page" do
    [Ops::HEAP_DUMP, Ops::PPROF, Ops::EXPVAR, Ops::PROMETHEUS, Ops::NGINX].map(&.severity).should eq([
      Gori::Store::Severity::High, Gori::Store::Severity::Medium, Gori::Store::Severity::Medium,
      Gori::Store::Severity::Low, Gori::Store::Severity::Info,
    ])
  end

  it "keeps every kind label safe to accumulate" do
    {Ops::PROMETHEUS, Ops::PPROF, Ops::EXPVAR, Ops::NGINX, Ops::PHP_FPM, Ops::APACHE, Ops::ACTUATOR, Ops::HEAP_DUMP}.each do |k|
      k.label.should_not contain(",")
      Gori::Store.merge_evidence(k.label, k.label).should eq(k.label)
    end
    Gori::Store.accumulate_evidence?("ops_endpoint_exposed").should be_true
  end

  it "judges hostile 64 KiB bodies on every branch quickly" do
    with_store do |store|
      n = 64 * 1024
      bodies = {
        {PROM_CT, "# HELP " + "# TYPE a counter\n" * (n // 16)},
        {PROM_CT, "# TYPE a counter\na{" + "\"" * n},
        {"application/json", "{\n\"" + "[" * n},
        {"application/json", %({"_links":) + "[" * n},
        {"application/json", %({"_links":{"self":{"href":"x"},) + %("a":{"href":"x/a"},) * (n // 20) + "}}"},
        {"application/json", %({"pool":") + "a" * n},
        {"text/plain", "Active connections: " + "1" * n},
        {"text/plain", "pool: " + " " * n},
        {"text/html", "<html>\n<head>\n<title>/debug/pprof/</title>" + "<" * n},
        {"text/html", "<" * n},
      }
      bodies.each do |(ct, body)|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n", content_type: ct, body: body)
        elapsed = Time.measure { probe_check(Ops.new, detail) }
        elapsed.should be < 100.milliseconds
      end
    end
  end

  it "runs from the passive scan" do
    with_store do |store|
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{PROM_CT}\r\n\r\n",
        content_type: PROM_CT, body: PROM)).should contain("ops_endpoint_exposed")
    end
  end
end
