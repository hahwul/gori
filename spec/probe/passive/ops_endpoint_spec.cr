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

private APACHE_AUTO_24 = "acme.test\nServerVersion: Apache/2.4.58 (Ubuntu)\nServerMPM: event\n" \
                         "Server Built: 2024-04-18T15:13:41\nCurrentTime: Wednesday, 16-Dec-2026 10:00:00 UTC\n" \
                         "ServerUptimeSeconds: 3600\nLoad1: 0.00\nTotal Accesses: 120\nTotal kBytes: 340\n" \
                         "CPULoad: .00138889\nUptime: 3600\nReqPerSec: .0333333\nBusyWorkers: 1\n" \
                         "IdleWorkers: 49\nProcesses: 2\nStopping: 0\nConnsTotal: 1\n" \
                         "Scoreboard: _____W______________________________________________....................\n"
private APACHE_AUTO_22 = "Total Accesses: 120\nTotal kBytes: 340\nCPULoad: .00138889\nUptime: 3600\n" \
                         "ReqPerSec: .0333333\nBytesPerSec: 96.7111\nBytesPerReq: 2901.33\nBusyWorkers: 1\n" \
                         "IdleWorkers: 9\nScoreboard: _W________......\n"
private TENGINE = "Active connections: 1 \nserver accepts handled requests request_time\n" \
                  " 1140 1140 1140 75806 \nReading: 0 Writing: 1 Waiting: 0 \n"

private def link(base : String, id : String) : String
  %("#{id}":{"href":"#{base}/#{id}","templated":false})
end

private def actuator_index(ids : Array(String), base = "http://acme.test/actuator") : String
  %({"_links":{"self":{"href":"#{base}","templated":false},#{ids.map { |id| link(base, id) }.join(",")}}})
end

private LONG_TASK_TIMER = begin
  labels = %({exception="none",method="GET",outcome="SUCCESS",status="200",uri="UNKNOWN",})
  "# HELP http_server_requests_active_seconds  \n# TYPE http_server_requests_active_seconds summary\n" \
  "http_server_requests_active_seconds_active_count#{labels} 1.0\n" \
  "http_server_requests_active_seconds_duration_sum#{labels} 0.006\n" \
  "# HELP jvm_threads_live_threads The current number of live threads\n" \
  "# TYPE jvm_threads_live_threads gauge\njvm_threads_live_threads 24.0\n"
end

private BOOT1_HAL = %({"_links":{"self":{"href":"http://acme.test/actuator"},"env":{"href":"http://acme.test/env"},) +
                    %("heapdump":{"href":"http://acme.test/heapdump"},"trace":{"href":"http://acme.test/trace"},) +
                    %("dump":{"href":"http://acme.test/dump"},"autoconfig":{"href":"http://acme.test/autoconfig"}}})
private BOOT1_LINKS = %({"links":[{"rel":"self","href":"http://acme.test/actuator"},{"rel":"env","href":"http://acme.test/env"},) +
                      %({"rel":"heapdump","href":"http://acme.test/heapdump"},{"rel":"trace","href":"http://acme.test/trace"},) +
                      %({"rel":"dump","href":"http://acme.test/dump"}]})
private HAL_SESSIONS = %({"_links":{"self":{"href":"https://acme.test/api"},"sessions":{"href":"https://acme.test/api/sessions"},) +
                       %("speakers":{"href":"https://acme.test/api/speakers"},"info":{"href":"https://acme.test/api/info"}}})
private HAL_SERVICE = %({"_links":{"self":{"href":"https://acme.test/v1"},"health":{"href":"https://acme.test/v1/health"},) +
                      %("metrics":{"href":"https://acme.test/v1/metrics"},"orders":{"href":"https://acme.test/v1/orders"}}})

private HAPROXY = "<!DOCTYPE HTML>\n<html><head><title>Statistics Report for HAProxy on lb1</title>\n<style>#{"td{color:#000}\n" * 300}</style></head>" \
                  "<body><h1><a href=\"http://www.haproxy.org/\">HAProxy version 2.8.5</a></h1>\n<h2>Statistics Report for pid 8</h2></body></html>"
private APACHE_INFO = "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.0 Strict//EN\" \"http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd\">\n" \
                      "<html xmlns=\"http://www.w3.org/1999/xhtml\">\n<head>\n <title>Server Information</title>\n</head>\n" \
                      "<body><h1 style=\"text-align: center\">\nApache Server Information</h1>\n</body></html>"

private def hprof(id_size = 8_u8, lead = "")
  String.new(lead.to_slice + "JAVA PROFILE 1.0.2".to_slice + Bytes[0, 0, 0, 0, id_size, 0, 0, 1, 0x8c, 0xff, 0xfe, 0x01, 0x02, 0xc3, 0x28])
end

# {row, Content-Type, body, status, extra response header lines, expected evidence or nil}
private ROWS = [
  {"Prometheus from a Go client", PROM_CT, PROM, 200, "", "Prometheus metrics"},
  {"Prometheus with a similarly named version parameter", "text/plain; x-version=0.0.4", PROM, 200, "", nil},
  {"Prometheus with an empty version parameter", "text/plain; version=", PROM, 200, "", nil},
  {"OpenMetrics under a non-OpenMetrics subtype prefix", "application/openmetrics-textual", OPENMETRICS, 200, "", nil},
  {"Prometheus with the escaping parameter", "text/plain; version=0.0.4; charset=utf-8; escaping=underscores", PROM, 200, "", "Prometheus metrics"},
  {"OpenMetrics with a `}` and escaped quotes inside a label", "application/openmetrics-text; version=1.0.0; charset=utf-8", OPENMETRICS, 200, "", "Prometheus metrics"},
  {"a histogram whose first sample is a _bucket", PROM_CT, HISTOGRAM, 200, "", "Prometheus metrics"},
  {"Prometheus over the body cap", PROM_CT, BIG_PROM, 200, "", "Prometheus metrics"},
  {"Prometheus with CRLF lines", PROM_CT, PROM.gsub("\n", "\r\n"), 200, "", "Prometheus metrics"},
  {"Prometheus carrying a non-UTF-8 label byte", PROM_CT, String.new(PROM.to_slice + "go_info{v=\"\xff\"} 1\n".to_slice), 200, "", "Prometheus metrics"},
  {"Go pprof index", "text/html; charset=utf-8", PPROF, 200, "", "Go pprof index"},
  {"Go pprof index under a text/html prefix", "text/htmlish", PPROF, 200, "", nil},
  {"Go expvar", "application/json; charset=utf-8", EXPVAR, 200, "", "Go expvar"},
  {"Go expvar under a JSON profile on a PDF", "application/pdf; profile=application/json", EXPVAR, 200, "", nil},
  {"Go expvar with an app var sorted before cmdline", "application/json; charset=utf-8", EXPVAR_USER, 200, "", "Go expvar"},
  {"nginx stub_status", "text/plain", NGINX, 200, "", "nginx stub_status"},
  {"nginx stub_status under a text/plain prefix", "text/plainish", NGINX, 200, "", nil},
  {"PHP-FPM status", "text/plain;charset=UTF-8", FPM, 200, "", "PHP-FPM status"},
  {"PHP-FPM status, json form", "application/json", FPM_JSON, 200, "", "PHP-FPM status"},
  {"Apache server-status", "text/html; charset=ISO-8859-1", APACHE, 200, "", "Apache server-status"},
  {"Spring Boot Actuator index listing env and heapdump", ACTUATOR_CT, ACTUATOR, 200, "", "Spring Boot Actuator index"},
  {"Actuator index under plain json, a custom base path", "application/json", ACTUATOR.gsub("/actuator", "/manage"), 200, "", "Spring Boot Actuator index"},
  {"JVM heap dump", "application/octet-stream", hprof, 200, "", "JVM heap dump"},
  {"Apache server-status?auto from httpd 2.4", "text/plain; charset=ISO-8859-1", APACHE_AUTO_24, 200, "", "Apache server-status"},
  {"Apache server-status?auto with a graceful-worker line between the pair", "text/plain; charset=ISO-8859-1", APACHE_AUTO_24.sub("\nIdleWorkers:", "\nGracefulWorkers: 0\nIdleWorkers:"), 200, "", "Apache server-status"},
  {"server-status?auto with another line between the worker pair", "text/plain", APACHE_AUTO_24.sub("\nIdleWorkers:", "\nOtherWorkers: 0\nIdleWorkers:"), 200, "", nil},
  {"Apache server-status?auto from httpd 2.2", "text/plain; charset=ISO-8859-1", APACHE_AUTO_22, 200, "", "Apache server-status"},
  {"Tengine's stub_status with its request_time column", "text/plain", TENGINE, 200, "", "nginx stub_status"},
  {"an actuator index exposing Spring Cloud's gateway and refresh", ACTUATOR_CT, actuator_index(["health", "gateway", "refresh"]), 200, "", "Spring Boot Actuator index"},
  {"a Spring Boot 2 actuator index", "application/vnd.spring-boot.actuator.v2+json;charset=UTF-8", actuator_index(["health", "info", "env", "beans"]), 200, "", "Spring Boot Actuator index"},
  {"a Prometheus page whose first family is a Micrometer LongTaskTimer", PROM_CT, LONG_TASK_TIMER, 200, "", "Prometheus metrics"},
  {"JVM heap dump with 4-byte identifiers", nil, hprof(4_u8), 200, "", "JVM heap dump"},
  {"JVM heap dump served as an attachment", "application/octet-stream", hprof, 200, "Content-Disposition: attachment; filename=\"heapdump\"\r\n", "JVM heap dump"},

  {"HAProxy statistics page", "text/html", HAPROXY, 200, "", "HAProxy statistics"},
  {"HAProxy statistics as CSV", "text/plain", "# pxname,svname,qcur,qmax,scur,smax,slim,stot,\nweb,FRONTEND,,,1,2,2000,9,\n", 200, "", "HAProxy statistics"},
  {"Apache server-info", "text/html; charset=UTF-8", APACHE_INFO, 200, "", "Apache server-info"},
  {"actuator request history, credentials kept", ACTUATOR_CT,
   %({"exchanges":[{"request":{"method":"GET","uri":"https://acme.test/me","headers":{"cookie":["JSESSIONID=8F3A"]}}}]}), 200, "",
   "Spring Boot Actuator request history with credentials"},
  {"actuator request history, credentials left out", ACTUATOR_CT,
   %({"traces":[{"request":{"method":"GET","uri":"https://acme.test/me","headers":{"accept":["*/*"]}}}]}), 200, "",
   "Spring Boot Actuator request history"},
  {"actuator mappings", ACTUATOR_CT, %({"contexts":{"application":{"mappings":{"dispatcherServlets":{}}}}}), 200, "", "Spring Boot Actuator mappings"},
  {"actuator beans", ACTUATOR_CT, %({"contexts":{"app-1":{"beans":{"a.b":{"aliases":[],"scope":"singleton"}}}}}), 200, "", "Spring Boot Actuator beans"},
  {"actuator conditions", ACTUATOR_CT, %({"contexts":{"application":{"positiveMatches":{}}}}), 200, "", "Spring Boot Actuator conditions"},
  {"actuator thread dump", ACTUATOR_CT, %({"threads":[{"threadName":"main","threadId":1}]}), 200, "", "Spring Boot Actuator thread dump"},
  {"actuator loggers", ACTUATOR_CT, %({"levels":["OFF","ERROR"],"loggers":{"ROOT":{"effectiveLevel":"INFO"}}}), 200, "", "Spring Boot Actuator loggers"},

  {"an actuator's health", ACTUATOR_CT, %({"status":"UP"}), 200, "", nil},
  {"an actuator's request history before the first request", ACTUATOR_CT, %({"exchanges":[]}), 200, "", "Spring Boot Actuator request history"},
  {"configprops, which exposed_config reports", ACTUATOR_CT, %({"contexts":{"application":{"beans":{"a":{"prefix":"spring.x","properties":{}}}}}}), 200, "", nil},
  {"a trading API's exchanges", "application/json", %({"exchanges":[{"name":"NYSE"}]}), 200, "", nil},
  {"a forum's threads", "application/json", %({"threads":[{"threadName":"Welcome"}]}), 200, "", nil},
  {"an article about HAProxy's statistics", "text/html", "<html><head><title>Statistics Report for HAProxy, explained</title></head><body><p>Read it.</p></body></html>", 200, "", nil},
  {"a page titled Server Information", "text/html", "<html><head><title>Server Information</title></head><body><h1>Our game server</h1></body></html>", 200, "", nil},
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
  {"known miss: a Spring Boot 1.x discovery page", "application/hal+json;charset=UTF-8", BOOT1_HAL, 200, "", nil},
  {"known miss: a Spring Boot 1.x discovery page in its links form", "application/vnd.spring-boot.actuator.v1+json;charset=UTF-8", BOOT1_LINKS, 200, "", nil},
  {"a HAL API root whose resources are named like actuator ids", "application/hal+json", HAL_SESSIONS, 200, "", nil},
  {"a HAL service root linking health and metrics under self", "application/hal+json", HAL_SERVICE, 200, "", nil},
  {"an index whose links sit outside self", ACTUATOR_CT, actuator_index(["health", "env"]).gsub("/actuator/", "/"), 200, "", nil},
  {"known miss: an index listing one endpoint beside self", ACTUATOR_CT, actuator_index(["env"]), 200, "", nil},
  {"an actuator-shaped index whose self link omits templated", ACTUATOR_CT, actuator_index(["health", "env"]).sub(%("templated":false},), "},"), 200, "", nil},
  {"an actuator-shaped index whose self link is templated", ACTUATOR_CT, actuator_index(["health", "env"]).sub(%("templated":false},), %("templated":true},)), 200, "", nil},
  {"an actuator index cut short", ACTUATOR_CT, ACTUATOR[0, ACTUATOR.size - 20], 200, "", nil},
  {"expvar without memstats", "application/json", "{\n\"cmdline\": [\"/srv/api\"],\n\"requests\": 4\n}\n", 200, "", nil},
  {"expvar whose cmdline is a string", "application/json", "{\n\"cmdline\": \"/srv/api\",\n\"memstats\": {}\n}\n", 200, "", nil},
  {"known miss: expvar-like JSON in another layout", "application/json", %({"cmdline":["/srv/api"],"memstats":{}}), 200, "", nil},
  {"expvar cut short", "application/json", EXPVAR[0, EXPVAR.size - 10], 200, "", nil},
  {"expvar as HTML", "text/html", EXPVAR, 200, "", nil},
  {"stub_status with trailing text", "text/plain", NGINX + "see https://nginx.org/\n", 200, "", nil},
  {"stub_status missing a line", "text/plain", NGINX.sub("server accepts handled requests\n", ""), 200, "", nil},
  {"stub_status as HTML", "text/html", NGINX, 200, "", nil},
  {"stub_status with a fourth column under the plain heading", "text/plain", TENGINE.sub(" request_time", ""), 200, "", nil},
  {"stub_status with the request_time heading and three columns", "text/plain", NGINX.sub("requests\n", "requests request_time\n"), 200, "", nil},
  {"server-status?auto without a scoreboard", "text/plain", APACHE_AUTO_22.sub(/Scoreboard: .*\n/, ""), 200, "", nil},
  {"server-status?auto without its worker pair", "text/plain", APACHE_AUTO_22.sub("IdleWorkers: 9\n", ""), 200, "", nil},
  {"server-status?auto under text/html", "text/html", APACHE_AUTO_24, 200, "", nil},
  {"worker and scoreboard lines without the ?auto opening", "text/plain", "Example output:\nmore text\nBusyWorkers: 1\nIdleWorkers: 9\nScoreboard: _W\n", 200, "", nil},
  {"a text file that only opens like server-status?auto", "text/plain", "Total Accesses: see the manual\n", 200, "", nil},
  {"a line that is not a sample between families", PROM_CT, "# TYPE a counter\nrm -rf /tmp\n# TYPE b gauge\nb 1\n", 200, "", nil},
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

  it "rates an actuator index that adds only metrics endpoints as the metrics page" do
    with_store do |store|
      {["health", "prometheus"]            => Gori::Store::Severity::Low,
       ["health", "metrics", "prometheus"] => Gori::Store::Severity::Low,
       ["health", "prometheus", "env"]     => Gori::Store::Severity::Medium,
      }.each do |ids, severity|
        dets = ops(store, ACTUATOR_CT, actuator_index(ids))
        dets.map { |d| {d.evidence, d.severity} }.should eq([{"Spring Boot Actuator index", severity}])
      end
    end
  end

  it "keeps every kind label safe to accumulate" do
    {Ops::PROMETHEUS, Ops::PPROF, Ops::EXPVAR, Ops::NGINX, Ops::PHP_FPM, Ops::APACHE, Ops::ACTUATOR, Ops::ACTUATOR_METRICS, Ops::HEAP_DUMP}.each do |k|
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
        {"text/plain", "Total Accesses: 1\n" + "BusyWorkers: 1\n" * (n // 15)},
        {"text/plain", "x\nServerVersion: Apache/2\nBusyWorkers: 1\nIdleWorkers: 1\n" + "\nScoreboard: " * (n // 12)},
        {"text/plain", "Total Accesses: 1\nBusyWorkers: 1\nIdleWorkers: 1\nScoreboard: " + "_" * n + "x"},
        {PROM_CT, "# TYPE a gauge\n" + "b{x=\"1\"} 1\n" * (n // 11)},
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

  it "leaves a public code host or paste site alone, and still reports a self-hosted forge" do
    with_store do |store|
      seen = ->(host : String) {
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n",
          host: host, content_type: "text/plain", body: NGINX)
        probe_check(Ops.new, detail).map(&.evidence)
      }
      seen.call("raw.githubusercontent.com").should be_empty
      seen.call("gitlab.com").should be_empty
      seen.call("pastebin.com").should be_empty
      seen.call("git.acme.test").should eq(["nginx stub_status"])
      seen.call("notgithub.com").should eq(["nginx stub_status"])
      seen.call("github.com.evil.test").should eq(["nginx stub_status"])
    end
  end

  it "reads metrics sent as plain text at the path a scraper asks for" do
    with_store do |store|
      seen = ->(target : String, type : String?, body : String) {
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{type ? "Content-Type: #{type}\r\n" : ""}\r\n", target: target, content_type: type, body: body)
        probe_check(Ops.new, detail).map(&.evidence)
      }
      seen.call("/metrics", "text/plain; charset=utf-8", PROM).should eq(["Prometheus metrics"])
      seen.call("/internal/metrics?x=1", "text/plain", PROM).should eq(["Prometheus metrics"])
      seen.call("/raw/metrics.txt", "text/plain", PROM).should be_empty
      seen.call("/metrics", nil, PROM).should eq(["Prometheus metrics"])
      seen.call("/metrics", "application/octet-stream", PROM).should eq(["Prometheus metrics"])
      seen.call("/files/42", nil, PROM).should be_empty
      seen.call("/metrics", "text/html", PROM).should be_empty
      seen.call("/metrics", "text/plain", "requests: 12").should be_empty
    end
  end

  it "reads the names of an actuator's metrics, under its own media type only" do
    with_store do |store|
      names = %({"names":["application.ready.time","disk.free"]})
      found = ops(store, "application/vnd.spring-boot.actuator.v3+json", names)
      found.map { |d| {d.severity, d.evidence} }.should eq([{Gori::Store::Severity::Low, "Spring Boot Actuator metrics"}])
      ops(store, "application/json", names).should be_empty
    end
  end
end
