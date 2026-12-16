require "../../spec_helper"
require "../../support/probe_harness"

# Round 3 adversarial review of `ops_endpoint_exposed`. Every example states a claim the rule
# does not meet today, so every example here is expected to FAIL until the rule changes.
# Each shape says where it comes from: "source" is the emitting software's own code as the
# reviewer remembers it, "memory" a shape seen in the wild, "construction" a built document.

private alias Ops = Gori::Probe::Passive::OpsEndpoint

private ACTUATOR_CT = "application/vnd.spring-boot.actuator.v3+json"
private PROM_CT     = "text/plain;version=0.0.4;charset=utf-8"

private def evidence(ct : String?, body : String, headers = "") : Array(String?)
  found = [] of String?
  with_store do |store|
    head = "HTTP/1.1 200 OK\r\n#{ct ? "Content-Type: #{ct}\r\n" : ""}#{headers}\r\n"
    found = probe_check(Ops.new, probe_capture_flow(store, head, content_type: ct, body: body)).map(&.evidence)
  end
  found
end

private def link(base : String, id : String) : String
  %("#{id}":{"href":"#{base}/#{id}","templated":false})
end

# mod_status `?auto` (the machine form every monitoring agent asks for), httpd 2.4: the server
# name on line one, then `Key: value` lines ending in the scoreboard. Source: mod_status.c.
private APACHE_AUTO_24 = "acme.test\nServerVersion: Apache/2.4.58 (Ubuntu)\nServerMPM: event\n" \
                         "Server Built: 2024-04-18T15:13:41\nCurrentTime: Wednesday, 16-Dec-2026 10:00:00 UTC\n" \
                         "RestartTime: Wednesday, 16-Dec-2026 09:00:00 UTC\nParentServerConfigGeneration: 1\n" \
                         "ParentServerMPMGeneration: 0\nServerUptimeSeconds: 3600\nServerUptime: 1 hour\n" \
                         "Load1: 0.00\nLoad5: 0.01\nLoad15: 0.05\nTotal Accesses: 120\nTotal kBytes: 340\n" \
                         "Total Duration: 1200\nCPUUser: .03\nCPUSystem: .02\nCPUChildrenUser: 0\n" \
                         "CPUChildrenSystem: 0\nCPULoad: .00138889\nUptime: 3600\nReqPerSec: .0333333\n" \
                         "BytesPerSec: 96.7111\nBytesPerReq: 2901.33\nDurationPerReq: 10\nBusyWorkers: 1\n" \
                         "IdleWorkers: 49\nProcesses: 2\nStopping: 0\nConnsTotal: 1\nConnsAsyncWriting: 0\n" \
                         "ConnsAsyncKeepAlive: 0\nConnsAsyncClosing: 0\n" \
                         "Scoreboard: _____W____________________________________________....................\n"

# The same endpoint on httpd 2.2, which has no server-name or version lines.
private APACHE_AUTO_22 = "Total Accesses: 120\nTotal kBytes: 340\nCPULoad: .00138889\nUptime: 3600\n" \
                         "ReqPerSec: .0333333\nBytesPerSec: 96.7111\nBytesPerReq: 2901.33\nBusyWorkers: 1\n" \
                         "IdleWorkers: 9\nScoreboard: _W________......\n"

describe "ops_endpoint_exposed, round 3 review" do
  # FN, not in the class comment's known misses. Shape: source (mod_status.c), sure of both.
  it "fires on Apache server-status?auto from httpd 2.4" do
    evidence("text/plain; charset=ISO-8859-1", APACHE_AUTO_24).should eq(["Apache server-status"])
  end

  it "fires on Apache server-status?auto from httpd 2.2" do
    evidence("text/plain; charset=ISO-8859-1", APACHE_AUTO_22).should eq(["Apache server-status"])
  end

  # FN. Tengine patches stub_status to print a fourth counter under a longer heading. Shape:
  # memory of Tengine's module and of exporters failing to parse it; not checked against source.
  it "fires on Tengine's stub_status, which adds a request_time column" do
    body = "Active connections: 1 \nserver accepts handled requests request_time\n" \
           " 1140 1140 1140 75806 \nReading: 0 Writing: 1 Waiting: 0 \n"
    evidence("text/plain", body).should eq(["nginx stub_status"])
  end

  # FN, not the documented single-endpoint miss: two endpoints are listed, and the one beyond
  # health is Spring Cloud Gateway's (routes are readable and, on old versions, writable).
  # `ACTUATOR_IDS` holds Spring Boot's own ids only. Shape: source (the index lists every
  # exposed endpoint id, Spring Cloud's included); sure of the ids `gateway` and `refresh`.
  it "fires on an actuator index exposing health and Spring Cloud's gateway and refresh" do
    base = "http://acme.test/actuator"
    body = %({"_links":{"self":{"href":"#{base}","templated":false},#{link(base, "health")},) +
           %("health-path":{"href":"#{base}/health/{*path}","templated":true},) +
           %(#{link(base, "gateway")},#{link(base, "refresh")}}})
    evidence(ACTUATOR_CT, body).should eq(["Spring Boot Actuator index"])
  end

  # FN. Spring Boot 1.x mounts endpoints at the root, so the discovery page at /actuator links
  # to /env, not /actuator/env, and three of its ids (trace, dump, autoconfig) were renamed in
  # 2.0. Shape: memory of 1.5 output; the `links` array form is the one seen most often, the
  # `_links` form is what the HAL media type gave. Lower confidence, and 1.x is end of life.
  it "fires on a Spring Boot 1.x actuator discovery page" do
    hal = %({"_links":{"self":{"href":"http://acme.test/actuator"},"env":{"href":"http://acme.test/env"},) +
          %("heapdump":{"href":"http://acme.test/heapdump"},"trace":{"href":"http://acme.test/trace"},) +
          %("dump":{"href":"http://acme.test/dump"},"autoconfig":{"href":"http://acme.test/autoconfig"}}})
    plain = %({"links":[{"rel":"self","href":"http://acme.test/actuator"},{"rel":"env","href":"http://acme.test/env"},) +
            %({"rel":"heapdump","href":"http://acme.test/heapdump"},{"rel":"trace","href":"http://acme.test/trace"},) +
            %({"rel":"dump","href":"http://acme.test/dump"}]})
    evidence("application/hal+json;charset=UTF-8", hal).should eq(["Spring Boot Actuator index"])
    evidence("application/vnd.spring-boot.actuator.v1+json;charset=UTF-8", plain).should eq(["Spring Boot Actuator index"])
  end

  # FP. The class comment refuses "a HAL API whose `_links` are not actuator ids", but ordinary
  # resource names are actuator ids: sessions, info, metrics, health, caches, mappings, beans.
  # The worker's own lookalike row only passes because its hrefs sit outside `self`. Shape:
  # construction, a hand-written HAL root. Spring Boot 2+ writes `"templated":false` on every
  # link, `self` included, and Spring HATEOAS omits it when false, which tells the two apart.
  it "refuses a HAL API root whose resources are named like actuator ids" do
    api = %({"_links":{"self":{"href":"https://acme.test/api"},"sessions":{"href":"https://acme.test/api/sessions"},) +
          %("speakers":{"href":"https://acme.test/api/speakers"},"info":{"href":"https://acme.test/api/info"}}})
    evidence("application/hal+json", api).should be_empty
    svc = %({"_links":{"self":{"href":"https://acme.test/v1"},"health":{"href":"https://acme.test/v1/health"},) +
          %("metrics":{"href":"https://acme.test/v1/metrics"},"orders":{"href":"https://acme.test/v1/orders"}}})
    evidence("application/hal+json", svc).should be_empty
  end

  # FN. Only the first sample is read, and it must carry one of eight suffixes. Micrometer's
  # Prometheus registry (Spring Boot 3.0 to 3.2) writes a LongTaskTimer as `_active_count` and
  # `_duration_sum` under a `summary` TYPE, and its families come out in hash order, so this
  # one opens the page on some applications. Shape: memory of real /actuator/prometheus output.
  it "fires on a Prometheus page whose first family is a Micrometer LongTaskTimer" do
    labels = %({exception="none",method="GET",outcome="SUCCESS",status="200",uri="UNKNOWN",})
    body = "# HELP http_server_requests_active_seconds  \n# TYPE http_server_requests_active_seconds summary\n" \
           "http_server_requests_active_seconds_active_count#{labels} 1.0\n" \
           "http_server_requests_active_seconds_duration_sum#{labels} 0.006\n" \
           "# HELP jvm_threads_live_threads The current number of live threads\n" \
           "# TYPE jvm_threads_live_threads gauge\njvm_threads_live_threads 24.0\n"
    evidence(PROM_CT, body).should eq(["Prometheus metrics"])
  end

  # Severity. An index is rated Medium whatever it lists, so one that adds only `prometheus`
  # to the default `health` outranks the metrics page it points at (Low). A judgement call.
  it "does not rate an actuator index that only adds prometheus above the metrics page" do
    with_store do |store|
      base = "http://acme.test/actuator"
      body = %({"_links":{"self":{"href":"#{base}","templated":false},#{link(base, "health")},#{link(base, "prometheus")}}})
      head = "HTTP/1.1 200 OK\r\nContent-Type: #{ACTUATOR_CT}\r\n\r\n"
      dets = probe_check(Ops.new, probe_capture_flow(store, head, content_type: ACTUATOR_CT, body: body))
      dets.size.should eq(1)
      dets[0].severity.should be <= Ops::PROMETHEUS.severity
    end
  end
end
