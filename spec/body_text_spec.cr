require "./support/unit"
require "../src/gori/error"
require "compress/gzip"
require "../src/gori/body_text"

private def gzip(text : String) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.print(text))
  io.to_slice
end

private def read(head : String, body : String | Bytes, max : Int32 = Gori::BodyText::DECODE_MAX) : Gori::BodyText::Reading
  Gori::BodyText.read("HTTP/1.1 200 OK\r\n#{head}\r\n".to_slice, body.to_slice, max)
end

private def text?(bytes : String | Bytes, type : String?) : Bool
  Gori::BodyText.text?(Gori::BodyText::Reading.new(bytes.to_slice), type)
end

describe Gori::BodyText do
  it "reads an unencoded body as it is, without copying it" do
    body = "hello".to_slice
    reading = Gori::BodyText.read("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n".to_slice, body)
    reading.entity.to_unsafe.should eq(body.to_unsafe)
    reading.extra.should be_nil
    reading.opaque.should be_false
  end

  it "undoes Content-Encoding and stops at the cap" do
    String.new(read("Content-Encoding: gzip\r\n", gzip("needle in gzip")).entity).should eq("needle in gzip")
    read("Content-Encoding: gzip\r\n", gzip("a" * 100_000), 1000).entity.size.should eq(1000)
  end

  it "joins the chunks and keeps the wire form beside them" do
    wire = "3\r\nnee\r\n3\r\ndle\r\n0\r\n\r\n"
    reading = read("Transfer-Encoding: chunked\r\n", wire)
    String.new(reading.entity).should start_with("needle")
    String.new(reading.extra.not_nil!).should eq(wire)
  end

  it "keeps what follows the last chunk of a compressed body" do
    packed = gzip("page")
    wire = "#{packed.size.to_s(16)}\r\n".to_slice.to_a + packed.to_a + "\r\n0\r\n\r\nGET /admin HTTP/1.1\r\n".to_slice.to_a
    reading = read("Content-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n", Slice.new(wire.to_unsafe, wire.size))
    String.new(reading.entity).should eq("page")
    String.new(reading.extra.not_nil!).should contain("GET /admin")
  end

  it "decodes the part of a compressed body the capture kept" do
    packed = gzip((0..4000).join(' '))
    reading = read("Content-Encoding: gzip\r\n", packed[0, packed.size // 2])
    String.new(reading.entity).should start_with("0 1 2 3")
    reading.opaque.should be_false
  end

  it "marks a coding it cannot undo" do
    read("Content-Encoding: compress\r\n", "\x1f\x9dxyz").opaque.should be_true
    read("Content-Encoding: gzip\r\n", "not gzip at all").opaque.should be_true
  end

  it "reads an undeclared or textual type as text whatever its bytes" do
    [nil, "text/html", "application/json", "application/vnd.ms-x+json", "image/svg+xml", "application/xhtml+xml",
     "application/x-www-form-urlencoded", "multipart/form-data; boundary=x"].each do |type|
      text?("\0\0\0", type).should be_true
    end
  end

  it "judges a type that names a binary format by its bytes" do
    ["image/png", "application/octet-stream", "application/pdf", "font/woff2", "application/grpc-web",
     "application/x-protobuf", "application/zip"].each do |type|
      text?("DB_PASSWORD=hunter2\n", type).should be_true
      text?("\x89PNG\r\n\x1a\n\0\0", type).should be_false
    end
    text?("%PDF-1.7\n1 0 obj", "application/pdf").should be_false
    # EUC-KR: high bytes are not control characters.
    text?(Bytes[0xB0, 0xA1, 0xB3, 0xAA, 0x20, 0xB4, 0xD9], "application/octet-stream").should be_true
  end
end
