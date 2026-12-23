require "../../spec_helper"
require "log/spec"

private alias Frame = Gori::Proxy::H2::Frame
private alias HPACK = Gori::Proxy::H2::HPACK
private alias HeadBlock = Gori::Proxy::H2::Assembler::HeadBlock

# Records the decoded projection so a spec can assert what History would show.
private class RecSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest
  getter responses = [] of Gori::Store::CapturedResponse
  @id = 0_i64

  def on_request(req : Gori::Store::CapturedRequest) : Int64
    @requests << req
    @id += 1
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
    @responses << resp
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

# One literal substitution over the head TEXT — the shape every Match&Replace head rule has.
private class SubRewriter < Gori::Proxy::HeadRewriter
  def initialize(@from : String, @to : String, @on : Bool = true)
  end

  def active? : Bool
    @on
  end

  def rewrite_request(head : Bytes, host : String) : Bytes
    String.new(head).gsub(@from, @to).to_slice
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    String.new(head).gsub(@from, @to).to_slice
  end
end

private class HostSelectiveResponseRewriter < Gori::Proxy::HeadRewriter
  getter response_hosts = [] of String

  def initialize(@match_host : String)
  end

  def active? : Bool
    true
  end

  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    @response_hosts << host
    host == @match_host ? String.new(head).gsub("x-marker: original", "x-marker: rewritten").to_slice : head
  end
end

# The sandbox's BLOCKING gate: `StreamGate#undecodable` raises to end the connection when the
# sandbox is on and a head arrives with no URL to scope-test.
private class BlockingDeferrer
  include Gori::Proxy::H2::HeadRewrite::Deferrer
  getter told = [] of UInt32

  def defer?(block : Gori::Proxy::H2::HeadRewrite::Block) : Bool
    false
  end

  def undecodable(stream_id : UInt32) : Nil
    @told << stream_id
    raise Gori::Error.new("h2 sandbox: undecodable header block on stream #{stream_id}")
  end
end

# The sandbox-OFF disposition: told, but nothing is refused, so the frames go out verbatim (P7).
private class QuietDeferrer
  include Gori::Proxy::H2::HeadRewrite::Deferrer
  getter told = [] of UInt32

  def defer?(block : Gori::Proxy::H2::HeadRewrite::Block) : Bool
    false
  end

  def undecodable(stream_id : UInt32) : Nil
    @told << stream_id
  end
end

# A gate whose `defer?` RAISES — `StreamGate` ends the connection once `remember_refused`
# passes MAX_REFUSED_STREAMS, and that raise unwinds through the same `close`/`drain` path.
private class RefusingDeferrer
  include Gori::Proxy::H2::HeadRewrite::Deferrer

  def defer?(block : Gori::Proxy::H2::HeadRewrite::Block) : Bool
    raise Gori::Error.new("h2 out: over 4096 streams refused on one connection")
  end

  def undecodable(stream_id : UInt32) : Nil
  end
end

private class CountingRewriter < Gori::Proxy::HeadRewriter
  getter calls = 0

  def active? : Bool
    true
  end

  def rewrite_request(head : Bytes, host : String) : Bytes
    @calls += 1
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    @calls += 1
    head
  end
end

# Records the `head` of every block it is offered, and never defers one.
private class HeadRecorder
  include Gori::Proxy::H2::HeadRewrite::Deferrer
  getter heads = [] of Bytes?

  def defer?(block : Gori::Proxy::H2::HeadRewrite::Block) : Bool
    @heads << block.head
    false
  end

  def undecodable(stream_id : UInt32) : Nil
  end
end

# Records every block it is offered, and never defers one.
private class BlockRecorder
  include Gori::Proxy::H2::HeadRewrite::Deferrer
  getter blocks = [] of Gori::Proxy::H2::HeadRewrite::Block

  def defer?(block : Gori::Proxy::H2::HeadRewrite::Block) : Bool
    @blocks << block
    false
  end

  def undecodable(stream_id : UInt32) : Nil
  end
end

private def pipeline(rewriter : Gori::Proxy::HeadRewriter, direction = "out",
                     sink = RecSink.new) : {Gori::Proxy::H2::HeadRewrite, Gori::Proxy::H2::Assembler, RecSink}
  assembler = Gori::Proxy::H2::Assembler.new(sink, "api.example.com", 443)
  {Gori::Proxy::H2::HeadRewrite.new(direction, rewriter, assembler, "api.example.com"), assembler, sink}
end

# Feed one frame and collect what the relay would forward, plus the projection it would hand
# the assembler — mirroring `Relay#pump` exactly.
private def push(pipe, assembler, frame : Frame::Header) : Array(Frame::Header)
  emitted = [] of Frame::Header
  pipe.accept(frame) do |f, pre|
    emitted << f
    assembler.feed("out", f, pre)
  end
  emitted
end

private def headers(stream : UInt32, block : Bytes, flags = Frame::END_HEADERS | Frame::END_STREAM) : Frame::Header
  Frame::Header.new(Frame::Type::Headers.value, flags, stream, block)
end

private def req(path : String) : Array({String, String})
  [{":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", path}]
end

# One header block carrying an `Alt-Svc`, fed through `direction` with the h3 strip in the
# state the example is about. Yields what the client would receive. The switch is process-
# global, so it is restored whatever the example does.
private def with_strip(value : String, on : Bool, direction = "in", &)
  before = Gori::Settings.strip_alt_svc?
  begin
    Gori::Settings.strip_alt_svc = on
    pipe, assembler, sink = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: direction)
    # A response projects onto the request that opened its stream, so the "in" examples need
    # one — fed straight to the assembler, the way `Relay` would have on the other direction.
    if direction == "in"
      assembler.feed("out", headers(1_u32, HPACK::Encoder.new.encode(req("/a"))))
    end
    fields = direction == "in" ? [{":status", "200"}, {"alt-svc", value}] : req("/a") + [{"alt-svc", value}]
    block = HPACK::Encoder.new.encode(fields)
    emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed(direction, f, pre) }
    yield pipe, emitted, block, sink
  ensure
    Gori::Settings.strip_alt_svc = before
  end
end

# A pipeline with the dictionary offer strip in the state the example is about, restored after.
private def with_dictionary_strip(on : Bool, rewriter = SubRewriter.new("nothing", "matches", on: false),
                                  direction = "out", &)
  before = Gori::Settings.strip_available_dictionary?
  begin
    Gori::Settings.strip_available_dictionary = on
    yield pipeline(rewriter, direction: direction)
  ensure
    Gori::Settings.strip_available_dictionary = before
  end
end

describe Gori::Proxy::H2::HeadRewrite do
  it "forwards a head no rule changes byte-exact, and stays unengaged" do
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/public"))
    sent = push(pipe, assembler, headers(1_u32, block))

    sent.size.should eq(1)
    sent.first.payload.should eq(block) # untouched bytes on the wire (P7)
    pipe.engaged?.should be_false       # the peer's HPACK table is still the sender's to drive
  end

  it "does nothing at all when no rule is live" do
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten", on: false))
    block = HPACK::Encoder.new.encode(req("/secret"))
    sent = push(pipe, assembler, headers(1_u32, block))
    sent.first.payload.should eq(block)
    pipe.engaged?.should be_false
  end

  it "re-encodes a head a rule changed, and the peer reads the rewritten value" do
    pipe, assembler, sink = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/secret"))
    sent = push(pipe, assembler, headers(1_u32, block))

    sent.size.should eq(1)
    peer = HPACK::Decoder.new.decode(sent.first.payload)
    peer.find { |(n, _)| n == ":path" }.not_nil![1].should eq("/rewritten")
    pipe.engaged?.should be_true
    # P7: the capture shows what actually went on the wire, not the pre-rewrite bytes.
    String.new(sink.requests.first.head).should contain("GET /rewritten HTTP/2")
    sink.requests.first.target.should eq("/rewritten")
  end

  it "records the rules that changed a head, and the head they replaced (#1589)" do
    with_store do |store|
      rules = Gori::Rules.new(store, store.match_rules)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "/secret", "/rewritten")
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "/never", "/x")
      pipe, assembler, sink = pipeline(rules)
      push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/secret"))))
      push(pipe, assembler, headers(3_u32, HPACK::Encoder.new.encode(req("/public"))))

      fired = rules.rules.first
      rewrite = sink.requests[0].rewrite.should_not be_nil
      rewrite.hits.should eq([Gori::Store::RuleRef.new(fired.scope, fired.id)])
      String.new(rewrite.head.not_nil!).should contain("GET /secret HTTP/2")
      String.new(sink.requests[0].head).should contain("GET /rewritten HTTP/2")
      sink.requests[1].rewrite.should be_nil
    end
  end

  it "keeps re-encoding every later head in the direction — and that is what keeps the peer readable" do
    # The invariant, and the proof that "re-encode only the heads a rule changed" is unsound
    # rather than merely uncompressed. The sender indexes incrementally (§6.2.1), so its second
    # block back-references entries the peer only holds if it saw the first block's inserts.
    # Re-encoding block 1 literal-only means the peer never inserted them.
    sender = HPACK::Encoder.new(indexing: true)
    b1 = sender.encode(req("/secret") + [{"x-token", "abcdefghijklmnop"}])
    b2 = sender.encode(req("/public") + [{"x-token", "abcdefghijklmnop"}])
    b2.should_not eq(HPACK::Encoder.new.encode(req("/public") + [{"x-token", "abcdefghijklmnop"}]))

    # A peer that received block 1 re-encoded (so: no inserts) cannot read block 2 as sent.
    expect_raises(Exception) { HPACK::Decoder.new.decode(b2) }

    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    peer = HPACK::Decoder.new # ONE decoder for the connection, like a real peer
    out1 = push(pipe, assembler, headers(1_u32, b1))
    peer.decode(out1.first.payload)

    out2 = push(pipe, assembler, headers(3_u32, b2))
    pipe.engaged?.should be_true
    out2.first.payload.should_not eq(b2) # re-encoded although no rule touched it
    fields = peer.decode(out2.first.payload)
    fields.find { |(n, _)| n == ":path" }.not_nil![1].should eq("/public")
    fields.find { |(n, _)| n == "x-token" }.not_nil![1].should eq("abcdefghijklmnop")
  end

  it "re-encodes a trailer block once engaged, but never runs rules over it" do
    # A trailer block has no start line, and the header ops treat line 0 as one and skip it —
    # running them over trailers would mangle the first trailer. h1 rules never see trailers
    # either (they sit inside the chunked body), so not applying them is what keeps the two
    # protocols equivalent. Re-encoding them is NOT optional once the direction has engaged.
    pipe, assembler, _ = pipeline(SubRewriter.new("alpha", "beta"), direction: "in")
    sender = HPACK::Encoder.new(indexing: true)
    head = sender.encode([{":status", "200"}, {"x-tag", "alpha"}])
    trailer = sender.encode([{"grpc-status", "0"}, {"x-tag", "alpha"}])

    emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, head, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
    pipe.accept(headers(1_u32, trailer, Frame::END_HEADERS | Frame::END_STREAM)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }

    pipe.engaged?.should be_true
    peer = HPACK::Decoder.new
    peer.decode(emitted[0].payload).find { |(n, _)| n == "x-tag" }.not_nil![1].should eq("beta")
    emitted[1].payload.should_not eq(trailer) # re-encoded — the peer never saw the head's inserts
    peer.decode(emitted[1].payload).find { |(n, _)| n == "x-tag" }.not_nil![1].should eq("alpha")
  end

  it "splits an oversized re-encoded head into HEADERS + CONTINUATION at 16384" do
    # RFC 9113 §6.5.2 makes 16384 the floor every endpoint must accept, so re-framing needs
    # no reading of the peer's SETTINGS.
    big = "v" * 40_000
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/secret") + [{"x-big", big}])
    sent = push(pipe, assembler, headers(1_u32, block))

    sent.size.should be > 1
    sent.first.type.should eq(Frame::Type::Headers.value)
    sent.first.end_headers?.should be_false
    sent.first.end_stream?.should be_true # END_STREAM stays on the leading frame
    sent[1..].each { |f| f.type.should eq(Frame::Type::Continuation.value) }
    sent[1..-2].each(&.end_headers?.should(be_false))
    sent.last.end_headers?.should be_true
    sent.each { |f| f.payload.size.should be <= 16384 }

    joined = IO::Memory.new
    sent.each { |f| joined.write(f.payload) }
    HPACK::Decoder.new.decode(joined.to_slice)
      .find { |(n, _)| n == "x-big" }.not_nil![1].should eq(big)
  end

  it "emits nothing until END_HEADERS, then the whole block" do
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/secret"))
    half = block.size // 2

    push(pipe, assembler, headers(1_u32, block[0, half], 0_u8)).should be_empty
    sent = push(pipe, assembler,
      Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, 1_u32, block[half..]))
    HPACK::Decoder.new.decode(sent.first.payload)
      .find { |(n, _)| n == ":path" }.not_nil![1].should eq("/rewritten")
  end

  it "releases a buffered block verbatim, in arrival order, when an intruder frame arrives" do
    # RFC 9113 §6.2/§6.10: only a CONTINUATION for the same stream may follow an unterminated
    # HEADERS. Anything else is a connection error, so there is nothing worth rewriting — but
    # the frames the peer did send must still go out, in order (P7).
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/secret"))
    partial = headers(1_u32, block, 0_u8)
    push(pipe, assembler, partial).should be_empty

    intruder = Frame::Header.new(Frame::Type::Data.value, 0_u8, 3_u32, "x".to_slice)
    sent = push(pipe, assembler, intruder)
    sent.size.should eq(2)
    sent[0].payload.should eq(block) # the held HEADERS, untouched and first
    sent[1].payload.should eq("x".to_slice)
    pipe.engaged?.should be_false
  end

  it "releases a block still buffered at connection teardown" do
    pipe, assembler, _ = pipeline(SubRewriter.new("/secret", "/rewritten"))
    block = HPACK::Encoder.new.encode(req("/secret"))
    push(pipe, assembler, headers(1_u32, block, 0_u8)).should be_empty
    drained = [] of Frame::Header
    pipe.drain { |f, _| drained << f }
    drained.map(&.payload).should eq([block])
  end

  it "forwards the original head when a rule mangles it beyond parsing" do
    # Loud, not silent: the relay logs it once per direction. Forwarding garbage is not an
    # option on h2, and dropping the stream would be worse than not applying the rule.
    pipe, assembler, _ = pipeline(SubRewriter.new("Host: ", "Host "))
    block = HPACK::Encoder.new.encode(req("/secret"))
    sent = push(pipe, assembler, headers(1_u32, block))
    sent.first.payload.should eq(block)
    pipe.engaged?.should be_false
  end

  it "stays byte-exact for a rule whose change cannot reach the h2 wire at all" do
    # `HTTP/2` is a token the synthesized head carries and the wire format does not. A rule
    # rewriting it changes the text and no field, so re-encoding would cost fidelity for
    # nothing — and must not engage the latch either.
    pipe, assembler, _ = pipeline(SubRewriter.new("HTTP/2", "HTTP/1.1"))
    block = HPACK::Encoder.new.encode(req("/x"))
    sent = push(pipe, assembler, headers(1_u32, block))
    sent.first.payload.should eq(block)
    pipe.engaged?.should be_false
  end

  it "restores content-length so the untouched DATA frames still match the head" do
    # DATA streams untouched until #492 step 5, and h2 validates content-length against it
    # (RFC 9113 §8.1.1) — a rule-changed value would RST the stream instead of rewriting.
    pipe, assembler, _ = pipeline(SubRewriter.new("content-length: 5", "content-length: 999"))
    block = HPACK::Encoder.new.encode(req("/x") + [{"content-length", "5"}])
    sent = push(pipe, assembler, headers(1_u32, block, Frame::END_HEADERS))
    HPACK::Decoder.new.decode(sent.first.payload)
      .find { |(n, _)| n == "content-length" }.not_nil![1].should eq("5")
  end

  it "does not record a rule whose content-length change was restored, beside one that went out (#1589)" do
    with_store do |store|
      rules = Gori::Rules.new(store, store.match_rules)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "Content-Length", "999",
        Gori::Store::RuleOp::SetHeader)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-B", "1",
        Gori::Store::RuleOp::AddHeader)
      _, added = rules.rules
      pipe, assembler, sink = pipeline(rules)
      block = HPACK::Encoder.new.encode(req("/x") + [{"content-length", "5"}])
      sent = HPACK::Decoder.new.decode(push(pipe, assembler, headers(1_u32, block)).first.payload)
      sent.should contain({"content-length", "5"})
      sent.should contain({"x-b", "1"})
      sink.requests.first.rewrite.not_nil!.hits.should eq([Gori::Store::RuleRef.new(added.scope, added.id)])
    end
  end

  it "rewrites a response head and leaves the request direction alone" do
    pipe, assembler, _ = pipeline(SubRewriter.new("HTTP/2 200", "HTTP/2 503"), direction: "in")
    block = HPACK::Encoder.new.encode([{":status", "200"}, {"content-type", "text/html"}])
    emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
    HPACK::Decoder.new.decode(emitted.first.payload)
      .find { |(n, _)| n == ":status" }.not_nil![1].should eq("503")
  end

  it "never rewrites an interim 1xx head, as HTTP/1.1 does not" do
    pipe, assembler, _ = pipeline(SubRewriter.new("a.css", "evil.css"), direction: "in")
    sender = HPACK::Encoder.new
    hints = sender.encode([{":status", "103"}, {"link", "</a.css>; rel=preload"}])
    final = sender.encode([{":status", "200"}, {"link", "</a.css>; rel=preload"}])
    emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, hints, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
    emitted.first.payload.should eq(hints)
    pipe.engaged?.should be_false
    pipe.accept(headers(1_u32, final)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
    HPACK::Decoder.new.decode(emitted.last.payload).should contain({"link", "</evil.css>; rel=preload"})
  end

  it "scopes a coalesced response rewrite to that stream's request authority" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "api.example.com", 443)
    rewriter = HostSelectiveResponseRewriter.new("other.example.com")
    pipe = Gori::Proxy::H2::HeadRewrite.new("in", rewriter, assembler, "api.example.com")
    api_request = HPACK::Encoder.new.encode([
      {":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"},
      {":path", "/api"},
    ])
    other_request = HPACK::Encoder.new.encode([
      {":method", "GET"}, {":scheme", "https"}, {":authority", "other.example.com:443"},
      {":path", "/resource"},
    ])
    assembler.feed("out", headers(1_u32, api_request))
    assembler.feed("out", headers(3_u32, other_request))

    api_response = HPACK::Encoder.new.encode([{":status", "200"}, {"x-marker", "original"}])
    api_emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, api_response)) do |frame, pre|
      api_emitted << frame
      assembler.feed("in", frame, pre)
    end
    other_response = HPACK::Encoder.new.encode([{":status", "200"}, {"x-marker", "original"}])
    other_emitted = [] of Frame::Header
    pipe.accept(headers(3_u32, other_response)) do |frame, pre|
      other_emitted << frame
      assembler.feed("in", frame, pre)
    end

    rewriter.response_hosts.should eq(["api.example.com", "other.example.com"])
    HPACK::Decoder.new.decode(api_emitted.first.payload)
      .find { |(name, _)| name == "x-marker" }.not_nil![1].should eq("original")
    HPACK::Decoder.new.decode(other_emitted.first.payload)
      .find { |(name, _)| name == "x-marker" }.not_nil![1].should eq("rewritten")
  end

  it "records request authority before forwarding can wake the response pump" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "api.example.com", 443)
    rewriter = HostSelectiveResponseRewriter.new("other.example.com")
    out = Gori::Proxy::H2::HeadRewrite.new("out", rewriter, assembler, "api.example.com")
    incoming = Gori::Proxy::H2::HeadRewrite.new("in", rewriter, assembler, "api.example.com")
    request = HPACK::Encoder.new.encode([
      {":method", "GET"}, {":scheme", "https"}, {":authority", "other.example.com:443"},
      {":path", "/resource"},
    ])
    # The callback would write then feed the request into Assembler. Leave it parked here to
    # model the response pump running as soon as the upstream write wakes the origin.
    out.accept(headers(1_u32, request)) { |_frame, _pre| }

    response = HPACK::Encoder.new.encode([{":status", "200"}, {"x-marker", "original"}])
    emitted = [] of Frame::Header
    incoming.accept(headers(1_u32, response)) do |frame, pre|
      emitted << frame
      assembler.feed("in", frame, pre)
    end

    rewriter.response_hosts.should eq(["other.example.com"])
    HPACK::Decoder.new.decode(emitted.first.payload)
      .find { |(name, _)| name == "x-marker" }.not_nil![1].should eq("rewritten")
  end

  it "falls back to the CONNECT host when no request reference exists" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "api.example.com", 443)
    rewriter = HostSelectiveResponseRewriter.new("api.example.com")
    pipe = Gori::Proxy::H2::HeadRewrite.new("in", rewriter, assembler, "api.example.com")
    response = HPACK::Encoder.new.encode([{":status", "200"}, {"x-marker", "original"}])
    emitted = [] of Frame::Header
    pipe.accept(headers(1_u32, response)) do |frame, pre|
      emitted << frame
      assembler.feed("in", frame, pre)
    end

    rewriter.response_hosts.should eq(["api.example.com"])
    HPACK::Decoder.new.decode(emitted.first.payload)
      .find { |(name, _)| name == "x-marker" }.not_nil![1].should eq("rewritten")
  end

  describe "the h3 Alt-Svc strip (settings network.strip_alt_svc)" do
    it "keeps the origin's head, Alt-Svc included, as a rule's original — as HTTP/1.1 does (#1589)" do
      before = Gori::Settings.strip_alt_svc?
      begin
        Gori::Settings.strip_alt_svc = true
        with_store do |store|
          rules = Gori::Rules.new(store, store.match_rules)
          rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head, "X-B", "1",
            Gori::Store::RuleOp::AddHeader)
          pipe, assembler, sink = pipeline(rules, direction: "in")
          assembler.feed("out", headers(1_u32, HPACK::Encoder.new.encode(req("/a"))))
          block = HPACK::Encoder.new.encode([{":status", "200"}, {"alt-svc", %(h3=":443")}])
          emitted = [] of Frame::Header
          pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
          HPACK::Decoder.new.decode(emitted.first.payload).should eq([{":status", "200"}, {"x-b", "1"}])
          resp = sink.responses.first
          String.new(resp.rewrite.not_nil!.head.not_nil!).should contain(%(alt-svc: h3=":443"))
          String.new(resp.head).should_not contain("alt-svc")
        end
      ensure
        Gori::Settings.strip_alt_svc = before
      end
    end

    it "removes it from what the client receives, and re-encodes the block to do it" do
      with_strip(%(h3=":443"; ma=86400), on: true) do |pipe, emitted, _, sink|
        peer = HPACK::Decoder.new.decode(emitted.first.payload)
        peer.find { |(n, _)| n == "alt-svc" }.should be_nil
        peer.find { |(n, _)| n == ":status" }.not_nil![1].should eq("200")
        # The passthrough branch would have forwarded the frame AS IT ARRIVED, which still
        # carries the field — so the strip has to engage the re-encode, and stay engaged.
        pipe.engaged?.should be_true
      end
    end

    it "tells the flow what it removed" do
      with_strip(%(h3=":443"), on: true) do |_, _, _, sink|
        advisory = sink.responses.first.advisory.to_s
        advisory.should contain("Alt-Svc")
        advisory.should contain(%(h3=":443"))
        advisory.should contain("network.strip_alt_svc")
      end
    end

    it "forwards the head byte-exact when the switch is off — which is the default" do
      with_strip(%(h3=":443"), on: false) do |pipe, emitted, block, _|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      end
    end

    it "says so when the switch is off and the advertisement gets through (#835)" do
      # The bytes still go out untouched and the latch stays open — this is a NOTICE, not an
      # edit. What changes is that the flow now records the blind spot instead of leaving a gap
      # in History that reads exactly like an origin with nothing more to say.
      with_strip(%(h3=":443"; ma=86400), on: false) do |pipe, emitted, block, sink|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
        advisory = sink.responses.first.advisory.to_s
        advisory.should contain(%(h3=":443"; ma=86400))
        advisory.should contain("network.strip_alt_svc")
      end
    end

    it "emits the IDENTICAL sentence h1 does" do
      # Two wordings would read as two different events to an operator comparing an h1 flow
      # with an h2 one, which is why `Gori::AltSvc` owns the words for both transports. The h1
      # half asserts against the same constructor (spec/proxy/alt_svc_strip_spec.cr).
      with_strip(%(h3=":443"), on: false) do |_, _, _, sink|
        sink.responses.first.advisory.to_s.should eq(Gori::AltSvc.kept_note([%(h3=":443")]))
      end
    end

    it "announces a kept advertisement to gori.log once per host per SESSION, not per connection" do
      # This half fires in the DEFAULT configuration against origins that mostly advertise h3,
      # and a browser opens several h2 connections per origin — a per-connection latch would
      # be a log flood. The flow's advisory carries the fact every time; the LOG line is the
      # once-per-host marker (`Settings.first_alt_svc_h3_notice?`), shared with h1.
      Gori::Settings.reset_alt_svc_h3_notices
      begin
        capturing_log do |log|
          2.times do
            with_strip(%(h3=":443"), on: false) do |_, _, _, sink|
              sink.responses.first.advisory.to_s.should eq(Gori::AltSvc.kept_note([%(h3=":443")]))
            end
          end
          lines = log.entries.map(&.message).select(&.includes?("api.example.com"))
          lines.size.should eq(1)
          lines.first.should eq("h2 api.example.com: #{Gori::AltSvc.kept_note([%(h3=":443")])}")
          # …and it was the SHARED latch that got spent, not one of this transport's own: the
          # h1 path asks the same question for the same host and must now get "no", which is
          # what makes "once per host per session" hold across an h1 and an h2 connection to
          # one origin (spec/proxy/alt_svc_strip_spec.cr asserts the mirror image).
          Gori::Settings.first_alt_svc_h3_notice?("api.example.com").should be_false
        end
      ensure
        Gori::Settings.reset_alt_svc_h3_notices
      end
    end

    it "says nothing about clear / h2= / a near-miss protocol-id, switch off" do
      {"clear", %(h2=":8443"), %(fooh3=":443"), %(h32=":443")}.each do |value|
        with_strip(value, on: false) do |pipe, emitted, block, sink|
          emitted.first.payload.should eq(block)
          pipe.engaged?.should be_false
          sink.responses.first.advisory.should be_nil
        end
      end
    end

    it "never notices a REQUEST head, switch off" do
      # `Alt-Svc` is a response header; a request field by that name is the client's own bytes
      # and none of gori's business — the same rule the strip follows.
      with_strip(%(h3=":443"), on: false, direction: "out") do |pipe, emitted, block, sink|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
        sink.requests.first?.try(&.advisory).should be_nil
      end
    end

    it "leaves an Alt-Svc that advertises no h3 alone, switch on, and stays unengaged" do
      # `clear` and a plain h2 alternative cost gori no visibility. Engaging the HPACK
      # re-encode for them would spend the connection's compression on nothing.
      with_strip("clear", on: true) do |pipe, emitted, block, _|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      end
      with_strip(%(h2=":8443"), on: true) do |pipe, emitted, block, _|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      end
    end

    it "leaves a TRAILER block alone, so a hostile origin cannot close the latch with one" do
      # `Alt-Svc` in a trailer is a field no client acts on, and stripping it would spend the
      # connection's HPACK passthrough — one-way, for the rest of the connection — on nothing.
      before = Gori::Settings.strip_alt_svc?
      begin
        Gori::Settings.strip_alt_svc = true
        pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: "in")
        sender = HPACK::Encoder.new
        head = sender.encode([{":status", "200"}])
        trailer = sender.encode([{"grpc-status", "0"}, {"alt-svc", %(h3=":443")}])
        emitted = [] of Frame::Header
        pipe.accept(headers(1_u32, head, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        pipe.accept(headers(1_u32, trailer, Frame::END_HEADERS | Frame::END_STREAM)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        emitted[1].payload.should eq(trailer)
        pipe.engaged?.should be_false
      ensure
        Gori::Settings.strip_alt_svc = before
      end
    end

    # An interim 1xx is the third head that arrives on this direction and is not one a client
    # acts on an `Alt-Svc` in — and unlike a trailer, it carries `:status`, so the old
    # `message_head?` gate took it. `Assembler#finish_header_block` REPLACES an interim head
    # with the final one, so with the switch off the flow ended up carrying "kept 1 Alt-Svc
    # HTTP/3 advertisement … in this response" against a stored head that contains no such
    # field; with it on, gori edited a head the HTTP/1.1 path forwards byte-exact and closed
    # this connection's one-way re-encode latch to do it.
    it "leaves a 103 Early Hints head alone, switch off, and says nothing about it" do
      before = Gori::Settings.strip_alt_svc?
      begin
        Gori::Settings.strip_alt_svc = false
        pipe, assembler, sink = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: "in")
        assembler.feed("out", headers(1_u32, HPACK::Encoder.new.encode(req("/a"))))
        sender = HPACK::Encoder.new
        hints = sender.encode([{":status", "103"}, {"alt-svc", %(h3=":443")},
                               {"link", "</a.css>; rel=preload"}])
        final = sender.encode([{":status", "200"}, {"content-type", "text/html"}])
        emitted = [] of Frame::Header
        pipe.accept(headers(1_u32, hints, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        pipe.accept(headers(1_u32, final)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        emitted.first.payload.should eq(hints)
        pipe.engaged?.should be_false
        sink.responses.first.advisory.should be_nil
      ensure
        Gori::Settings.strip_alt_svc = before
      end
    end

    it "does not strip a 103 Early Hints head, switch on, and stays unengaged" do
      before = Gori::Settings.strip_alt_svc?
      begin
        Gori::Settings.strip_alt_svc = true
        pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: "in")
        block = HPACK::Encoder.new.encode([{":status", "103"}, {"alt-svc", %(h3=":443")}])
        emitted = [] of Frame::Header
        pipe.accept(headers(1_u32, block, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      ensure
        Gori::Settings.strip_alt_svc = before
      end
    end

    it "leaves a PUSH_PROMISE alone — it is a request head arriving on the response side" do
      before = Gori::Settings.strip_alt_svc?
      begin
        Gori::Settings.strip_alt_svc = true
        pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: "in")
        block = HPACK::Encoder.new.encode(req("/a") + [{"alt-svc", %(h3=":443")}])
        payload = Bytes[0, 0, 0, 2] + block # the promised stream id prefixes the block
        frame = Frame::Header.new(Frame::Type::PushPromise.value, Frame::END_HEADERS, 1_u32, payload)
        emitted = [] of Frame::Header
        pipe.accept(frame) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        emitted.first.payload.should eq(payload)
        pipe.engaged?.should be_false
      ensure
        Gori::Settings.strip_alt_svc = before
      end
    end

    it "never touches a REQUEST head, whatever it carries" do
      # `Alt-Svc` is a response header; a request field by that name is the client's own bytes
      # and none of gori's business (P7).
      with_strip(%(h3=":443"), on: true, direction: "out") do |pipe, emitted, block, _|
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      end
    end
  end

  describe "the dictionary offer strip (settings network.strip_available_dictionary)" do
    offer = [{"accept-encoding", "gzip, br, zstd, dcb, dcz"}, {"available-dictionary", ":aGFzaA==:"},
             {"dictionary-id", %("app-v1")}]

    it "removes both fields from the request the origin receives, and tells the flow" do
      with_dictionary_strip(true) do |pipe, assembler, sink|
        block = HPACK::Encoder.new.encode(req("/a") + offer)
        sent = HPACK::Decoder.new.decode(push(pipe, assembler, headers(1_u32, block)).first.payload)
        sent.map(&.[0]).should_not contain("available-dictionary")
        sent.map(&.[0]).should_not contain("dictionary-id")
        sent.should contain({"accept-encoding", "gzip, br, zstd, dcb, dcz"})
        pipe.engaged?.should be_true
        advisory = sink.requests.first.advisory.to_s
        advisory.should start_with(Gori::DictionaryTransport.removal_note(
          ["Available-Dictionary: :aGFzaA==:", %(Dictionary-ID: "app-v1")]))
        advisory.should contain("re-encodes its request heads")
      end
    end

    it "re-encodes every later request head on the connection, field or not" do
      with_dictionary_strip(true) do |pipe, assembler, _|
        sender = HPACK::Encoder.new(indexing: true) # so a re-encoded block cannot match its bytes
        push(pipe, assembler, headers(1_u32, sender.encode(req("/a") + offer)))
        plain = sender.encode(req("/b"))
        push(pipe, assembler, headers(3_u32, plain)).first.payload.should_not eq(plain)
      end
    end

    it "forwards the head byte-exact when the switch is off, which is the default" do
      with_dictionary_strip(false) do |pipe, assembler, sink|
        block = HPACK::Encoder.new.encode(req("/a") + offer)
        push(pipe, assembler, headers(1_u32, block)).first.payload.should eq(block)
        pipe.engaged?.should be_false
        sink.requests.first.advisory.should be_nil
      end
    end

    it "leaves a request TRAILER block alone and keeps the latch open" do
      with_dictionary_strip(true) do |pipe, assembler, _|
        sender = HPACK::Encoder.new
        push(pipe, assembler, headers(1_u32, sender.encode(req("/a")), Frame::END_HEADERS))
        trailer = sender.encode([{"available-dictionary", ":aGFzaA==:"}])
        push(pipe, assembler, headers(1_u32, trailer)).first.payload.should eq(trailer)
        pipe.engaged?.should be_false
      end
    end

    it "never touches a RESPONSE head carrying the field name" do
      with_dictionary_strip(true, direction: "in") do |pipe, assembler, _|
        assembler.feed("out", headers(1_u32, HPACK::Encoder.new.encode(req("/a"))))
        block = HPACK::Encoder.new.encode([{":status", "200"}, {"available-dictionary", ":aGFzaA==:"}])
        emitted = [] of Frame::Header
        pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
        emitted.first.payload.should eq(block)
        pipe.engaged?.should be_false
      end
    end

    it "lets a head rule put a field back, and then does not claim it is gone" do
      put_back = SubRewriter.new("accept-encoding:", "available-dictionary: :put-back=:\r\naccept-encoding:")
      with_dictionary_strip(true, put_back) do |pipe, assembler, sink|
        block = HPACK::Encoder.new.encode(req("/a") + offer)
        sent = HPACK::Decoder.new.decode(push(pipe, assembler, headers(1_u32, block)).first.payload)
        sent.should contain({"available-dictionary", ":put-back=:"})
        advisory = sink.requests.first.advisory.to_s
        advisory.should start_with(Gori::DictionaryTransport.removal_note([%(Dictionary-ID: "app-v1")]))
        advisory.should_not contain("aGFzaA")
      end
    end

    it "keeps the client's head, offer included, as a rule's original, as HTTP/1.1 does (#1589)" do
      with_store do |store|
        rules = Gori::Rules.new(store, store.match_rules)
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-B", "1",
          Gori::Store::RuleOp::AddHeader)
        with_dictionary_strip(true, rules) do |pipe, assembler, sink|
          push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/a") + offer)))
          original = String.new(sink.requests.first.rewrite.not_nil!.head.not_nil!)
          original.should start_with("GET /a HTTP/2")
          original.should contain("available-dictionary: :aGFzaA==:")
          String.new(sink.requests.first.head).should_not contain("available-dictionary")
        end
      end
    end
  end

  it "keeps a head-block decode from happening twice (the projection comes from the relay)" do
    # A stateful HPACK decoder run twice over one block is desynced from the sender for the
    # rest of the connection. The assembler must take the relay's already-decoded fields.
    pipe, assembler, sink = pipeline(SubRewriter.new("/secret", "/rewritten"))
    sender = HPACK::Encoder.new(indexing: true)
    push(pipe, assembler, headers(1_u32, sender.encode(req("/secret") + [{"x-a", "0123456789abcdef"}])))
    push(pipe, assembler, headers(3_u32, sender.encode(req("/second") + [{"x-a", "0123456789abcdef"}])))

    # The second block back-references the first's insert; only a decoder advanced exactly
    # once per block resolves it.
    sink.requests.size.should eq(2)
    sink.requests[1].target.should eq("/second")
    String.new(sink.requests[1].head).should contain("x-a: 0123456789abcdef")
  end

  # The sandbox gate is BLOCKING, so `undecodable` raises — and the raise unwinds through
  # `Relay#pump_gated`'s `ensure gate.close`, which drains this very buffer to the peer. If the
  # frames are still buffered when the deferrer is told, the refusal forwards the exact block it
  # refused: an unexamined, out-of-scope request reaching the origin while the WARN says the
  # connection was closed instead. Measured at the wire before the fix — a PADDED head with a
  # bad pad length arrived at the origin complete (END_STREAM|END_HEADERS), and a CONTINUATION
  # flood past the 1 MiB ceiling delivered ~1.06 MB. Both assert on `drain` because `close` is
  # what writes them.
  describe "an undecodable block the sandbox refuses" do
    # PADDED with a pad length past the end of the payload: RFC 9113 §6.1, the block cannot be
    # located, so `finish` takes the `unreadable` path.
    bad_pad = Bytes.new(20) { |i| i == 0 ? 250_u8 : 0_u8 }

    it "leaves nothing buffered, so connection teardown cannot forward what was refused" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = deferrer = BlockingDeferrer.new

      expect_raises(Gori::Error, /undecodable/) do
        push(pipe, assembler, headers(1_u32, bad_pad, Frame::END_HEADERS | Frame::END_STREAM | Frame::PADDED))
      end

      deferrer.told.should eq([1_u32])
      drained = [] of Frame::Header
      pipe.drain { |f, _| drained << f }
      drained.should be_empty
    end

    it "leaves nothing buffered when the block passes the 1 MiB ceiling either" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = deferrer = BlockingDeferrer.new
      over = Bytes.new(Gori::Proxy::H2::Assembler::MAX_HEADER_BLOCK + 1)

      expect_raises(Gori::Error, /undecodable/) do
        push(pipe, assembler, headers(3_u32, over, 0_u8)) # no END_HEADERS: a CONTINUATION flood
      end

      deferrer.told.should eq([3_u32])
      drained = [] of Frame::Header
      pipe.drain { |f, _| drained << f }
      drained.should be_empty
    end

    # A frame with no payload adds nothing to a ceiling that counts payload, so nine wire octets
    # at a time grew this buffer for as long as the peer cared to send them.
    it "counts CONTINUATION frames that carry nothing against the same ceiling" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = deferrer = QuietDeferrer.new
      push(pipe, assembler, headers(1_u32, Bytes[0x88], 0_u8))
      empty = Frame::Header.new(Frame::Type::Continuation.value, 0_u8, 1_u32, Bytes.empty)

      limit = Gori::Proxy::H2::Assembler::MAX_HEADER_BLOCK // Frame::HELD_OVERHEAD
      held = 1
      while held <= limit && push(pipe, assembler, empty).empty?
        held += 1
      end

      held.should be <= limit
      deferrer.told.should eq([1_u32])
      push(pipe, assembler, empty).size.should eq(1) # streamed from here on, not buffered
    end

    it "still forwards it verbatim when the sandbox is OFF (P7 — the raw log is the truth)" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = deferrer = QuietDeferrer.new

      sent = push(pipe, assembler, headers(1_u32, bad_pad, Frame::END_HEADERS | Frame::END_STREAM | Frame::PADDED))

      sent.map(&.payload).should eq([bad_pad]) # byte-exact, as it arrived
      deferrer.told.should eq([1_u32])         # told either way; only the disposition differs
      drained = [] of Frame::Header
      pipe.drain { |f, _| drained << f }
      drained.should be_empty # and not left behind to be written a second time
    end
  end

  # The same buffered-block leak as the `undecodable` pair, reached through the two OTHER ways
  # `accept` can part with a block. Both were measured at the wire against a real client.
  describe "a block abandoned without ever being scope-tested" do
    it "does not forward an intruder-interrupted block, which never reached the decode at all" do
      # Three frames: HEADERS with END_HEADERS cleared, ANY intruder (a bare PRIORITY does it),
      # then the CONTINUATION. The block never reaches `finish`, so it is never decoded and
      # never scope-tested — and flushing it verbatim put an out-of-scope request on the wire
      # that the origin ANSWERED, while the same request without the intruder got RST_STREAM.
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = deferrer = BlockingDeferrer.new
      block = HPACK::Encoder.new.encode(req("/blocked"))

      push(pipe, assembler, headers(1_u32, block, 0_u8)).should be_empty # buffered, no END_HEADERS
      expect_raises(Gori::Error, /undecodable/) do
        push(pipe, assembler, Frame::Header.new(Frame::Type::Priority.value, 0_u8, 3_u32, Bytes.new(5)))
      end

      deferrer.told.should eq([1_u32])
      drained = [] of Frame::Header
      pipe.drain { |f, _| drained << f }
      drained.should be_empty
    end

    it "still releases an intruder-interrupted block verbatim, in arrival order, with the sandbox OFF" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = QuietDeferrer.new
      block = HPACK::Encoder.new.encode(req("/blocked"))
      intruder = Frame::Header.new(Frame::Type::Priority.value, 0_u8, 3_u32, Bytes.new(5))

      push(pipe, assembler, headers(1_u32, block, 0_u8)).should be_empty
      sent = push(pipe, assembler, intruder)

      sent.size.should eq(2)
      sent[0].payload.should eq(block) # the held block first...
      sent[1].frame_type.should eq(Frame::Type::Priority)
      pipe.drain { |_, _| fail "nothing should be left buffered" }
    end

    # The FIFTH site: a block with no END_HEADERS never reaches `finish`, so it is still buffered
    # when the connection ends — and `StreamGate#close` calls `drain`, which wrote it to the peer.
    # Measured at the wire as one HEADERS(no END_HEADERS) for an out-of-scope path plus a hangup.
    # `drain(discard: true)` is the sandbox's answer; `discard: false` keeps the P7 verbatim
    # release. `StreamGate#close` computes the flag as `@ordered && sandbox_enabled?`.
    it "drains a no-END_HEADERS block verbatim by default but drops it when discard is set" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      block = HPACK::Encoder.new.encode(req("/blocked"))
      push(pipe, assembler, headers(1_u32, block, 0_u8)).should be_empty # buffered, no END_HEADERS

      released = [] of Frame::Header
      pipe.drain(discard: false) { |f, _| released << f }
      released.map(&.payload).should eq([block]) # P7: verbatim when the sandbox is off
    end

    it "drops a buffered no-END_HEADERS block under discard, leaving close nothing to write" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/blocked")), 0_u8)).should be_empty
      pipe.drain(discard: true) { |_, _| fail "discard must not yield the unexamined block" }
    end

    it "does not forward a completed block when the gate refuses the connection at defer?" do
      # `defer?` raises past MAX_REFUSED_STREAMS, and `accept`'s `reset` only ran after `finish`
      # RETURNED — so the completed block sat in `@buf` and teardown wrote it to the peer.
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      pipe.deferrer = RefusingDeferrer.new

      expect_raises(Gori::Error, /streams refused/) do
        push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/blocked"))))
      end

      drained = [] of Frame::Header
      pipe.drain { |f, _| drained << f }
      drained.should be_empty
    end
  end

  # `StreamGate` now routes connection-level frames through `accept`, and a HEADERS/PUSH_PROMISE
  # on stream 0 is a §6.2 connection error. It must NOT open a buffered block — otherwise a Slot
  # keyed 0 could be minted and later PINGs would park behind it (the freeze D1 rule 1 forbids).
  describe "a header-type frame on stream 0" do
    it "is yielded straight through, never buffered" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      zero = headers(0_u32, HPACK::Encoder.new.encode(req("/x")))
      sent = push(pipe, assembler, zero)
      sent.size.should eq(1)
      sent.first.stream_id.should eq(0_u32)
      pipe.drain { |_, _| fail "a stream-0 HEADERS must not be left buffered" }
    end

    it "does not become the opener a following CONTINUATION on stream 1 attaches to" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      push(pipe, assembler, headers(0_u32, HPACK::Encoder.new.encode(req("/x")))) # not an opener
      # A real block on stream 1 now opens cleanly; the stream-0 frame did not leave state behind.
      out = push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/y"))))
      out.size.should eq(1)
      out.first.stream_id.should eq(1_u32)
    end
  end

  # #517. A field value carrying the head's own delimiter has no h1-text form, and the bridge
  # used to turn it into two well-formed wire fields — a message the far endpoint would have
  # REJECTED (RFC 9113 §8.2.1) arriving as one it accepts. Everything below decodes what the
  # far side actually receives, with a fresh decoder, exactly as a real peer would.
  describe "a peer head the h1 text cannot carry (#517)" do
    it "does not split a CRLF-bearing request value into a second header" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"))
      fields = req("/x") + [{"x-tag", "a"}, {"x-echo", "safe\r\nx-admin: true"}]
      block = HPACK::Encoder.new.encode(fields)
      sent = push(pipe, assembler, headers(1_u32, block))

      origin = HPACK::Decoder.new.decode(sent.first.payload)
      origin.should eq(fields)                                         # the peer's head, field for field
      origin.map(&.[0]).should_not contain("x-admin")                  # nothing was invented
      origin.count { |(n, _)| n == "x-echo" }.should eq(1)             # one field in, one field out
      origin.find { |(n, _)| n == "x-tag" }.not_nil![1].should eq("a") # the rule did NOT run
    end

    it "does not split a CRLF-bearing response value into a second header" do
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"), direction: "in")
      fields = [{":status", "200"}, {"x-tag", "a"}, {"x-echo", "safe\r\nset-cookie: injected=1"}]
      block = HPACK::Encoder.new.encode(fields)
      emitted = [] of Frame::Header
      pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }

      client = HPACK::Decoder.new.decode(emitted.first.payload)
      client.should eq(fields)
      client.map(&.[0]).should_not contain("set-cookie")
    end

    it "still RE-ENCODES it once the direction has latched, rather than falling back to passthrough" do
      # The disposition is "emit the ORIGINAL FIELDS", not "forward the original frames". On an
      # engaged direction those are not the same thing: the sender's encoder has kept indexing
      # (§6.2.1) against a table the peer no longer shares, so a passthrough block here would
      # resolve its dynamic indices against the wrong table. Malformed in, malformed out — but
      # re-encoded, because the latch is one-way.
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: alpha", "x-tag: beta"), direction: "in")
      sender = HPACK::Encoder.new(indexing: true)
      b1 = sender.encode([{":status", "200"}, {"x-tag", "alpha"}, {"x-token", "abcdefghijklmnop"}])
      evil = [{":status", "200"}, {"x-echo", "safe\r\nset-cookie: injected=1"}, {"x-token", "abcdefghijklmnop"}]
      b2 = sender.encode(evil)

      peer = HPACK::Decoder.new # ONE decoder for the connection, like a real client
      out1 = [] of Frame::Header
      pipe.accept(headers(1_u32, b1)) { |f, pre| out1 << f; assembler.feed("in", f, pre) }
      peer.decode(out1.first.payload)
      pipe.engaged?.should be_true

      out2 = [] of Frame::Header
      pipe.accept(headers(3_u32, b2)) { |f, pre| out2 << f; assembler.feed("in", f, pre) }
      out2.first.payload.should_not eq(b2) # re-encoded, not forwarded as it arrived
      peer.decode(out2.first.payload).should eq(evil)
    end

    it "refuses an intercept edit of one, because the text the operator edited is not the message" do
      pipe, _, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b"), direction: "in")
      evil = [HPACK::Field.new(":status", "200"),
              HPACK::Field.new("x-echo", "safe\r\nset-cookie: injected=1")]
      block = Gori::Proxy::H2::HeadRewrite::Block.new(
        [] of Frame::Header, HeadBlock.new(evil.map(&.to_tuple)), evil,
        "HTTP/2 200\r\nx-echo: safe\r\nset-cookie: injected=1\r\n\r\n".to_slice,
        headers(1_u32, Bytes.empty), Bytes.empty, false)
      pipe.encode_edited(block, "HTTP/2 200\r\nx-echo: edited\r\n\r\n".to_slice).should be_nil

      # Control: the same edit on a head the text CAN carry is applied as it always was.
      ok = [HPACK::Field.new(":status", "200"), HPACK::Field.new("x-echo", "safe")]
      fine = Gori::Proxy::H2::HeadRewrite::Block.new(
        [] of Frame::Header, HeadBlock.new(ok.map(&.to_tuple)), ok,
        "HTTP/2 200\r\nx-echo: safe\r\n\r\n".to_slice,
        headers(1_u32, Bytes.empty), Bytes.empty, false)
      edited = pipe.encode_edited(fine, "HTTP/2 200\r\nx-echo: edited\r\n\r\n".to_slice).not_nil!
      edited.fields.map(&.to_tuple).should eq([{":status", "200"}, {"x-echo", "edited"}])
    end

    # R3-F3. `finish` snapshots the buffer and calls `reset` up front — deliberately, it closes
    # a whole class of leak — and `reset` zeroes `@block_stream`. Every warning below that point
    # then named "stream 0", a stream that cannot exist (stream 0 is the connection). An
    # operator who did go looking could not map the warning to a flow.
    it "names the REAL stream in the rule-path warning, not the zeroed @block_stream" do
      pipe, assembler, _ = pipeline(SubRewriter.new("/two", "/twoLONGER"), direction: "out")
      evil = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"},
              {":path", "/two"}, {"x-reflected", "a\r\nx-injected: 1"}]
      block = HPACK::Encoder.new.encode(evil)
      Log.capture do |logs|
        pipe.accept(headers(3_u32, block)) { |f, pre| assembler.feed("out", f, pre) }
        entry = logs.check(:warn, /no HTTP\/1\.1 text form/).entry
        entry.message.should contain("stream 3")
        entry.message.should_not contain("stream 0")
        # ...and it names the offending FIELD, which is what connects the warning to the probe
        # that induced it.
        entry.message.should contain("x-reflected")
      end
    end

    # R4. The stream id was right after R3-F3 and the statement still reached nobody: one WARN
    # per direction per connection on `gori run capture`'s STDERR, correlated with no flow. The
    # skip is a PER-MESSAGE fact ("did my rule run on THIS request?"), so it goes on the flow
    # row — `Store::FlowRow#advisory`, the HTTP twin of the `[gori] …` rows a WebSocket flow
    # has carried since #518.
    it "records the skip on the FLOW, not only in the log" do
      pipe, assembler, sink = pipeline(SubRewriter.new("/two", "/twoLONGER"), direction: "out")
      evil = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"},
              {":path", "/two"}, {"x-reflected", "a\r\nx-injected: 1"}]
      pipe.accept(headers(3_u32, HPACK::Encoder.new.encode(evil))) { |f, pre| assembler.feed("out", f, pre) }

      advisory = sink.requests.first.advisory.not_nil!
      advisory.should contain("Match&Replace was NOT applied to this request head")
      advisory.should contain("x-reflected") # the FIELD, which is what names the probe that induced it
      advisory.should contain("no HTTP/1.1 text form")
    end

    # The complement of the fix condition: two messages on ONE connection, only the second
    # unfaithful. The log line is once per connection; the advisory must be per MESSAGE, so the
    # faithful flow must carry none and the unfaithful one must carry its own.
    it "leaves a faithful head's flow with no advisory on the same connection" do
      pipe, assembler, sink = pipeline(SubRewriter.new("/two", "/twoLONGER"), direction: "out")
      ok = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"}, {":path", "/two"}]
      evil = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"},
              {":path", "/two"}, {"x-reflected", "a\r\nx-injected: 1"}]
      enc = HPACK::Encoder.new
      pipe.accept(headers(1_u32, enc.encode(ok))) { |f, pre| assembler.feed("out", f, pre) }
      pipe.accept(headers(3_u32, enc.encode(evil))) { |f, pre| assembler.feed("out", f, pre) }

      sink.requests.size.should eq(2)
      sink.requests[0].advisory.should be_nil
      sink.requests[1].advisory.not_nil!.should contain("x-reflected")
    end

    # The other complement: no rule live means nothing failed to fire, so there is nothing to
    # report. An advisory on every CRLF-carrying head would be noise about a rule table that
    # is empty.
    it "says nothing when no head rule is live" do
      pipe, assembler, sink = pipeline(SubRewriter.new("/two", "/twoLONGER", on: false), direction: "out")
      evil = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"},
              {":path", "/two"}, {"x-reflected", "a\r\nx-injected: 1"}]
      pipe.accept(headers(3_u32, HPACK::Encoder.new.encode(evil))) { |f, pre| assembler.feed("out", f, pre) }
      sink.requests.first.advisory.should be_nil
    end

    # The RESPONSE direction reaches the same seam through `emit_response`, and it must not
    # erase what the request side already stored — `update_one` writes the column outright.
    it "carries a response-direction advisory without dropping the request-direction one" do
      sink = RecSink.new
      assembler = Gori::Proxy::H2::Assembler.new(sink, "a.test", 443)
      out_pipe = Gori::Proxy::H2::HeadRewrite.new("out", SubRewriter.new("/two", "/twoLONGER"), assembler, "a.test")
      in_pipe = Gori::Proxy::H2::HeadRewrite.new("in", SubRewriter.new("x-tag: a", "x-tag: b"), assembler, "a.test")
      evil_req = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"},
                  {":path", "/two"}, {"x-reflected", "a\r\nx-injected: 1"}]
      evil_resp = [{":status", "200"}, {"x-echo", "safe\r\nset-cookie: injected=1"}]
      out_pipe.accept(headers(1_u32, HPACK::Encoder.new.encode(evil_req))) { |f, pre| assembler.feed("out", f, pre) }
      in_pipe.accept(headers(1_u32, HPACK::Encoder.new.encode(evil_resp))) { |f, pre| assembler.feed("in", f, pre) }

      resp = sink.responses.first.advisory.not_nil!
      resp.should contain("request head") # the request-direction line survived
      resp.should contain("response head")
      resp.lines.size.should eq(2)
    end

    # The complement: the SAME connection, the same rule, a head the text CAN carry — the rule
    # fires and nothing is warned about.
    it "fires the rule normally on a head that has an h1 text form" do
      pipe, assembler, sink = pipeline(SubRewriter.new("/two", "/twoLONGER"), direction: "out")
      ok = [{":method", "GET"}, {":scheme", "https"}, {":authority", "a.test"}, {":path", "/two"}]
      emitted = [] of Frame::Header
      pipe.accept(headers(1_u32, HPACK::Encoder.new.encode(ok))) do |f, pre|
        emitted << f
        assembler.feed("out", f, pre)
      end
      HPACK::Decoder.new.decode(emitted.first.payload)
        .find { |(n, _)| n == ":path" }.not_nil![1].should eq("/twoLONGER")
      sink.requests.first.target.should eq("/twoLONGER")
    end

    # R3-F2. `restore_length` is provenance: an editor that recomputed Content-Length against a
    # body h2 will not send gets the peer's value back; an operator who DECLARED one keeps it,
    # exactly as h1 forwards the identical edit byte-exact.
    it "honours a declared content-length on an edit, and reverts a synced one" do
      sink = RecSink.new
      assembler = Gori::Proxy::H2::Assembler.new(sink, "a.test", 443)
      pipe = Gori::Proxy::H2::HeadRewrite.new("out", nil, assembler, "a.test")
      fields = [HPACK::Field.new(":method", "POST"), HPACK::Field.new(":scheme", "https"),
                HPACK::Field.new(":authority", "a.test"), HPACK::Field.new(":path", "/cl"),
                HPACK::Field.new("content-length", "10")]
      block = Gori::Proxy::H2::HeadRewrite::Block.new(
        [] of Frame::Header, HeadBlock.new(fields.map(&.to_tuple)), fields,
        "POST /cl HTTP/2\r\nHost: a.test\r\ncontent-length: 10\r\n\r\n".to_slice,
        headers(1_u32, Bytes.empty), Bytes.empty, true)
      edit = "POST /cl HTTP/2\r\nHost: a.test\r\ncontent-length: 3\r\nx-probe: cl\r\n\r\n".to_slice

      declared = pipe.encode_edited(block, edit, false).not_nil!
      declared.fields.map(&.to_tuple).should eq([
        {":method", "POST"}, {":scheme", "https"}, {":authority", "a.test"}, {":path", "/cl"},
        {"content-length", "3"}, {"x-probe", "cl"},
      ])

      synced = pipe.encode_edited(block, edit).not_nil!
      synced.fields.map(&.to_tuple).should eq([
        {":method", "POST"}, {":scheme", "https"}, {":authority", "a.test"}, {":path", "/cl"},
        {"content-length", "10"}, {"x-probe", "cl"},
      ])
    end

    it "still adds two headers for a CRLF the OPERATOR wrote — those are their bytes (P7)" do
      # The guard reads what the PEER sent, never what a rule produced. The identical rule adds
      # two headers on h1; making h2 disagree would be the silent-divergence class this epic
      # exists to remove.
      pipe, assembler, _ = pipeline(SubRewriter.new("x-tag: a", "x-tag: b\r\nx-added: 1"), direction: "in")
      block = HPACK::Encoder.new.encode([{":status", "200"}, {"x-tag", "a"}])
      emitted = [] of Frame::Header
      pipe.accept(headers(1_u32, block)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
      HPACK::Decoder.new.decode(emitted.first.payload)
        .should eq([{":status", "200"}, {"x-tag", "b"}, {"x-added", "1"}])
    end
  end

  # RFC 7541 §4.2: a receiver that lowered SETTINGS_HEADER_TABLE_SIZE may require a dynamic table
  # size update at the start of the next block, and the shared decoder has already consumed the
  # peer's. A re-encode must carry it over, at the start, as the peer sent it.
  describe "a dynamic table size update at the start of a re-encoded block" do
    it "is carried over once the direction re-encodes" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false))
      pipe.latch
      updates = Bytes[0x20, 0x3f, 0xe1, 0x1f] # §6.3: to 0, then to 4096 (a multi-byte integer)
      block = IO::Memory.new
      block.write(updates)
      block.write(HPACK::Encoder.new.encode(req("/x")))
      sent = push(pipe, assembler, headers(1_u32, block.to_slice))

      sent.first.payload[0, 4].should eq(updates)
      receiver = HPACK::Decoder.new
      receiver.decode(sent.first.payload).should eq(req("/x"))
      receiver.max_size.should eq(4096)
    end

    # A hold engages a passthrough block and writes it later, so the update leads whichever block
    # the gate writes first (`lead`), not this one.
    it "is owed when a passthrough block is engaged later, and leads the next block written, once" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false))
      recorder = BlockRecorder.new
      pipe.deferrer = recorder
      block = IO::Memory.new
      block.write_byte(0x20_u8)
      block.write(HPACK::Encoder.new.encode(req("/x")))
      push(pipe, assembler, headers(1_u32, block.to_slice)).first.payload.should eq(block.to_slice)
      pipe.owes?.should be_false

      engaged = pipe.engage(recorder.blocks.first)
      engaged.frames.first.payload.should eq(HPACK::Encoder.new.encode(req("/x")))
      pipe.owes?.should be_true
      led = pipe.lead(engaged.frames.first)
      led.payload[0].should eq(0x20_u8)
      receiver = HPACK::Decoder.new
      receiver.decode(led.payload).should eq(req("/x"))
      receiver.max_size.should eq(0)
      pipe.owes?.should be_false
      pipe.lead(engaged.frames.first).should eq(engaged.frames.first)
      pipe.engage(recorder.blocks.first) # owing it again once led is a no-op
      pipe.owes?.should be_false
    end

    # A run of updates leaves the same table and limit as its smallest followed by its last, and
    # the far decoder is never sent more than `LEAD_RESERVE` bytes of them.
    it "keeps a run of updates as its smallest and its last, behind a PRIORITY prefix" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false))
      pipe.latch
      block = IO::Memory.new
      block.write(Bytes[0x3f, 0xe1, 0x1f, 0x3f, 0x45, 0x3f, 0xe1, 0x3f]) # 4096, 100, 8192
      block.write(HPACK::Encoder.new.encode(req("/x")))
      priority = Bytes[0x80, 0, 0, 3, 15] # exclusive, depends on stream 3, weight 16
      frame = Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS | Frame::PRIORITY, 1_u32,
        priority + block.to_slice)
      sent = push(pipe, assembler, frame)

      sent.first.payload[0, 5].should eq(priority)
      sent.first.payload[5, 5].should eq(Bytes[0x3f, 0x45, 0x3f, 0xe1, 0x3f]) # 100, then 8192
      receiver = HPACK::Decoder.new
      receiver.decode(sent.first.payload[5..]).should eq(req("/x"))
      receiver.max_size.should eq(8192)
    end

    it "adds none to a block that carried none" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false))
      pipe.latch
      sent = push(pipe, assembler, headers(1_u32, HPACK::Encoder.new.encode(req("/x"))))
      sent.first.payload.should eq(HPACK::Encoder.new.encode(req("/x")))
    end
  end

  # HPACK indexing amplifies: one ~64 KB dynamic-table entry referenced by 250 one-byte `0xBE`s
  # is a 263-byte block that decodes to a ~16 MiB list. Such a block has no h1 text form (h1
  # refuses a head past `MAX_HEAD_BYTES`), so the pipeline must not synthesize one, on the pump
  # fiber, for every interim 103 an origin cares to send.
  describe "a decoded header list past the h1 head limit" do
    it "gives the block no head, runs no rule, forwards it as it arrived, and stays cheap" do
      rewriter = CountingRewriter.new
      deferrer = HeadRecorder.new
      pipe, assembler, _ = pipeline(rewriter, direction: "in")
      pipe.deferrer = deferrer
      assembler.feed("out", headers(1_u32, HPACK::Encoder.new.encode(req("/x"))))
      seed = IO::Memory.new
      seed.write(Bytes[0x3f, 0xe1, 0xff, 0x03]) # §6.3 size update to 65536
      seed.write(HPACK::Encoder.new(65536, indexing: true).encode([{":status", "103"}, {"x-big", "A" * 65000}]))
      pipe.accept(headers(1_u32, seed.to_slice, Frame::END_HEADERS)) { |f, pre| assembler.feed("in", f, pre) }
      deferrer.heads.last.should_not be_nil # a 65 KB head is still an ordinary head

      flood = IO::Memory.new
      flood.write(HPACK::Encoder.new.encode([{":status", "103"}]))
      250.times { flood.write_byte(0xbe_u8) } # dynamic index 62, the 65 KB entry
      wire = flood.to_slice
      emitted = [] of Frame::Header
      GC.collect
      before = GC.stats.total_bytes
      20.times do
        pipe.accept(headers(1_u32, wire, Frame::END_HEADERS)) { |f, pre| emitted << f; assembler.feed("in", f, pre) }
      end
      allocated = GC.stats.total_bytes - before

      deferrer.heads.size.should eq(21)
      deferrer.heads[1..].all?(Nil).should be_true
      emitted.all? { |f| f.payload == wire }.should be_true # verbatim, as with no rule
      # 20 synthesized heads cost ~640 MiB; the decode itself shares the table's Strings.
      allocated.should be < 8 * 1024 * 1024

      # A FINAL head of the same shape reaches no rule either.
      final = IO::Memory.new
      final.write(HPACK::Encoder.new.encode([{":status", "200"}]))
      250.times { final.write_byte(0xbe_u8) }
      pipe.accept(headers(1_u32, final.to_slice)) { |f, pre| assembler.feed("in", f, pre) }
      deferrer.heads.last.should be_nil
      rewriter.calls.should eq(0)
      pipe.engaged?.should be_false
    end

    it "is never re-encoded once the direction is engaged, and with no gate ends the connection" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false), direction: "in")
      pipe.latch
      block = IO::Memory.new
      block.write(Bytes[0x3f, 0xe1, 0xff, 0x03])
      block.write(HPACK::Encoder.new(65536, indexing: true).encode([{":status", "200"}, {"x-big", "A" * 65000}]))
      250.times { block.write_byte(0xbe_u8) }
      written = 0
      expect_raises(Gori::Error, /stream was reset/) do
        pipe.accept(headers(1_u32, block.to_slice)) { |f, pre| written += f.payload.size; assembler.feed("in", f, pre) }
      end
      written.should eq(0)
    end

    it "comes back unsendable, not re-encoded, when the gate engages the direction on it late" do
      pipe, assembler, _ = pipeline(SubRewriter.new("nothing", "matches", on: false))
      recorder = BlockRecorder.new
      pipe.deferrer = recorder
      block = IO::Memory.new
      block.write(Bytes[0x3f, 0xe1, 0xff, 0x03])
      block.write(HPACK::Encoder.new(65536, indexing: true).encode([{"x-big", "A" * 65000}]))
      250.times { block.write_byte(0xbe_u8) }
      push(pipe, assembler, headers(1_u32, block.to_slice)).first.payload.should eq(block.to_slice)

      engaged = pipe.engage(recorder.blocks.first)
      engaged.unsendable.should be_true
      engaged.frames.should be_empty
      pipe.engaged?.should be_true
      pipe.reencode(recorder.blocks.first, recorder.blocks.first.fields).unsendable.should be_true
    end

    it "says so on the flow" do
      pipe, assembler, sink = pipeline(SubRewriter.new("x", "y"), direction: "out")
      pipe.deferrer = HeadRecorder.new
      block = IO::Memory.new
      block.write(Bytes[0x3f, 0xe1, 0xff, 0x03])
      block.write(HPACK::Encoder.new(65536, indexing: true).encode(req("/x") + [{"x-big", "A" * 65000}]))
      5.times { block.write_byte(0xbe_u8) }
      pipe.accept(headers(1_u32, block.to_slice)) { |f, pre| assembler.feed("out", f, pre) }
      sink.requests.first.advisory.not_nil!.should contain("no HTTP/1.1 text form")
    end
  end
end
