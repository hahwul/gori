require "../../support/unit"
require "compress/gzip"
require "../../../src/gori/proxy/codec/content_decode"

private alias Scratch = Gori::Proxy::Codec::Scratch
private alias Decode = Gori::Proxy::Codec::ContentDecode

private def gzip(data : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(data))
  io.to_slice
end

private GZIP = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice

describe Gori::Proxy::Codec::Scratch do
  it "gives one body after another the same buffer, and nobody outside of the block" do
    scratch = Scratch.new
    first = scratch.use { Decode.decode(GZIP, gzip("first " * 500))[0].not_nil! }
    first.should eq(("first " * 500).to_slice)
    second = scratch.use { Decode.decode(GZIP, gzip("second"))[0].not_nil! }
    second.should eq("second".to_slice)
    second.to_unsafe.should eq(first.to_unsafe)
    Decode.decode(GZIP, gzip("third"))[0].should eq("third".to_slice)
    second.should eq("second".to_slice)
  end

  it "never hands out the buffer its input lies in" do
    scratch = Scratch.new
    scratch.use do
      bytes = Scratch.bytes(100, Bytes.empty)
      Scratch.bytes(100, bytes[10, 20]).to_unsafe.should_not eq(bytes.to_unsafe)
      Scratch.bytes(100, Bytes.new(4)).to_unsafe.should eq(bytes.to_unsafe)
      io = Scratch.io(100, Bytes.empty)
      io << "output of a layer"
      Scratch.io(100, io.to_slice[7, 2]).should_not be(io)
      Scratch.io(100, Bytes.new(4)).should be(io)
      io.bytesize.should eq(0)
    end
  end

  it "goes back to the scratch around it, also after a raise" do
    outer, inner = Scratch.new, Scratch.new
    outer.use do
      bytes = Scratch.bytes(10, Bytes.empty)
      expect_raises(Exception, "inner") do
        inner.use do
          Scratch.bytes(10, Bytes.empty).to_unsafe.should_not eq(bytes.to_unsafe)
          raise "inner"
        end
      end
      Scratch.bytes(10, Bytes.empty).to_unsafe.should eq(bytes.to_unsafe)
    end
  end

  it "keeps no more than it was told to" do
    scratch = Scratch.new(2000)
    scratch.use do
      small = Scratch.bytes(1000, Bytes.empty)
      Scratch.bytes(2001, Bytes.empty).size.should eq(2001)
      Scratch.bytes(1000, Bytes.empty).to_unsafe.should eq(small.to_unsafe)
      io = Scratch.io(1000, Bytes.empty)
      Scratch.io(2001, Bytes.empty).should_not be(io)
      io.write(Bytes.new(2000))
      scratch.trim
      Scratch.io(1000, Bytes.empty).should be(io)
      io.write(Bytes.new(2001))
      scratch.trim
      Scratch.io(1000, Bytes.empty).should_not be(io)
    end
  end
end
