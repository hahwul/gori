require "../../spec_helper"

private alias Frame = Gori::Proxy::H2::Frame

private def hexb(s : String) : Bytes
  clean = s.gsub(/\s/, "")
  Bytes.new(clean.size // 2) { |i| clean[i * 2, 2].to_u8(16) }
end

private def headers_frame(stream : UInt32, flags : UInt8, block : Bytes) : Frame::Header
  Frame::Header.new(Frame::Type::Headers.value, flags, stream, block)
end

private def data_frame(stream : UInt32, flags : UInt8, body : String) : Frame::Header
  Frame::Header.new(Frame::Type::Data.value, flags, stream, body.to_slice)
end

private def goaway_frame(last_stream_id : UInt32) : Frame::Header
  payload = Bytes.new(8)
  IO::ByteFormat::BigEndian.encode(last_stream_id, payload)
  Frame::Header.new(Frame::Type::Goaway.value, 0_u8, 0_u32, payload)
end

# An RFC 8441 extended CONNECT head — `:method CONNECT` with a `:protocol` pseudo-header,
# which is how a WebSocket is opened over HTTP/2. Encoded rather than hard-coded because
# `:protocol` is not in the HPACK static table.
private def connect_block : Bytes
  Gori::Proxy::H2::HPACK::Encoder.new.encode([
    {":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"},
    {":path", "/chat"}, {":authority", "ws.example.com"},
    {"sec-websocket-version", "13"},
  ])
end

# The same shape WITHOUT `:protocol`: an ordinary CONNECT tunnel.
private def plain_connect_block : Bytes
  Gori::Proxy::H2::HPACK::Encoder.new.encode([
    {":method", "CONNECT"}, {":authority", "tunnel.example.com:443"},
  ])
end

# A trailing HEADERS block of `count` DISTINCT literal-without-indexing fields with empty
# values — the cheapest legal way for an origin to hand the assembler a big trailer-name list
# (9 wire bytes each here), and small enough per field that the whole block stays under
# MAX_HEADER_BLOCK and its decoded size under the HPACK decoder's MAX_HEADER_LIST cap.
private def distinct_trailer_block(count : Int32) : Bytes
  io = IO::Memory.new
  count.times do |i|
    name = "t%05d" % i
    io.write_byte(0x00_u8) # literal w/o indexing, new name
    io.write_byte(name.bytesize.to_u8)
    io << name
    io.write_byte(0x00_u8) # empty value
  end
  io.to_slice
end

# HPACK amplification: one literal-with-incremental-indexing field (`x`: 4000 octets) that
# lands in the dynamic table, then `refs` one-octet references to it (0xBE = index 62, the
# newest dynamic entry). ~4 KiB plus `refs` on the wire; ~4 KB per reference decoded.
private def amplified_block(prefix : Bytes, refs : Int32) : Bytes
  io = IO::Memory.new
  io.write(prefix)
  io.write(Bytes[0x40_u8, 0x01_u8, 'x'.ord.to_u8])
  io.write(Bytes[0x7f_u8, 0xa1_u8, 0x1e_u8]) # length 4000: 127 + 3873 as 7-bit groups
  io << "v" * 4000
  refs.times { io.write_byte(0xbe_u8) }
  io.to_slice
end

# A GET whose block touches only the static table, so it leaves the dynamic one alone.
private STATIC_GET = Bytes[0x82_u8, 0x84_u8, 0x86_u8]
# `:path /secret` as a literal WITH incremental indexing: it inserts into the dynamic table.
private INSERT_SECRET = Bytes[0x82_u8, 0x86_u8, 0x44_u8, 0x07_u8] + "/secret".to_slice
# A GET whose `:path` is the newest dynamic entry (index 62).
private REF_SECRET = Bytes[0x82_u8, 0x86_u8, 0xbe_u8]

private def push_promise(stream : UInt32, promised : UInt32, block : Bytes,
                         flags : UInt8 = Frame::END_HEADERS) : Frame::Header
  io = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(promised, io)
  io.write(block)
  Frame::Header.new(Frame::Type::PushPromise.value, flags, stream, io.to_slice)
end

# Records emitted flows (decoded projection) without a DB.
private class RecSink < Gori::Proxy::FlowSink
  getter requests = [] of Gori::Store::CapturedRequest
  getter responses = [] of Gori::Store::CapturedResponse
  getter tunnel_completions = [] of Int64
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

  def on_tunnel_complete(flow_id : Int64) : Nil
    @tunnel_completions << flow_id
  end
end

describe Gori::Proxy::H2::Assembler do
  it "waits for a split gRPC trailer block before recording the response status" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    request = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":method", "POST"}, {":scheme", "https"}, {":path", "/svc/Call"},
      {":authority", "grpc.test"}, {"content-type", "application/grpc"},
    ])
    encoder = Gori::Proxy::H2::HPACK::Encoder.new
    response = encoder.encode([{":status", "200"}, {"content-type", "application/grpc"}])
    trailers = encoder.encode([{"grpc-status", "5"}, {"grpc-message", "missing"}])

    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, request))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, response))
    assembler.feed("in", headers_frame(1_u32, Frame::END_STREAM, trailers[0, 5]))
    sink.responses.should be_empty
    assembler.feed("in", Frame::Header.new(Frame::Type::Continuation.value,
      Frame::END_HEADERS, 1_u32, trailers[5..]))

    sink.responses.size.should eq(1)
    head = String.new(sink.responses.first.head)
    head.should contain("grpc-status: 5")
    head.should contain("grpc-message: missing")
    head.should contain("X-Gori-Trailers: grpc-status, grpc-message")
  end

  it "records an interrupted trailer block as an aborted response" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88]))
    trailer = Gori::Proxy::H2::HPACK::Encoder.new.encode([{"grpc-status", "0"}])
    assembler.feed("in", headers_frame(1_u32, Frame::END_STREAM, trailer[0, 5]))
    assembler.finalize_all("h2 connection closed")
    sink.responses.size.should eq(1)
    sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
  end

  it "assembles a request stream into a flow (HPACK-decoded)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "fallback.host", 443)

    # RFC 7541 C.4.1 header block → GET http / www.example.com, with END_STREAM.
    block = hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, block))

    sink.requests.size.should eq(1)
    req = sink.requests.first
    req.method.should eq("GET")
    req.scheme.should eq("http")
    req.target.should eq("/")
    req.host.should eq("www.example.com")
    req.port.should eq(443)
    req.http_version.should eq("HTTP/2")
    String.new(req.head).should contain("GET / HTTP/2")
    # The h2 `:authority` pseudo-header is rendered as a `Host:` line so the
    # synthesized head carries the target host (else `show` / QL header:host miss it).
    String.new(req.head).should contain("Host: www.example.com")
  end

  it "links a response (HEADERS + DATA) to the request flow" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)

    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))

    # RFC 7541 C.6.1 response header block (status 302, ...), END_HEADERS only.
    resp_block = hexb("48826402 5885aec3771a4b 6196d07abe941054d444a8200595040b8166e082a62d1bff " \
                      "6e919d29ad1718 63c78f0b97c8e9ae82ae43d3")
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, resp_block))
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "hello h2 body"))

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.status.should eq(302)
    resp.flow_id.should eq(1) # links to the request flow id
    String.new(resp.body.not_nil!).should eq("hello h2 body")
    String.new(resp.head).should contain("HTTP/2 302")
    String.new(resp.head).should contain("location: https://www.example.com")
    # h2 flows must record latency like h1 does — without this, History/QL/`gori
    # run` JSON show a null duration for every (h2-negotiated) HTTPS flow.
    resp.duration_us.should_not be_nil
    resp.duration_us.not_nil!.should be >= 0
    resp.ttfb_us.should_not be_nil # first response HEADERS frame anchors ttfb
  end

  it "reports the FINAL status, not an interim 1xx, when a 100 precedes the 200" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    # Interim 100 Continue (END_HEADERS, NO END_STREAM): HPACK literal :status = "100".
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS,
      Bytes[0x48_u8, 0x03_u8, 0x31_u8, 0x30_u8, 0x30_u8]))
    # Then the real 200 (static index 8) + body + END_STREAM.
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "ok"))

    sink.responses.size.should eq(1)
    sink.responses.first.status.should eq(200) # was: 100 — the interim block merged ahead of the final
    String.new(sink.responses.first.head).should contain("HTTP/2 200")
  end

  it "keeps each replaced interim head on the response, in order, and caps a flood of them" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    enc = Gori::Proxy::H2::HPACK::Encoder.new
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, enc.encode([{":status", "100"}])))
    extra = Gori::Store::Interims::MAX_KEPT + 3
    extra.times do |i|
      assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS,
        enc.encode([{":status", "103"}, {"link", "</#{i}.css>; rel=preload"}])))
    end
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, enc.encode([{":status", "200"}])))
    # A :status block AFTER the final head is a late interim — a trailer finding, not one of these.
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      enc.encode([{":status", "103"}])))

    resp = sink.responses.first
    resp.status.should eq(200)
    interims = resp.interims.not_nil!
    interims.heads.size.should eq(Gori::Store::Interims::MAX_KEPT)
    interims.heads.first.status.should eq(100)
    String.new(interims.heads.first.head).should eq("HTTP/2 100\r\n\r\n")
    String.new(interims.heads[1].head).should contain("link: </0.css>")
    interims.omitted.should eq(extra + 1 - Gori::Store::Interims::MAX_KEPT)
    interims.omitted_note.not_nil!.should contain("sent #{extra + 1} interim 1xx responses")
  end

  # h1 refuses a run past `MAX_INTERIM`; h2 cannot stop the relay, so the projection stops
  # COUNTING there and says so once, rather than tallying a flood without end.
  it "stops counting interims at h1's MAX_INTERIM and names the flood in an advisory" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    enc = Gori::Proxy::H2::HPACK::Encoder.new
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    cap = Gori::Proxy::ClientConn::MAX_INTERIM
    (cap + 50).times do
      assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, enc.encode([{":status", "103"}])))
    end
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, enc.encode([{":status", "204"}])))

    resp = sink.responses.first
    resp.status.should eq(204)
    interims = resp.interims.not_nil!
    interims.heads.size.should eq(Gori::Store::Interims::MAX_KEPT)
    (interims.heads.size + interims.omitted).should eq(cap)
    resp.advisory.not_nil!.should contain("more than #{cap} interim 1xx header blocks")
  end

  # RFC 9113 8.1 forbids pseudo-headers in trailers, so a `:status` arriving AFTER a final
  # response head is a broken or hostile origin — not the interim-1xx handover the replace
  # branch exists for. It used to take that branch anyway: the trailer REPLACED the real
  # head, so the flow reported the trailer's status and lost the head's content-type and
  # Set-Cookie, with `trailer_names.clear` erasing the marker that would have explained it.
  it "does not let a status-bearing TRAILER replace a final response head" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    # A real 200 head carrying a content-type worth losing.
    head = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":status", "200"}, {"content-type", "application/grpc"},
    ])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, head))
    assembler.feed("in", data_frame(1_u32, 0_u8, "body"))
    # Then a trailer block that illegally carries :status alongside grpc-status.
    trailer = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":status", "500"}, {"grpc-status", "13"},
    ])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, trailer))

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.status.should eq(200)                               # not the trailer's 500
    String.new(resp.head).should contain("application/grpc") # the real head survives
    String.new(resp.head).should contain("grpc-status")      # the trailer is still recorded
  end

  # …and it SAYS so. Keeping the head's own status was only half the answer: nothing on disk
  # showed that the origin had restated it. The field never reaches the stored head
  # (`synth_response` emits the status line and the regular fields, never a pseudo-header),
  # and listing `:status` in `X-Gori-Trailers` pointed a reader at a name no surface can show.
  # A trailing `:status` is what an h2 response-splitting probe produces, so it is a finding,
  # and `advisory` is where a finding gori has about a flow lives.
  # A head keeps its pseudo-headers whatever their size; a trailing block's count, or a flood of
  # them would add to the stored head for as long as the origin sent them.
  it "stops merging trailer blocks once the head limit is spent, their pseudo-headers included" do
    assembler = Gori::Proxy::H2::Assembler.new(RecSink.new, "api.example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{":method", "GET"}, {":scheme", "https"}, {":authority", "api.example.com"}, {":path", "/"}])))
    encoder = Gori::Proxy::H2::HPACK::Encoder.new
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, encoder.encode([{":status", "200"}])))
    block = encoder.encode(Array.new(6) { {":x", "v" * 4000} })
    100.times { assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, block)) }

    side = assembler.@streams[1_u32].resp
    side.headers.not_nil!.sum { |(n, v)| n.bytesize + v.bytesize }.should be <= Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES
    side.head_truncated?.should be_true
  end

  it "reports a pseudo-header in a trailer section, and keeps it out of the trailer marker" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    head = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":status", "200"}, {"content-type", "application/grpc"},
    ])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, head))
    trailer = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":status", "500"}, {"grpc-status", "13"},
    ])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, trailer))

    resp = sink.responses.first
    advisory = resp.advisory.to_s
    advisory.should contain("RFC 9113 §8.1")
    advisory.should contain(":status")
    advisory.should contain("response")
    # The marker names only what a reader can actually find in the head above it.
    String.new(resp.head).should contain("#{Gori::Proxy::H2::HeadCodec::TRAILER_MARKER}: grpc-status")
    String.new(resp.head).should_not contain("#{Gori::Proxy::H2::HeadCodec::TRAILER_MARKER}: :status")
  end

  # An INTERIM status in that trailing block is the same §8.1 violation with a name of its own,
  # and it is the one an h2 response-splitting probe actually produces. `Repeater::H2Engine`
  # has reported it as an RFC 9110 §15.2 clause since the interim-handover fix; the capture
  # path said nothing, so the two surfaces described one wire two ways. It keeps the block's
  # regular fields where the repeater discards them — on a proxy those fields ARE the finding.
  it "names a late interim block the way the repeater does, and keeps its fields" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    head = Gori::Proxy::H2::HPACK::Encoder.new.encode([
      {":status", "200"}, {"content-type", "text/plain"},
    ])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, head))
    assembler.feed("in", data_frame(1_u32, 0_u8, "final-body"))
    late = Gori::Proxy::H2::HPACK::Encoder.new.encode([{":status", "103"}, {"link", "</a>"}])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, late))

    resp = sink.responses.first
    resp.status.should eq(200)
    advisory = resp.advisory.to_s
    advisory.should contain("interim 103")
    advisory.should contain("RFC 9110 §15.2")
    # The injected field stays visible, marked as what it was.
    String.new(resp.head).should contain("link: </a>")
    String.new(resp.head).should contain("#{Gori::Proxy::H2::HeadCodec::TRAILER_MARKER}: link")
  end

  it "carries a request body across DATA frames" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    # POST-like: headers without END_STREAM, then a DATA frame closes the stream.
    assembler.feed("out", headers_frame(3_u32, Frame::END_HEADERS,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(0) # not complete until END_STREAM
    assembler.feed("out", data_frame(3_u32, Frame::END_STREAM, "q=1&x=2"))
    sink.requests.size.should eq(1)
    String.new(sink.requests.first.body.not_nil!).should eq("q=1&x=2")
  end

  it "emits both halves when the response completes before the request body (early response)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)

    # Client sends request HEADERS but keeps streaming its body (no END_STREAM).
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(0)

    # Server responds and closes its half BEFORE the client finished (e.g. 413).
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88_u8]))
    sink.requests.size.should eq(0) # nothing emitted / lost prematurely
    sink.responses.size.should eq(0)

    # Client finally finishes its request body.
    assembler.feed("out", data_frame(1_u32, Frame::END_STREAM, "late upload"))

    sink.requests.size.should eq(1) # was: silently dropped entirely
    sink.responses.size.should eq(1)
    sink.responses.first.flow_id.should eq(1)
    sink.responses.first.status.should eq(200)
  end

  it "flushes a partial response as Aborted when the stream is reset mid-stream" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)

    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(1)
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8])) # 200, no END_STREAM
    assembler.feed("in", data_frame(1_u32, 0_u8, "partial"))                       # DATA, still open
    sink.responses.size.should eq(0)

    # Client cancels the stream (RST_STREAM, error code 8 = CANCEL) mid-stream.
    assembler.feed("in", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))

    sink.responses.size.should eq(1) # was: whole response discarded, flow left Pending
    resp = sink.responses.first
    resp.state.should eq(Gori::Store::FlowState::Aborted)
    String.new(resp.body.not_nil!).should eq("partial")
  end

  it "keeps interim responses when a stream is cancelled before the final response" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    enc = Gori::Proxy::H2::HPACK::Encoder.new
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      enc.encode([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}])))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, enc.encode([{":status", "100"}])))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS,
      enc.encode([{":status", "103"}, {"link", "</site.css>; rel=preload"}])))
    assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))

    sink.responses.size.should eq(1)
    response = sink.responses.first
    response.state.should eq(Gori::Store::FlowState::Aborted)
    response.status.should eq(0)
    interims = response.interims.not_nil!.heads
    interims.map(&.status).should eq([100, 103])
    String.new(interims.last.head).should contain("link: </site.css>; rel=preload")
  end

  it "finalizes an in-flight stream when the connection closes (no permanent Pending)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)

    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8])) # 200, no END_STREAM
    assembler.feed("in", data_frame(1_u32, 0_u8, "chunk1"))                        # server-stream, never ends
    sink.responses.size.should eq(0)

    assembler.finalize_all("h2 connection closed")

    sink.responses.size.should eq(1)
    sink.responses.first.state.should eq(Gori::Store::FlowState::Aborted)
    String.new(sink.responses.first.body.not_nil!).should eq("chunk1")
  end

  it "records an excluded request whose header block was still being projected at GOAWAY" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(3_u32, Frame::END_STREAM, STATIC_GET[0, 1]))
    assembler.feed("in", goaway_frame(1_u32))
    assembler.feed("in", goaway_frame(5_u32)) # a later GOAWAY cannot reopen the stream
    assembler.feed("out", Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, 3_u32, STATIC_GET[1..]))
    assembler.finalize_all("h2 connection closed")

    sink.requests.map(&.h2_stream_id).should eq([3_i64])
    sink.responses.size.should eq(1)
    sink.responses.first.error.not_nil!.should contain("last stream ID 1")
  end

  it "applies a client's GOAWAY to server pushes and lets its own request finish" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(3_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    assembler.feed("in", push_promise(3_u32, 2_u32, STATIC_GET))
    assembler.feed("out", goaway_frame(0_u32))

    sink.responses.size.should eq(1)
    pushed = sink.responses.first
    pushed.state.should eq(Gori::Store::FlowState::Aborted)
    pushed.error.not_nil!.should contain("client's GOAWAY")
    assembler.feed("in", headers_frame(3_u32, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88]))
    sink.responses.map(&.state).should eq([Gori::Store::FlowState::Aborted, Gori::Store::FlowState::Complete])
  end

  it "lets a local reply complete above the origin's GOAWAY limit" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("in", goaway_frame(1_u32))
    assembler.note_short_circuit(3_u32, "local reply")
    assembler.feed("out", headers_frame(3_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET), relayed: false)
    assembler.feed("in", headers_frame(3_u32, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88]))

    sink.responses.size.should eq(1)
    sink.responses.first.state.should eq(Gori::Store::FlowState::Complete)
    sink.responses.first.status.should eq(200)
  end

  it "skips a PADDED DATA frame whose pad length exceeds the payload (no garbage projection)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(5_u32, Frame::END_HEADERS,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff"))) # request headers, stream open
    # PADDED DATA: payload[0]=0xff claims 255 pad bytes, but only 4 data bytes follow.
    bad = Bytes[0xff_u8, 'd'.ord.to_u8, 'a'.ord.to_u8, 't'.ord.to_u8, 'a'.ord.to_u8]
    assembler.feed("out", Frame::Header.new(Frame::Type::Data.value, Frame::PADDED | Frame::END_STREAM, 5_u32, bad))
    sink.requests.size.should eq(0) # malformed pad → frame skipped, not projected as a body
  end

  it "emits the request when END_STREAM (illegally) rides on a CONTINUATION frame" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    block = hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")
    # HEADERS without END_HEADERS (partial block), then CONTINUATION carrying the rest
    # with END_HEADERS|END_STREAM — RFC-illegal, but must not silently drop + leak.
    assembler.feed("out", headers_frame(7_u32, 0_u8, block[0, 4]))
    assembler.feed("out", Frame::Header.new(Frame::Type::Continuation.value,
      Frame::END_HEADERS | Frame::END_STREAM, 7_u32, block[4..]))
    sink.requests.size.should eq(1) # emitted, not dropped
    sink.requests.first.method.should eq("GET")
  end

  it "ignores connection-level frames (stream 0)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", Frame::Header.new(Frame::Type::Settings.value, 0_u8, 0_u32, Bytes.empty))
    sink.requests.should be_empty
  end

  it "merges h2 trailers into the response (gRPC grpc-status)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))

    # initial response HEADERS: :status 200 (static index 8 → indexed field 0x88)
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, 0_u8, "msg")) # DATA, no END_STREAM
    # trailers: literal "grpc-status: 0", END_HEADERS|END_STREAM
    trailer = IO::Memory.new
    trailer.write_byte(0x00_u8) # literal w/o indexing, new name
    trailer.write_byte(0x0b_u8) # name length 11
    trailer << "grpc-status"
    trailer.write_byte(0x01_u8) # value length 1
    trailer << "0"
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, trailer.to_slice))

    sink.responses.size.should eq(1)
    resp = sink.responses.first
    resp.status.should eq(200)
    head = String.new(resp.head)
    head.should contain("grpc-status: 0") # trailer merged into the head — that merge is why
    # grpc-status is reachable at all, and it is also why a trailer used to be
    # INDISTINGUISHABLE from a header the origin sent in the head. For gRPC the trailer IS
    # the call's real status, and whether a target treats a trailer as a header is itself a
    # test — so the merge stays and the head now names which fields came from a trailer.
    head.should contain("X-Gori-Trailers: grpc-status")
  end

  it "does not name a trailer when the response had no trailing HEADERS block" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "body"))
    String.new(sink.responses.first.head).should_not contain("X-Gori-Trailers")
  end

  # R3-F5. The request side got the merge and not the marker, so `x-req-trailer` read exactly
  # like a header the client sent in its head — a gRPC client-streaming call or a `TE: trailers`
  # probe is the same test on this side as `grpc-status` is on the other.
  it "names REQUEST trailers in the stored request head, as it already did for the response" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.feed("out", data_frame(1_u32, 0_u8, "body"))
    trailer = IO::Memory.new
    trailer.write_byte(0x00_u8)
    trailer.write_byte(0x0d_u8)
    trailer << "x-req-trailer"
    trailer.write_byte(0x03_u8)
    trailer << "yes"
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, trailer.to_slice))

    head = String.new(sink.requests.first.head)
    head.should contain("x-req-trailer: yes")
    head.should contain("X-Gori-Trailers: x-req-trailer")
  end

  # Complement: the same request WITHOUT a trailing block must be byte-identical to before.
  it "does not name a trailer on a request that had no trailing HEADERS block" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    String.new(sink.requests.first.head).should_not contain("X-Gori-Trailers")
  end

  # Trailer names used to be deduped with `Array#includes?`, a linear scan per field, so a
  # block of N distinct names cost N^2/2 String compares — one legal 1 MiB block (~174k
  # names, still under both the per-block and the cumulative cap) measured 39s. That runs
  # inside the Assembler mutex with no IO, so on Crystal's single-threaded scheduler the TUI,
  # every other connection and the Store writer fiber got no turn for the whole of it (P6).
  it "records a large trailer block without a quadratic dedupe scan" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))

    block = distinct_trailer_block(60_000)
    block.size.should be < Gori::Proxy::H2::Assembler::MAX_HEADER_BLOCK # accepted whole
    elapsed = Time.measure do
      assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, block))
    end
    elapsed.should be < 10.seconds # was: minutes, all of it inside the mutex

    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, ""))
    head = String.new(sink.responses.first.head)
    head.should contain("X-Gori-Trailers: t00000, t00001") # the marker keeps arrival order…
    # …up to h1's head limit, which this block is well past (`fit_head`).
    head.should_not contain("t59999")
    sink.responses.first.advisory.not_nil!.should contain("response header list exceeded")
  end

  # The membership index has to be cleared with the array it indexes. A final status block
  # REPLACES an interim 1xx head, taking that head's trailer names with it; an index that
  # remembered `grpc-status` from the discarded head would silently suppress it from the real
  # trailer's marker line.
  it "still names a trailer whose name was already recorded against a replaced interim head" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "grpc.test", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    # Interim 100, then a trailer recorded against it.
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{":status", "100"}])))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{"grpc-status", "0"}])))
    # The real response replaces the interim head, then carries its own grpc-status trailer.
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, 0_u8, "msg"))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{"grpc-status", "13"}])))

    head = String.new(sink.responses.first.head)
    head.should contain("grpc-status: 13")
    head.should contain("X-Gori-Trailers: grpc-status")
  end

  # A ~8 KiB block that decodes to a ~16 MiB header list used to become a ~16 MiB stored head,
  # built under the mutex, per response. h1 refuses a head past MAX_HEAD_BYTES; h2 keeps the
  # fields that fit and says so.
  it "caps the head an amplified HPACK response block synthesizes at h1's head limit" do
    cap = Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    block = amplified_block(Bytes[0x88_u8], 4000)
    block.size.should be < 10_000
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, block))

    resp = sink.responses.first
    resp.status.should eq(200)
    resp.head.size.should be <= cap
    String.new(resp.head).should start_with("HTTP/2 200\r\nx: vvv")
    resp.advisory.not_nil!.should contain("response header list exceeded #{cap // 1024} KiB")
  end

  it "caps the head an amplified HPACK request block synthesizes at h1's head limit" do
    cap = Gori::Proxy::Codec::Http1::MAX_HEAD_BYTES
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    block = amplified_block(hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff"), 4000)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, block))

    req = sink.requests.first
    req.method.should eq("GET")
    req.head.size.should be <= cap
    req.advisory.not_nil!.should contain("request header list exceeded")
  end

  # Cutting at the first field over the limit dropped a 300 KB `:path` (and `:authority` after
  # it), so the request was stored as `GET /` on the connection host — a different request.
  it "keeps the leading pseudo-headers whole when they alone pass the limit" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "conn.host", 443)
    path = "/long?a=" + "a" * 300_000
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{":method", "POST"}, {":scheme", "https"},
                                                  {":path", path}, {":authority", "target.example"}, {"x-extra", "1"}])))

    req = sink.requests.first
    req.method.should eq("POST")
    req.host.should eq("target.example")
    req.target.should eq(path)
    String.new(req.head).should_not contain("x-extra")
    req.advisory.not_nil!.should contain("request header list exceeded")
  end

  it "stores a large header list under h1's head limit whole, with no advisory" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    big = "c" * (100 * 1024)
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      Gori::Proxy::H2::HPACK::Encoder.new.encode([{":status", "200"}, {"set-cookie", big}])))

    resp = sink.responses.first
    String.new(resp.head).should eq("HTTP/2 200\r\nset-cookie: #{big}\r\n\r\n")
    resp.advisory.should be_nil
  end

  it "captures a server push (PUSH_PROMISE → promised-stream flow + response)" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)

    # PUSH_PROMISE on stream 1 promising stream 2, request = GET / www.example.com.
    pp = IO::Memory.new
    pp.write(Bytes[0x00, 0x00, 0x00, 0x02]) # promised stream id = 2
    pp.write(hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff"))
    assembler.feed("in", Frame::Header.new(Frame::Type::PushPromise.value, Frame::END_HEADERS, 1_u32, pp.to_slice))

    sink.requests.size.should eq(1)
    req = sink.requests.first
    req.method.should eq("GET")
    req.host.should eq("www.example.com")
    req.h2_stream_id.should eq(2)

    # the pushed response arrives on the promised (even) stream
    assembler.feed("in", headers_frame(2_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(2_u32, Frame::END_STREAM, "pushed body"))
    sink.responses.size.should eq(1)
    sink.responses.first.status.should eq(200)
    String.new(sink.responses.first.body.not_nil!).should eq("pushed body")

    # R3-F4. A promise is the ORIGIN inventing a request. Projected as an ordinary flow it was
    # indistinguishable in History / QL / the Sitemap from one the client made — rows the
    # origin authored, inside the evidence an operator came to read.
    String.new(req.head).should contain("X-Gori-Pushed: server push promised on stream 1")
    # R4: and as DATA on the row, not only as a line inside the head TEXT. History, QL, the
    # Sitemap, MCP `get_flow` and a HAR export all read the row, and none of them parses a
    # stored head looking for a marker.
    req.advisory.not_nil!.should contain("server push")
    req.advisory.not_nil!.should contain("PUSH_PROMISE on stream 1")
    # The response half must not drop it: `update_one` writes the column outright.
    sink.responses.first.advisory.not_nil!.should contain("server push")
  end

  # Complement: a request the client actually sent carries no push marker.
  it "does not mark an ordinary client request as pushed" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    String.new(sink.requests.first.head).should_not contain("X-Gori-Pushed")
    sink.requests.first.advisory.should be_nil
  end

  # `HeadRewrite` runs BEFORE the frame reaches `feed`, so an advisory can arrive for a stream
  # this assembler has never seen. It has to open the entry the way `feed_locked` does, or the
  # statement is dropped for exactly the messages it is about.
  it "records an advisory that arrives BEFORE the stream's first frame" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.note_advisory(1_u32, "a rule could not run here")
    assembler.note_advisory(1_u32, "a rule could not run here") # deduped, not doubled
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.first.advisory.should eq("a rule could not run here")
  end

  # The complement of "opens the entry": stream 0 is the CONNECTION, never a message, so an
  # advisory keyed to it must not mint a phantom stream (`feed` already treats 0 as
  # not-a-stream, and a Slot keyed 0 is the freeze D1 rule 1 forbids).
  it "ignores an advisory for stream 0" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.note_advisory(0_u32, "not about any message")
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.first.advisory.should be_nil
  end

  # R5-F4. gori relays an RFC 8441 extended CONNECT byte-for-byte (with settings
  # `network.strip_extended_connect` off it also relays the origin's SETTINGS verbatim, so a
  # client facing an 8441 origin is entitled to send one) — but it
  # decodes nothing on it: the WS transcript, the message gate, intercept and Match&Replace all
  # live on the h1 Upgrade path. The flow used to end as a bare "h2 connection closed", which
  # describes the symptom and not the fact.
  it "names RFC 8441 extended CONNECT on the flow instead of only the symptom" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "ws.test", 443)
    block = IO::Memory.new
    [{":method", "CONNECT"}, {":scheme", "https"}, {":authority", "ws.test"},
     {":path", "/chat"}, {":protocol", "websocket"}].each do |(n, v)|
      block.write_byte(0x00_u8)
      block.write_byte(n.bytesize.to_u8)
      block << n
      block.write_byte(v.bytesize.to_u8)
      block << v
    end
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, block.to_slice))
    assembler.finalize_all("h2 connection closed")

    err = sink.responses.first.error.not_nil!
    err.should contain("h2 connection closed")
    err.should contain("RFC 8441 extended CONNECT")
    err.should contain("websocket")
    err.should contain("HTTP/1.1 Upgrade path")
  end

  # Complement: an ordinary stream torn down the same way keeps the bare reason.
  it "leaves an ordinary aborted stream's reason alone" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    assembler.finalize_all("h2 connection closed")
    sink.responses.first.error.should eq("h2 connection closed")
  end

  # #409: a CONTINUATION frame with no preceding un-terminated HEADERS is a protocol violation
  # (RFC 9113 §6.10). A hostile peer sends a lone one to FABRICATE a flow on a never-opened
  # stream — after which the real HEADERS that arrive later would be dropped, spoofing gori's
  # view. It must be ignored, and must not open/track the stream.
  it "drops a lone CONTINUATION on a never-opened stream and still emits the real request" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    # A single CONTINUATION with END_HEADERS|END_STREAM, empty payload, on a stream that never
    # had HEADERS — the fabrication primitive.
    assembler.feed("out", Frame::Header.new(Frame::Type::Continuation.value,
      Frame::END_HEADERS | Frame::END_STREAM, 3_u32, Bytes.empty))
    sink.requests.should be_empty # nothing fabricated

    # The genuine request on the same stream id must still be assembled (not shadowed by a phantom).
    assembler.feed("out", headers_frame(3_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(1)
    sink.requests.first.method.should eq("GET")
    sink.requests.first.host.should eq("www.example.com")
  end

  # #409: a CONTINUATION after a header block already ended (END_HEADERS seen) must also drop,
  # not append to / re-emit the finished stream.
  it "drops a CONTINUATION that arrives after the header block already ended" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(5_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(1)
    # A trailing CONTINUATION with a bogus block — awaiting_continuation is already false.
    assembler.feed("out", Frame::Header.new(Frame::Type::Continuation.value,
      Frame::END_HEADERS, 5_u32, Bytes[0x88_u8, 0x88_u8]))
    sink.requests.size.should eq(1) # not re-emitted, not corrupted
  end

  # #412: only HEADERS opens a stream. A flood of frames that never open one (PRIORITY /
  # WINDOW_UPDATE / DATA / RST for an unknown id) must not consume MAX_LIVE_STREAMS slots and
  # blind capture for the rest of the connection.
  it "does not let non-opening frames exhaust the live-stream cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    # More WINDOW_UPDATE frames than the cap, each on a distinct unknown (even) stream id.
    (1_u32..1500_u32).each do |i|
      sid = i * 2
      assembler.feed("in", Frame::Header.new(Frame::Type::WindowUpdate.value, 0_u8, sid,
        Bytes[0_u8, 0_u8, 0_u8, 1_u8]))
    end
    # A genuine request on a fresh odd id must still be tracked and emitted.
    assembler.feed("out", headers_frame(9001_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.size.should eq(1)
    sink.requests.first.method.should eq("GET")
  end

  # The origin's answer to a request the client already cancelled (gRPC deadlines, fetch
  # aborts) arrives after the RST. It used to open an entry nothing ever emitted or deleted,
  # so a long-lived connection ran out of MAX_LIVE_STREAMS and stopped recording requests.
  it "does not let late responses on reset streams exhaust the live-stream cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    get = hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")
    rst = Bytes[0, 0, 0, 8] # CANCEL
    rounds = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS + 8
    rounds.times do |i|
      sid = (i * 2 + 1).to_u32
      assembler.feed("out", headers_frame(sid, Frame::END_HEADERS | Frame::END_STREAM, get))
      assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, sid, rst))
      assembler.feed("in", headers_frame(sid, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88_u8]))
      assembler.feed("in", data_frame(sid, Frame::END_STREAM, "late"))
    end
    sink.requests.size.should eq(rounds)
    late = (rounds * 2 + 1).to_u32
    assembler.feed("out", headers_frame(late, Frame::END_HEADERS | Frame::END_STREAM, get))
    sink.requests.size.should eq(rounds + 1) # still tracked
    assembler.feed("in", headers_frame(late, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88_u8]))
    sink.responses.last.status.should eq(200)
  end

  # A stream id is never reused (RFC 9113 §5.1.1), so a head arriving on a CLOSED id projects
  # nothing at the head. Two paths projected one anyway — a PUSH_PROMISE naming the closed id,
  # and an extended CONNECT head (projected at the head, `open_ws_capture`) — and the late-frame
  # branch then forgot the stream, so its row sat Pending until shutdown.
  it "projects no flow for a PUSH_PROMISE that names an already-closed stream" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    get = hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, get))
    assembler.feed("in", headers_frame(2_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 2_u32, Bytes[0, 0, 0, 8]))
    # A late head whose framing fails (pad past the payload) must leave no entry under the closed id.
    assembler.feed("in", headers_frame(2_u32, Frame::END_HEADERS | Frame::PADDED, Bytes[0xff_u8, 0x88_u8]))
    pp = IO::Memory.new
    pp.write(Bytes[0x00, 0x00, 0x00, 0x02]) # promises the stream just reset
    pp.write(get)
    assembler.feed("in", Frame::Header.new(Frame::Type::PushPromise.value, Frame::END_HEADERS, 1_u32, pp.to_slice))
    assembler.feed("in", data_frame(2_u32, Frame::END_STREAM, "late"))
    assembler.finalize_all("h2 connection closed")

    sink.requests.map(&.h2_stream_id).should eq([1_i64])
    sink.responses.size.should eq(sink.requests.size) # nothing left Pending
  end

  # Refused promises must not hold a live-stream slot: one each, never projected or deleted,
  # and MAX_LIVE_STREAMS of them blinded capture for the rest of the connection.
  it "does not let PUSH_PROMISEs naming closed streams exhaust the live-stream cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    get = hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")
    rounds = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS + 8
    rounds.times do |i|
      sid = (i * 2 + 2).to_u32
      assembler.feed("in", headers_frame(sid, Frame::END_HEADERS, Bytes[0x88_u8]))
      assembler.feed("in", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, sid, Bytes[0, 0, 0, 8]))
      pp = IO::Memory.new
      IO::ByteFormat::BigEndian.encode(sid, pp)
      pp.write(get)
      assembler.feed("in", Frame::Header.new(Frame::Type::PushPromise.value, Frame::END_HEADERS, 1_u32, pp.to_slice))
    end
    sink.requests.should be_empty
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, get))
    sink.requests.map(&.h2_stream_id).should eq([1_i64]) # still tracked
  end

  it "projects no flow for an extended CONNECT head on an already-closed stream" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88_u8]))
    assembler.feed("in", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 7]))
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, connect_block))
    sink.requests.should be_empty

    # A CONNECT on a fresh id is still projected at its head, as before.
    assembler.feed("out", headers_frame(3_u32, Frame::END_HEADERS, connect_block))
    sink.requests.map(&.h2_stream_id).should eq([3_i64])
    assembler.finalize_all("h2 connection closed")
    sink.responses.size.should eq(sink.requests.size)
  end

  # A header block gori projects nothing from still has to run through the sender's decoder: it
  # can insert into the dynamic table, and every later head on the connection reads that table.
  # Each of these sends one inserting block down a path that used to skip it, then a head that
  # references the entry (`0xbe`, the newest dynamic one) — which decoded wrong or raised.
  it "decodes a HEADERS block past the live-stream cap, so a later head reads the right table" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    cap = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS
    cap.times { |i| assembler.feed("out", headers_frame((i * 2 + 1).to_u32, Frame::END_HEADERS, STATIC_GET)) }
    over = (cap * 2 + 1).to_u32
    assembler.feed("out", headers_frame(over, Frame::END_HEADERS | Frame::END_STREAM, INSERT_SECRET))
    assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))
    assembler.feed("out", headers_frame(over + 2, Frame::END_HEADERS | Frame::END_STREAM, REF_SECRET))
    sink.requests.last.h2_stream_id.should eq(over + 2)
    sink.requests.last.target.should eq("/secret")
  end

  # A stub's synthetic frames can be fed between an untracked block's frames; that must not
  # abandon the block, or its table insert is lost as it never was for a tracked Side's block.
  it "keeps a split untracked block across a frame fed on another stream" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    cap = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS
    cap.times { |i| assembler.feed("out", headers_frame((i * 2 + 1).to_u32, Frame::END_HEADERS, STATIC_GET)) }
    over = (cap * 2 + 1).to_u32
    assembler.feed("out", headers_frame(over, Frame::END_STREAM, INSERT_SECRET))
    assembler.feed("out", data_frame(3_u32, 0_u8, "interleaved"))
    assembler.feed("out", Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, over, Bytes.empty))
    assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 1_u32, Bytes[0, 0, 0, 8]))
    assembler.feed("out", headers_frame(over + 2, Frame::END_HEADERS | Frame::END_STREAM, REF_SECRET))
    sink.requests.last.target.should eq("/secret")
  end

  it "decodes the block of every PUSH_PROMISE it refuses, so a later push reads the right table" do
    cases = {
      "already promised"      => {push_promise(1_u32, 2_u32, STATIC_GET), push_promise(1_u32, 2_u32, INSERT_SECRET)},
      "odd promised id"       => {push_promise(1_u32, 3_u32, INSERT_SECRET), nil},
      "promised id 0"         => {push_promise(1_u32, 0_u32, INSERT_SECRET), nil},
      "split by CONTINUATION" => {
        push_promise(1_u32, 2_u32, INSERT_SECRET[0, 4], 0_u8),
        Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, 1_u32, INSERT_SECRET[4..]),
      },
    }
    targets = cases.transform_values do |(first, second)|
      sink = RecSink.new
      assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
      assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, STATIC_GET))
      assembler.feed("in", first)
      assembler.feed("in", second) if second
      assembler.feed("in", push_promise(1_u32, 4_u32, REF_SECRET))
      sink.requests.find { |r| r.h2_stream_id == 4 }.try(&.target)
    end
    targets.should eq(cases.transform_values { "/secret" })
  end

  # A HEADERS whose framing or decode failed left its freshly opened, empty entry behind for
  # good, and MAX_LIVE_STREAMS of them blinded capture for the rest of the connection (#412).
  it "does not let failed header blocks exhaust the live-stream cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    rounds = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS + 8
    rounds.times do |i|
      sid = (i * 2 + 1).to_u32
      if i.even? # pad length past the payload
        assembler.feed("out", headers_frame(sid, Frame::END_HEADERS | Frame::PADDED, Bytes[0xff_u8, 0x82_u8]))
      else # a dynamic index into an empty table
        assembler.feed("out", headers_frame(sid, Frame::END_HEADERS, Bytes[0xbe_u8]))
      end
    end
    fresh = (rounds * 2 + 1).to_u32
    assembler.feed("out", headers_frame(fresh, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    sink.requests.map(&.h2_stream_id).should eq([fresh.to_i64])
  end

  # A late head with no END_HEADERS waited in an entry for a CONTINUATION that never came.
  it "does not let late heads awaiting CONTINUATION exhaust the live-stream cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    rounds = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS + 8
    rounds.times do |i|
      sid = (i * 2 + 1).to_u32
      assembler.feed("out", headers_frame(sid, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
      assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, sid, Bytes[0, 0, 0, 8]))
      assembler.feed("in", headers_frame(sid, 0_u8, Bytes[0x88_u8]))
    end
    fresh = (rounds * 2 + 1).to_u32
    assembler.feed("out", headers_frame(fresh, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    sink.requests.size.should eq(rounds + 1)
    sink.requests.last.h2_stream_id.should eq(fresh)
  end

  # The response pump can feed before the request block does (`remember_request_authority`),
  # so a failed RESPONSE head must not write off the stream its request is about to open.
  it "keeps the request when a response head that arrived first fails to decode" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0xbe_u8]))
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    sink.requests.map(&.h2_stream_id).should eq([1_i64])
  end

  # A split PUSH_PROMISE's CONTINUATION rides the ASSOCIATED stream, which is a tracked request:
  # its failure belongs to the promise and must not touch that stream's entry.
  it "leaves the associated stream alone when a split PUSH_PROMISE fails to decode" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.remember_request_authority(1_u32, "example.com")
    assembler.feed("in", push_promise(1_u32, 2_u32, INSERT_SECRET[0, 4], 0_u8))
    assembler.feed("in", Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, 1_u32, Bytes[0x2f_u8]))
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    sink.requests.map(&.h2_stream_id).should eq([1_i64])
  end

  # A split promise whose CONTINUATION never came must not swallow a later block on that id.
  it "routes a CONTINUATION to the head it continues, not to an abandoned push block" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    assembler.feed("in", push_promise(1_u32, 2_u32, STATIC_GET, 0_u8))
    assembler.feed("in", headers_frame(1_u32, Frame::END_STREAM, Bytes.empty))
    assembler.feed("in", Frame::Header.new(Frame::Type::Continuation.value, Frame::END_HEADERS, 1_u32, Bytes[0x88_u8]))
    sink.responses.map(&.status).should eq([200])
  end

  # A promise refused at the cap left its id open, so the pushed response opened an entry
  # nothing ever emitted once a slot freed — and took that slot for good.
  it "does not let the response to a push refused at the cap take a live-stream slot" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    cap = Gori::Proxy::H2::Assembler::MAX_LIVE_STREAMS
    cap.times { |i| assembler.feed("out", headers_frame((i * 2 + 1).to_u32, Frame::END_HEADERS, STATIC_GET)) }
    assembler.feed("in", push_promise(1_u32, 2_u32, STATIC_GET))
    assembler.feed("out", Frame::Header.new(Frame::Type::RstStream.value, 0_u8, 3_u32, Bytes[0, 0, 0, 8]))
    assembler.feed("in", headers_frame(2_u32, Frame::END_HEADERS | Frame::END_STREAM, Bytes[0x88_u8]))
    fresh = (cap * 2 + 1).to_u32
    assembler.feed("out", headers_frame(fresh, Frame::END_HEADERS | Frame::END_STREAM, STATIC_GET))
    sink.requests.last.h2_stream_id.should eq(fresh)
  end

  # --- RFC 8441 extended CONNECT (a WebSocket over h2) ----------------------------------
  #
  # The relay works end to end, and that is exactly the problem these cover: the flow it
  # leaves behind said nothing. `extended_connect_note` hung off `finalize_stream`, which is
  # reached only when a stream ABORTS — so the normal teardown (a WebSocket Close handshake
  # and END_STREAM, what every conforming client does) completed through `emit_ready` with
  # `error` NULL and `advisory` NULL, and `synth_request`'s pseudo filter dropped `:protocol`
  # from the stored head. Nothing on disk — History, the QL, `run show`, HAR, MCP `get_flow` —
  # could identify the flow as a WebSocket that ran with no transcript, no message intercept
  # and no Match&Replace.
  it "advises on a CLEANLY closed extended CONNECT stream, not only on an aborted one" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, connect_block))
    # The origin accepts, relays frames, and both halves END_STREAM: state Complete.
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    sink.tunnel_completions.should be_empty
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "\x81\x03one"))
    sink.tunnel_completions.should be_empty # wait for the client's CLOSE / END_STREAM too
    assembler.feed("out", data_frame(1_u32, Frame::END_STREAM, "\x88\x02\x03\xe8"))

    sink.requests.size.should eq(1)
    # TWO response writes, and deliberately: since #733 the socket's HTTP half is projected the
    # moment the origin's 200 arrives (the way the h1 path records its 101 before the tunnel
    # starts), so the flow does not sit Pending for the socket's whole life while its transcript
    # fills in underneath it. The row is written again at teardown with the final state and the
    # full duration — `update_response` is last-write-wins.
    sink.responses.size.should eq(2)
    resp = sink.responses.last
    resp.state.should eq(Gori::Store::FlowState::Complete)
    resp.error.should be_nil # the stream really did complete — this is not a failure
    # `advisory_of` joins the accumulated set onto BOTH halves, so it survives to the request
    # row and the response row alike (`update_one` writes the column outright).
    sink.requests.first.advisory.not_nil!.should contain("RFC 8441 extended CONNECT")
    sink.requests.first.advisory.not_nil!.should contain(":protocol \"websocket\"")
    # The sentence's second half, which is the one #733 changed: the transcript IS there now,
    # and what is still missing is the per-message hold and Match&Replace. See
    # `spec/proxy/h2/ws_capture_spec.cr` for the transcript itself.
    resp.advisory.not_nil!.should contain("gori read its frames")
    resp.advisory.not_nil!.should contain("Match&Replace are NOT available")
    sink.tunnel_completions.should eq([1_i64])
    # ... and the head names the stream shape, which the pseudo filter dropped entirely.
    String.new(sink.requests.first.head).should contain("X-Gori-Protocol: websocket")
  end

  # The same stream ABORTED: the reason on `flows.error` still explains itself (that path is
  # what an operator reads first), and the advisory is there too rather than instead.
  it "keeps the aborted extended CONNECT reason AND writes the advisory" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, connect_block))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.finalize_all("h2 connection closed")

    # `.last`, not `.first`: the 200 that opened the socket is projected when it arrives (see
    # the spec above), so the ABORT is the second write to the same row.
    resp = sink.responses.last
    resp.state.should eq(Gori::Store::FlowState::Aborted)
    resp.error.not_nil!.should contain("h2 connection closed")
    resp.error.not_nil!.should contain("RFC 8441 extended CONNECT")
    resp.advisory.not_nil!.should contain("RFC 8441 extended CONNECT")
    sink.tunnel_completions.should eq([1_i64])
  end

  it "notifies capture completion for accepted WebSockets past the transcript cap" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "ws.example.com", 443)
    max = Gori::Proxy::H2::WsCapture::MAX_STREAMS
    ids = (0..max).map { |i| (i * 2 + 1).to_u32 }

    ids.each do |id|
      assembler.feed("out", headers_frame(id, Frame::END_HEADERS, connect_block))
      assembler.feed("in", headers_frame(id, Frame::END_HEADERS,
        Gori::Proxy::H2::HPACK::Encoder.new.encode([{":status", "200"}])))
    end
    sink.tunnel_completions.should be_empty # all sockets remain open

    assembler.finalize_all("h2 connection closed")

    sink.requests.size.should eq(max + 1)
    sink.tunnel_completions.should eq(Array(Int64).new(max + 1) { |i| (i + 1).to_i64 })
    sink.requests.last.advisory.not_nil!.should contain("no message transcript")
  end

  # A REFUSED extended CONNECT, which is the common answer: a WAF, a gateway or an origin with
  # no RFC 8441 support turns the upgrade down with 426/400/403. `answer_ws_capture` takes the
  # WebSocket codec back off the stream for that (`close_ws`), and the guard in `emit_ready`
  # used to read `stream.ws` — nil by then — so the stream was DELETED with the client's
  # request half still open. The client's next frame on that id allocated a fresh `Stream` and
  # produced a second, invented `GET /` row against the target host.
  it "does not invent a second flow when the origin refuses an extended CONNECT" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "ws.example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, connect_block))
    refusal = Gori::Proxy::H2::HPACK::Encoder.new.encode([{":status", "400"}])
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, refusal))
    # The refusal is a complete HTTP response before the client half-closes.
    sink.responses.map(&.status).should eq([400])
    # The client has not half-closed yet — it sends one more block on the same stream, exactly
    # as it may (RFC 9113 §5.1: the request half is open until END_STREAM).
    assembler.feed("out", data_frame(1_u32, 0_u8, "still finishing"))
    late = Gori::Proxy::H2::HPACK::Encoder.new.encode([{"x-late", "1"}])
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM, late))
    assembler.finalize_all("h2 connection closed")

    sink.requests.size.should eq(1)
    sink.requests.first.method.should eq("CONNECT")
    sink.requests.first.target.should eq("/chat")
    sink.responses.map(&.status).should eq([400])
    sink.responses.first.flow_id.should eq(1_i64)
  end

  # The 2xx control for the spec above: an ACCEPTED extended CONNECT was always one flow, and
  # must stay one. A count-only assertion cannot tell "the refusal path is fixed" from "the
  # projection stopped happening", so both dispositions are pinned side by side.
  it "still projects exactly one flow when the origin ACCEPTS the extended CONNECT" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "ws.example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, connect_block))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "\x81\x03one"))
    assembler.feed("out", data_frame(1_u32, Frame::END_STREAM, "\x88\x02\x03\xe8"))

    sink.requests.size.should eq(1)
    sink.requests.first.method.should eq("CONNECT")
  end

  # The complement that decides whether either of the above means anything: an ordinary
  # CONNECT tunnel — no `:protocol` pseudo — must get NO advisory and NO head marker, or the
  # signal is on every CONNECT and says nothing.
  it "leaves an ordinary CONNECT tunnel unannotated" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS, plain_connect_block))
    assembler.feed("in", headers_frame(1_u32, Frame::END_HEADERS, Bytes[0x88_u8]))
    assembler.feed("in", data_frame(1_u32, Frame::END_STREAM, "bytes"))
    assembler.feed("out", data_frame(1_u32, Frame::END_STREAM, "bytes"))

    sink.requests.first.advisory.should be_nil
    sink.responses.first.advisory.should be_nil
    String.new(sink.requests.first.head).should_not contain("X-Gori-Protocol")
  end

  # ... and neither does an ordinary GET, which is what every other flow on the connection is.
  it "leaves an ordinary request unannotated" do
    sink = RecSink.new
    assembler = Gori::Proxy::H2::Assembler.new(sink, "example.com", 443)
    assembler.feed("out", headers_frame(1_u32, Frame::END_HEADERS | Frame::END_STREAM,
      hexb("828684418cf1e3c2e5f23a6ba0ab90f4ff")))
    sink.requests.first.advisory.should be_nil
    String.new(sink.requests.first.head).should_not contain("X-Gori-Protocol")
  end
end

describe "Gori::Proxy::H2::Assembler with a StoreSink" do
  # Each stream's insert and update used to wait for its commit on the frame pump, so one
  # connection's streams were captured one commit at a time.
  it "queues each stream's capture without waiting for the commit, and stores every flow complete" do
    with_store do |store|
      assembler = Gori::Proxy::H2::Assembler.new(Gori::Proxy::StoreSink.new(store), "example.com", 443)
      req_enc = Gori::Proxy::H2::HPACK::Encoder.new
      resp_enc = Gori::Proxy::H2::HPACK::Encoder.new
      ids = (0...32).map { |i| (i * 2 + 1).to_u32 }
      ids.each do |sid|
        block = req_enc.encode([{":method", "GET"}, {":scheme", "https"}, {":path", "/s#{sid}"},
                                {":authority", "example.com"}])
        assembler.feed("out", headers_frame(sid, Frame::END_HEADERS | Frame::END_STREAM, block))
      end
      # Nothing yielded to the writer yet: a pump that waited would have committed every row.
      store.count.should eq(0)

      ids.reverse_each do |sid|
        block = resp_enc.encode([{":status", "200"}, {"content-type", "text/plain"}])
        assembler.feed("in", headers_frame(sid, Frame::END_HEADERS, block))
        assembler.feed("in", data_frame(sid, Frame::END_STREAM, "body #{sid}"))
      end
      store.flush

      rows = store.recent_flows(100)
      rows.size.should eq(32)
      rows.each do |row|
        row.state.should eq(Gori::Store::FlowState::Complete)
        row.status.should eq(200)
        detail = store.get_flow(row.id).not_nil!
        String.new(detail.response_body.not_nil!).should eq("body #{row.target.lchop("/s")}")
      end
    end
  end
end
