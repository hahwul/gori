require "../../spec_helper"

private alias Frame = Gori::Proxy::H2::Frame

describe Gori::Proxy::H2::Frame do
  it "round-trips a frame through to_bytes / read (byte-exact)" do
    payload = Bytes[0x00, 0x01, 0x02, 0xff]
    f = Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, 5_u32, payload)
    wire = f.to_bytes
    wire.size.should eq(Frame::HEADER_SIZE + payload.size)

    io = IO::Memory.new(wire)
    back = Frame.read(io).not_nil!
    back.type.should eq(Frame::Type::Data.value)
    back.frame_type.should eq(Frame::Type::Data)
    back.stream_id.should eq(5)
    back.end_stream?.should be_true
    back.payload.should eq(payload)
    back.to_bytes.should eq(wire) # stable serialization
  end

  it "encodes the 24-bit length and 31-bit stream id correctly" do
    payload = Bytes.new(300, 0xab_u8) # length spans two octets
    f = Frame::Header.new(Frame::Type::Headers.value, Frame::END_HEADERS, 0x7fffffff_u32, payload)
    wire = f.to_bytes
    # length 300 = 0x00012C
    wire[0].should eq(0x00)
    wire[1].should eq(0x01)
    wire[2].should eq(0x2c)
    back = Frame.read(IO::Memory.new(wire)).not_nil!
    back.stream_id.should eq(0x7fffffff)
    back.end_headers?.should be_true
    back.payload.size.should eq(300)
  end

  it "masks the reserved high bit of the stream id on read" do
    # craft a header with the reserved bit (0x80 on octet 5) set
    raw = Bytes[0, 0, 0, Frame::Type::WindowUpdate.value, 0, 0x80, 0, 0, 0x01]
    f = Frame.read(IO::Memory.new(raw)).not_nil!
    f.stream_id.should eq(1) # reserved bit ignored
  end

  it "keeps an unknown frame type as a raw octet (forward-compat)" do
    f = Frame::Header.new(0xfe_u8, 0_u8, 1_u32, Bytes.empty)
    f.frame_type.should be_nil
    Frame.read(IO::Memory.new(f.to_bytes)).not_nil!.type.should eq(0xfe)
  end

  it "returns nil on a clean EOF at a frame boundary" do
    Frame.read(IO::Memory.new(Bytes.empty)).should be_nil
  end

  it "raises on a truncated frame" do
    truncated = Bytes[0, 0, 0x05, Frame::Type::Data.value, 0, 0, 0, 0, 1, 0xaa] # declares 5, gives 1
    expect_raises(Gori::Error, /EOF mid-frame/) { Frame.read(IO::Memory.new(truncated)) }
  end

  it "reads and validates the client connection preface" do
    io = IO::Memory.new(Frame::PREFACE.dup)
    Frame.read_preface(io).should eq(Frame::PREFACE)
    expect_raises(Gori::Error, /preface/) { Frame.read_preface(IO::Memory.new("not-a-preface-24-bytes!!".to_slice)) }
  end

  it "distinguishes ACK (settings/ping) which shares the END_STREAM bit" do
    settings_ack = Frame::Header.new(Frame::Type::Settings.value, Frame::ACK, 0_u32, Bytes.empty)
    settings_ack.ack?.should be_true
  end

  # #417: MAX_PAYLOAD is the 24-bit length field's true maximum, so the default `read` never
  # rejects a well-formed frame (a relay must forward whatever the peer legally sends) — but a
  # caller passing a SMALLER cap gets a real, firing guard (it used to be 1<<24, one more than
  # any 24-bit length, so `len > max_payload` could never be true).
  it "caps the frame payload at the 24-bit maximum, and a tighter cap bites" do
    Frame::MAX_PAYLOAD.should eq((1 << 24) - 1)
    # A 300-byte frame is accepted by default...
    payload = Bytes.new(300, 0xab_u8)
    wire = Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, payload).to_bytes
    Frame.read(IO::Memory.new(wire)).not_nil!.payload.size.should eq(300)
    # ...but rejected when the caller asks for a tighter ceiling.
    expect_raises(Gori::Error, /too large/) { Frame.read(IO::Memory.new(wire), max_payload: 100) }
  end

  describe "with a deadline" do
    it "tells a wait between frames from one that broke off inside a frame" do
      peer, socket = stream_pair
      socket.read_timeout = 5.seconds
      wire = Frame::Header.new(Frame::Type::Data.value, 0_u8, 1_u32, "abcd".to_slice).to_bytes
      peer.write(wire)
      Frame.read(socket, deadline: Time.instant + 5.seconds).not_nil!.wire_bytes.should eq(wire)

      ex = expect_raises(IO::TimeoutError) { Frame.read(socket, deadline: Time.instant + 50.milliseconds) }
      ex.should_not be_a(Frame::TornError)

      peer.write(wire[0, 11])
      expect_raises(Frame::TornError) { Frame.read(socket, deadline: Time.instant + 50.milliseconds) }
      socket.read_timeout.should eq(5.seconds)
    ensure
      peer.try(&.close)
      socket.try(&.close)
    end
  end
end
