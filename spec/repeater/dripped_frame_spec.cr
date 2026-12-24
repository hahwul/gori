require "../spec_helper"
require "socket"

# A peer that sends one HTTP/2 frame a byte at a time. Every byte lands inside the socket's
# per-read timeout and starts it again, so only an absolute deadline ends the wait: the caller's
# `timeout` used to hold between frames and not inside one.

private alias Frame = Gori::Proxy::H2::Frame
private alias HPACK = Gori::Proxy::H2::HPACK
private alias H2Engine = Gori::Repeater::H2Engine

private GAP     = 50.milliseconds
private TIMEOUT = 400.milliseconds
# The drip goes on for 6 s: a wait that only the end of it stops is far past this.
private BYTES = 120
private LIMIT = 3.seconds

private def frame(type : Frame::Type, flags : UInt8, stream : UInt32, payload : Bytes = Bytes.empty) : Bytes
  Frame::Header.new(type.value, flags, stream, payload).to_bytes
end

private def settings(payload : Bytes = Bytes.empty) : Bytes
  frame(Frame::Type::Settings, 0_u8, 0_u32, payload)
end

private def head(stream : UInt32 = 1_u32) : Bytes
  frame(Frame::Type::Headers, Frame::END_HEADERS, stream, HPACK::Encoder.new.encode([{":status", "200"}]))
end

# Answers the preface with `opening`, waits for `after` request header blocks, writes `answer`,
# then drips a DATA frame that declares 16000 bytes.
private def dripping_origin(opening : Bytes, answer : Bytes = Bytes.empty, after : Int32 = 0) : Int32
  origin = TCPServer.new("127.0.0.1", 0)
  spawn do
    conn = origin.accept
    conn.sync = true
    Frame.read_preface(conn)
    conn.write(opening)
    while after > 0
      f = Frame.read(conn) || break
      after -= 1 if f.frame_type == Frame::Type::Headers
    end
    conn.write(answer)
    conn.write(Bytes[0, 0x3e, 0x80, 0, 0, 0, 0, 0, 1])
    BYTES.times do
      conn.write(Bytes[0x41])
      sleep GAP
    end
  rescue IO::Error
    # gori hung up, as it should
  ensure
    conn.try(&.close) rescue nil
    origin.close
  end
  origin.local_address.port
end

private def elapsed(&) : Time::Span
  started = Time.instant
  yield
  Time.instant - started
end

describe "an HTTP/2 frame sent a byte at a time" do
  it "ends a send at its timeout and keeps the response that did arrive" do
    port = dripping_origin(settings, head)
    result = nil
    elapsed do
      result = H2Engine.send("GET / HTTP/1.1\r\nHost: t\r\n\r\n".to_slice, scheme: "http",
        host: "127.0.0.1", port: port, verify_upstream: false, timeout: TIMEOUT)
    end.should be < LIMIT
    result = result.not_nil!
    result.response.try(&.status).should eq(200)
    result.timed_out?.should be_true
    result.incomplete?.should be_true
  end

  it "ends a send that is waiting for window to write its body" do
    no_window = settings(Bytes[0, 4, 0, 0, 0, 0])
    port = dripping_origin(no_window)
    result = nil
    elapsed do
      result = H2Engine.send("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\n\r\nabc".to_slice,
        scheme: "http", host: "127.0.0.1", port: port, verify_upstream: false, timeout: TIMEOUT)
    end.should be < LIMIT
    result.not_nil!.error.to_s.should contain("only 0 of 3 request body bytes could be sent")
  end

  it "ends a send that is waiting for the origin's SETTINGS" do
    port = dripping_origin(Bytes.empty)
    elapsed do
      H2Engine.send("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 3\r\n\r\nabc".to_slice,
        scheme: "http", host: "127.0.0.1", port: port, verify_upstream: false, timeout: TIMEOUT)
        .response.should be_nil
    end.should be < LIMIT
  end

  it "ends a single-packet race and keeps the member that finished" do
    done = frame(Frame::Type::Headers, Frame::END_HEADERS | Frame::END_STREAM, 3_u32,
      HPACK::Encoder.new.encode([{":status", "204"}]))
    port = dripping_origin(settings, done + head, after: 2)
    results = [] of Gori::Repeater::Result
    elapsed do
      results = H2Engine.single_packet(Array.new(2) { "GET / HTTP/2\r\nHost: t\r\n\r\n".to_slice },
        scheme: "http", host: "127.0.0.1", port: port, verify_upstream: false, timeout: TIMEOUT)
    end.should be < LIMIT
    results[0].incomplete?.should be_true
    results[1].response.try(&.status).should eq(204)
  end

  describe "under a WebSocket" do
    connect = "CONNECT /chat HTTP/2\r\nHost: t\r\nX-Gori-Protocol: websocket\r\n\r\n".to_slice
    offer = settings(Bytes[0, 8, 0, 0, 0, 1])

    {"its SETTINGS" => {Bytes.empty, 0}, "its answer to the CONNECT" => {offer, 1}}.each do |what, (opening, after)|
      it "ends the handshake while the origin drips #{what}" do
        port = dripping_origin(opening, after: after)
        conn = H2Engine.dial("http", "127.0.0.1", port, false, nil, TIMEOUT, nil, nil)[0].not_nil!
        opened = nil
        elapsed do
          opened = Gori::Repeater::H2WsStream.open(conn, connect, scheme: "http", host: "127.0.0.1",
            port: port, stall: TIMEOUT)
        end.should be < LIMIT
        opened.not_nil!.error.to_s.should contain("127.0.0.1:#{port}")
      ensure
        conn.try(&.close)
      end
    end

    it "ends the session, which cannot be read past the broken frame" do
      port = dripping_origin(offer, head, after: 1)
      conn = H2Engine.dial("http", "127.0.0.1", port, false, nil, TIMEOUT, nil, nil)[0].not_nil!
      stream = Gori::Repeater::H2WsStream.open(conn, connect, scheme: "http", host: "127.0.0.1",
        port: port, stall: TIMEOUT).stream.not_nil!
      elapsed do
        expect_raises(IO::Error, /part-way through an HTTP\/2 frame/) { stream.read(Bytes.new(16)) }
      end.should be < LIMIT
    ensure
      conn.try(&.close)
    end
  end
end
