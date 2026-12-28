require "../../spec_helper"
require "../../support/probe_harness"

describe Gori::Probe::Active::InsecureHttpMethods do
  probe = Gori::Probe::Active::InsecureHttpMethods.new

  it "sends an OPTIONS probe and a TRACE probe carrying a reflection canary" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/app", content_type: nil)
      plan = probe.plan(flow).not_nil!
      String.new(plan.request).each_line.first.should start_with("OPTIONS /app ")
      plan.followups.size.should eq(1)
      trace = String.new(plan.followups.first)
      trace.each_line.first.should start_with("TRACE /app ")
      canary = plan.params.first.canary
      trace.should contain("X-Gori-Trace: #{canary}")
      probe.dedup_key(flow).should eq(plan.dedup_key)
    end
  end

  it "flags dangerous methods advertised in Allow and TRACE that echoes the request" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/app", content_type: nil)
      plan = probe.plan(flow).not_nil!
      canary = plan.params.first.canary

      options = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAllow: GET, POST, PUT, DELETE, OPTIONS\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      trace = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        "TRACE /app HTTP/1.1\r\nX-Gori-Trace: #{canary}\r\n".to_slice, nil, 1_i64)

      codes = probe.detections_all(plan, [options, trace], flow).map(&.code)
      codes.should contain("dangerous_methods_allowed")
      codes.should contain("trace_enabled")
    end
  end

  it "does not flag a safe Allow list or a TRACE the server rejected" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/app", content_type: nil)
      plan = probe.plan(flow).not_nil!

      options = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\nAllow: GET, HEAD, POST, OPTIONS\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      trace = Gori::Repeater::Result.new(
        "HTTP/1.1 405 Method Not Allowed\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      probe.detections_all(plan, [options, trace], flow).should be_empty
    end
  end

  # An app route that answers any method and prints the request's headers.
  it "does not flag a JSON echo of the headers, which is not the request message" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/app", content_type: nil)
      plan = probe.plan(flow).not_nil!
      options = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nAllow: GET\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      echo = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n".to_slice,
        %({"method":"TRACE","headers":{"X-Gori-Trace":"#{plan.params.first.canary}"}}).to_slice, nil, 1_i64)
      probe.detections_all(plan, [options, echo], flow).should be_empty
    end
  end

  it "does not flag a TRACE 200 whose body does not echo our canary" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/app", content_type: nil)
      plan = probe.plan(flow).not_nil!
      options = Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nAllow: GET\r\n\r\n".to_slice, Bytes.empty, nil, 1_i64)
      trace = Gori::Repeater::Result.new(
        "HTTP/1.1 200 OK\r\n\r\n".to_slice, "a generic 200 page, no echo".to_slice, nil, 1_i64)
      probe.detections_all(plan, [options, trace], flow).should be_empty
    end
  end

  # Tomcat, WebDAV handlers and API gateways list TRACE and refuse it.
  it "does not call TRACE allowed when the TRACE request was refused" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/files/", content_type: nil)
      run = ->(allow : String, trace : String) {
        origin = ProbeSimOrigin.new(->(req : String) {
          req.starts_with?("TRACE ") ? {trace, "", "refused"} : {"200 OK", "Allow: #{allow}\r\n", ""}
        })
        probe_run_only("insecure_http_methods", flow, origin).map(&.evidence)
      }
      run.call("GET, TRACE", "405 Method Not Allowed").should be_empty
      run.call("GET, PUT, TRACE", "405 Method Not Allowed").should eq(["Allow: PUT"])
      run.call("GET, TRACE", "503 Service Unavailable").should eq(["Allow: TRACE"])
    end
  end

  it "reports the methods of a REST resource as Info, and any wider list as Low" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api/items", content_type: nil)
      run = ->(allow : String) {
        origin = ProbeSimOrigin.new(->(req : String) {
          req.starts_with?("TRACE ") ? {"405 Method Not Allowed", "", "refused"} : {"200 OK", "Allow: #{allow}\r\n", ""}
        })
        probe_run_only("insecure_http_methods", flow, origin).map { |d| {d.severity, d.evidence} }
      }
      info, low = Gori::Store::Severity::Info, Gori::Store::Severity::Low
      run.call("GET, HEAD, PUT, PATCH, DELETE, OPTIONS").should eq([{info, "Allow: PUT, DELETE, PATCH"}])
      run.call("GET, PUT, TRACE").should eq([{info, "Allow: PUT"}]) # TRACE itself was refused
      run.call("GET, PUT, CONNECT").should eq([{low, "Allow: PUT, CONNECT"}])
      # A file server open to writes, not a REST resource.
      run.call("OPTIONS, GET, PUT, DELETE, PROPFIND, MKCOL").should eq([{low, "Allow: PUT, DELETE"}])
    end
  end

  it "asks once for paths that differ only in a number" do
    with_store do |store|
      key = ->(target : String) {
        probe.dedup_key(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: nil))
      }
      key.call("/users/1/orders/20").should eq(key.call("/users/2/orders/31?page=3"))
      key.call("/users/1").should_not eq(key.call("/users/me"))
      key.call("/users/1").should_not eq(key.call("/users/1/"))
      key.call("/api/v1/users").should_not eq(key.call("/api/v2/users"))
    end
  end

  it "asks once for the paths of one directory that were not found" do
    with_store do |store|
      key = ->(target : String, status : Int32, method : String) {
        flow = probe_capture_flow(store, "HTTP/1.1 #{status} X\r\n\r\n", target: target, status: status, method: method, content_type: nil)
        probe.dedup_key(flow).should eq(probe.plan(flow).not_nil!.dedup_key)
        probe.dedup_key(flow)
      }
      key.call("/admin/backup", 404, "GET").should eq(key.call("/admin/old.zip", 404, "GET"))
      key.call("/admin/backup", 404, "GET").should_not eq(key.call("/api/backup", 404, "GET"))
      key.call("/admin/backup", 404, "GET").should_not eq(key.call("/admin/users", 200, "GET"))
      key.call("/admin/a", 200, "GET").should_not eq(key.call("/admin/b", 200, "GET"))
      # A record that is not there says that the route is.
      key.call("/api/items/a", 404, "PUT").should_not eq(key.call("/api/items/b", 404, "GET"))
    end
  end

  it "asks once for the static files of one directory" do
    with_store do |store|
      key = ->(target : String, type : String) {
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, content_type: type)
        probe.dedup_key(flow).should eq(probe.plan(flow).not_nil!.dedup_key)
        probe.dedup_key(flow)
      }
      js = "application/javascript"
      key.call("/js/app.js?v=3", js).should eq(key.call("/js/vendor.js", js))
      key.call("/js/app.js", js).should_not eq(key.call("/js/app.css", "text/css"))
      key.call("/js/app.js", js).should_not eq(key.call("/lib/app.js", js))
      key.call("/files/a.json", "application/json").should_not eq(key.call("/files/b.json", "application/json"))
    end
  end
end
