require "../../spec_helper"
require "../../support/plist_vectors"

private alias Plist = Gori::Decoder::Serialized::Plist

# A deliberately small independent writer for malformed and boundary vectors. References
# use one byte; independent golden vectors above exercise a production writer.
private def bplist(objects : Array(Bytes), root : Int32 = 0, offset_size : Int32 = 4, ref_size : Int32 = 1) : Bytes
  io = IO::Memory.new
  io << "bplist00"
  offsets = [] of UInt32
  objects.each do |obj|
    offsets << io.pos.to_u32
    io.write(obj)
  end
  table = io.pos.to_u64
  offsets.each { |offset| io.write(offset.to_s(16).rjust(offset_size * 2, '0').hexbytes) }
  io.write(Bytes.new(6, 0_u8))
  io.write(Bytes[offset_size.to_u8, ref_size.to_u8])
  [objects.size.to_u64, root.to_u64, table].each { |n| io.write_bytes(n, IO::ByteFormat::BigEndian) }
  io.to_slice
end

private def plist_json(data : Bytes) : JSON::Any
  result = Plist.render(data)
  result.complete.should be_true, result.json
  JSON.parse(result.json)
end

describe Plist do
  it "reads independently generated binary and XML property lists without losing types" do
    {PlistVectors::BINARY, PlistVectors::XML}.each do |data|
      result = plist_json(data)
      result["name"].as_s.should eq("모바일 😃")
      result["enabled"].as_bool.should be_true
      result["off"].as_bool.should be_false
      result["items"].as_a.map(&.to_json).should eq(["0", "255", "65535", "4294967296", "-1", "-9223372036854775808", "1.5"])
      result["data"]["$bin"].as_s.should eq("AP8=")
    end
    plist_json(PlistVectors::BINARY)["when"]["$apple_date"].as_f.should eq(1.0)
    plist_json(PlistVectors::XML)["when"]["$date"].as_s.should eq("2001-01-01T00:00:01Z")
  end

  it "preserves NSKeyedArchiver class descriptors, object table and cyclic archive UIDs" do
    result = plist_json(PlistVectors::ARCHIVE)
    result["$archiver"].as_s.should eq("NSKeyedArchiver")
    result["$version"].as_i.should eq(100000)
    result["$top"]["root"]["$uid"].as_i.should eq(1)
    objects = result["$objects"].as_a
    objects[1]["$class"]["$uid"].as_i.should eq(2)
    objects[1]["NS.objects"][0]["$uid"].as_i.should eq(1)
    objects[2]["$classname"].as_s.should eq("NSMutableDictionary")
    objects[2]["$classes"].as_a.map(&.as_s).should eq(["NSMutableDictionary", "NSDictionary", "NSObject"])
  end

  it "keeps whitespace-only string values and dictionary keys in XML" do
    result = plist_json("<plist><dict><key> </key><string> \t\n </string></dict></plist>".to_slice)
    result[" "].as_s.should eq(" \t\n ")
    plist_json("<plist><string>x&amp;&lt;&#x1f603;</string></plist>".to_slice).as_s.should eq("x&<😃")
  end

  it "never resolves a DTD or its entities" do
    [%(<!DOCTYPE plist SYSTEM "file:///etc/passwd"><plist><string>&secret;</string></plist>),
     %(<!DOCTYPE plist [<!ENTITY x "value">]><plist><string>&x;</string></plist>)].each do |xml|
      Plist.render(xml.to_slice).decoded.should be_false
      Gori::Decoder::Serialized.sniff(xml.to_slice).should be_nil
    end
  end

  it "accepts non-power-of-two offset and reference byte widths" do
    (1..8).each do |width|
      references = Bytes.new(width, 0_u8)
      references[width - 1] = 1_u8
      plist_json(bplist([Bytes[0xa1] + references, Bytes[0x09]], offset_size: width, ref_size: width))[0].as_bool.should be_true
    end
  end

  it "names binary-only values and values JSON cannot represent" do
    plist_json(bplist([Bytes[0x00]])).raw.should be_nil
    plist_json(bplist([Bytes[0x23] + "7ff0000000000000".hexbytes]))["$float"].as_s.should eq("Infinity")
    plist_json(bplist([Bytes[0x14] + Bytes.new(16, 0xff_u8)]))["$integer128"].as_s.should eq("ff" * 16)
    plist_json(bplist([Bytes[0x80, 0xff]]))["$uid"].as_i.should eq(255)
    plist_json(bplist([Bytes[0x52, 0xc3, 0xa9]]))["$str_invalid_ascii"].as_s.should eq("w6k=")
    plist_json(bplist([Bytes[0x72, 0xc3, 0xa9]])).as_s.should eq("é")
    plist_json(bplist([Bytes[0x61, 0xd8, 0x00]]))["$str_invalid_utf16be"].as_s.should eq("2AA=")
    plist_json(bplist([Bytes[0xc1, 1], Bytes[0x09]]))["$set"][0].as_bool.should be_true
    plist_json(bplist([Bytes[0xb1, 1], Bytes[0x09]]))["$ordered_set"][0].as_bool.should be_true
  end

  it "emits shared or cyclic binary containers as object-table references" do
    plist_json(bplist([Bytes[0xa2, 1, 1], Bytes[0xa1, 0]]))[1]["$plist_ref"].as_i.should eq(1)
    result = plist_json(bplist([Bytes[0xa1, 0]]))[0]
    result["$plist_ref"].as_i.should eq(0)
    result["$path"].as_s.should eq("")
    plist_json(bplist([Bytes[0xa2, 1, 1], Bytes[0xa0]]))[1]["$path"].as_s.should eq("/0")
  end

  it "retains duplicate keys in the JSON text" do
    data = bplist([Bytes[0xd2, 1, 1, 2, 3], Bytes[0x51, 0x61], Bytes[0x10, 1], Bytes[0x10, 2]])
    Plist.render(data).json.should eq(%({"a":1,"a":2}))
    Plist.render("<plist><dict><key>a</key><integer>1</integer><key>a</key><integer>2</integer></dict></plist>".to_slice)
      .json.should eq(%({"a":1,"a":2}))
  end

  it "rejects lying trailers, lengths, references, and unsupported binary versions" do
    good = bplist([Bytes[0x09]])
    bad = [good + Bytes[0], bplist([Bytes[0xaf, 0x13] + Bytes.new(8, 0xff_u8)]),
           bplist([Bytes[0xa1, 0xff]]), bplist([Bytes[0xd1, 1, 1], Bytes[0x09]]),
           "bplist01".to_slice + good[8..]]
    [6, 7, 8, 16, 24].each do |at|
      altered = good.dup
      altered[altered.size - 32 + at] = 0xff_u8
      bad << altered
    end
    bad.each do |data|
      result = Plist.render(data)
      result.complete.should be_false
      result.describes?(data.size).should be_false
      JSON.parse(result.json)
    end
  end

  it "never raises or emits invalid JSON across truncations and mutated binary inputs" do
    rng = Random.new(2026)
    vectors = [PlistVectors::BINARY, PlistVectors::ARCHIVE, PlistVectors::XML]
    vectors.each do |data|
      (0...data.size).each do |size|
        result = Plist.render(data[0, size])
        JSON.parse(result.json)
        result.complete.should be_false if Plist.binary?(data)
      end
      300.times do
        mutated = data.dup
        mutated[rng.rand(mutated.size)] = rng.rand(256).to_u8
        JSON.parse(Plist.render(mutated).json)
      end
    end
  end

  it "bounds work, nesting, and scalar output before allocating from claimed lengths" do
    chain = (1..40).map { |i| Bytes[0xa1, i.to_u8] } + [Bytes[0x00]]
    Plist.render(bplist(chain)).stop.should eq("max_depth")
    count = 110_000
    header = IO::Memory.new
    header.write(Bytes[0xaf, 0x12])
    header.write_bytes(count.to_u32, IO::ByteFormat::BigEndian)
    Plist.render(bplist([header.to_slice + Bytes.new(count, 1_u8), Bytes[0x09]])).stop.should eq("max_items")
    xml = "<plist><string>" + "\t" * (2 * 1024 * 1024) + "</string></plist>"
    result = Plist.render(xml.to_slice)
    result.stop.should eq("max_bytes")
    result.json.bytesize.should be < Gori::Decoder::Serialized::MAX_JSON_BYTES
  end
end
