require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID         = "websocket_origin_active"
private CAPTURED   = "dGhlIHNhbXBsZSBub25jZQ=="
private HANDSHAKE  = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{CAPTURED}\r\n"
private ACCEPTED   = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{Gori::Proxy::WS::Handshake.accept_value(CAPTURED)}\r\n\r\n"
private SAME_ORIGN = "Origin: https://acme.test\r\nSec-Fetch-Site: same-origin\r\n"

# A request header's value, matched case-insensitively.
private def header(req : String, name : String) : String?
  req.split("\r\n").each do |l|
    n, sep, v = l.partition(':')
    return v.strip if !sep.empty? && n.strip.compare(name, case_insensitive: true) == 0
  end
  nil
end

private def upgrade(req : String, accept_for : String? = nil) : {String, String, String}
  key = accept_for || header(req, "Sec-WebSocket-Key") || ""
  {"101 Switching Protocols",
   "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{Gori::Proxy::WS::Handshake.accept_value(key)}\r\n", ""}
end

private DENIED = {"403 Forbidden", "", "origin not allowed"}

# Upgrades any origin, but only for a request carrying the session cookie.
private def cookie_authed
  ProbeSimOrigin.new(->(req : String) {
    req.includes?("sid=abc123") ? upgrade(req) : DENIED
  })
end

private def ws_flow(store, req_headers = "#{HANDSHAKE}#{SAME_ORIGN}Cookie: sid=abc123\r\n", resp = ACCEPTED,
                    status = 101, target = "/live?room=7", method = "GET")
  probe_capture_flow(store, resp, status: status, target: target, method: method, req_headers: req_headers,
    content_type: nil)
end

# A handshake flow on any host and port, for the probe-origin shapes.
private def ws_flow_at(store, host : String, port : Int32)
  head = "GET /live HTTP/1.1\r\nHost: #{host}\r\n#{HANDSHAKE}Cookie: sid=abc123\r\n\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_000_i64, scheme: "https", host: host, port: port,
    method: "GET", target: "/live", http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 101, head: ACCEPTED.to_slice, body: nil,
    reason: "Switching Protocols", content_type: nil, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# A cookie-authenticated socket whose Origin check is `allowed`.
private def origin_checked(&allowed : String -> Bool)
  ProbeSimOrigin.new(->(req : String) {
    req.includes?("sid=abc123") && allowed.call(header(req, "Origin") || "") ? upgrade(req) : DENIED
  })
end

private def run(store, origin, flow = nil) : Array(Gori::Probe::Detection)
  probe_run_only(ID, flow || ws_flow(store), origin)
end

describe A::WebSocketOriginActive do
  rule = A::WebSocketOriginActive.new

  describe "fires" do
    it "when a foreign origin upgrades with the cookie and is refused without it" do
      with_store do |store|
        origin = cookie_authed
        dets = run(store, origin)
        dets.size.should eq(1)
        d = dets.first
        d.code.should eq("ws_cross_site_cookie")
        d.severity.should eq(Gori::Store::Severity::Info)
        d.url.should eq("https://acme.test/live")
        origin.wire.size.should eq(2)
        keys = origin.wire.map { |w| header(w, "Sec-WebSocket-Key") }
        keys.uniq.size.should eq(2)
        keys.should_not contain(CAPTURED)
        origin.wire.each do |w|
          w.should start_with("GET /live?room=7 HTTP/1.1\r\n")
          w.should end_with("\r\n\r\n")
          header(w, "Origin").should eq("https://acme.test.gori-ws-acme.test")
          header(w, "Sec-Fetch-Site").should eq("cross-site")
          header(w, "Upgrade").should eq("websocket")
          w.scan(/^Origin:/im).size.should eq(1)
        end
        header(origin.wire[0], "Cookie").should eq("sid=abc123")
        header(origin.wire[1], "Cookie").should be_nil
      end
    end

    it "on a capture with lower- and upper-case header names" do
      with_store do |store|
        lower = "upgrade: WebSocket\r\nconnection: keep-alive, Upgrade\r\nsec-websocket-version: 13\r\n" \
                "sec-websocket-key: #{CAPTURED}\r\nCOOKIE: sid=abc123\r\n"
        origin = cookie_authed
        run(store, origin, ws_flow(store, req_headers: lower)).size.should eq(1)
        header(origin.wire[0], "Cookie").should eq("sid=abc123")
      end
    end

    it "when the session rides in the second of several Cookie headers" do
      with_store do |store|
        flow = ws_flow(store, req_headers: "#{HANDSHAKE}Cookie: theme=\r\nCookie: sid=abc123\r\n")
        origin = cookie_authed
        run(store, origin, flow).size.should eq(1)
        origin.wire[0].scan(/^Cookie:/im).size.should eq(2)
      end
    end

    # Each accepts an origin anyone can register (`https://acme.test.attacker.example`,
    # `https://attacker-acme.test`), and so accepts the probe's.
    it "past an Origin allowlist an attacker-registered host satisfies: prefix, substring, undotted suffix" do
      with_store do |store|
        run(store, origin_checked(&.starts_with?("https://acme.test"))).size.should eq(1)
        run(store, origin_checked(&.includes?("acme.test"))).size.should eq(1)
        run(store, origin_checked(&.ends_with?("acme.test"))).size.should eq(1)
      end
    end

    it "when the session cookie's name merely starts like an edge cookie (bm_session)" do
      with_store do |store|
        flow = ws_flow(store, req_headers: "#{HANDSHAKE}Cookie: bm_session=abc123; theme=dark\r\n")
        origin = ProbeSimOrigin.new(->(req : String) { req.includes?("bm_session=abc123") ? upgrade(req) : DENIED })
        run(store, origin, flow).size.should eq(1)
        header(origin.wire[1], "Cookie").should be_nil
      end
    end

    it "on a resource id in the URL that is not a secret (?room=<24 hex>)" do
      with_store do |store|
        flow = ws_flow(store, target: "/live?room=65f1c0de9a2b4c3d5e6f7a8b")
        run(store, cookie_authed, flow).size.should eq(1)
      end
    end

    it "mirroring the capture's Fetch Metadata: cross-site and its mode when it had them, none when it did not" do
      with_store do |store|
        plain = cookie_authed
        run(store, plain, ws_flow(store, req_headers: "#{HANDSHAKE}Origin: https://acme.test\r\nCookie: sid=abc123\r\n")).size.should eq(1)
        plain.wire.each(&.should_not(contain("Sec-Fetch")))
        fetch = cookie_authed
        meta = "#{HANDSHAKE}Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: websocket\r\nSec-Fetch-Dest: empty\r\nCookie: sid=abc123\r\n"
        run(store, fetch, ws_flow(store, req_headers: meta)).size.should eq(1)
        fetch.wire.each do |w|
          header(w, "Sec-Fetch-Site").should eq("cross-site")
          header(w, "Sec-Fetch-Mode").should eq("websocket")
          header(w, "Sec-Fetch-Dest").should be_nil
        end
      end
    end

    it "with a probe origin shaped for the host: a subdomain, an IP literal, a non-default port" do
      with_store do |store|
        rule.probe_origin(ws_flow_at(store, "api.acme.com", 443).row).should eq("https://api.acme.com.gori-ws-acme.com")
        rule.probe_origin(ws_flow_at(store, "shop.acme.co.uk", 443).row).should eq("https://shop.acme.co.uk.gori-ws-acme.co.uk")
        rule.probe_origin(ws_flow_at(store, "10.0.0.5", 443).row).should eq("https://10.0.0.5.gori-ws-probe.example")
        rule.probe_origin(ws_flow_at(store, "::1", 443).row).should eq("https://gori-ws-probe.example")
        rule.probe_origin(ws_flow_at(store, "acme.test", 8443).row).should eq("https://acme.test.gori-ws-acme.test:8443")
        sibling = origin_checked(&.ends_with?(".acme.com"))
        run(store, sibling, ws_flow_at(store, "api.acme.com", 443)).should be_empty
      end
    end

    it "when the cookie-less leg is a definite refusal: 400, 401, 403, 404 or a redirect to login" do
      with_store do |store|
        {
          {"400 Bad Request", "", ""}, {"401 Unauthorized", "", ""}, {"403 Forbidden", "", ""},
          {"404 Not Found", "", ""}, {"302 Found", "Location: /login\r\n", ""},
        }.each do |refusal|
          backend = ProbeSimOrigin.new(->(req : String) { req.includes?("sid=abc123") ? upgrade(req) : refusal })
          run(store, backend).size.should eq(1), refusal[0]
        end
      end
    end
  end

  describe "refuses" do
    it "when the cookie-less leg failed transiently or was answered by another responder" do
      with_store do |store|
        {"408 Request Timeout", "429 Too Many Requests", "500 Internal Server Error", "502 Bad Gateway",
         "503 Service Unavailable", "504 Gateway Timeout", "200 OK"}.each do |status|
          backend = ProbeSimOrigin.new(->(req : String) { req.includes?("sid=abc123") ? upgrade(req) : {status, "", ""} })
          run(store, backend).should be_empty, status
        end
      end
    end

    it "a 101 that does not complete the upgrade for the key it sent" do
      with_store do |store|
        {
          ->(req : String) { upgrade(req, CAPTURED) },
          ->(_req : String) { {"101 Switching Protocols", "Connection: Upgrade\r\nSec-WebSocket-Accept: x\r\n", ""} },
          ->(req : String) {
            s, h, b = upgrade(req)
            {s, h.sub("Connection: Upgrade\r\n", ""), b}
          },
          ->(req : String) {
            s, h, b = upgrade(req)
            {s, h.sub("Upgrade: websocket\r\n", "Upgrade: h2c\r\n"), b}
          },
          ->(req : String) {
            s, h, b = upgrade(req)
            {s, h + h.lines.last + "\r\n", b}
          },
        }.each_with_index do |handler, i|
          gated = ->(req : String) { (header(req, "Cookie") || "").empty? ? DENIED : handler.call(req) }
          run(store, ProbeSimOrigin.new(gated)).should be_empty, "case #{i}"
        end
      end
    end

    it "a cookie leg answered 200, 403 or 426" do
      with_store do |store|
        {"200 OK", "403 Forbidden", "426 Upgrade Required"}.each do |status|
          origin = ProbeSimOrigin.new(->(_req : String) { {status, "", ""} })
          run(store, origin).should be_empty, status
          origin.wire.size.should eq(1) # nothing to compare the cookie-less leg with
        end
      end
    end

    it "a server that checks Origin, by exact match or by a pattern over its own host" do
      with_store do |store|
        exact = ProbeSimOrigin.new(->(req : String) { header(req, "Origin") == "https://acme.test" ? upgrade(req) : DENIED })
        run(store, exact).should be_empty
        pattern = ProbeSimOrigin.new(->(req : String) { (header(req, "Origin") || "").ends_with?(".acme.test") ? upgrade(req) : DENIED })
        run(store, pattern).should be_empty
      end
    end

    # Undecidable from the wire whether a URL value is a secret or a public resource id, so the
    # NAME decides; a subprotocol entry is judged by shape, since registered names are short words.
    it "a handshake carrying a secret a cross-site page cannot know: a secret-named URL value or a credential subprotocol" do
      with_store do |store|
        [
          ws_flow(store, target: "/live?csrf=9f8e7d6c5b4a39281706f5e4d3c2b1a0"),
          ws_flow(store, target: "/live?room=7&access_token=abc"),
          ws_flow(store, target: "/live?t=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.c2lnbmF0dXJlLXZhbHVl"),
          ws_flow(store, req_headers: "#{HANDSHAKE}Sec-WebSocket-Protocol: v1.chat, csrf.9f8e7d6c5b4a39281706f5e4d3c2b1a0\r\nCookie: sid=abc123\r\n"),
        ].each_with_index do |flow, i|
          rule.plan(flow).should be_nil, "case #{i}"
          rule.dedup_key(flow).should be_nil, "case #{i}"
        end
        csrf_url = ProbeSimOrigin.new(->(req : String) {
          req.includes?("sid=abc123") && req.lines.first.includes?("csrf=9f8e7d6c5b4a39281706f5e4d3c2b1a0") ? upgrade(req) : DENIED
        })
        run(store, csrf_url, ws_flow(store, target: "/live?csrf=9f8e7d6c5b4a39281706f5e4d3c2b1a0")).should be_empty
        csrf_url.wire.should be_empty
        rule.plan(ws_flow(store, req_headers: "#{HANDSHAKE}Sec-WebSocket-Protocol: graphql-transport-ws, actioncable-v1-json\r\nCookie: sid=abc123\r\n")).should_not be_nil
      end
    end

    it "a socket that upgrades without the cookie: token in the URL, token subprotocol, or public" do
      with_store do |store|
        url_token = ProbeSimOrigin.new(->(req : String) { req.lines.first.includes?("token=") ? upgrade(req) : DENIED })
        run(store, url_token, ws_flow(store, target: "/live?token=s3cr3t")).should be_empty
        proto = ProbeSimOrigin.new(->(req : String) { (header(req, "Sec-WebSocket-Protocol") || "").includes?("auth.") ? upgrade(req) : DENIED })
        run(store, proto, ws_flow(store, req_headers: "#{HANDSHAKE}Sec-WebSocket-Protocol: chat, auth.s3cr3t\r\nCookie: sid=abc123\r\n")).should be_empty
        anyone = ProbeSimOrigin.new(->(req : String) { upgrade(req) })
        run(store, anyone).should be_empty
      end
    end

    it "a public socket whose edge demands only a bot-management cookie" do
      with_store do |store|
        flow = ws_flow(store, req_headers: "#{HANDSHAKE}Cookie: cf_clearance=ok1; sid=abc123\r\n")
        edge = ProbeSimOrigin.new(->(req : String) { req.includes?("cf_clearance=ok1") ? upgrade(req) : DENIED })
        run(store, edge, flow).should be_empty
        header(edge.wire[1], "Cookie").should eq("cf_clearance=ok1")
        session = cookie_authed
        run(store, session, flow).size.should eq(1)
      end
    end

    it "when the cookie-less leg did not complete" do
      with_store do |store|
        flow = ws_flow(store)
        plan = rule.plan(flow).not_nil!
        ok = Gori::Repeater::Result.new(
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{Gori::Proxy::WS::Handshake.accept_value(plan.params[0].canary)}\r\n\r\n".to_slice,
          nil, nil, 1_i64)
        failed = Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, error: "connection reset")
        rule.detections_all(plan, [ok, failed], flow).should be_empty
        rule.detections_all(plan, [ok], flow).should be_empty
        denied = Gori::Repeater::Result.new("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n".to_slice, nil, nil, 1_i64)
        rule.detections_all(plan, [ok, denied], flow).size.should eq(1)
      end
    end

    it "a capture with no usable cookie, not a 101 HTTP/1.1 GET upgrade, or not a WebSocket" do
      with_store do |store|
        [
          ws_flow(store, req_headers: "#{HANDSHAKE}#{SAME_ORIGN}"),
          ws_flow(store, req_headers: "#{HANDSHAKE}Cookie: sid=\r\n"),
          ws_flow(store, resp: "HTTP/1.1 403 Forbidden\r\n\r\n", status: 403),
          ws_flow(store, req_headers: "Cookie: sid=abc123\r\n"),
          ws_flow(store, method: "POST"),
        ].each_with_index do |flow, i|
          rule.plan(flow, A::Options.new(allow_unsafe: true)).should be_nil, "case #{i}"
          rule.dedup_key(flow, A::Options.new(allow_unsafe: true)).should be_nil, "case #{i}"
        end
      end
    end
  end

  it "probes each endpoint once, with a dedup key equal to the plan's" do
    with_store do |store|
      a = ws_flow(store)
      key = rule.dedup_key(a).not_nil!
      key.should eq("#{ID}|acme.test:443|GET|/live")
      key.should eq(rule.plan(a).not_nil!.dedup_key)
      rule.dedup_key(ws_flow(store, target: "/live?room=8")).should eq(key)
      rule.dedup_key(ws_flow(store, target: "/feed")).should_not eq(key)
      rule.requests_per_flow.should eq(1..2)
      rule.plan(a).not_nil!.followups.size.should eq(1)
      # SockJS puts a random server and session id in every connection's path.
      sock = rule.dedup_key(ws_flow(store, target: "/stomp/417/kq0vwbxr/websocket")).not_nil!
      sock.should eq(rule.dedup_key(ws_flow(store, target: "/stomp/052/x3r1p9ad/websocket")))
      sock.should eq(rule.plan(ws_flow(store, target: "/stomp/417/kq0vwbxr/websocket")).not_nil!.dedup_key)
      rule.dedup_key(ws_flow(store, target: "/stomp/417/kq0vwbxr/xhr")).should eq("#{ID}|acme.test:443|GET|/stomp/417/kq0vwbxr/xhr")
      rule.dedup_key(ws_flow(store, target: "/v1/2024/jobs/websocket")).should_not eq(rule.dedup_key(ws_flow(store, target: "/v1/2025/jobs/websocket")))
    end
  end
end
