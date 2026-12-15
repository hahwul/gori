require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Adversarial review of `websocket_origin_active` at d8a3d4a30. Every example here FAILS on
# that commit; each name states the realistic server behind it.

private alias A = Gori::Probe::Active
private ID        = "websocket_origin_active"
private CAPTURED  = "dGhlIHNhbXBsZSBub25jZQ=="
private HANDSHAKE = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{CAPTURED}\r\n" \
                    "Origin: https://acme.test\r\n"
private ACCEPTED = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{Gori::Proxy::WS::Handshake.accept_value(CAPTURED)}\r\n\r\n"
private DENIED   = {"403 Forbidden", "", "forbidden"}

private def header(req : String, name : String) : String?
  req.split("\r\n").each do |l|
    n, sep, v = l.partition(':')
    return v.strip if !sep.empty? && n.strip.compare(name, case_insensitive: true) == 0
  end
  nil
end

private def upgrade(req : String) : {String, String, String}
  key = header(req, "Sec-WebSocket-Key") || ""
  {"101 Switching Protocols",
   "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{Gori::Proxy::WS::Handshake.accept_value(key)}\r\n", ""}
end

private def ws_flow(store, cookie = "sid=abc123", target = "/live?room=7", extra = "")
  probe_capture_flow(store, ACCEPTED, status: 101, target: target, content_type: nil,
    req_headers: "#{HANDSHAKE}#{extra}Cookie: #{cookie}\r\n")
end

# A cookie-authenticated socket whose Origin check is `allowed`.
private def cookie_authed(&allowed : String -> Bool)
  ProbeSimOrigin.new(->(req : String) {
    req.includes?("sid=abc123") && allowed.call(header(req, "Origin") || "") ? upgrade(req) : DENIED
  })
end

describe "review: websocket_origin_active" do
  describe "false negatives: an Origin allowlist an attacker-registered host satisfies" do
    # All three accept `https://acme.test.attacker.example` or `https://attacker-acme.test`,
    # hosts anyone can register. The single probe origin shares no label with the target, so it
    # is the one foreign origin these checks do refuse.
    it "a prefix check: origin.startsWith('https://acme.test')" do
      with_store do |store|
        probe_run_only(ID, ws_flow(store), cookie_authed { true }).size.should eq(1) # control: no Origin check
        probe_run_only(ID, ws_flow(store), cookie_authed(&.starts_with?("https://acme.test"))).size.should eq(1)
      end
    end

    it "a substring check: strings.Contains(origin, r.Host) in a gorilla CheckOrigin" do
      with_store do |store|
        probe_run_only(ID, ws_flow(store), cookie_authed(&.includes?("acme.test"))).size.should eq(1)
      end
    end

    it "a suffix check with no leading dot: origin.endsWith('acme.test')" do
      with_store do |store|
        probe_run_only(ID, ws_flow(store), cookie_authed(&.ends_with?("acme.test"))).size.should eq(1)
      end
    end
  end

  describe "false negatives: the cookie-less leg still carries the session" do
    it "an application session cookie whose name merely starts with an edge prefix (bm_session)" do
      with_store do |store|
        flow = ws_flow(store, cookie: "bm_session=abc123; theme=dark")
        origin = ProbeSimOrigin.new(->(req : String) { req.includes?("bm_session=abc123") ? upgrade(req) : DENIED })
        probe_run_only(ID, flow, origin).size.should eq(1)
      end
    end
  end

  describe "request budget: two handshakes per endpoint" do
    # SockJS (Spring STOMP's default transport) puts a random server id and session id in the
    # path of every connection: /{prefix}/{server}/{session}/websocket.
    it "probes a SockJS endpoint once, not once per connection" do
      with_store do |store|
        rule = A::WebSocketOriginActive.new
        first = rule.dedup_key(ws_flow(store, target: "/stomp/417/kq0vwbxr/websocket")).not_nil!
        first.should eq(rule.dedup_key(ws_flow(store, target: "/stomp/052/x3r1p9ad/websocket")))
      end
    end
  end

  describe "false positives: a handshake a cross-site page cannot build" do
    # The textbook CSWSH defence: the handshake needs the session cookie AND a per-session
    # token the page reads from its own DOM. Both legs replay the captured token, so the only
    # thing the cookie-less leg proves is that the cookie is needed too.
    it "a socket that needs the session cookie and a per-session CSRF token in the URL" do
      with_store do |store|
        flow = ws_flow(store, target: "/live?csrf=9f8e7d6c5b4a39281706f5e4d3c2b1a0")
        origin = ProbeSimOrigin.new(->(req : String) {
          req.includes?("sid=abc123") && req.lines.first.includes?("csrf=9f8e7d6c5b4a39281706f5e4d3c2b1a0") ? upgrade(req) : DENIED
        })
        probe_run_only(ID, flow, origin).should be_empty
      end
    end

    it "a socket that needs the session cookie and a per-session token in Sec-WebSocket-Protocol" do
      with_store do |store|
        flow = ws_flow(store, extra: "Sec-WebSocket-Protocol: v1.chat, csrf.9f8e7d6c5b4a39281706f5e4d3c2b1a0\r\n")
        origin = ProbeSimOrigin.new(->(req : String) {
          req.includes?("sid=abc123") && (header(req, "Sec-WebSocket-Protocol") || "").includes?("csrf.9f8e7d6c") ? upgrade(req) : DENIED
        })
        probe_run_only(ID, flow, origin).should be_empty
      end
    end
  end
end
