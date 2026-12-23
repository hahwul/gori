require "./spec_helper"

# A loop over remote bytes must let other fibers run even when no read of it ever waits: gori has
# one scheduler thread, and an origin that keeps the socket full with tiny chunks or frames held
# it for as long as it liked. Every loop here reads from memory, so nothing but `TimeSlice` can
# make it give way.

private alias Frame = Gori::Proxy::H2::Frame
private alias Codec = Gori::Proxy::Codec
private alias WS = Gori::Proxy::WS

# Well past `TimeSlice::GRACE`.
private UNITS = 5_000

# A peer whose next bytes are always there. The first read starts a second fiber; `shared?` says
# whether that fiber had run by the time the last byte was read. Halfway through, a read spends
# the whole budget, so the answer does not depend on how fast the machine is.
private class FloodIO < IO
  getter? shared = false
  @pos = 0
  @other_ran = false
  @spent = false

  def initialize(@data : Bytes, @step : Int32 = Int32::MAX)
  end

  def read(slice : Bytes) : Int32
    return 0 if @pos == @data.size
    spawn { @other_ran = true } if @pos == 0
    spend_budget if !@spent && @pos >= @data.size // 2
    n = {slice.size, @step, @data.size - @pos}.min
    slice.copy_from(@data[@pos, n])
    @pos += n
    @shared = @other_ran if @pos == @data.size
    n
  end

  def write(slice : Bytes) : Nil
  end

  private def spend_budget : Nil
    @spent = true
    until_time = Time.instant + Gori::TimeSlice::BUDGET
    while Time.instant < until_time
    end
  end
end

# The other leg: `greeting`, then silence until the relay closes it.
private class QuietIO < IO
  @closed = Channel(Nil).new

  def initialize(greeting : Bytes = Bytes.empty)
    @greeting = IO::Memory.new(greeting)
  end

  def read(slice : Bytes) : Int32
    n = @greeting.read(slice)
    @closed.receive? if n == 0
    n
  end

  def write(slice : Bytes) : Nil
  end

  def close : Nil
    @closed.close
  end
end

private class NoSink < Gori::Proxy::FlowSink
  def on_request(req : Gori::Store::CapturedRequest) : Int64
    1_i64
  end

  def on_response(resp : Gori::Store::CapturedResponse) : Nil
  end

  def on_ws_message(flow_id : Int64, direction : String, opcode : Int32, payload : Bytes,
                    shape : Gori::Proxy::WS::Shape = Gori::Proxy::WS::Shape::DEFAULT) : Nil
  end
end

# Live for the origin's WebSocket messages, so that direction runs on the assembling pump.
private class WsInRewriter < Gori::Proxy::HeadRewriter
  def rewrite_request(head : Bytes, host : String) : Bytes
    head
  end

  def rewrite_response(head : Bytes, host : String) : Bytes
    head
  end

  def rewrites_ws_in_for_host?(host : String) : Bool
    true
  end
end

private def repeated(unit : Bytes, times : Int32 = UNITS, tail : Bytes = Bytes.empty) : Bytes
  io = IO::Memory.new(unit.size * times + tail.size)
  times.times { io.write(unit) }
  io.write(tail)
  io.to_slice
end

private def h2(type : Frame::Type, flags : UInt8, stream : UInt32, payload : Bytes) : Bytes
  Frame::Header.new(type.value, flags, stream, payload).to_bytes
end

private PING    = h2(Frame::Type::Ping, 0_u8, 0_u32, Bytes.new(8))
private WS_PING = Bytes[0x89, 0x00]

private def stream_body(io : IO, framing : Codec::BodyFraming, length : Int64 = 0_i64) : Bool
  Codec::Body.stream(io, IO::Memory.new, framing, length, Codec::DiscardIO.new)
end

private def relay_h2(origin : FloodIO, interceptor : Gori::Interceptor? = nil) : Nil
  Gori::Proxy::H2::Relay.run(QuietIO.new(Frame::PREFACE), origin, "origin.test", 443, NoSink.new,
    interceptor: interceptor)
end

describe Gori::TimeSlice do
  describe "gives other fibers a turn during" do
    it "a chunked body of one-byte chunks" do
      origin = FloodIO.new(repeated("1\r\na\r\n".to_slice, tail: "0\r\n\r\n".to_slice))
      stream_body(origin, Codec::BodyFraming::Chunked).should be_true
      origin.shared?.should be_true
    end

    it "one chunk that arrives a byte at a time" do
      data = IO::Memory.new
      data << UNITS.to_s(16) << "\r\n" << "a" * UNITS << "\r\n0\r\n\r\n"
      origin = FloodIO.new(data.to_slice, step: 1)
      stream_body(origin, Codec::BodyFraming::Chunked).should be_true
      origin.shared?.should be_true
    end

    it "a Content-Length or close-delimited body that arrives a byte at a time" do
      {Codec::BodyFraming::Length, Codec::BodyFraming::CloseDelimited}.each do |framing|
        origin = FloodIO.new(Bytes.new(UNITS), step: 1)
        stream_body(origin, framing, UNITS.to_i64).should be_true
        origin.shared?.should be_true
      end
    end

    it "a head that arrives a byte at a time" do
      origin = FloodIO.new("HTTP/1.1 200 OK\r\nX: #{"a" * UNITS}\r\n\r\n".to_slice, step: 1)
      Codec::Http1.read_head(origin).should_not be_nil
      origin.shared?.should be_true
    end

    it "a blind tunnel" do
      origin = FloodIO.new(Bytes.new(UNITS), step: 1)
      Gori::Proxy::Pump.copy(origin, IO::Memory.new).should eq(UNITS)
      origin.shared?.should be_true
    end

    it "an h2 relay, with and without the stream gates" do
      origin = FloodIO.new(repeated(PING))
      relay_h2(origin)
      origin.shared?.should be_true

      with_store do |store|
        origin = FloodIO.new(repeated(PING))
        relay_h2(origin, Gori::Interceptor.new(Gori::Scope.load(store)))
        origin.shared?.should be_true
      end
    end

    it "a WebSocket relay, on the byte-exact pump and the assembling one" do
      {nil, WsInRewriter.new}.each do |rewriter|
        origin = FloodIO.new(repeated(WS_PING))
        WS::Relay.run(QuietIO.new, origin, 1_i64, NoSink.new, rewriter)
        origin.shared?.should be_true
      end
    end

    it "one frame that arrives a byte at a time" do
      payload = Bytes.new(UNITS)
      origin = FloodIO.new(h2(Frame::Type::Data, 0_u8, 1_u32, payload), step: 1)
      Frame.read(origin).try(&.payload.size).should eq(UNITS)
      origin.shared?.should be_true

      origin = FloodIO.new(payload, step: 1)
      WS.stream_payload(origin, IO::Memory.new, UNITS.to_u64, Bytes.new(1024)).should be_true
      origin.shared?.should be_true

      header = WS::Header.new(true, WS::OP_BIN, false, UNITS.to_u64, Bytes[0x82, 126, UNITS >> 8, UNITS & 0xff])
      origin = FloodIO.new(payload, step: 1)
      WS.read_body(origin, header, deadline: Time.instant + 1.minute).should_not be_nil
      origin.shared?.should be_true
    end

    it "an h2 repeater send, while it reads the answer and while it waits to write the body" do
      answer = h2(Frame::Type::Headers, Frame::END_STREAM | Frame::END_HEADERS, 1_u32, Bytes[0x88])
      get = "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n"
      origin = FloodIO.new(repeated(PING, tail: answer))
      send_h2(origin, get).response.try(&.status).should eq(200)
      origin.shared?.should be_true

      # A zero stream window, then no grant: the read under test is the write's own.
      no_window = h2(Frame::Type::Settings, 0_u8, 0_u32, Bytes[0, 4, 0, 0, 0, 0])
      origin = FloodIO.new(no_window + repeated(PING, tail: answer))
      send_h2(origin, "POST / HTTP/1.1\r\nHost: a.test\r\nContent-Length: 1\r\n\r\na").response.try(&.status).should eq(200)
      origin.shared?.should be_true
    end

    it "a WebSocket session, over HTTP/1.1 and over an h2 stream" do
      origin = FloodIO.new(repeated(WS_PING))
      session = Gori::Repeater::WsSession.new(origin, [] of Gori::Repeater::WsSession::AutoReply, nil)
      until session.closed?
        sleep 1.millisecond
      end
      origin.shared?.should be_true

      origin = FloodIO.new(repeated(PING, tail: h2(Frame::Type::Data, 0_u8, 1_u32, "a".to_slice)))
      flow = Gori::Repeater::H2Engine::SendFlow.new
      flow.id = 1_u32
      stream = Gori::Repeater::H2WsStream.new(Gori::Repeater::H2Engine::Conn.new(origin), flow, 200, "a.test", 443)
      stream.read(Bytes.new(1)).should eq(1)
      origin.shared?.should be_true
    end
  end

  it "stays out of a short message, so a timed response gains no yield" do
    origin = FloodIO.new(repeated("1\r\na\r\n".to_slice, Gori::TimeSlice::GRACE, "0\r\n\r\n".to_slice))
    stream_body(origin, Codec::BodyFraming::Chunked).should be_true
    origin.shared?.should be_false
  end

  # With a slice of its own for each loop, eight of them would leave the bystander an eighth of
  # the turns one leaves it.
  it "shares one budget between the loops, however many there are" do
    turns = {1, 8}.map do |loops|
      stop = Time.instant + 200.milliseconds
      done = Channel(Nil).new
      loops.times do
        spawn do
          while Time.instant < stop
            Gori::TimeSlice.tick(Int32::MAX)
          end
          done.send(nil)
        end
      end
      count = 0
      while Time.instant < stop
        Fiber.yield
        count += 1
      end
      loops.times { done.receive }
      count
    end
    turns[1].should be > turns[0] // 4
  end
end

private def send_h2(origin : FloodIO, request : String) : Gori::Repeater::Result
  Gori::Repeater::H2Engine.exchange_request(Gori::Repeater::H2Engine::Conn.new(origin), request.to_slice,
    scheme: "https", host: "a.test", port: 443, started: Time.instant)
end
