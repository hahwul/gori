require "../../spec_helper"

{% skip_file if flag?(:without_http3) %}

require "../../support/h3_proxy_rig"

private alias Proxy = Gori::Proxy
private alias H3 = Gori::Proxy::H3
private alias Quic = Gori::Proxy::Quic
private alias Field = Gori::Proxy::H3::Qpack::Field
private alias Rig = H3ProxyRig::Rig
private alias Nat = H3ProxyRig::Nat
private alias Answer = H3ProxyRig::Answer

private REQ  = Gori::Store::RuleTarget::Request
private RESP = Gori::Store::RuleTarget::Response
private HEAD = Gori::Store::RulePart::Head
private BODY = Gori::Store::RulePart::Body
private STUB = Gori::Store::RuleOp::ShortCircuit
private SNI  = H3ProxyRig::SNI
private WAIT = H3ProxyRig::WAIT

describe Gori::Proxy::H3::Relay do
  it "keeps many requests on one connection apart" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.on { |req, stream| H3Origin.respond(stream, 200, body: "echo #{req.path}") }
      conn = rig.dial
      results = Channel({Int32, String}).new(20)
      20.times do |i|
        spawn do
          results.send({i, H3ProxyRig.exchange(conn, H3ProxyRig.get("/n/#{i}")).body})
        rescue ex
          results.send({i, "failed: #{ex.message}"})
        end
      end
      got = Array.new(20) { results.receive }.to_h
      20.times { |i| got[i].should eq("echo /n/#{i}") }
      rig.sink.await(20)
      rig.sink.requests.map(&.target).sort!.should eq((0...20).map { |i| "/n/#{i}" }.sort!)
      origin.connections.should eq(1)
      conn.close
    end
  end

  it "ends the origin's connection when the client's ends" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/")).status.should eq("200")
      origin.connections.should eq(1)
      conn.close
      deadline = Time.instant + WAIT
      until rig.server.http3_listening? && H3ProxyRig.origin_idle?(origin)
        fail "the origin leg outlived the client's" if Time.instant > deadline
        sleep 20.milliseconds
      end
    end
  end

  it "passes the origin's GOAWAY on, and refuses a later request as safe to retry" do
    H3ProxyRig.with_rig do |rig, origin|
      conn = rig.dial
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/first")).status.should eq("200")
      origin.goaway
      deadline = Time.instant + WAIT
      until conn.goaway_id
        fail "the client was never told the connection is going away" if Time.instant > deadline
        sleep 10.milliseconds
      end
      # The first request the client has not sent: the one it already had answered stands.
      conn.goaway_id.should eq(4_u64)
      # A client that sends anyway (the race a real one loses) is told it may retry.
      stream = H3::RequestStream.new(conn, conn.quic.open_bidi(WAIT))
      stream.read_timeout = WAIT
      stream.write_headers(H3ProxyRig.get("/late"))
      stream.finish
      error = expect_raises(IO::Error) { H3ProxyRig.read_answer(stream) }
      error.message.not_nil!.should contain("H3_REQUEST_REJECTED")
      origin.requests.map(&.path).should eq(["/first"])
      conn.close
    end
  end

  it "writes a held request off when its connection ends first" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, _origin|
        conn = rig.dial
        spawn { H3ProxyRig.exchange(conn, H3ProxyRig.get("/abandoned")) rescue nil }
        H3ProxyRig.await_held(ic)
        conn.close
        rig.sink.await
        rig.sink.responses.first.error.should eq(H3::Exchange::CLOSED_WHILE_HELD_REASON)
        ic.pending.should be_empty
      end
    end
  end

  # A browser's Stop cancels the request and keeps the connection, so nothing ends the hold.
  it "marks a held request its client cancelled, and still sends it when it is forwarded" do
    pending!("this ngtcp2 does not report STOP_SENDING") unless Quic.reports_stop_sending?
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        stream = conn.open_request(WAIT)
        stream.write_headers(H3ProxyRig.get("/cancelled"))
        stream.finish
        item = H3ProxyRig.await_held(ic)
        item.client_gone?.should be_false
        stream.stream.stop(0x010c_u64) # H3_REQUEST_CANCELLED
        deadline = Time.instant + WAIT
        until item.client_gone?
          fail "the cancelled hold was never marked" if Time.instant > deadline
          sleep 10.milliseconds
        end
        ic.pending.should eq([item])
        ic.forward(item.id).should be_true
        until origin.requests.map(&.path) == ["/cancelled"]
          fail "the forwarded request never reached the origin" if Time.instant > deadline
          sleep 10.milliseconds
        end
        conn.quic.dead?.should be_false
        conn.close
      end
    end
  end

  it "keeps both connections up while a request waits at Intercept past the idle timeout" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      ic.toggle
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, origin|
        conn = rig.dial
        result = Channel(Answer).new(1)
        spawn { result.send(H3ProxyRig.exchange(conn, H3ProxyRig.get("/patient"))) }
        item = H3ProxyRig.await_held(ic)
        conn.quic.dead?.should be_false
        origin.connections.should eq(1)
        ic.forward(item.id).should be_true
        result.receive.status.should eq("200")
        conn.close
      end
    end
  end

  # The frame log (History's FRAMES pane): every frame that crossed, in order, under the
  # CLIENT's stream id, with both peers' control streams beside them.
  it "logs the frames it relays and both peers' SETTINGS, and links each flow to them" do
    H3ProxyRig.with_rig do |rig, origin|
      origin.raw do |stream|
        while stream.read_event
        end
        stream.write_headers([Field.new(":status", "200")])
        stream.write_frame(0x21_u64, "grease".to_slice)
        stream.write_data("pong".to_slice)
        stream.finish
      end
      conn = rig.dial
      H3ProxyRig.exchange(conn, H3ProxyRig.get("/log", method: "POST"), "ping").body.should eq("pong")
      rig.sink.await
      flow = rig.sink.requests.first
      flow.h2_conn_id.should eq(rig.sink.frame_conns.first[0])
      flow.h2_stream_id.should eq(0_i64)
      rig.sink.frame_conns.first.should eq({1_i64, "localhost", origin.port, "h3"})

      on_stream = rig.sink.frames.select { |f| f[:stream] == 0 }
      on_stream.map { |f| {f[:direction], H3::Frame.name(f[:type]), f[:size]} }.should eq([
        {"out", "HEADERS", on_stream[0][:size]}, {"out", "DATA", 4},
        {"in", "HEADERS", on_stream[2][:size]}, {"in", "GREASE(0x21)", 6}, {"in", "DATA", 4},
      ])
      # Each peer's control stream opens with SETTINGS; the client's is `out`, the origin's `in`.
      settings = rig.sink.frames.select { |f| f[:type] == H3::Frame::SETTINGS }
      settings.map { |f| f[:direction] }.sort!.should eq(["in", "out"])
      settings.each(&.[:stream].should_not(eq(0)))
      conn.close
    end
  end

  it "logs what gori answered itself as the client's half of the stream" do
    H3ProxyRig.with_project do |rules, ic, _scope, _store|
      rules.add(REQ, HEAD, "/stub", "200 OK\n\nfrom gori", op: STUB).should be_true
      H3ProxyRig.with_rig(rules: rules, interceptor: ic) do |rig, _origin|
        conn = rig.dial
        H3ProxyRig.exchange(conn, H3ProxyRig.get("/stub")).body.should eq("from gori")
        rig.sink.await
        on_stream = rig.sink.frames.select { |f| f[:stream] == 0 }
        on_stream.map { |f| {f[:direction], H3::Frame.name(f[:type])} }.should eq([{"in", "HEADERS"}, {"in", "DATA"}])
        conn.close
      end
    end
  end
end
