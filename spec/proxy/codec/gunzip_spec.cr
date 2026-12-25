require "../../support/unit"
require "compress/gzip"
require "../../../src/gori/error"
require "../../../src/gori/proxy/codec/content_decode"

private HEAD   = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice
private Decode = Gori::Proxy::Codec::ContentDecode
private Gunzip = Gori::Proxy::Codec::Gunzip

private def gzip(data : Bytes, level = 6) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, level: level, &.write(data))
  io.to_slice
end

# What the standard reader makes of `data`, by `ContentDecode`'s rules.
private def reference(data : Bytes, max : Int32) : {Bytes, Bool}
  kept = IO::Memory.new
  reader = Compress::Gzip::Reader.new(IO::Memory.new(data))
  buf = Bytes.new(32768)
  while (n = reader.read(buf)) > 0
    kept.write(buf[0, n])
    return {kept.to_slice[0, max], false} if kept.size > max
  end
  {kept.to_slice, true}
rescue
  {(kept || IO::Memory.new).to_slice, false}
end

describe Gori::Proxy::Codec::Gunzip do
  it "reads one member as the standard reader does, whole, cut or capped" do
    rng = Random.new(7)
    text = Array.new(30_000) { rng.hex(rng.rand(1..5)) }.join(' ').to_slice # past every size below
    read = 0
    400.times do
      size = {0, 1, 63, 64, 65, 32768, rng.rand(2000), rng.rand(90_000)}.sample(rng)
      plain = rng.rand(3) == 0 ? rng.random_bytes(size) : text[rng.rand(100), size]
      data = gzip(plain, {1, 6, 9}.sample(rng))
      data = data[0, rng.rand(1..data.size)] if rng.rand(3) == 0
      max = {1 << 25, size, Math.max(size - 1, 0), size + 1, rng.rand(0..size)}.sample(rng)
      next unless got = Gunzip.read(data, max, {0, size, 10}.sample(rng))
      read += 1
      got.should eq(reference(data, max))
    end
    read.should be > 300
  end

  it "leaves what is not one clean member to the standard reader" do
    one, two = gzip("first ".to_slice), gzip("second".to_slice)
    joined = Bytes.new(one.size + two.size)
    one.copy_to(joined)
    two.copy_to(joined + one.size)
    Gunzip.read(joined, 100, 0).should be_nil
    String.new(Decode.decode(HEAD, joined)[0].not_nil!).should eq("first second")

    Gunzip.read("not gzip at all".to_slice, 100, 0).should be_nil
    Gunzip.read(one[0, 6], 100, 0).should be_nil
    Gunzip.read(Bytes.empty, 100, 0).should be_nil
    spoiled = one.dup
    spoiled[spoiled.size - 6] ^= 1 # the checksum
    Gunzip.read(spoiled, 100, 0).should be_nil
    Decode.decode_full(HEAD, spoiled).should eq({"first ".to_slice, "decoded: gzip (stream truncated)", false})
    # And the shared stream reads the next one.
    Gunzip.read(two, 100, 0).should eq({"second".to_slice, true})
  end

  it "keeps the start of a corrupt stream that reaches the cap first" do
    data = gzip(Random.new(3).random_bytes(20_000), 0)
    data[data.size // 2] ^= 0xFF
    Decode.decode_full(HEAD, data, 100)[2].should be_false
    Decode.decode_full(HEAD, data, 100)[0].not_nil!.size.should eq(100)
  end

  it "writes one output over the last inside reusing, and never over its own input" do
    one, two = "first body ".to_slice, ("second " * 5000).to_slice
    nested = gzip(gzip(gzip(two)))
    head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip, gzip, gzip\r\n\r\n".to_slice
    Gunzip.reusing do
      first = Gunzip.read(gzip(one), 1 << 20, 4096).not_nil![0]
      first.should eq(one)
      Gunzip.read(gzip(one), 1 << 20, 0).not_nil![0].to_unsafe.should eq(first.to_unsafe)
      Decode.decode(head, nested)[0].should eq(two)
      Gunzip.read(gzip(one), 5, 0).should eq({one[0, 5], false})
    end
    kept = Gunzip.read(gzip(one), 1 << 20, 0).not_nil![0]
    Gunzip.read(gzip(two), 1 << 20, 0).not_nil![0].should eq(two)
    kept.should eq(one)
  end

  it "trusts no length the stream declares" do
    data = gzip(("x" * 5000).to_slice).dup
    {0_u32, 1_u32, UInt32::MAX}.each do |declared|
      IO::ByteFormat::LittleEndian.encode(declared, data[data.size - 4, 4])
      decoded, _, clean = Decode.decode_full(HEAD, data)
      decoded.not_nil!.size.should eq(5000)
      clean.should be_false
    end
  end
end
