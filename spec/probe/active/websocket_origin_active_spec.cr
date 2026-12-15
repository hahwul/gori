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
          header(w, "Origin").should eq(A::WebSocketOriginActive::PROBE_ORIGIN)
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
          run(store, ProbeSimOrigin.new(->(_req : String) { {status, "", ""} })).should be_empty, status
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
      rule.requests_per_flow.should eq(2..2)
      rule.plan(a).not_nil!.followups.size.should eq(1)
    end
  end
end
