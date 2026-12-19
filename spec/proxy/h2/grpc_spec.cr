require "../../spec_helper"
require "compress/gzip"

private alias Grpc = Gori::Proxy::H2::Grpc

# Build a gRPC-framed body (1-byte flag + 4-byte big-endian length + payload)*.
private def framed(*msgs : String) : Bytes
  io = IO::Memory.new
  msgs.each do |m|
    io.write_byte(0_u8)
    len = m.bytesize
    io.write_byte(((len >> 24) & 0xff).to_u8)
    io.write_byte(((len >> 16) & 0xff).to_u8)
    io.write_byte(((len >> 8) & 0xff).to_u8)
    io.write_byte((len & 0xff).to_u8)
    io << m
  end
  io.to_slice
end

# Build a single grpc-web TRAILER frame (flag 0x80 + 4-byte length + ASCII payload).
private def trailer_frame(payload : String) : Bytes
  io = IO::Memory.new
  io.write_byte(0x80_u8)
  len = payload.bytesize
  io.write_byte(((len >> 24) & 0xff).to_u8)
  io.write_byte(((len >> 16) & 0xff).to_u8)
  io.write_byte(((len >> 8) & 0xff).to_u8)
  io.write_byte((len & 0xff).to_u8)
  io << payload
  io.to_slice
end

describe Gori::Proxy::H2::Grpc do
  it "detects application/grpc content types" do
    Grpc.grpc?("application/grpc").should be_true
    Grpc.grpc?("application/grpc+proto").should be_true
    Grpc.grpc?("application/json").should be_false
    Grpc.grpc?(nil).should be_false
  end

  it "frames length-prefixed messages" do
    msgs = Grpc.messages(framed("hello", "world!"))
    msgs.size.should eq(2)
    String.new(msgs[0].data).should eq("hello")
    String.new(msgs[1].data).should eq("world!")
    msgs[0].compressed.should be_false
  end

  it "ignores a trailing partial frame (still streaming)" do
    io = IO::Memory.new
    io.write(framed("done"))
    io.write(Bytes[0x00, 0x00, 0x00, 0x00, 0x05, 0x61]) # declares 5, gives 1
    Grpc.messages(io.to_slice).map { |m| String.new(m.data) }.should eq(["done"])
  end

  it "marks compressed messages" do
    m = Grpc.messages(Bytes[0x01, 0x00, 0x00, 0x00, 0x02, 0xab, 0xcd]).first
    m.compressed.should be_true
    m.trailer.should be_false # flag 0x01 → compressed, not a trailer
    m.data.should eq(Bytes[0xab, 0xcd])
  end

  it "flags a grpc-web trailer frame (top bit 0x80) and does not treat it as compressed" do
    m = Grpc.messages(trailer_frame("grpc-status: 0\r\ngrpc-message: OK\r\n")).first
    m.trailer.should be_true
    m.compressed.should be_false
  end

  it "reads the compressed bit independently of the trailer bit (flag 0x81)" do
    m = Grpc.messages(Bytes[0x81_u8, 0x00, 0x00, 0x00, 0x02, 0xab, 0xcd]).first
    m.compressed.should be_true
    m.trailer.should be_true
  end

  it "parses grpc-status / grpc-message from a trailer payload" do
    h = Grpc.trailer_headers("grpc-status: 5\r\ngrpc-message: not found\r\n".to_slice)
    h["grpc-status"].should eq("5")
    h["grpc-message"].should eq("not found")
  end

  # The doc has always promised "CR, LF, or CRLF terminated"; `each_line` split on LF alone,
  # so a bare-CR producer folded the whole frame into ONE header whose value carried every
  # line after the first — `grpc-status` then read as `0\rgrpc-message: …`.
  it "parses a trailer payload terminated with bare CRs" do
    h = Grpc.trailer_headers("grpc-status: 5\rgrpc-message: not found\r".to_slice)
    h["grpc-status"].should eq("5")
    h["grpc-message"].should eq("not found")
  end

  it "parses a trailer payload with an invalid UTF-8 byte instead of raising" do
    payload = Bytes[0x67, 0x72, 0x70, 0x63, 0x2d, 0x6d, 0x65, 0x73, 0x73, 0x61, 0x67,
      0x65, 0x3a, 0x20, 0xff, 0x0d, 0x0a] # "grpc-message: \xFF\r\n"
    h = Grpc.trailer_headers(payload)
    h["grpc-message"]?.should_not be_nil
  end

  it "names known status codes and falls back for unknown ones" do
    Grpc.status_name(0).should eq("OK")
    Grpc.status_name(7).should eq("PERMISSION_DENIED")
    Grpc.status_name(16).should eq("UNAUTHENTICATED")
    Grpc.status_name(99).should eq("CODE99")
  end

  describe ".frame" do
    it "prefixes a payload with the flag + big-endian length (inverse of .messages)" do
      f = Grpc.frame(false, Bytes[0xDE, 0xAD, 0xBE, 0xEF])
      f.should eq(Bytes[0x00, 0x00, 0x00, 0x00, 0x04, 0xDE, 0xAD, 0xBE, 0xEF])
      msgs = Grpc.messages(f)
      msgs.size.should eq(1)
      msgs[0].compressed.should be_false
      msgs[0].data.should eq(Bytes[0xDE, 0xAD, 0xBE, 0xEF])
    end

    it "preserves the compressed flag" do
      Grpc.frame(true, Bytes[0x01])[0].should eq(1_u8)
    end

    it "recomputes the length prefix for an edited (grown) payload" do
      # a hex edit that changes the byte count must re-length or the origin rejects it
      grown = Grpc.frame(false, "hello world".to_slice)
      Grpc.messages(grown).first.data.should eq("hello world".to_slice)
      grown[1, 4].should eq(Bytes[0x00, 0x00, 0x00, 0x0B]) # 11
    end

    it "frames an empty payload as a 5-byte header with zero length" do
      Grpc.frame(false, Bytes.empty).should eq(Bytes[0x00, 0x00, 0x00, 0x00, 0x00])
    end

    it "sets the trailer bit (0x80) and round-trips via messages" do
      f = Grpc.frame(false, "grpc-status: 0\r\n".to_slice, trailer: true)
      f[0].should eq(0x80_u8)
      Grpc.messages(f).first.trailer.should be_true
    end
  end

  # PR 7 — the OPT-IN inverse of the `grpc_stale` report. Everything here is about what
  # `reframe` REFUSES to do: the default across gori stays "a stale prefix is the operator's
  # bytes", so the repair has to be unambiguous or not happen at all.
  describe ".reframe" do
    it "recomputes the prefix for a unary message whose payload GREW" do
      # prefix says 5, payload is 8 — the exact shape a fuzz payload leaves behind.
      stale = Bytes[0, 0, 0, 0, 5, 65, 65, 65, 65, 65, 65, 65, 65]
      fixed = Grpc.reframe(stale).not_nil!
      fixed.size.should eq(stale.size) # size-preserving: only the four length octets move
      fixed[1, 4].should eq(Bytes[0, 0, 0, 8])
      msgs, residual = Grpc.scan(fixed)
      residual.should eq(0)
      msgs[0].data.should eq("AAAAAAAA".to_slice)
    end

    it "recomputes the prefix for a unary message whose payload SHRANK" do
      # An over-claiming prefix frames NOTHING at all, so `scan` returns zero messages —
      # the other half of the unary case, and the one a smaller payload produces.
      stale = Bytes[0, 0, 0, 0, 5, 120]
      Grpc.scan(stale)[0].size.should eq(0)
      fixed = Grpc.reframe(stale).not_nil!
      fixed.should eq(Bytes[0, 0, 0, 0, 1, 120])
    end

    it "keeps the flag byte verbatim, compressed and TRAILER bits included" do
      Grpc.reframe(Bytes[0x01, 0, 0, 0, 5, 9, 9]).not_nil![0].should eq(0x01_u8)
      Grpc.reframe(Bytes[0x80, 0, 0, 0, 5, 9, 9]).not_nil![0].should eq(0x80_u8)
    end

    it "leaves a body that already frames cleanly alone" do
      Grpc.reframe(framed("hello")).should be_nil
      # …including a CLIENT-STREAMING body, where every prefix present is the honest one and
      # collapsing them into a single frame would send a different message.
      Grpc.reframe(framed("hello", "world")).should be_nil
    end

    it "refuses a broken STREAMING body, where 'which message grew?' has no answer" do
      # Two complete messages, then a third prefix that over-claims. `scan` consumed 2, so
      # the unary rewrite would swallow both honest frames into one.
      body = framed("hello", "world")
      broken = Bytes.new(body.size + 6)
      body.copy_to(broken)
      Bytes[0, 0, 0, 0, 99, 65].copy_to(broken[body.size, 6])
      Grpc.scan(broken)[1].should be > 0
      Grpc.reframe(broken).should be_nil
    end

    it "refuses a body too short to hold a prefix" do
      Grpc.reframe(Bytes[0, 0, 0, 0]).should be_nil
      Grpc.reframe(Bytes.empty).should be_nil
    end
  end

  describe ".reframe_body" do
    it "reframes only for a declared gRPC content-type" do
      stale = Bytes[0, 0, 0, 0, 5, 65, 65, 65, 65, 65, 65, 65, 65]
      Grpc.reframe_body("application/grpc", stale).not_nil![1, 4].should eq(Bytes[0, 0, 0, 8])
      Grpc.reframe_body("application/grpc-web+proto", stale).not_nil![1, 4].should eq(Bytes[0, 0, 0, 8])
      Grpc.reframe_body("application/json", stale).should be_nil
      Grpc.reframe_body(nil, stale).should be_nil
    end

    it "leaves grpc-web-TEXT alone — its frames are base64, so no rewrite is size-preserving" do
      Grpc.reframe_body("application/grpc-web-text",
        Base64.strict_encode(Bytes[0, 0, 0, 0, 5, 65, 65, 65, 65, 65, 65, 65, 65]).to_slice).should be_nil
    end
  end

  # `application/grpc-web-text` is grpc-web for clients that cannot carry binary: the FRAMING
  # is identical, but the whole framed stream is base64 on the wire. Scanning the raw bytes
  # therefore reads a length prefix built out of base64 characters and reports nothing —
  # which every surface renders as "no complete gRPC messages", i.e. exactly what a body that
  # is not gRPC at all looks like.
  describe "grpc-web-text (base64 framing)" do
    it "recognises the type, and only that type" do
      Grpc.web_text?("application/grpc-web-text").should be_true
      Grpc.web_text?("application/grpc-web-text+proto; charset=utf-8").should be_true
      Grpc.web_text?("application/grpc-web+proto").should be_false
      Grpc.web_text?("application/grpc").should be_false
      Grpc.web_text?(nil).should be_false
    end

    it "deframes a base64 body that raw scanning cannot see" do
      wire = Base64.strict_encode(framed("hello")).to_slice
      Grpc.scan(wire)[0].should be_empty # the bug: base64 text is not framing
      msgs, residual = Grpc.scan_body("application/grpc-web-text", wire)
      residual.should eq(0)
      String.new(msgs.first.data).should eq("hello")
    end

    it "deframes a JSON grpc-web-text response and keeps its status" do
      body = framed(%({"id":1})) + trailer_frame("grpc-status: 5\r\n")
      wire = Base64.strict_encode(body).to_slice
      msgs, residual = Grpc.scan_body("application/grpc-web-text+json", wire)
      residual.should eq(0)
      msgs.size.should eq(2)
      msgs.first.json.should be_true
      msgs.last.json.should be_false
      String.new(msgs.first.data).should eq(%({"id":1}))
      Grpc.trailer_status("application/grpc-web-text+json", msgs).should eq({5, nil})
    end

    # Each HTTP chunk (and the trailer frame) is base64-encoded INDEPENDENTLY, so the wire
    # body is a concatenation of separately-padded base64 documents. One `Base64.decode` over
    # the join yields garbage from the first interior pad onward.
    it "decodes padding-delimited chunks that a single decode would corrupt" do
      wire = (Base64.strict_encode(framed("hello")) +
              Base64.strict_encode(trailer_frame("grpc-status: 0\r\n"))).to_slice
      msgs, residual = Grpc.scan_body("application/grpc-web-text", wire)
      residual.should eq(0)
      msgs.size.should eq(2)
      String.new(msgs[0].data).should eq("hello")
      msgs[1].trailer.should be_true
      Grpc.trailer_headers(msgs[1].data)["grpc-status"].should eq("0")
    end

    # P7: a body that will not decode is still shown as it arrived, and the residual then
    # says the framing failed — never an empty view.
    it "falls back to the raw bytes when a -text body does not decode" do
      Grpc.framed_bytes("application/grpc-web-text", "!!!not base64!!!".to_slice)
        .should eq("!!!not base64!!!".to_slice)
    end

    it "leaves a binary body untouched" do
      body = framed("hello")
      Grpc.framed_bytes("application/grpc+proto", body).should eq(body)
      Grpc.scan_body("application/grpc+proto", body)[0].size.should eq(1)
    end
  end

  it "marks gRPC JSON messages as JSON for both native and web calls" do
    ["application/grpc+json", "application/grpc-web+json"].each do |content_type|
      msgs, residual = Grpc.scan_body(content_type, framed(%({"id":1})))
      residual.should eq(0)
      msgs.first.json.should be_true
    end
    Grpc.scan_body("application/grpc+proto", framed(%({"id":1})))[0].first.json.should be_false
  end

  # grpc-web has no HTTP trailers: the call's outcome is a FRAME inside the body, and every
  # surface that only read the response head reported nothing for it — while the HTTP status
  # is 200 for a denial as much as for a grant.
  describe ".trailer_status" do
    it "reads a compressed trailer under grpc-encoding on binary and text responses" do
      trailer = "grpc-status: 5\r\ngrpc-message: missing".to_slice
      ["gzip", "deflate"].each do |encoding|
        frame = Grpc.frame(true, Grpc.compress(encoding, trailer).not_nil!, trailer: true)
        body = framed("hello") + frame
        ["application/grpc-web+proto", "application/grpc-web-text+json"].each do |type|
          head = "HTTP/2 200\r\nContent-Type: #{type}\r\ngrpc-encoding: #{encoding}\r\n\r\n".to_slice
          wire = Grpc.web_text?(type) ? Base64.strict_encode(body).to_slice : body
          Grpc.wire_trailer_status(head, wire).should eq({5, "missing"})
        end
      end
    end

    it "does not read an undecodable compressed trailer as plain text or report an earlier OK" do
      body = trailer_frame("grpc-status: 0") + Grpc.frame(true, "grpc-status: 5".to_slice, trailer: true)
      Grpc.trailer_status("application/grpc-web", body, "gzip").should eq({nil, nil})
      Grpc.trailer_status("application/grpc-web", body).should eq({nil, nil})
    end

    it "reads grpc-status / grpc-message out of a binary grpc-web body" do
      body = framed("hi") + trailer_frame("grpc-status: 7\r\ngrpc-message: denied\r\n")
      Grpc.trailer_status("application/grpc-web+proto", body).should eq({7, "denied"})
    end

    it "reads it through grpc-web-text's base64" do
      wire = (Base64.strict_encode(framed("hi")) +
              Base64.strict_encode(trailer_frame("grpc-status: 5\r\n"))).to_slice
      Grpc.trailer_status("application/grpc-web-text", wire).should eq({5, nil})
    end

    it "takes the LAST trailer frame, so a promoted 0 cannot hide the code the call ended on" do
      body = trailer_frame("grpc-status: 0\r\n") + trailer_frame("grpc-status: 7\r\n")
      Grpc.trailer_status("application/grpc-web+proto", body).should eq({7, nil})
    end

    it "answers nil for a body with no trailer frame, and for one that is not gRPC" do
      Grpc.trailer_status("application/grpc-web+proto", framed("hi")).should eq({nil, nil})
      Grpc.trailer_status("application/octet-stream",
        framed("hi") + trailer_frame("grpc-status: 7\r\n")).should eq({nil, nil})
      Grpc.trailer_status("application/grpc-web+proto", nil).should eq({nil, nil})
    end

    # The 0x80 trailer frame is grpc-web's alone. In a native gRPC body it is a malformed
    # frame, and reading it as the outcome let one hostile frame report `0 OK` beside the
    # HTTP/2 trailer's 7.
    it "does not read a trailer frame out of a NATIVE gRPC body" do
      body = framed("hi") + trailer_frame("grpc-status: 0\r\n")
      Grpc.trailer_status("application/grpc", body).should eq({nil, nil})
      Grpc.trailer_status("application/grpc", Grpc.scan(body)[0]).should eq({nil, nil})
      Grpc.trailer_status("application/grpc-web", Grpc.scan(body)[0]).should eq({0, nil})
    end

    # A frame carrying only a message is not an outcome — the pair travels together.
    it "ignores a trailer frame with no grpc-status" do
      Grpc.trailer_status("application/grpc-web+proto",
        trailer_frame("grpc-message: something\r\n")).should eq({nil, nil})
    end
  end

  # The frames sit INSIDE any HTTP content-coding. Scanning the gzipped octets reported a
  # well-framed call as bytes that are not gRPC frames, and lost grpc-web's trailer frame.
  describe ".scan_wire" do
    it "undoes the Content-Encoding before deframing" do
      io = IO::Memory.new
      Compress::Gzip::Writer.open(io) do |gz|
        gz.write(framed("hi") + trailer_frame("grpc-status: 7\r\n"))
      end
      head = ("HTTP/1.1 200 OK\r\nContent-Type: application/grpc-web+proto\r\n" \
              "Content-Encoding: gzip\r\n\r\n").to_slice
      msgs, residual = Grpc.scan_wire(head, io.to_slice)
      residual.should eq(0)
      msgs.size.should eq(2)
      String.new(msgs[0].data).should eq("hi")
      Grpc.wire_trailer_status(head, io.to_slice).should eq({7, nil})
    end
  end

  # `grpc-status` is `1*DIGIT`. `to_i?` also took `+0`, so a malformed status was named —
  # and painted — as OK instead of being shown as itself.
  it "parses a grpc-status value as digits only" do
    Grpc.parse_status(" 7 ").should eq(7)
    Grpc.parse_status("+0").should be_nil
    Grpc.parse_status("-1").should be_nil
    Grpc.parse_status("").should be_nil
    Grpc.status_label("+7").should eq("+7")
    Grpc.status_label("7").should eq("7 PERMISSION_DENIED")
  end

  # `grpc?` is what the Repeater, the PROTO column, the QL filter and every headless
  # projection ask. Parameters and spacing must not change the answer.
  it "reads the media type through its parameters" do
    Grpc.grpc?("application/grpc-web+proto").should be_true
    Grpc.grpc?("APPLICATION/GRPC; charset=utf-8").should be_true
    Grpc.grpc?("  application/grpc  ").should be_true
    Grpc.grpc?("application/grpc-web-text").should be_true
    Grpc.grpc?("text/plain").should be_false
  end
end

# #1629: a compressed message is inflated for display, editing and fuzzing — a derived
# projection, capped so a bomb is refused rather than allocated.
describe "Grpc.inflate / compress" do
  data = "hello, inflated world".to_slice

  it "round-trips gzip and deflate" do
    %w[gzip deflate].each do |enc|
      packed = Grpc.compress(enc, data).not_nil!
      packed.should_not eq(data)
      Grpc.inflate(enc, packed).should eq(data)
    end
  end

  it "reads a raw (unwrapped) deflate stream under `deflate`" do
    io = IO::Memory.new
    Compress::Deflate::Writer.open(io, &.write(data))
    Grpc.inflate("deflate", io.to_slice).should eq(data)
  end

  it "gives identity bytes back and refuses a codec it cannot write" do
    Grpc.inflate("identity", data).should eq(data)
    Grpc.compress("snappy", data).should be_nil
  end

  it "names an unknown or missing encoding instead of raising" do
    gz = Grpc.compress("gzip", data).not_nil!
    Grpc.inflate("snappy", gz).as(String).should contain("snappy")
    Grpc.inflate(nil, gz).as(String).should contain("no grpc-encoding")
  end

  it "refuses a corrupt or truncated stream" do
    gz = Grpc.compress("gzip", data).not_nil!
    Grpc.inflate("gzip", gz[0, gz.size - 4]).should be_a(String)
    Grpc.inflate("gzip", "not gzip".to_slice).should be_a(String)
  end

  it "refuses a bomb at the cap instead of inflating it in full" do
    bomb = Grpc.compress("gzip", Bytes.new(1_000_000)).not_nil!
    bomb.size.should be < 2_000
    Grpc.inflate("gzip", bomb, max_out: 1024).as(String).should contain("cap")
    Grpc.inflate("gzip", Grpc.compress("gzip", Bytes.new(1024)).not_nil!, max_out: 1024).should be_a(Bytes)
  end

  it "charges compressed messages and trailers to the same display budget" do
    gz = Grpc.compress("gzip", data).not_nil!
    plains = Grpc.payloads([Grpc::Message.new(true, gz), Grpc::Message.new(false, data),
                            Grpc::Message.new(true, gz, trailer: true)], "gzip")
    plains.should eq([data, data, data])
    msgs = [Grpc::Message.new(true, gz), Grpc::Message.new(true, gz, trailer: true)]
    Grpc.payloads(msgs, "gzip", budget: data.size).last.as(String).should contain("budget")
  end

  # One cap per BODY, not per frame: many small bombs must not add up to hundreds of MiB.
  it "keeps a body of many bomb frames within one inflate budget" do
    bomb = Grpc.compress("gzip", Bytes.new(1024)).not_nil!
    msgs = Array.new(10) { Grpc::Message.new(true, bomb) }
    plains = Grpc.payloads(msgs, "gzip", budget: 3000)
    inflated = plains.select(Bytes)
    inflated.size.should eq(2)
    inflated.sum(&.size).should be <= 3000
    plains[2..].each { |p| p.as(String).should contain("budget") }
  end

  it "reads grpc-encoding off a head, case-insensitively" do
    Grpc.encoding("POST / HTTP/2\r\nGRPC-Encoding: GZip \r\n\r\n".to_slice).should eq("gzip")
    Grpc.encoding("POST / HTTP/2\r\nhost: x\r\n\r\n".to_slice).should be_nil
    Grpc.encoding(nil).should be_nil
  end
end
