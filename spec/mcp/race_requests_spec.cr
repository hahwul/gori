require "../spec_helper"
require "../support/mcp_harness"

# An h1 origin that accepts N connections (one per race member) and records each request line,
# replying 200 + a per-path body (`hit /path`) so a test can tell the members apart.
private def start_mcp_race_origin(seen : Channel(String)) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  port = origin.local_address.port
  spawn do
    while conn = origin.accept?
      spawn_with(conn) do |c|
        head = Gori::Proxy::Codec::Http1.read_head(c)
        line = head ? String.new(head).lines.first? : nil
        seen.send(line || "")
        body = "hit #{line.try(&.split(' ')[1]?)}"
        c << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n" << body
        c.flush
        c.close rescue nil
      end
    end
  rescue
  end
  port
end

private def seed_race_repeater(store, port : Int32, path : String) : Int64
  store.insert_repeater(target: "http://127.0.0.1:#{port}",
    request: "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n".to_slice,
    http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
end

# An origin answering every request with a REPLY_ROWS_BUDGET-sized body, a credential and
# `pad` bytes of filler header — the shape that outgrows a reply when nothing caps the members.
private def start_big_race_origin(pad : Int32 = 0) : TCPServer
  origin = TCPServer.new("127.0.0.1", 0)
  big = "x" * Gori::MCP::Tools::REPLY_ROWS_BUDGET
  filler = pad > 0 ? "X-Pad: #{"p" * pad}\r\n" : ""
  spawn do
    while conn = origin.accept?
      spawn_with(conn) do |c|
        Gori::Proxy::Codec::Http1.read_head(c)
        c << "HTTP/1.1 200 OK\r\nSet-Cookie: sid=secret\r\n#{filler}Content-Length: #{big.bytesize}\r\nConnection: close\r\n\r\n" << big
        c.flush
        c.close rescue nil
      end
    end
  rescue
  end
  origin
end

describe Gori::MCP::Server do
  describe "race_requests" do
    it "races two saved repeaters against one origin and returns a result per member" do
      with_store do |store|
        seen = Channel(String).new(4)
        port = start_mcp_race_origin(seen)
        a = seed_race_repeater(store, port, "/apply-coupon")
        b = seed_race_repeater(store, port, "/checkout")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_false
        payload = mcp_tool_payload(resp)
        payload["transport"].as_s.should eq("last-byte-sync h1")
        payload["responded"].as_i.should eq(2)
        members = payload["members"].as_a
        members.size.should eq(2)
        members.all?(&.["ok"].as_bool).should be_true
        members.all? { |m| m["status"].as_i == 200 }.should be_true
        # #1678: each member names its session and carries its own head and body — when every
        # side answers 200 the body is the only evidence of which request won.
        members.map(&.["id"].as_i64).should eq([a, b])
        members.each { |m| m["head"].as_s.should start_with("HTTP/1.1 200 OK\r\n") }
        members.map(&.["body"]["text"].as_s).should eq(["hit /apply-coupon", "hit /checkout"])
        payload["won_2xx"].as_i.should eq(2)

        got = [seen.receive, seen.receive].map(&.strip)
        got.sort.should eq(["GET /apply-coupon HTTP/1.1", "GET /checkout HTTP/1.1"])
      end
    end

    # The heads are redacted as send_request's headers are, and the bodies share the reply
    # budget: a race is not stored, so there is no chunk tool to page the rest from.
    it "redacts each member's head and holds the bodies to the reply budget" do
      with_store do |store|
        origin = start_big_race_origin
        port = origin.local_address.port
        a = seed_race_repeater(store, port, "/a")
        b = seed_race_repeater(store, port, "/b")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        members = mcp_tool_payload(resp)["members"].as_a
        members.each do |m|
          m["head"].as_s.should contain("Set-Cookie: sid=[REDACTED]")
          m["head"].as_s.should_not contain("secret")
          m["body"]["size"].as_i.should eq(Gori::MCP::Tools::REPLY_ROWS_BUDGET)
          m["body"]["truncated"].as_bool.should be_true
        end
        members.sum(&.["body"]["text"].as_s.bytesize).should be < Gori::MCP::Tools::REPLY_ROWS_BUDGET
        origin.close
      end
    end

    # Large heads must not eat the bodies (Σheads past the budget used to cut every body to 0
    # bytes) nor push the reply past the budget (heads went out whole: 256 KiB × 20 members).
    it "caps large heads too, keeping a body floor and the whole reply under budget" do
      with_store do |store|
        origin = start_big_race_origin(pad: 40_000)
        port = origin.local_address.port
        ids = %w[/a /b /c].map { |path| seed_race_repeater(store, port, path) }
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":#{ids},"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["content"][0]["text"].as_s.bytesize.should be <= Gori::MCP::Tools::REPLY_ROWS_BUDGET
        members = mcp_tool_payload(resp)["members"].as_a
        members.size.should eq(3)
        members.each do |m|
          m["head_truncated"].as_bool.should be_true
          m["head_size"].as_i.should be > 40_000
          m["head"].as_s.should contain("Set-Cookie: sid=[REDACTED]")
          m["body"]["text"].as_s.bytesize.should be > 0
        end
        origin.close
      end
    end

    # Layer 1 is asked of every member, not just the first: an out-of-scope path behind an
    # in-scope one used to go out, while the same request alone through send_request was refused.
    it "refuses the whole race when any member is out of scope, sending nothing" do
      with_store do |store|
        seen = Channel(String).new(4)
        port = start_mcp_race_origin(seen)
        Gori::Scope.load(store).add("include", "string", "127.0.0.1/api/")
        a = seed_race_repeater(store, port, "/api/ok")
        b = seed_race_repeater(store, port, "/internal/delete-all")
        tools = tools_for(store)
        # The first member alone is in scope: the refusal below is about the second.
        tools.call("send_request", JSON.parse(%({"repeater_id":#{a}}))).is_error.should be_false
        seen.receive.strip.should eq("GET /api/ok HTTP/1.1")
        {"race_requests", "timing_requests"}.each do |tool|
          r = tools.call(tool, JSON.parse(%({"repeater_ids":[#{a},#{b}]})))
          r.is_error.should be_true
          r.error_code.should eq("SCOPE_BLOCKED")
          r.text.should_not contain("/internal/delete-all")
          r.text.should start_with("repeater ##{b} on 127.0.0.1") # the session to fix, not "member 2"
        end
        select
        when line = seen.receive
          fail "a request went out: #{line}"
        when timeout(100.milliseconds)
        end
      end
    end

    # A PATH exclude on an included host said "target host … is outside the project's configured
    # scope", sending the agent to add an include that changes nothing.
    it "names the EXCLUDE rule when one refused an included host" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "127.0.0.1")
        scope.add("exclude", "string", "/admin")
        a = seed_race_repeater(store, 9, "/ok")
        b = seed_race_repeater(store, 9, "/admin/x")
        tools = tools_for(store)
        r = tools.call("race_requests", JSON.parse(%({"repeater_ids":[#{a},#{b}]})))
        r.error_code.should eq("SCOPE_BLOCKED")
        r.text.should match(/\Arepeater ##{b} on 127\.0\.0\.1 matches scope EXCLUDE rule #\d+ string "\/admin"/)
        r.text.should_not contain("outside")
        sent = tools.call("send_request", JSON.parse(%({"repeater_id":#{b}})))
        sent.text.should start_with("the target on 127.0.0.1 matches scope EXCLUDE rule #")
      end
    end

    it "refuses a race of fewer than two members" do
      with_store do |store|
        rid = seed_race_repeater(store, 9, "/only")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{rid}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("at least two")
      end
    end

    it "refuses a race whose members resolve to different origins" do
      with_store do |store|
        a = seed_race_repeater(store, 8001, "/a")
        b = seed_race_repeater(store, 8002, "/b")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("differ in origin")
      end
    end

    it "refuses a member id that names no session" do
      with_store do |store|
        a = seed_race_repeater(store, 9, "/a")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},999999],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("no repeater with id 999999")
      end
    end

    # Sibling parity: send_request's repeater_id replay and the TUI's group both refuse a session
    # whose request still holds live §…§ markers — the race must too, or it would put the literal
    # § bytes on the wire. verbatim waives it.
    it "refuses a member whose stored request holds live §…§ markers (waived by verbatim)" do
      with_store do |store|
        a = seed_race_repeater(store, 9, "/apply")
        b = store.insert_repeater(target: "http://127.0.0.1:9",
          request: "GET /q?x=§payload§ HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        args = %({"repeater_ids":[#{a},#{b}],"allow_unscoped":true})
        resp = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":#{args}}}), verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("§")
        # verbatim waives it → past the marker gate (fails later on the dead port, not INVALID_ARGUMENT).
        vargs = %({"repeater_ids":[#{a},#{b}],"allow_unscoped":true,"verbatim":true})
        vresp = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":#{vargs}}}), verify_upstream: false)[0]
        mcp_tool_payload(vresp)["members"]?.should_not be_nil # produced a race result, not a marker refusal
      end
    end

    # The group rides one Sender built from the anchor, so a member differing in SNI (or CL
    # policy / TLS preset) would be silently sent under the anchor's — refuse instead.
    it "refuses members that share an origin but differ in SNI" do
      with_store do |store|
        a = store.insert_repeater(target: "http://127.0.0.1:9", request: "GET /a HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        b = store.insert_repeater(target: "http://127.0.0.1:9", request: "GET /b HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: "other.example")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        text = resp["result"]["content"][0]["text"].as_s
        text.should contain("differ in SNI —")
        text.should_not contain("Content-Length policy")
      end
    end

    # send_request{repeater_id} refuses a handshake session ("use send_websocket"); a race sent it
    # as a plain request and reported the 101 as the exchange.
    it "refuses a WebSocket handshake member as send_request does" do
      with_store do |store|
        a = seed_race_repeater(store, 9, "/a")
        ws = "GET /chat HTTP/1.1\r\nHost: 127.0.0.1:9\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        b = store.insert_repeater(target: "http://127.0.0.1:9", request: ws.to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        resp["result"]["isError"].as_bool.should be_true
        resp["result"]["content"][0]["text"].as_s.should contain("repeater #{b} is a WebSocket handshake — use send_websocket")
      end
    end

    # A stored `""` SNI dials exactly like an unset one (`Plan` reads `sni.presence`), so it must
    # not split the group — the refusal used to fire naming every field and none that differed.
    it "races a member with an empty stored SNI beside one with none" do
      with_store do |store|
        a = store.insert_repeater(target: "http://127.0.0.1:9", request: "GET /a HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: nil)
        b = store.insert_repeater(target: "http://127.0.0.1:9", request: "GET /b HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".to_slice,
          http2: false, auto_cl: true, flow_id: nil, position: 0, sni: "")
        call = %({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"race_requests","arguments":{"repeater_ids":[#{a},#{b}],"allow_unscoped":true}}})
        resp = mcp_drive(store, call, verify_upstream: false)[0]
        mcp_tool_payload(resp)["members"]?.should_not be_nil
      end
    end

    # A race member goes through `Repeater::Sender`, whose Layer 2 is `send_block` (Sandbox
    # only): an exclude does not stop a hand-authored send, so the waiver must not promise one.
    it "promises only the Sandbox under allow_unscoped, as send_block enforces" do
      with_store do |store|
        listed = mcp_drive(store, %({"jsonrpc":"2.0","id":1,"method":"tools/list"}))[0]["result"]["tools"].as_a
        %w[race_requests timing_requests].each do |name|
          desc = listed.find! { |t| t["name"].as_s == name }["inputSchema"]["properties"]["allow_unscoped"]["description"].as_s
          desc.should contain("Sandbox still applies")
          desc.should_not contain("exclude")
        end
      end
    end
  end
end
