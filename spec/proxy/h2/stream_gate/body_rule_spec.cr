require "../../../spec_helper"
require "../../../support/h2_flow_rig"

# #1628: a Match&Replace BODY rule runs on HTTP/2 instead of downgrading the host. Every example
# puts a real h2 client and a real h2 origin on either side of `H2::Relay` over 127.0.0.1, both
# of which keep flow control honestly: each tracks its receive windows and records a
# FLOW_CONTROL_ERROR the moment one goes negative, and each sends only what its send windows
# allow. A shrink that strands credit or a grow that overruns a window shows up as a stall or an
# error, not as a pass.

private alias Frame = Gori::Proxy::H2::Frame
private alias HPACK = Gori::Proxy::H2::HPACK

private REQ  = Gori::Store::RuleTarget::Request
private RESP = Gori::Store::RuleTarget::Response
private BODY = Gori::Store::RulePart::Body

private alias BodySink = H2FlowRig::Sink
private alias Peer = H2FlowRig::Peer
private alias Answer = H2FlowRig::Answer
private alias BodyRig = H2FlowRig::Rig

private def post(path : String, length : Int32? = nil, authority = "127.0.0.1",
                 type = "application/x-www-form-urlencoded") : Array({String, String})
  head = [{":method", "POST"}, {":scheme", "https"}, {":authority", authority}, {":path", path},
          {"content-type", type}]
  head << {"content-length", length.to_s} if length
  head
end

private def get(path : String, authority = "127.0.0.1") : Array({String, String})
  [{":method", "GET"}, {":scheme", "https"}, {":authority", authority}, {":path", path}]
end

private def ok(length : Int32? = nil, type = "text/plain") : Array({String, String})
  head = [{":status", "200"}, {"content-type", type}]
  head << {"content-length", length.to_s} if length
  head
end

private def grpc_post : Array({String, String})
  [{":method", "POST"}, {":scheme", "https"}, {":authority", "127.0.0.1"},
   {":path", "/pkg.Svc/Ping"}, {"content-type", "application/grpc"}, {"te", "trailers"}]
end

private def echo(stream : UInt32, peer : Peer) : Answer
  {ok, "ok".to_slice, nil}
end

private def field(fields : Array({String, String}), name : String) : String?
  fields.find { |(n, _)| n == name }.try(&.[1])
end

# At rest, the sender's view of the receiver's connection window is the receiver's own: credit
# was neither stranded (a shrink) nor invented (a grow).
private def settled(sender : Peer, receiver : Peer) : Nil
  50.times do
    break if sender.send_conn == receiver.recv_conn
    sleep 10.milliseconds
  end
  sender.send_conn.should eq(receiver.recv_conn)
end

private def with_rules(&)
  with_store do |store|
    yield Gori::Rules.load(store), Gori::Interceptor.new(Gori::Scope.load(store))
  end
end

describe "H2::StreamGate body rules (#1628)" do
  it "shrinks a request body and makes its content-length true" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "hunter2", "x", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        body = "user=admin&password=hunter2"
        rig.client.send(1_u32, post("/login", body.bytesize), body.to_slice)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq("user=admin&password=x")
        field(origin.heads[1_u32], "content-length").should eq("21")
        rig.client.body_of(1_u32).should eq("ok")
        (rig.client.errors + origin.errors).should be_empty

        captured = rig.sink.requests.first
        String.new(captured.body.not_nil!).should eq("user=admin&password=x")
        rewrite = captured.rewrite.not_nil!
        String.new(rewrite.body.not_nil!).should eq(body)
        rewrite.hits.size.should eq(1)
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  # 100 KiB in, 200 KiB out: both past the 65,535-byte initial window, against an origin that
  # only allows 16 KiB per stream and credits it late, so the re-emit has to wait on the
  # origin's WINDOW_UPDATEs rather than on its connection window alone.
  it "grows a request body past the initial window without a stall or FLOW_CONTROL_ERROR" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "aa", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic, origin_window: 16_384_i64, lag: 20.milliseconds) { |s, p| echo(s, p) }
      begin
        body = "a" * 100_000
        rig.client.send(1_u32, post("/upload", body.bytesize), body.to_slice)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq("a" * 200_000)
        field(origin.heads[1_u32], "content-length").should eq("200000")
        (rig.client.errors + origin.errors).should be_empty

        # And the connection still carries a second, ordinary exchange afterwards: no credit was
        # stranded on either leg.
        rig.client.send(3_u32, post("/again", 3), "abc".to_slice)
        rig.client.wait_done(3_u32).should be_true
        origin.body_of(3_u32).should eq("aabc")
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  # The rewrite grows stream 1 by 29,000 bytes the client never sent, so the origin's connection
  # window is 29,000 short of what the client believes, and an origin slow to credit does not say
  # so for a while. Stream 3 is passthrough and fills what the client thinks is free: without
  # gori holding back what would overrun the origin, that is FLOW_CONTROL_ERROR.
  it "holds passthrough DATA back while the origin still owes gori for a grown body" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "x", "x" * 30, host: "127.0.0.1")
      rig = BodyRig.new(rules, ic, lag: 150.milliseconds) { |s, p| echo(s, p) }
      begin
        rig.client.send(1_u32, post("/grow", 1_000), ("x" * 1_000).to_slice)
        rig.client.wait_done(1_u32).should be_true
        body = "p" * 60_000
        rig.client.send(3_u32, post("/pass", body.bytesize, authority: "other.test"), body.to_slice)
        rig.client.wait_done(3_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq("x" * 30_000)
        origin.body_of(3_u32).should eq(body)
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  it "shrinks a response body past the initial window and fixes its content-length" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
      body = "SECRET" * 20_000 + "tail"
      rig = BodyRig.new(rules, ic) { |_, _| {ok(body.bytesize), body.to_slice, nil} }
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("tail")
        field(rig.client.heads[1_u32], "content-length").should eq("4")
        (rig.client.errors + rig.wait_origin.errors).should be_empty

        rig.client.send(3_u32, post("/y", 1), "q".to_slice)
        rig.client.wait_done(3_u32).should be_true
        rig.client.body_of(3_u32).should eq("tail")
        (rig.client.errors + rig.wait_origin.errors).should be_empty
        settled(rig.wait_origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  it "grows a response body with no declared length past the client's window" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "bbb", host: "127.0.0.1")
      body = "b" * 70_000
      rig = BodyRig.new(rules, ic) { |_, _| {ok, body.to_slice, nil} }
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("b" * 210_000)
        field(rig.client.heads[1_u32], "content-length").should be_nil
        (rig.client.errors + rig.wait_origin.errors).should be_empty
        settled(rig.wait_origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  # Stream 1's response is a body rule's and is still arriving; stream 3's is for a host no rule
  # matches (RFC 9113 §9.1.1 coalescing) and finishes its whole exchange in the meantime.
  it "does not hold up a concurrent stream the rule does not match" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "half", "HALF", host: "127.0.0.1")
      release = Channel(Nil).new
      rig = BodyRig.new(rules, ic) do |s, p|
        next {ok, "half".to_slice, nil} unless s == 1_u32
        p.send_head(1_u32, ok, false)
        p.send_body(1_u32, "first half,".to_slice, false)
        release.receive
        p.send_body(1_u32, " second half".to_slice, true)
        nil
      end
      begin
        rig.client.send_head(1_u32, get("/slow"), true)
        sleep 50.milliseconds
        rig.client.send_head(3_u32, get("/fast", "other.test"), true)
        rig.client.wait_done(3_u32).should be_true
        rig.client.body_of(3_u32).should eq("half")
        rig.client.heads.has_key?(1_u32).should be_true   # no declared length: the head went out
        rig.client.bodies.has_key?(1_u32).should be_false # its body is still with gori

        release.send(nil)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("first HALF, second HALF")
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Stream 1 declares its length, so its head waits for its body — and RFC 9113 §5.1.1 puts the
  # later stream 3 behind it. Stream 3's DATA waits parked, then both go out in order.
  it "releases a later stream behind a request head that waited for its body" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "one", "ONE", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send_head(1_u32, post("/first", 6), false)
        rig.client.send_body(1_u32, "one".to_slice, false)
        rig.client.send(3_u32, post("/second", 3, authority: "other.test"), "one".to_slice)
        sleep 50.milliseconds
        origin = rig.wait_origin
        origin.heads.should be_empty # nothing may open ahead of stream 1's held head

        rig.client.send_body(1_u32, "two".to_slice, true)
        rig.client.wait_done(1_u32).should be_true
        rig.client.wait_done(3_u32).should be_true
        origin.body_of(1_u32).should eq("ONEtwo")
        origin.body_of(3_u32).should eq("one")
        field(origin.heads[1_u32], "content-length").should eq("6")
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  it "carries trailers after a rewritten body" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "cat", "dog", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send(1_u32, post("/t", 5, type: "text/plain"), "a cat".to_slice, [{"x-checksum", "1"}])
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq("a dog")
        origin.trailers[1_u32].should eq([{"x-checksum", "1"}])
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # A padded frame is bytes only the assembler knows how to strip, so the body goes out as it
  # arrived, padding and all, and the flow says why.
  it "forwards a padded body unmodified" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "abc", "xyz", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send_head(1_u32, post("/p", 3), false)
        padded = Bytes[2] + "abc".to_slice + Bytes[0, 0]
        rig.client.send_raw_data(1_u32, padded, Frame::END_STREAM | Frame::PADDED)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.bodies[1_u32].to_slice.should eq(padded)
        rig.sink.requests.first.advisory.not_nil!.should contain("arrived padded")
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  # No declared length, so gori only finds out mid-body that it is over the ceiling: what it
  # buffered goes out as it arrived and the rest streams after it, credit following the bytes.
  it "spills a body that runs past the buffering ceiling and forwards it unmodified" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "z", "Z", host: "127.0.0.1")
      body = Bytes.new(Gori::Proxy::H2::StreamGate::MAX_RULE_BODY + 100_000, 'z'.ord.to_u8)
      rig = BodyRig.new(rules, ic) { |_, _| {ok, body, nil} }
      begin
        rig.client.send_head(1_u32, get("/big"), true)
        rig.client.wait_done(1_u32, 30.seconds).should be_true
        rig.client.bodies[1_u32].to_slice.should eq(body)
        rig.sink.responses.first.advisory.not_nil!.should contain("ceiling")
        (rig.client.errors + rig.wait_origin.errors).should be_empty
        settled(rig.wait_origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  # The rule is scoped to a host this connection is not, so the relay never builds the body
  # path: the origin sees the client's own DATA frames, boundaries and all.
  it "keeps the untouched frame path for a host no body rule matches" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: "alpha.test")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        body = "a" * 40_000
        rig.client.send(1_u32, post("/x", body.bytesize), body.to_slice)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq(body)
        origin.data_frames[1_u32].should eq([16_384, 16_384, 7_232])
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  it "forwards a body no rule changed as the peer's own frames" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        body = "a" * 40_000
        rig.client.send(1_u32, post("/x", body.bytesize), body.to_slice)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.body_of(1_u32).should eq(body)
        origin.data_frames[1_u32].should eq([16_384, 16_384, 7_232])
        field(origin.heads[1_u32], "content-length").should eq("40000")
        rig.sink.requests.first.rewrite.should be_nil
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  it "leaves a multipart/x-mixed-replace push streaming" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |_, _|
        {ok(type: "multipart/x-mixed-replace; boundary=frame"), "SECRET".to_slice, nil}
      end
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("SECRET")
      ensure
        rig.close
      end
    end
  end

  # #1901. As on h1, where one that is not chunked is buffered and rewritten.
  it "rewrites a multipart/x-mixed-replace body that declares its length" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |_, _|
        {ok(10, type: "multipart/x-mixed-replace; boundary=frame"), "SECRETtail".to_slice, nil}
      end
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("tail")
      ensure
        rig.close
      end
    end
  end

  # #1901. NDJSON is plain lines, so one that declares its length is a document that ends.
  it "rewrites an NDJSON body that declares its length" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
      body = %({"a":"SECRET"}\n{"b":"SECRET"}\n)
      rig = BodyRig.new(rules, ic) { |_, _| {ok(body.bytesize, type: "application/x-ndjson"), body.to_slice, nil} }
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq(%({"a":""}\n{"b":""}\n))
        field(rig.client.heads[1_u32], "content-length").should eq("18")
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  it "leaves a message stream with no declared length streaming, and says the rule did not run" do
    {"application/x-ndjson", "application/grpc-web+proto", "text/event-stream"}.each do |type|
      with_rules do |rules, ic|
        rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
        rig = BodyRig.new(rules, ic) { |_, _| {ok(type: type), "SECRET".to_slice, nil} }
        begin
          rig.client.send(1_u32, post("/x", 1), "q".to_slice)
          rig.client.wait_done(1_u32).should be_true
          rig.client.body_of(1_u32).should eq("SECRET")
          20.times { rig.sink.responses.empty? ? sleep(10.milliseconds) : break }
          advisory = rig.sink.responses.first.advisory.to_s
          advisory.should contain("Match&Replace was NOT applied to this response body")
          advisory.should contain(type)
        ensure
          rig.close
        end
      end
    end
  end

  # A length does not make these rewritable: each message carries its own length prefix.
  it "leaves gRPC-Web streaming even when it declares its length" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "SECRET", "", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |_, _| {ok(6, type: "application/grpc-web+proto"), "SECRET".to_slice, nil} }
      begin
        rig.client.send(1_u32, post("/x", 1), "q".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("SECRET")
      ensure
        rig.close
      end
    end
  end

  it "leaves a compressed body alone and says so on the flow" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        head = post("/x", 3) << {"content-encoding", "gzip"}
        rig.client.send(1_u32, head, "aaa".to_slice)
        rig.client.wait_done(1_u32).should be_true
        rig.wait_origin.body_of(1_u32).should eq("aaa")
        rig.sink.requests.first.advisory.not_nil!.should contain("arrived compressed")
      ensure
        rig.close
      end
    end
  end

  # gRPC (#1637): length-prefixed messages, `te: trailers`, and the status in TRAILERS. A unary
  # call has the rule run over each message's payload and the 5-byte prefix re-framed around it,
  # on a connection that stays h2.
  it "rewrites a unary gRPC call both ways, re-framing each message" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PINGED", host: "127.0.0.1")
      rules.add(RESP, BODY, "pong", "P", host: "127.0.0.1")
      message = Bytes[0, 0, 0, 0, 4] + "ping".to_slice
      reply = Bytes[0, 0, 0, 0, 4] + "pong".to_slice
      rig = BodyRig.new(rules, ic) do |_, _|
        {[{":status", "200"}, {"content-type", "application/grpc"}], reply, [{"grpc-status", "0"}]}
      end
      begin
        rig.client.send(1_u32, grpc_post, message)
        rig.client.wait_done(1_u32).should be_true
        origin = rig.wait_origin
        origin.bodies[1_u32].to_slice.should eq(Bytes[0, 0, 0, 0, 6] + "PINGED".to_slice)
        rig.client.bodies[1_u32].to_slice.should eq(Bytes[0, 0, 0, 0, 1] + "P".to_slice)
        rig.client.trailers[1_u32].should eq([{"grpc-status", "0"}])
        rig.sink.requests.first.rewrite.not_nil!.body.not_nil!.should eq(message)
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
      ensure
        rig.close
      end
    end
  end

  it "leaves a client-streaming gRPC call as it arrived" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PONG", host: "127.0.0.1")
      body = Bytes[0, 0, 0, 0, 4] + "ping".to_slice + Bytes[0, 0, 0, 0, 4] + "ping".to_slice
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send(1_u32, grpc_post, body)
        rig.client.wait_done(1_u32).should be_true
        rig.wait_origin.bodies[1_u32].to_slice.should eq(body)
        rig.sink.requests.first.advisory.not_nil!.should contain("more than one gRPC message")
      ensure
        rig.close
      end
    end
  end

  it "leaves a compressed gRPC message as it arrived" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PONG", host: "127.0.0.1")
      message = Bytes[1, 0, 0, 0, 4] + "ping".to_slice
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send(1_u32, grpc_post << {"grpc-encoding", "gzip"}, message)
        rig.client.wait_done(1_u32).should be_true
        rig.wait_origin.bodies[1_u32].to_slice.should eq(message)
        rig.sink.requests.first.advisory.not_nil!.should contain("compressed")
      ensure
        rig.close
      end
    end
  end

  # A bidirectional call whose client sends one message and waits for the reply before ending
  # the request: buffering it to END_STREAM would deadlock, so it goes on after the grace.
  it "lets a gRPC message whose stream does not end go on after the grace" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PONG", host: "127.0.0.1")
      message = Bytes[0, 0, 0, 0, 4] + "ping".to_slice
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send_head(1_u32, grpc_post, false)
        rig.client.send_body(1_u32, message, false)
        origin = rig.wait_origin
        deadline = Time.instant + 2.seconds
        until origin.bodies[1_u32].size == message.size || Time.instant > deadline
          sleep 5.milliseconds
        end
        origin.bodies[1_u32].to_slice.should eq(message)
        rig.client.send_body(1_u32, Bytes.empty, true)
        rig.client.wait_done(1_u32).should be_true
        rig.sink.requests.first.advisory.not_nil!.should contain("may be a streaming call")
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # The stall timer may be asleep until a held upload's 5 s deadline; a gRPC grace started under
  # it still runs out on time.
  it "ends a gRPC grace on time while a held upload's timer sleeps" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PONG", host: "127.0.0.1")
      message = Bytes[0, 0, 0, 0, 4] + "ping".to_slice
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send_head(1_u32, grpc_post, false)
        rig.client.send_head(3_u32, post("/up", 100), false)
        rig.client.send_body(3_u32, ("a" * 10).to_slice, false)
        sleep 50.milliseconds
        rig.client.send_body(1_u32, message, false)
        origin = rig.wait_origin
        deadline = Time.instant + 1.second
        until origin.bodies[1_u32].size == message.size || Time.instant > deadline
          sleep 5.milliseconds
        end
        origin.bodies[1_u32].to_slice.should eq(message)
      ensure
        rig.close
      end
    end
  end

  # Review #1: curl/nghttp2 and Firefox widen a stream's window right after the request and ack
  # late. That credit reached the origin before gori owned the response, so it is gori's to
  # spend: seeding the owned stream at the initial window alone stalled it at 65,535 bytes.
  it "spends stream credit the client granted before the response arrived" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      body = "b" * 300_000
      rig = BodyRig.new(rules, ic) { |_, _| {ok, body.to_slice, nil} }
      begin
        rig.client.stream_ack = 500_000_i64
        rig.client.send_head(1_u32, get("/x"), true)
        rig.client.bump(1_u32, 1_000_000)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("c" * 300_000)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Review #4: a request with no declared length may be full duplex, so it is never buffered —
  # here the origin answers before the request ends, as a Connect or ndjson stream would.
  it "leaves a request with no declared length streaming, full duplex included" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "ping", "PONG", host: "127.0.0.1")
      opened = ->(stream : UInt32, origin : Peer) do
        origin.send(stream, ok, "pong".to_slice)
        nil
      end
      rig = BodyRig.new(rules, ic, opened: opened) { |_, _| nil }
      begin
        rig.client.send_head(1_u32, post("/duplex"), false)
        rig.client.send_body(1_u32, "ping,".to_slice, false)
        rig.client.wait_done(1_u32).should be_true # the reply arrived while the request is open
        rig.client.send_body(1_u32, "ping".to_slice, true)
        origin = rig.wait_origin
        origin.wait_done(1_u32).should be_true
        origin.body_of(1_u32).should eq("ping,ping")
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Review #4: a response held for its declared length must not hold the origin's stream credit
  # for the REQUEST with it, or an origin that finishes its reply only after the whole upload
  # waits on an upload that waits on that credit.
  it "keeps the request's stream credit moving while its response head is held" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "hello", "HELLO", host: "127.0.0.1")
      opened = ->(stream : UInt32, origin : Peer) do
        origin.send_head(stream, ok(10), false)
        origin.send_body(stream, "hello".to_slice, false)
        origin.wait_done(stream)
        origin.send_body(stream, "world".to_slice, true)
        nil
      end
      rig = BodyRig.new(rules, ic, opened: opened) { |_, _| nil }
      begin
        upload = "u" * 200_000
        rig.client.send_head(1_u32, post("/up", type: "text/plain"), false)
        rig.client.send_body(1_u32, upload.to_slice, true)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("HELLOworld")
        rig.wait_origin.body_of(1_u32).should eq(upload)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Review #2: the origin would answer 100 Continue to a head gori was holding for the very body
  # the client will not send until it does.
  it "does not hold a request head that asks for 100-continue" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "abc", "xyz", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) { |s, p| echo(s, p) }
      begin
        rig.client.send_head(1_u32, post("/c", 3) << {"expect", "100-continue"}, false)
        origin = rig.wait_origin
        10.times { break if origin.heads.has_key?(1_u32); sleep 20.milliseconds }
        origin.heads.has_key?(1_u32).should be_true
        rig.client.send_body(1_u32, "abc".to_slice, true)
        rig.client.wait_done(1_u32).should be_true
        origin.body_of(1_u32).should eq("abc")
        rig.sink.requests.first.advisory.not_nil!.should contain("100-continue")
      ensure
        rig.close
      end
    end
  end

  # Review #3: each owned stream is credited as it arrives, so without a budget across streams
  # two bodies just over 8 MiB would sit in memory at once. The one that crosses it spills.
  # #1906: keep its credited bytes queued across the other stream's empty END_STREAM;
  # a frame that adds no bytes must not make that other stream spill too.
  it "spills the stream that crosses the connection's buffering budget" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      body = Bytes.new(8 * 1024 * 1024 + 32_768, 'b'.ord.to_u8)
      # Both bodies fit in the sender's credited window after the spill, even while
      # the receiver's connection window stays shut.
      sent = Channel(Nil).new(2)
      go = Channel(Nil).new(2)
      ended = Channel(Nil).new(2)
      rig = BodyRig.new(rules, ic) do |s, p|
        next {ok(65_534), Bytes.new(65_534, 'w'.ord.to_u8), nil} if s == 1_u32
        next {ok(0), Bytes.empty, nil} if s == 7_u32
        p.send_head(s, ok, false)
        p.send_body(s, body, false)
        sent.send(nil)
        go.receive
        p.send_raw_data(s, Bytes.empty, Frame::END_STREAM)
        ended.send(nil)
        nil
      end
      begin
        rig.client.hold_conn = true
        rig.client.stream_ack = 1_000_000_000_i64
        # Leave only one byte of connection window for the spilled body to drain into.
        rig.client.send_head(1_u32, get("/prime"), true)
        rig.client.wait_done(1_u32).should be_true
        rig.client.recv_conn.should eq(1)
        rig.client.send_head(3_u32, get("/one"), true)
        rig.client.send_head(5_u32, get("/two"), true)
        2.times { sent.receive }
        2.times { go.send(nil) }
        2.times { ended.receive }
        # A later response on the same origin socket proves both empty ends were handled
        # before the client reopens its window; no delay stands in for that ordering.
        rig.client.send_head(7_u32, get("/barrier"), true)
        rig.client.wait_done(7_u32).should be_true
        rig.client.stream_ack = 0_i64
        [3_u32, 5_u32].each { |id| rig.client.bump(id, body.size) }
        rig.client.release_conn
        rig.client.wait_done(3_u32, 30.seconds).should be_true
        rig.client.wait_done(5_u32, 30.seconds).should be_true
        got = [3_u32, 5_u32].map { |id| rig.client.bodies[id].to_slice }
        got.each(&.size.should(eq(body.size)))
        got.count(&.==(body)).should eq(1) # one spilled unmodified, the other was rewritten
        got.count(&.==(Bytes.new(body.size, 'c'.ord.to_u8))).should eq(1)
        advisories = rig.sink.responses.compact_map(&.advisory)
        advisories.any?(&.includes?("buffered on this connection")).should be_true
        (rig.client.errors + rig.wait_origin.errors).should be_empty
        settled(rig.wait_origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  # A body that finished arriving still sits with gori until a slow reader takes it, and its
  # sender was credited on arrival: it counts against the budget until it is written, or three
  # 8 MiB downloads to a client that never widens its streams hold 24 MiB.
  it "counts a finished body against the budget until the receiver takes it" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "zzz", "yyy", host: "127.0.0.1")
      size = 8 * 1024 * 1024
      sent = [] of UInt32
      rig = BodyRig.new(rules, ic) do |s, p|
        spawn do
          p.send(s, ok(size), Bytes.new(size, 'a'.ord.to_u8))
          sent << s
        end
        nil
      end
      begin
        rig.client.stream_ack = 1_000_000_000_i64 # a slow reader: no stream credit past the first window
        [1_u32, 3_u32, 5_u32].each do |id|
          rig.client.send_head(id, get("/big#{id}"), true)
          40.times { break if sent.includes?(id); sleep 50.milliseconds }
        end
        sent.should eq([1_u32, 3_u32]) # the third spilled, so its origin is credited only as gori sends
      ensure
        rig.close
      end
    end
  end

  # Review #5: h1 runs no rule over an empty body, so a `^` pattern does not invent one.
  it "runs no rule over an empty body" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "^", "X", match_kind: Gori::Store::MatchKind::Regex, host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |s, p|
        p.send_head(s, ok, false)
        p.send_raw_data(s, Bytes.empty, Frame::END_STREAM)
        nil
      end
      begin
        rig.client.send_head(1_u32, get("/empty"), true)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("")
      ensure
        rig.close
      end
    end
  end

  it "survives a reset from either side mid-buffer, and the connection carries on" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "q", "Q", host: "127.0.0.1")
      rules.add(RESP, BODY, "r", "R", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |s, p|
        case s
        when 3_u32 # the origin resets a response it was sending
          p.send_head(s, ok(10), false)
          p.send_body(s, "rrr".to_slice, false)
          p.send_rst(s)
          nil
        when 5_u32 # a response the client will reset
          p.send_head(s, ok, false)
          p.send_body(s, "rrr".to_slice, false)
          nil
        else
          {ok, "rr".to_slice, nil}
        end
      end
      begin
        # The client resets a request whose head gori is still holding for its body.
        rig.client.send_head(1_u32, post("/a", 10), false)
        rig.client.send_body(1_u32, "qqq".to_slice, false)
        rig.client.send_rst(1_u32)

        rig.client.send(3_u32, post("/b", 1), "q".to_slice)
        10.times { break if rig.client.resets.includes?(3_u32); sleep 20.milliseconds }
        rig.client.resets.should contain(3_u32)
        rig.client.heads.has_key?(3_u32).should be_false # its head was held for the body

        rig.client.send(5_u32, post("/c", 1), "q".to_slice)
        sleep 50.milliseconds
        rig.client.send_rst(5_u32)

        rig.client.send(7_u32, post("/d", 2), "qq".to_slice)
        rig.client.wait_done(7_u32).should be_true
        rig.client.body_of(7_u32).should eq("RR")
        origin = rig.wait_origin
        origin.heads.has_key?(1_u32).should be_false # never opened on the origin
        origin.body_of(7_u32).should eq("QQ")
        origin.resets.should contain(5_u32)
        (rig.client.errors + origin.errors).should be_empty
        settled(rig.client, origin)
        settled(origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  # The client widens SETTINGS_INITIAL_WINDOW_SIZE while gori owns its response and never acks
  # the stream itself, so the only room past 20,000 bytes is the setting's change (§6.9.2).
  it "follows a SETTINGS_INITIAL_WINDOW_SIZE change on an owned stream" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      body = "b" * 60_000
      rig = BodyRig.new(rules, ic, client_window: 20_000_i64) { |_, _| {ok, body.to_slice, nil} }
      begin
        rig.client.stream_ack = 10_000_000_i64
        rig.client.send_head(1_u32, get("/x"), true)
        sleep 100.milliseconds
        rig.client.bodies[1_u32].size.should eq(20_000)
        rig.client.change_initial(100_000_i64)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("c" * 60_000)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # A client that advertises a zero initial window and opens each stream only once its response
  # head is in: that credit is the origin's only way to send at all, so it cannot stop at gori.
  it "passes stream credit through to a sender that has none" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic, client_window: 0_i64) { |_, _| {ok, "bbbb".to_slice, nil} }
      begin
        rig.client.send_head(1_u32, get("/x"), true)
        50.times { break if rig.client.heads.has_key?(1_u32); sleep 20.milliseconds }
        rig.client.bump(1_u32, 100_000)
        rig.client.wait_done(1_u32, 3.seconds).should be_true
        rig.client.body_of(1_u32).should eq("cccc")
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # A spilled stream whose sender has used its whole window while the receiver's connection
  # window is spent: gori owes the sender the credit of every frame it still queues, so stream
  # credit the receiver grants then is not the sender's as well, or it is paid twice.
  it "passes no stream credit to a sender that queued frames gori still owes it for" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |s, p|
        p.send_head(s, ok, false)
        p.send_raw_data(s, Bytes[2] + "aaaaaaa".to_slice + Bytes[0, 0], Frame::PADDED) # spills it
        p.send_body(s, Bytes.new(200_000, 'a'.ord.to_u8), true)
        nil
      end
      begin
        rig.client.hold_conn = true
        rig.client.stream_ack = 1_000_000_000_i64
        rig.client.send_head(1_u32, get("/x"), true)
        origin = rig.wait_origin
        100.times { break if origin.send_conn == 0 && origin.send_window(1_u32) == 0; sleep 20.milliseconds }
        origin.send_window(1_u32).should eq(0)
        rig.client.bump(1_u32, 1_000)
        sleep 100.milliseconds
        origin.send_window(1_u32).should eq(0)
        rig.client.release_conn
        rig.client.bump(1_u32, 200_000)
        rig.client.wait_done(1_u32).should be_true
        rig.client.bodies[1_u32].size.should eq(200_010)
        (rig.client.errors + origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Review r2 #1: credit a client gives a stream AFTER its response ended (a slow reader acking
  # what it consumed) used to stay recorded for good, and past 1,024 such streams the stall the
  # pre-response credit fixes came back for every new one.
  it "keeps spending pre-response credit after many streams were credited late" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      body = "b" * 300_000
      rig = BodyRig.new(rules, ic) { |s, _| s < 2_049_u32 ? {ok, "ok".to_slice, nil} : {ok, body.to_slice, nil} }
      begin
        stream = 1_u32
        1_024.times do
          rig.client.send_head(stream, get("/x"), true)
          rig.client.wait_done(stream).should be_true
          rig.client.bump(stream, 1_000)
          stream += 2
        end
        rig.client.stream_ack = 500_000_i64
        rig.client.send_head(stream, get("/x"), true)
        rig.client.bump(stream, 1_000_000)
        rig.client.wait_done(stream).should be_true
        rig.client.body_of(stream).should eq("c" * 300_000)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # The same, through the other exit: the client credits a stream up front and the ORIGIN resets
  # it before any response, which only the response gate's own write of the RST sees.
  it "keeps spending pre-response credit after many origin resets" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      body = "b" * 300_000
      rig = BodyRig.new(rules, ic) do |s, p|
        next {ok, body.to_slice, nil} if s >= 2_049_u32
        p.send_rst(s)
        nil
      end
      begin
        stream = 1_u32
        1_024.times do
          rig.client.send_head(stream, get("/x"), true)
          rig.client.bump(stream, 1_000)
          stream += 2
        end
        50.times { break if rig.client.resets.size == 1_024; sleep 20.milliseconds }
        rig.client.resets.size.should eq(1_024)
        rig.client.stream_ack = 500_000_i64
        rig.client.send_head(stream, get("/x"), true)
        rig.client.bump(stream, 1_000_000)
        rig.client.wait_done(stream).should be_true
        rig.client.body_of(stream).should eq("c" * 300_000)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # GOAWAY names the last stream the origin will process; an owned one below it still finishes.
  it "finishes an owned stream across a GOAWAY" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "b", "c", host: "127.0.0.1")
      rig = BodyRig.new(rules, ic) do |s, p|
        p.send_goaway(s)
        {ok(5), "bbbbb".to_slice, nil}
      end
      begin
        rig.client.send_head(1_u32, get("/x"), true)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("ccccc")
        rig.client.goaways.should eq(1)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # A WebSocket over h2 (RFC 8441): the origin's `:status 200` opens a tunnel that never ends on
  # its own, so a response rule buffering it would hold every server frame until the socket closed.
  it "relays an extended CONNECT's tunnel with a response body rule live" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "zzz", "yyy", host: "127.0.0.1")
      opened = ->(stream : UInt32, origin : Peer) do
        origin.send_head(stream, [{":status", "200"}], false)
        origin.send_body(stream, Bytes[0x81, 0x05] + "hello".to_slice, false)
        nil
      end
      rig = BodyRig.new(rules, ic, opened: opened) { |_, _| nil }
      begin
        head = [{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"},
                {":authority", "127.0.0.1"}, {":path", "/chat"}, {"sec-websocket-version", "13"}]
        rig.client.send_head(1_u32, head, false)
        50.times { break if rig.client.bodies[1_u32].size > 0; sleep 20.milliseconds }
        rig.client.bodies[1_u32].size.should eq(7)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end

  # Past `Assembler::MAX_LIVE_STREAMS` open streams the assembler tracks no new one, so the gate
  # cannot see that this answer is to a CONNECT; it must not own a response it cannot place.
  it "relays an extended CONNECT's tunnel the assembler is not tracking" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "zzz", "yyy", host: "127.0.0.1")
      last = 2_u32 * Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS + 1
      opened = ->(stream : UInt32, origin : Peer) do
        if stream == last
          origin.send_head(stream, [{":status", "200"}], false)
          origin.send_body(stream, Bytes[0x81, 0x05] + "hello".to_slice, false)
        end
        nil
      end
      rig = BodyRig.new(rules, ic, opened: opened) { |_, _| nil }
      begin
        (1_u32...last).step(2) { |id| rig.client.send_head(id, get("/open#{id}"), true) }
        head = [{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"},
                {":authority", "127.0.0.1"}, {":path", "/chat"}, {"sec-websocket-version", "13"}]
        rig.client.send_head(last, head, false)
        100.times { break if rig.client.bodies[last].size > 0; sleep 20.milliseconds }
        rig.client.bodies[last].size.should eq(7)
        (rig.client.errors + rig.wait_origin.errors).should be_empty
      ensure
        rig.close
      end
    end
  end
end

# Against the gates directly, so the deadline can be short.
private class GatePair
  getter sink = BodySink.new
  getter up = IO::Memory.new   # what the origin was sent
  getter down = IO::Memory.new # what the client was sent
  getter out_gate : Gori::Proxy::H2::StreamGate
  getter in_gate : Gori::Proxy::H2::StreamGate
  @enc_in = HPACK::Encoder.new

  # `indexing`: the client's encoder inserts into its dynamic table, as a browser's does, so a
  # block that reaches the origin out of order or re-encoded is one that would decode wrong.
  def initialize(rules : Gori::Rules, ic : Gori::Interceptor, deadline : Time::Span, indexing = false)
    @enc_out = HPACK::Encoder.new(indexing: indexing)
    host = "api.example.com"
    assembler = Gori::Proxy::H2::Assembler.new(@sink, host, 443)
    @out_gate = Gori::Proxy::H2::StreamGate.new("out", @up, 1_i64, @sink, assembler, host, 443, ic,
      Gori::Proxy::H2::HeadRewrite.new("out", rules, assembler, host, true), body_rewriter: rules)
    @in_gate = Gori::Proxy::H2::StreamGate.new("in", @down, 1_i64, @sink, assembler, host, 443, ic,
      Gori::Proxy::H2::HeadRewrite.new("in", rules, assembler, host, true), nil, rules)
    @out_gate.peer = @in_gate
    @in_gate.peer = @out_gate
    @out_gate.hold_wait_deadline = deadline
    @in_gate.hold_wait_deadline = deadline
  end

  # The HEADERS payload the client sent.
  def request(stream : UInt32, fields : Array({String, String}), end_stream = false) : Bytes
    flags = Frame::END_HEADERS | (end_stream ? Frame::END_STREAM : 0_u8)
    payload = @enc_out.encode(fields)
    @out_gate.accept(Frame::Header.new(Frame::Type::Headers.value, flags, stream, payload))
    payload
  end

  def response(stream : UInt32, fields : Array({String, String})) : Nil
    @in_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, stream, @enc_in.encode(fields)))
  end

  def data(gate : Gori::Proxy::H2::StreamGate, stream : UInt32, body : String, last = false) : Nil
    gate.accept(Frame::Header.new(Frame::Type::Data.value, last ? Frame::END_STREAM : 0_u8, stream, body.to_slice))
  end

  def frames(io : IO::Memory) : Array(Frame::Header)
    GatePair.frames_of(io)
  end

  def self.frames_of(io : IO::Memory) : Array(Frame::Header)
    frames = [] of Frame::Header
    reader = IO::Memory.new(io.to_slice)
    while f = Frame.read(reader)
      frames << f
    end
    frames
  end

  def close : Nil
    @out_gate.close
    @in_gate.close
  end
end

private def shape(frames : Array(Frame::Header)) : Array({Frame::Type?, UInt32})
  frames.map { |w| {w.frame_type, w.stream_id} }
end

private API = "api.example.com"

describe "H2::StreamGate body rules: the stall deadline" do
  # Review #2: a request head held for a declared length whose body stalls goes out by the
  # deadline, and the stream opened behind it goes out after it.
  it "releases a stalled request head, and the stream behind it" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "one", "ONE", host: API)
      g = GatePair.new(rules, ic, 50.milliseconds)
      g.request(1_u32, post("/first", 10, authority: API))
      g.data(g.out_gate, 1_u32, "one")
      g.request(3_u32, get("/second", API), true)
      g.up.size.should eq(0) # stream 1 waits for its body, stream 3 waits for stream 1

      sleep 150.milliseconds
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}, {Frame::Type::Headers, 3_u32}])
      String.new(frames[1].payload).should eq("one") # the partial body, unmodified
      g.close
    end
  end

  # Review r2 #2: the deadline measures a STALL. A body still arriving is waited for, however
  # long it takes in total — with nothing waiting behind it, the wall never runs (#1658).
  it "waits for a request body that is slow but still arriving" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: API)
      g = GatePair.new(rules, ic, 80.milliseconds)
      g.request(1_u32, post("/slow", 6, authority: API))
      6.times do |i|
        sleep 40.milliseconds
        g.data(g.out_gate, 1_u32, "a", i == 5)
      end
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}])
      String.new(frames[1].payload).should eq("bbbbbb") # rewritten: 240 ms in all, never 80 idle
      g.close
    end
  end

  # Review r2 #2: a held RESPONSE head blocks no other stream, so it has no deadline at all.
  it "waits for a response body however slowly it arrives" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "one", "ONE", host: API)
      g = GatePair.new(rules, ic, 30.milliseconds)
      g.request(1_u32, get("/x", API), true)
      g.response(1_u32, ok(6))
      g.data(g.in_gate, 1_u32, "one")
      sleep 120.milliseconds
      g.down.size.should eq(0)
      g.data(g.in_gate, 1_u32, "two", true)
      frames = g.frames(g.down)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}])
      String.new(frames[1].payload).should eq("ONEtwo")
      g.close
    end
  end

  # Review r2 #3: a request that finished and was rewritten, then waited behind a slower lower
  # stream, is not stalled. Stream 3 finishes at once; stream 1 keeps trickling, so if stream 3
  # still counted as held it would be the first judged late, and spilled with a false advisory.
  it "does not skip a finished request that waited behind a slower one" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "one", "ONE", host: API)
      g = GatePair.new(rules, ic, 80.milliseconds)
      g.request(1_u32, post("/slow", 10, authority: API))
      g.data(g.out_gate, 1_u32, "o")
      g.request(3_u32, post("/done", 3, authority: API))
      g.data(g.out_gate, 3_u32, "one", true)
      sleep 50.milliseconds
      g.data(g.out_gate, 1_u32, "n") # stream 1 is still arriving: its stall clock restarts
      sleep 200.milliseconds         # ...then it stalls, and goes out at the deadline
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}, {Frame::Type::Data, 1_u32},
                               {Frame::Type::Headers, 3_u32}, {Frame::Type::Data, 3_u32}])
      String.new(frames[4].payload).should eq("ONE")
      done = g.sink.requests.find! { |r| r.target == "/done" }
      done.advisory.should be_nil
      g.close
    end
  end

  # #1658: a body still arriving is waited for only while nothing queues behind it. Once a later
  # open waits, the wall runs, and past it the upload goes out unmodified so the open can go.
  it "releases a slow upload by the wall clock once a later request waits behind it" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: API)
      g = GatePair.new(rules, ic, 60.milliseconds)
      g.request(1_u32, post("/slow", 8, authority: API))
      g.request(3_u32, get("/next", API), true)
      8.times do |i|
        sleep 20.milliseconds # never 60 idle: only the wall can release it
        g.data(g.out_gate, 1_u32, "a", i == 7)
      end
      frames = shape(g.frames(g.up))
      frames.index!({Frame::Type::Headers, 3_u32}).should be < frames.rindex!({Frame::Type::Data, 1_u32})
      data_of(g.frames(g.up), 1_u32).should eq("aaaaaaaa") # unmodified
      slow = g.sink.requests.find! { |r| r.target == "/slow" }
      slow.advisory.not_nil!.should contain("still arriving")
      g.close
    end
  end

  # Review of #1663: only the head first in line holds the opens behind it. One behind an
  # intercept hold moves nothing by spilling, so it keeps waiting for its body and its rewrite.
  it "runs no wall on an upload queued behind another hold" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: API)
      ic.toggle
      ic.set_filter("path:/held")
      g = GatePair.new(rules, ic, 60.milliseconds)
      g.request(1_u32, get("/held", API), true)
      ic.pending.size.should eq(1)
      g.request(3_u32, post("/slow", 8, authority: API))
      g.request(5_u32, get("/next", API), true)
      8.times do |i|
        sleep 20.milliseconds # never 60 idle; 160 ms in all, past the wall
        g.data(g.out_gate, 3_u32, "a", i == 7)
      end
      g.up.size.should eq(0) # stream 1 is still held
      ic.forward(ic.pending.first.id)
      sleep 50.milliseconds
      data_of(g.frames(g.up), 3_u32).should eq("bbbbbbbb")
      g.sink.requests.find! { |r| r.target == "/slow" }.advisory.should be_nil
      g.close
    end
  end
end

# #1658: a request head held only for a body rule, or for order behind one, keeps the client's
# own HEADERS unless something actually goes out ahead of it or it does not go out as it came.
describe "H2::StreamGate body rules: the HPACK latch" do
  it "keeps the client's HEADERS byte for byte when nothing overtook a held head" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      sent = [g.request(1_u32, post("/first", 3, authority: API))]
      sent << g.request(3_u32, post("/second", 3, authority: API)) # queued behind stream 1
      g.data(g.out_gate, 1_u32, "one", true)
      g.data(g.out_gate, 3_u32, "two", true)
      sent << g.request(5_u32, get("/third", API), true)
      g.frames(g.up).select(&.frame_type.==(Frame::Type::Headers)).map(&.payload).should eq(sent)
      g.out_gate.@heads.engaged?.should be_false
      g.close
    end
  end

  it "re-encodes a block that goes out ahead of a held head, and the held head still decodes" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      g.request(1_u32, post("/stream", authority: API)) # no length: never held, stays open
      g.request(3_u32, post("/held", 3, authority: API) + [{"x-tag", "t3"}])
      trailer = [{"x-tag", "t3"}] # indexed against stream 3's insertion
      g.request(1_u32, trailer, true)
      g.data(g.out_gate, 3_u32, "one", true)
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Headers, 1_u32},
                               {Frame::Type::Headers, 3_u32}, {Frame::Type::Data, 3_u32}])
      heads_of(frames, 1_u32).last.should eq(trailer)
      heads_of(frames, 3_u32).first.should eq(post("/held", 3, authority: API) + [{"x-tag", "t3"}])
      g.close
    end
  end

  it "re-encodes a head queued behind one whose rewrite changed its length" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "one", "ONE!", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      g.request(1_u32, post("/grown", 3, authority: API) + [{"x-tag", "t1"}])
      second = post("/kept", 3, authority: API) + [{"x-tag", "t1"}] # indexed against stream 1's
      g.request(3_u32, second)
      g.data(g.out_gate, 3_u32, "two", true)
      g.data(g.out_gate, 1_u32, "one", true)
      frames = g.frames(g.up)
      field(heads_of(frames, 1_u32).first, "content-length").should eq("4")
      heads_of(frames, 3_u32).first.should eq(second)
      g.close
    end
  end

  it "re-encodes trailers parked behind a held head, ahead of a head queued after them" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      g.request(1_u32, post("/held", 3, authority: API))
      g.request(3_u32, post("/stream", authority: API)) # no length: queued for order only
      g.request(5_u32, get("/next", API) + [{"x-tag", "t5"}], true)
      trailer = [{"x-tag", "t5"}] # indexed against stream 5's insertion
      g.request(3_u32, trailer, true)
      g.data(g.out_gate, 1_u32, "one", true)
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}, {Frame::Type::Headers, 3_u32},
                               {Frame::Type::Headers, 3_u32}, {Frame::Type::Headers, 5_u32}])
      heads_of(frames, 3_u32).last.should eq(trailer)
      heads_of(frames, 5_u32).first.should eq(get("/next", API) + [{"x-tag", "t5"}])
      g.close
    end
  end

  # A block that overtakes a head held verbatim may carry a size update that SHRINKS the table,
  # evicting entries the held head's indexed references still name. The far decoder gets that
  # update only once no head held verbatim is left to go out, on the next block gori encodes.
  it "keeps a table shrink on an overtaking block until the verbatim head behind it is out" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      first = post("/stream", authority: API) + [{"x-tag", "t1"}]
      g.request(1_u32, first)                                             # no length: never held, stays open
      held = post("/held", 3, authority: API) + [{"x-tag", "t1"}]         # indexed against stream 1's
      g.request(3_u32, held)                                              # held verbatim for its body
      shrink = Bytes[0x20] + HPACK::Encoder.new.encode([{"x-done", "1"}]) # table to 0, then literals
      g.out_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        1_u32, shrink))
      g.data(g.out_gate, 3_u32, "one", true)
      g.out_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        5_u32, HPACK::Encoder.new.encode(get("/next", API))))

      heads = g.frames(g.up).select(&.frame_type.==(Frame::Type::Headers))
      heads.map(&.stream_id).should eq([1_u32, 1_u32, 3_u32, 5_u32])
      far = HPACK::Decoder.new # the origin's decoder, strict about every index
      heads.map { |f| far.decode(f.payload) }.should eq([first, [{"x-done", "1"}], held, get("/next", API)])
      heads[1].payload[0].should_not eq(0x20_u8)
      heads[3].payload[0].should eq(0x20_u8)
      far.max_size.should eq(0)
      g.close
    end
  end

  it "re-encodes a head queued behind a held head the client reset" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds, indexing: true)
      g.request(1_u32, post("/gone", 3, authority: API) + [{"x-tag", "t1"}])
      second = post("/kept", 3, authority: API) + [{"x-tag", "t1"}] # indexed against stream 1's
      sent = g.request(3_u32, second)
      g.out_gate.accept(Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))
      g.data(g.out_gate, 3_u32, "two", true)
      frames = g.frames(g.up)
      shape(frames).should eq([{Frame::Type::Headers, 3_u32}, {Frame::Type::Data, 3_u32}])
      frames.first.payload.should_not eq(sent)
      heads_of(frames, 3_u32).first.should eq(second)
      g.close
    end
  end
end

# One 4000-byte literal inserted into the dynamic table, then `n` one-byte references to it: a
# few KB of HPACK that decodes to n × 4 KB, with no pseudo-header (a trailer block).
private def amplified_trailers(n : Int32) : Bytes
  io = IO::Memory.new
  io.write_byte(0x40_u8) # literal with incremental indexing, new name
  io.write_byte(3_u8)
  io << "x-a"
  io.write_byte(0x7f_u8) # value length 4000, raw: 127 + varint(3873)
  rest = 4000 - 127
  while rest >= 128
    io.write_byte(((rest & 0x7f) | 0x80).to_u8)
    rest >>= 7
  end
  io.write_byte(rest.to_u8)
  io << "a" * 4000
  n.times { io.write_byte(0xbe_u8) } # dynamic index 62
  io.to_slice
end

# The frames without gori's WINDOW_UPDATEs, which credit an owned body back to its sender.
private def no_credit(frames : Array(Frame::Header)) : Array(Frame::Header)
  frames.reject(&.frame_type.==(Frame::Type::WindowUpdate))
end

# A block the gate re-encodes only when it engages the direction LATE — trailers behind an owned
# body, or a block overtaking a head held verbatim — reached that re-encode with no size check,
# so ~20 KB of HPACK became ~16 MB of literals written on the pump fiber. Such a block is refused
# as `finish` refuses one on a direction already engaged.
describe "H2::StreamGate body rules: an oversized block engaged late" do
  it "resets a stream whose trailers behind an owned response body decode past the h1 head limit" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "a", "b", host: API)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, get("/big", API), true)
      g.response(1_u32, ok) # no length: the head goes out, the body is owned
      g.data(g.in_gate, 1_u32, "aaa")
      g.in_gate.@heads.engaged?.should be_false
      GC.collect
      before = GC.stats.total_bytes
      g.in_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        1_u32, amplified_trailers(4000)))
      allocated = GC.stats.total_bytes - before

      shape(no_credit(g.frames(g.down))).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::RstStream, 1_u32}])
      shape(no_credit(g.frames(g.up))).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::RstStream, 1_u32}])
      g.sink.responses.first.error.should eq(Gori::Proxy::H2::HeadRewrite::OVERSIZED_REASON)
      allocated.should be < 4 * 1024 * 1024

      g.request(3_u32, get("/next", API), true)
      g.response(3_u32, ok(2))
      g.data(g.in_gate, 3_u32, "aa", true)
      frames = g.frames(g.down)
      heads_of(frames, 3_u32).first.should eq(ok(2))
      data_of(frames, 3_u32).should eq("bb")
      g.close
    end
  end

  it "resets a stream whose block overtaking a verbatim head decodes past the h1 head limit" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "absent", "x", host: API)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, post("/stream", authority: API)) # no length: never held, stays open
      g.request(3_u32, post("/held", 3, authority: API))
      GC.collect
      before = GC.stats.total_bytes
      g.out_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        1_u32, amplified_trailers(4000)))
      allocated = GC.stats.total_bytes - before
      allocated.should be < 4 * 1024 * 1024
      g.data(g.out_gate, 3_u32, "one", true)

      up = g.frames(g.up)
      shape(up).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::RstStream, 1_u32},
                           {Frame::Type::Headers, 3_u32}, {Frame::Type::Data, 3_u32}])
      heads_of(up, 3_u32).first.should eq(post("/held", 3, authority: API))
      shape(no_credit(g.frames(g.down))).should eq([{Frame::Type::RstStream, 1_u32}])
      g.close
    end
  end

  it "refuses an oversized request queued verbatim behind a head whose rewrite changed its length" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "one", "ONE!", host: API)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, post("/grown", 3, authority: API))
      big = IO::Memory.new
      big.write(HPACK::Encoder.new.encode(get("/big", API)))
      big.write(amplified_trailers(4000))
      g.out_gate.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM,
        3_u32, big.to_slice))
      GC.collect
      before = GC.stats.total_bytes
      g.data(g.out_gate, 1_u32, "one", true) # the rewrite re-encodes every head queued behind it
      allocated = GC.stats.total_bytes - before
      allocated.should be < 4 * 1024 * 1024

      up = g.frames(g.up)
      shape(up).should eq([{Frame::Type::Headers, 1_u32}, {Frame::Type::Data, 1_u32}])
      field(heads_of(up, 1_u32).first, "content-length").should eq("4")
      shape(no_credit(g.frames(g.down))).should eq([{Frame::Type::RstStream, 3_u32}])
      g.close
    end
  end
end

# Every header block in `frames` for `stream`, decoded in wire order (one HPACK context).
private def heads_of(frames : Array(Frame::Header), stream : UInt32) : Array(Array({String, String}))
  dec = HPACK::Decoder.new
  frames.select(&.frame_type.==(Frame::Type::Headers)).compact_map do |f|
    fields = dec.decode(f.payload)
    f.stream_id == stream ? fields : nil
  end
end

private def data_of(frames : Array(Frame::Header), stream : UInt32) : String
  String.build { |io| frames.each { |f| io.write(f.payload) if f.frame_type == Frame::Type::Data && f.stream_id == stream } }
end

# h1 rewrites a held body before the operator sees it (`ClientConn#handle_held_request`).
describe "H2::StreamGate body rules: an intercept hold" do
  it "shows and forwards the rule's rewrite of a held request body" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "hunter2", "x", host: API)
      ic.toggle
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, post("/login", 16, authority: API))
      g.data(g.out_gate, 1_u32, "password=hunter2", true)
      item = ic.pending.first
      String.new(item.raw).should contain("content-length: 10")
      String.new(item.raw).should end_with("password=x")
      ic.forward(item.id)
      sleep 50.milliseconds

      frames = g.frames(g.up)
      field(heads_of(frames, 1_u32).first, "content-length").should eq("10")
      data_of(frames, 1_u32).should eq("password=x")
      captured = g.sink.requests.first
      String.new(captured.body.not_nil!).should eq("password=x")
      captured.rewrite.not_nil!.hits.size.should eq(1)
      captured.intercept_original.should be_nil
      g.close
    end
  end

  it "keeps the client's own request beside an edit of the rewrite" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "hunter2", "x", host: API)
      ic.toggle
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, post("/login", 16, authority: API))
      g.data(g.out_gate, 1_u32, "password=hunter2", true)
      item = ic.pending.first
      ic.forward(item.id, String.new(item.raw).sub("password=x", "password=y").to_slice)
      sleep 50.milliseconds

      data_of(g.frames(g.up), 1_u32).should eq("password=y")
      original = String.new(g.sink.requests.first.intercept_original.not_nil!)
      original.should contain("content-length: 16")
      original.should end_with("password=hunter2")
      g.close
    end
  end

  # The response leg's twin (V54): the origin's own response, before the rule, is kept beside
  # the operator's edit, and the rule's record keeps its hits only.
  it "keeps the origin's own response beside an edit of the rewrite" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "a", "b", host: API)
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, get("/x", API), true)
      g.response(1_u32, ok(3))
      g.data(g.in_gate, 1_u32, "aaa", true)
      item = ic.pending.first
      String.new(item.raw).should end_with("bbb")
      ic.forward(item.id, String.new(item.raw).sub("bbb", "ccc").to_slice)
      sleep 50.milliseconds

      data_of(g.frames(g.down), 1_u32).should eq("ccc")
      captured = g.sink.responses.first
      String.new(captured.body.not_nil!).should eq("ccc")
      String.new(captured.intercept_original.not_nil!).should end_with("aaa")
      captured.rewrite.not_nil!.hits.size.should eq(1)
      g.close
    end
  end

  it "keeps no response original when the held rewrite is forwarded as shown" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "a", "b", host: API)
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, get("/x", API), true)
      g.response(1_u32, ok(3))
      g.data(g.in_gate, 1_u32, "aaa", true)
      ic.forward(ic.pending.first.id)
      sleep 50.milliseconds

      captured = g.sink.responses.first
      captured.intercept_original.should be_nil
      String.new(captured.rewrite.not_nil!.body.not_nil!).should eq("aaa")
      g.close
    end
  end

  # A HEAD-ONLY hold (no content-length) lets DATA past the gate untouched, so the origin's body
  # is the one the flow stores: the original carries it, not an empty body the origin never sent.
  it "keeps the passed-through body in the original of an edited head-only response hold" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "a", "b", host: API)
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, get("/x", API), true)
      g.response(1_u32, ok)
      sleep 20.milliseconds
      item = ic.pending.first
      item.head_only?.should be_true
      ic.forward(item.id, String.new(item.raw).sub("text/plain", "text/html").to_slice)
      sleep 30.milliseconds
      g.data(g.in_gate, 1_u32, "aaa", true)
      sleep 50.milliseconds

      captured = g.sink.responses.first
      String.new(captured.body.not_nil!).should eq("aaa")
      original = String.new(captured.intercept_original.not_nil!)
      original.should contain("text/plain")
      original.should end_with("\r\n\r\naaa")
      g.close
    end
  end

  it "keeps the passed-through body in the original of an edited head-only request hold" do
    with_rules do |rules, ic|
      ic.toggle
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, [{":method", "POST"}, {":scheme", "https"}, {":authority", API}, {":path", "/up"}])
      sleep 20.milliseconds
      item = ic.pending.first
      item.head_only?.should be_true
      ic.forward(item.id, String.new(item.raw).sub("/up", "/edited").to_slice)
      sleep 30.milliseconds
      g.data(g.out_gate, 1_u32, "upload", true)
      g.response(1_u32, ok(0))
      g.data(g.in_gate, 1_u32, "", true)
      sleep 50.milliseconds

      captured = g.sink.requests.first
      captured.target.should eq("/edited")
      original = String.new(captured.intercept_original.not_nil!)
      original.should contain("/up")
      original.should end_with("\r\n\r\nupload")
      g.close
    end
  end

  # A held response's receiver window is known only as far as its sender was granted it.
  it "does not grow a held response past what its sender was allowed" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "a", "aaaa", host: API)
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      g = GatePair.new(rules, ic, 5.seconds)
      g.request(1_u32, get("/x", API), true)
      g.response(1_u32, ok(3))
      g.data(g.in_gate, 1_u32, "aaa", true)
      ic.forward(ic.pending.first.id)
      sleep 50.milliseconds

      data_of(g.frames(g.down), 1_u32).should eq("aaa")
      g.sink.responses.first.advisory.not_nil!.should contain("held at intercept")
      g.close
    end
  end
end

# `Relay#gates` is private; a thin caller (test binary only) lets the spec read the gates it
# builds for one connection.
class Gori::Proxy::H2::Relay
  def spec_gates : {Gori::Proxy::H2::StreamGate?, Gori::Proxy::H2::StreamGate?}
    gates(1_i64, Gori::Proxy::H2::Assembler.new(@sink, @host, @port))
  end
end

describe "H2::Relay body-rule path" do
  # A connection no body rule matches pays nothing for the path (P6): no flow-control state, so
  # every frame takes each gate's plain branch.
  it "builds flow-control state only for a host a body rule matches" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "a", "b", host: "alpha.test")
      [{"127.0.0.1", false}, {"alpha.test", true}].each do |(host, built)|
        relay = Gori::Proxy::H2::Relay.new(IO::Memory.new, IO::Memory.new, host, 443, BodySink.new,
          rewriter: rules, interceptor: ic)
        relay.spec_gates.each { |gate| gate.not_nil!.@flow.nil?.should eq(!built) }
      end
    end
  end
end

# The two gates of a body-rule connection over in-memory legs, driven frame by frame, so a spec
# can play a sender that ignores flow control (the peers in `H2FlowRig` never do).
private class MemRig
  getter c2s : Gori::Proxy::H2::StreamGate
  getter s2c : Gori::Proxy::H2::StreamGate
  getter sink : BodySink
  getter client = IO::Memory.new
  getter enc_out = HPACK::Encoder.new
  getter enc_in = HPACK::Encoder.new

  def initialize(rules : Gori::Rules, ic : Gori::Interceptor)
    @sink = BodySink.new
    assembler = Gori::Proxy::H2::Assembler.new(@sink, "api.example.com", 443)
    @c2s = Gori::Proxy::H2::StreamGate.new("out", IO::Memory.new, 1_i64, @sink, assembler, "api.example.com", 443, ic,
      Gori::Proxy::H2::HeadRewrite.new("out", rules, assembler, "api.example.com", true), body_rewriter: rules)
    @s2c = Gori::Proxy::H2::StreamGate.new("in", @client, 1_i64, @sink, assembler, "api.example.com", 443, ic,
      Gori::Proxy::H2::HeadRewrite.new("in", rules, assembler, "api.example.com", true), nil, rules)
    @c2s.peer = @s2c
    @s2c.peer = @c2s
  end

  def open(response : Array({String, String})) : Nil
    @c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::END_STREAM, 1_u32,
      @enc_out.encode(get("/big", "api.example.com"))))
    @s2c.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32, @enc_in.encode(response)))
  end

  def written_data : Int32
    frames = [] of Frame::Header
    reader = IO::Memory.new(@client.to_slice)
    while frame = (Frame.read(reader) rescue nil)
      frames << frame
    end
    frames.select { |f| f.frame_type == Frame::Type::Data }.sum(&.payload.size)
  end
end

# How many of `count` 16 KiB DATA frames the origin got to send before the gate ended the
# connection, or nil when it took them all. `padded` pads the first one (pad length 0).
private def blast_until_refused(rig : MemRig, count : Int32, padded = false) : Int32?
  count.times do |i|
    flags = padded && i == 0 ? Frame::PADDED : 0_u8
    payload = Bytes.new(16384) { |j| flags != 0 && j == 0 ? 0_u8 : 0x41_u8 }
    rig.s2c.accept(Frame::Header.new(Frame::Type::Data.value, flags, 1_u32, payload))
  rescue Gori::Error
    return i
  end
  nil
end

private EMPTY_DATA  = Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, Bytes.empty)
private KEPT_FRAMES = Gori::Proxy::H2::StreamGate::MAX_RULE_BUFFERED // Gori::Proxy::H2::StreamGate::EMPTY_DATA_COST

private BLAST_BOUND = 65_535 + Gori::Proxy::H2::StreamGate::OVERRUN_SLACK + 16384

# A conformant sender never sends past the window its receiver advertised; on the plain relay TCP
# backpressure is what stops one that does. Nothing blocks on the body-rule path, so every frame
# such a sender sent past the window used to be parked here, without bound.
describe "H2::StreamGate body rules against a sender that ignores flow control" do
  it "ends the connection instead of parking passthrough DATA past the receiver's window" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      # gzip: the rule cannot read it, so this is a passthrough stream on a rule connection.
      rig.open(ok + [{"content-encoding", "gzip"}])
      refused_at = blast_until_refused(rig, 256).not_nil!
      (refused_at * 16384).should be <= BLAST_BOUND
      rig.written_data.should be <= 65_535 # nothing past the receiver's window was written
    end
  end

  it "ends the connection instead of queueing an owned stream's DATA past the windows" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.open(ok) # owned: the rule can read it, and the padded first frame spills it at once
      refused_at = blast_until_refused(rig, 256, padded: true).not_nil!
      # gori credits the sender for every owned byte it writes, so the window it may legitimately
      # fill is the receiver's twice over: what gori wrote, and what that credit allowed after it.
      (refused_at * 16384).should be <= BLAST_BOUND + 65_535
    end
  end

  # A frame with no payload spends no window and no buffer budget, so neither ceiling above ever
  # stopped a sender of nothing else.
  it "gives up buffering a body made of empty DATA frames" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.open(ok(100))
      rig.client.size.should eq(0) # the head waits for its declared body
      (KEPT_FRAMES + 1).times { rig.s2c.accept(EMPTY_DATA) }
      frames = GatePair.frames_of(rig.client)
      frames.size.should be > KEPT_FRAMES # what arrived went out as it arrived
      frames.first.frame_type.should eq(Frame::Type::Headers)
    end
  end

  it "ends the connection instead of parking empty DATA behind a shut window" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.open(ok + [{"content-encoding", "gzip"}])
      5.times { rig.s2c.accept(Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, Bytes.new(16384, 0x41_u8))) }
      expect_raises(Gori::Error, /too many frames/) do
        (KEPT_FRAMES + 1).times { rig.s2c.accept(EMPTY_DATA) }
      end
    end
  end

  # Trailers wait behind an owned body re-encoded, so a few octets of table references park
  # hundreds of kilobytes each.
  it "ends the connection instead of parking trailer blocks behind a body that never ends" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.open(ok(100))
      trailers = Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32, amplified_trailers(50))
      expect_raises(Gori::Error, /too many frames/) { 200.times { rig.s2c.accept(trailers) } }
    end
  end

  it "takes everything a sender that keeps to the window sends" do
    with_rules do |rules, ic|
      rules.add(RESP, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.open(ok + [{"content-encoding", "gzip"}])
      blast_until_refused(rig, 3).should be_nil
      rig.s2c.accept(Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, Bytes.new(16383, 0x41_u8)))
      rig.written_data.should eq(65_535)
    end
  end

  it "retains arrived request body bytes in History when capture stops during a body rule buffer" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      headers = [
        {":method", "POST"}, {":scheme", "https"}, {":authority", "api.example.com"},
        {":path", "/upload"}, {"content-length", "10"},
      ]
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32, rig.enc_out.encode(headers)))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, "hello".to_slice))
      rig.c2s.close

      rig.sink.requests.size.should eq(1)
      rig.sink.requests.first.body.should eq("hello".to_slice)
      rig.sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    end
  end

  it "retains arrived request body bytes in History when the client resets a body-rule stream" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      headers = [
        {":method", "POST"}, {":scheme", "https"}, {":authority", "api.example.com"},
        {":path", "/upload"}, {"content-length", "10"},
      ]
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32, rig.enc_out.encode(headers)))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, "hello".to_slice))
      rig.c2s.accept(Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))

      rig.sink.requests.size.should eq(1)
      rig.sink.requests.first.body.should eq("hello".to_slice)
      rig.sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    end
  end

  # Stream 1 is still waiting for its body, so stream 3's finished body sits in `sends`
  # (not `arrived`) until the earlier stream can release. Resetting it must keep those bytes.
  it "retains a finished body-rule request queued behind an earlier stream" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32,
        rig.enc_out.encode(post("/first", 10, "api.example.com"))))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 3_u32,
        rig.enc_out.encode(post("/upload", 6, "api.example.com"))))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, 3_u32, "secret".to_slice))
      rig.c2s.accept(Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 3_u32, Bytes[0, 0, 0, 8]))

      upload = rig.sink.requests.find { |r| r.target == "/upload" }.not_nil!
      upload.body.should eq("x".to_slice)
      String.new(upload.head).should contain("content-length: 1")
      rig.sink.responses.size.should eq(1)
      rig.sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    end
  end

  it "retains an unrewritten finished body queued behind an earlier stream when capture stops" do
    with_rules do |rules, ic|
      rules.add(REQ, BODY, "secret", "x", host: "api.example.com")
      rig = MemRig.new(rules, ic)
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 1_u32,
        rig.enc_out.encode(post("/first", 10, "api.example.com"))))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 3_u32,
        rig.enc_out.encode(post("/upload", 5, "api.example.com"))))
      rig.c2s.accept(Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, 3_u32, "hello".to_slice))
      rig.c2s.close

      upload = rig.sink.requests.find { |r| r.target == "/upload" }.not_nil!
      upload.body.should eq("hello".to_slice)
      String.new(upload.head).should contain("content-length: 5")
    end
  end
end
