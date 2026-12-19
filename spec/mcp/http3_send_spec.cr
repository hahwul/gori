require "../spec_helper"
require "../support/mcp_harness"
require "../support/h3_origin"

{% skip_file if flag?(:without_http3) %}

# MCP sends over HTTP/3 against a real loopback QUIC origin (#825): `send_request` from each
# source and its seed rule, the saved session it leaves behind, a single-packet race, and a
# recorded, saved fuzz sweep. The origin listens on UDP only, so a send that is NOT HTTP/3
# reaches nothing on its port and the origin's request count proves which transport went out.

private def h3_send_call(tools, name : String, args) : Gori::MCP::Tools::Result
  tools.call(name, JSON.parse(args.to_json))
end

private def h3_send_ok(tools, name : String, args) : JSON::Any
  r = h3_send_call(tools, name, args)
  fail "tool #{name} errored: #{r.text}" if r.is_error
  JSON.parse(r.text)
end

private def h3_origin_flow(store, origin : H3Origin, version : String) : Int64
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "127.0.0.1", port: origin.port,
    method: "GET", target: "/seed", http_version: version,
    head: "GET /seed #{version}\r\nHost: localhost\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
end

private def h3_origin_repeater(store, origin : H3Origin, path : String, http3 = true) : Int64
  store.insert_repeater(target: "https://127.0.0.1:#{origin.port}",
    request: "GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n".to_slice,
    http2: false, http3: http3, auto_cl: true, flow_id: nil, position: 0, sni: "localhost")
end

# The version the reply says went out (the field `send_request` reports whether or not the
# send reached anything).
private def sent_version(r : Gori::MCP::Tools::Result) : String?
  JSON.parse(r.text)["effective_request"]["http_version"].as_s?
end

describe "MCP over HTTP/3" do
  it "sends a url over HTTP/3, records it as HTTP/3 and saves an HTTP/3 session" do
    H3Origin.open do |origin|
      origin.on { |request, stream| H3Origin.respond(stream, 200, {"x-path" => request.path}, "h3 ok") }
      with_store do |store|
        tools = tools_for(store)
        res = h3_send_ok(tools, "send_request", {url: "https://127.0.0.1:#{origin.port}/u", sni: "localhost",
                                                 http3: true, save_as_repeater: true, allow_unscoped: true})
        res["status"].as_i.should eq(200)
        res["effective_request"]["http_version"].as_s.should eq("HTTP/3")
        origin.requests.size.should eq(1)
        origin.requests.first.path.should eq("/u")

        flow = store.get_flow(res["recorded_flow_id"].as_i64).not_nil!
        flow.http_version.should eq("HTTP/3")
        String.new(flow.request_head).lines.first.should end_with("HTTP/3")

        rec = store.get_repeater(res["saved_repeater_id"].as_i64).not_nil!
        {rec.http2?, rec.http3?}.should eq({false, true})
        # …and the saved session replays over HTTP/3 with no flag.
        again = h3_send_ok(tools, "send_request", {repeater_id: rec.id, allow_unscoped: true, record_history: false})
        again["effective_request"]["http_version"].as_s.should eq("HTTP/3")
        origin.requests.size.should eq(2)
      end
    end
  end

  it "sends a field-native request over HTTP/3 with h2_fields + http3" do
    H3Origin.open do |origin|
      with_store do |store|
        fields = [[":method", "GET"], [":path", "/f"], [":scheme", "https"], [":authority", "localhost"]]
        res = h3_send_ok(tools_for(store), "send_request", {url: "https://127.0.0.1:#{origin.port}/", sni: "localhost",
                                                            h2_fields: fields, http3: true, allow_unscoped: true})
        res["effective_request"]["http_version"].as_s.should eq("HTTP/3")
        origin.requests.first.path.should eq("/f")
        flow = store.get_flow(res["recorded_flow_id"].as_i64).not_nil!
        flow.http_version.should eq("HTTP/3")
        String.new(flow.request_head).lines.first.should eq("GET /f HTTP/3")
      end
    end
  end

  it "follows an HTTP/3 flow's version, and an explicit flag overrides it both ways" do
    H3Origin.open do |origin|
      with_store do |store|
        tools = tools_for(store)
        h3 = h3_origin_flow(store, origin, "HTTP/3")
        h1 = h3_origin_flow(store, origin, "HTTP/1.1")

        sent = h3_send_ok(tools, "send_request", {flow_id: h3, allow_unscoped: true})
        sent["effective_request"]["http_version"].as_s.should eq("HTTP/3")
        origin.requests.size.should eq(1)

        # Not HTTP/3, so nothing reaches the UDP-only origin. (Over HTTP/1.1 the captured request
        # line goes out as stored, version token included, so `effective_request` echoes it.)
        down = h3_send_call(tools, "send_request", {flow_id: h3, http3: false, timeout_ms: 2000, allow_unscoped: true})
        down.is_error.should be_true
        over_h2 = h3_send_call(tools, "send_request", {flow_id: h3, http2: true, timeout_ms: 2000, allow_unscoped: true})
        sent_version(over_h2).should eq("HTTP/2")
        origin.requests.size.should eq(1)

        up = h3_send_ok(tools, "send_request", {flow_id: h1, http3: true, allow_unscoped: true})
        up["effective_request"]["http_version"].as_s.should eq("HTTP/3")
        origin.requests.size.should eq(2)
      end
    end
  end

  it "honors http3:false on a saved HTTP/3 session" do
    H3Origin.open do |origin|
      with_store do |store|
        rid = h3_origin_repeater(store, origin, "/r")
        r = h3_send_call(tools_for(store), "send_request", {repeater_id: rid, http3: false, timeout_ms: 2000, allow_unscoped: true})
        sent_version(r).should eq("HTTP/1.1")
        origin.requests.should be_empty
      end
    end
  end

  it "races saved HTTP/3 sessions as one single-packet h3 race" do
    H3Origin.open do |origin|
      with_store do |store|
        a = h3_origin_repeater(store, origin, "/a")
        b = h3_origin_repeater(store, origin, "/b")
        res = h3_send_ok(tools_for(store), "race_requests", {repeater_ids: [a, b], allow_unscoped: true})
        res["transport"].as_s.should eq("single-packet h3")
        res["responded"].as_i.should eq(2)
        origin.requests.map(&.path).sort!.should eq(["/a", "/b"])
        origin.connections.should eq(1)
      end
    end
  end

  it "forces a race of HTTP/1.1 sessions onto HTTP/3 with http3:true" do
    H3Origin.open do |origin|
      with_store do |store|
        a = h3_origin_repeater(store, origin, "/a", http3: false)
        b = h3_origin_repeater(store, origin, "/b", http3: false)
        res = h3_send_ok(tools_for(store), "race_requests", {repeater_ids: [a, b], http3: true, allow_unscoped: true})
        res["transport"].as_s.should eq("single-packet h3")
        res["responded"].as_i.should eq(2)
      end
    end
  end

  it "sweeps over HTTP/3, recording each flow and the saved run as HTTP/3" do
    H3Origin.open do |origin|
      with_store do |store|
        tools = tools_for(store)
        start = h3_send_ok(tools, "fuzz_start", {
          template: "GET /?q=§x§ HTTP/1.1\r\nHost: localhost\r\n\r\n", url: "https://127.0.0.1:#{origin.port}",
          sni: "localhost", payloads: [{list: ["a", "b"]}], http3: true, save_results: true,
          record_history: "all", allow_unscoped: true,
        })
        job_id = start["job_id"].as_s
        status = JSON::Any.new(nil)
        200.times do
          sleep 0.02.seconds
          status = h3_send_ok(tools, "fuzz_status", {job_id: job_id})
          break unless status["status"].as_s == "running"
        end
        status["status"].as_s.should eq("done")
        origin.requests.size.should be >= 2

        results = h3_send_ok(tools, "fuzz_results", {job_id: job_id})["results"].as_a
        results.should_not be_empty
        results.each do |row|
          store.get_flow(row["flow_id"].as_i64).not_nil!.http_version.should eq("HTTP/3")
        end

        run_id = status["run_id"]?.try(&.as_i64?)
        30.times do
          break if run_id
          sleep 0.02.seconds
          run_id = h3_send_ok(tools, "fuzz_status", {job_id: job_id})["run_id"]?.try(&.as_i64?)
        end
        run = h3_send_ok(tools, "get_fuzz_run", {run_id: run_id.not_nil!})["run"]
        run["http2"].as_bool.should be_false
        run["http3"].as_bool.should be_true
      end
    end
  end

  it "sweeps a saved HTTP/3 session over HTTP/3 with no flag" do
    H3Origin.open do |origin|
      with_store do |store|
        tools = tools_for(store)
        rid = h3_origin_repeater(store, origin, "/seeded")
        job_id = h3_send_ok(tools, "fuzz_start", {repeater_id: rid, payloads: [{null: 1}], allow_unscoped: true})["job_id"].as_s
        200.times do
          sleep 0.02.seconds
          break unless h3_send_ok(tools, "fuzz_status", {job_id: job_id})["status"].as_s == "running"
        end
        origin.requests.map(&.path).should contain("/seeded")
      end
    end
  end

  it "minimizes a saved HTTP/3 session over HTTP/3 and keeps it HTTP/3 on apply" do
    H3Origin.open do |origin|
      origin.on { |_request, stream| H3Origin.respond(stream, 200, {"content-type" => "text/plain"}, "same") }
      with_store do |store|
        rid = store.insert_repeater(target: "https://127.0.0.1:#{origin.port}",
          request: "GET /m HTTP/1.1\r\nHost: localhost\r\nUser-Agent: junk\r\n\r\n".to_slice,
          http2: false, http3: true, auto_cl: true, flow_id: nil, position: 0, sni: "localhost")
        res = h3_send_ok(tools_for(store), "minimize_repeater", {repeater_id: rid, apply: true, allow_unscoped: true})
        origin.requests.should_not be_empty, res.to_json
        res["applied"].as_bool.should be_true
        rec = store.get_repeater(rid).not_nil!
        String.new(rec.request).should_not contain("User-Agent")
        {rec.http2?, rec.http3?}.should eq({false, true})
      end
    end
  end
end
