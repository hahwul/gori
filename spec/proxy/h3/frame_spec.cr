require "../../spec_helper"

private alias H3 = Gori::Proxy::H3
private alias Varint = Gori::Proxy::H3::Varint
private alias Frame = Gori::Proxy::H3::Frame
private alias Settings = Gori::Proxy::H3::Settings

private def hex(bytes : Bytes) : String
  bytes.hexstring
end

describe Gori::Proxy::H3::Varint do
  # RFC 9000 §A.1's worked examples.
  it "encodes the RFC 9000 examples in their shortest form" do
    hex(Varint.encode(37_u64)).should eq("25")
    hex(Varint.encode(15293_u64)).should eq("7bbd")
    hex(Varint.encode(494_878_333_u64)).should eq("9d7f3e7d")
    hex(Varint.encode(151_288_809_941_952_652_u64)).should eq("c2197c5eff14e88c")
  end

  it "decodes them back, reporting the bytes each took" do
    Varint.decode("25".hexbytes).should eq({37_u64, 1})
    Varint.decode("7bbd".hexbytes).should eq({15293_u64, 2})
    Varint.decode("9d7f3e7d".hexbytes).should eq({494_878_333_u64, 4})
    Varint.decode("c2197c5eff14e88c".hexbytes).should eq({151_288_809_941_952_652_u64, 8})
  end

  it "picks the width at each boundary" do
    {0_u64 => 1, 63_u64 => 1, 64_u64 => 2, 16383_u64 => 2, 16384_u64 => 4,
     1_073_741_823_u64 => 4, 1_073_741_824_u64 => 8, Varint::MAX => 8}.each do |value, width|
      Varint.size(value).should eq(width)
      Varint.encode(value).size.should eq(width)
      Varint.decode(Varint.encode(value)).should eq({value, width})
    end
  end

  # The encoding is not canonical, and a hand-built frame may carry an over-long length on
  # purpose: the two-byte 0x4025 is RFC 9000's own example of 37 written wide.
  it "writes an over-long encoding when a width is given, and reads it as the same value" do
    hex(Varint.encode(37_u64, 2)).should eq("4025")
    hex(Varint.encode(37_u64, 8)).should eq("c000000000000025")
    Varint.decode("4025".hexbytes).should eq({37_u64, 2})
    Varint.decode("c000000000000025".hexbytes).should eq({37_u64, 8})
  end

  it "refuses a width that cannot hold the value, or is not a varint width" do
    expect_raises(Varint::Error, "needs 2 bytes") { Varint.encode(64_u64, 1) }
    expect_raises(Varint::Error, "1, 2, 4 or 8") { Varint.encode(1_u64, 3) }
    expect_raises(Varint::Error, "62 bits") { Varint.encode(Varint::MAX + 1) }
  end

  it "answers nil for a varint the buffer ends inside, without reading past it" do
    Varint.decode(Bytes.empty).should be_nil
    Varint.decode("7b".hexbytes).should be_nil
    Varint.decode("c2197c5eff14e8".hexbytes).should be_nil
    Varint.decode("25".hexbytes, 1).should be_nil
  end

  it "decodes at an offset" do
    Varint.decode("ff7bbd".hexbytes, 1).should eq({15293_u64, 2})
  end

  it "reads from an IO: nil at a clean end, an error inside a varint" do
    Varint.read(IO::Memory.new("7bbd25".hexbytes)).should eq(15293_u64)
    Varint.read(IO::Memory.new(Bytes.empty)).should be_nil
    expect_raises(IO::EOFError, "inside a varint") { Varint.read(IO::Memory.new("7b".hexbytes)) }
  end
end

describe Gori::Proxy::H3::Frame do
  it "encodes a frame as type, length, payload" do
    hex(Frame.encode(Frame::DATA, "hi".to_slice)).should eq("00026869")
    hex(Frame.encode(Frame::HEADERS, Bytes.empty)).should eq("0100")
    hex(Frame.header(Frame::DATA, 300_u64)).should eq("00412c")
  end

  it "writes a two-byte length once the payload passes 63 bytes" do
    frame = Frame.encode(Frame::DATA, Bytes.new(64, 0x61_u8))
    hex(frame[0, 3]).should eq("004040")
    frame.size.should eq(67)
  end

  it "round-trips a single-id frame and rejects trailing bytes" do
    goaway = Frame.encode_id(Frame::GOAWAY, 8_u64)
    hex(goaway).should eq("070108")
    Frame.decode_id(goaway[2..]).should eq(8_u64)
    Frame.decode_id("0800".hexbytes).should be_nil
    Frame.decode_id(Bytes.empty).should be_nil
  end

  it "names the frames it knows, the HTTP/2 ones HTTP/3 reserves, and GREASE" do
    Frame.name(Frame::HEADERS).should eq("HEADERS")
    Frame.name(0x06_u64).should eq("PING")
    Frame.name(0x21_u64).should eq("GREASE(0x21)")
    Frame.name(0x40_u64).should eq("GREASE(0x40)")
    Frame.name(0x0f_u64).should eq("0xf")
  end

  it "recognises the GREASE formula, 0x1f * N + 0x21" do
    Frame.grease?(0x21_u64).should be_true
    Frame.grease?(0x21_u64 + 0x1f * 1000).should be_true
    Frame.grease?(0x20_u64).should be_false
    Frame.grease?(0x00_u64).should be_false
    Frame.grease?(0x22_u64).should be_false
  end
end

describe Gori::Proxy::H3::Settings do
  it "round-trips a SETTINGS payload, order and repeats preserved" do
    pairs = [{Settings::QPACK_MAX_TABLE_CAPACITY, 4096_u64}, {Settings::MAX_FIELD_SECTION_SIZE, 65536_u64},
             {Settings::QPACK_MAX_TABLE_CAPACITY, 0_u64}, {0x21_u64, 7_u64}]
    payload = Settings.encode(pairs)
    Settings.decode(payload).should eq(pairs)
    # The FIRST value of a repeated id is the one read back: a repeat is the peer's error.
    Settings.value(pairs, Settings::QPACK_MAX_TABLE_CAPACITY).should eq(4096_u64)
    Settings.value(pairs, Settings::QPACK_BLOCKED_STREAMS).should be_nil
  end

  it "answers nil for a payload that ends inside a pair" do
    Settings.decode("01".hexbytes).should be_nil
    Settings.decode("0140".hexbytes).should be_nil
    Settings.decode(Bytes.empty).should eq(Settings::Pairs.new)
  end

  it "names the identifiers, including the ones HTTP/2 defined and HTTP/3 forbids" do
    Settings.name(Settings::ENABLE_CONNECT_PROTOCOL).should eq("ENABLE_CONNECT_PROTOCOL")
    Settings.name(0x21_u64).should eq("GREASE(0x21)")
    Settings::H2_ONLY.should contain(0x04_u64)
  end
end

describe Gori::Proxy::H3::Error do
  it "carries an HTTP/3 error code, GENERAL_PROTOCOL_ERROR by default" do
    H3::Error.new("x").code.should eq(H3::Code::GENERAL_PROTOCOL_ERROR)
    H3::Error.new("x", H3::Code::FRAME_UNEXPECTED).code.should eq(0x0105_u64)
  end
end
