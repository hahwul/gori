require "../../spec_helper"
require "../../support/probe_harness"

private LOW  = Gori::Store::Severity::Low
private INFO = Gori::Store::Severity::Info

# A JPEG head whose Exif holds a position: `lat`/`lon` as three fractions.
private def jpeg(lat = { {37, 1}, {33, 1}, {59, 1} }, lon = { {126, 1}, {58, 1}, {40, 1} }, *, big = false, sides = {"N", "E"}, tags = {1, 2, 3, 4}, before = Bytes.empty) : Bytes
  format = big ? IO::ByteFormat::BigEndian : IO::ByteFormat::LittleEndian
  tiff = IO::Memory.new
  short = ->(n : Int32) { tiff.write_bytes(n.to_u16, format) }
  long = ->(n : Int32) { tiff.write_bytes(n.to_u32, format) }
  tiff << (big ? "MM" : "II")
  short.call(42)
  long.call(8)
  short.call(1)
  short.call(0x8825); short.call(4); long.call(1); long.call(26)
  long.call(0)
  short.call(4)
  short.call(tags[0]); short.call(2); long.call(2); tiff << sides[0] << "\0\0\0"
  short.call(tags[1]); short.call(5); long.call(3); long.call(80)
  short.call(tags[2]); short.call(2); long.call(2); tiff << sides[1] << "\0\0\0"
  short.call(tags[3]); short.call(5); long.call(3); long.call(104)
  long.call(0)
  {lat, lon}.each &.each { |(above, below)| long.call(above); long.call(below) }
  out = IO::Memory.new
  out.write(Bytes[0xff, 0xd8])
  out.write(before)
  out.write(Bytes[0xff, 0xe1])
  out.write_bytes((tiff.size + 8).to_u16, IO::ByteFormat::BigEndian)
  out << "Exif\0\0"
  out.write(tiff.to_slice)
  out.write(Bytes[0xff, 0xda, 0, 2])
  out.write(Bytes.new(64, 0x20))
  out.to_slice
end

private def places(store, body : Bytes, *, target = "/uploads/avatars/7.jpg", type = "image/jpeg")
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, body: String.new(body), target: target)
  probe_check(Gori::Probe::Passive::ImageGpsMetadata.new, detail).map { |d| {d.severity, d.evidence} }
end

describe Gori::Probe::Passive::ImageGpsMetadata do
  it "flags a picture that says where it was taken, in either byte order" do
    with_store do |store|
      places(store, jpeg).should eq([{LOW, "37.57N 126.98E"}])
      places(store, jpeg(big: true, sides: {"S", "W"})).should eq([{LOW, "37.57S 126.98W"}])
      places(store, jpeg(before: Bytes[0xff, 0xe0, 0, 4, 1, 2])).should eq([{LOW, "37.57N 126.98E"}])
      places(store, jpeg, target: "/static/hero.jpg").should eq([{INFO, "37.57N 126.98E"}])
      places(store, jpeg, target: "/img/chateau-preview.jpg").should eq([{INFO, "37.57N 126.98E"}])
      # Storage, for a file that was uploaded without a type.
      places(store, jpeg, type: "binary/octet-stream").should eq([{LOW, "37.57N 126.98E"}])
    end
  end

  it "reads one however it was fetched" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\n\r\n", content_type: "image/jpeg",
        body: String.new(jpeg), target: "/avatar/7", req_headers: "User-Agent: curl/8.7.1\r\n")
      probe_check(Gori::Probe::Passive::ImageGpsMetadata.new, detail).size.should eq(1)
    end
  end

  it "needs a whole position" do
    with_store do |store|
      zero = { {0, 1}, {0, 1}, {0, 1} }
      places(store, jpeg(zero, zero)).should be_empty
      places(store, jpeg({ {0, 0}, {0, 0}, {0, 0} })).should be_empty
      places(store, jpeg({ {191, 1}, {0, 1}, {0, 1} })).should be_empty
      places(store, jpeg(tags: {1, 2, 3, 9})).should be_empty
      places(store, jpeg, type: "text/plain").should be_empty
    end
  end

  it "reads a cut or a lying file without harm" do
    with_store do |store|
      whole = jpeg
      (0...whole.size).step(7) { |size| places(store, whole[0, size]) }
      (2...whole.size - 64).each do |at|
        broken = whole.dup
        broken[at] = 0xff
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\n\r\n", content_type: "image/jpeg", body: String.new(broken))
        probe_check(Gori::Probe::Passive::ImageGpsMetadata.new, detail)
      end
    end
  end

  it "does not read the host of a plain HTTP request as its path" do
    with_store do |store|
      places(store, jpeg, target: "http://media.acme.test/static/hero.jpg").should eq([{INFO, "37.57N 126.98E"}])
    end
  end
end
