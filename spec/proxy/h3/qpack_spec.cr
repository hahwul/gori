require "../../spec_helper"

{% skip_file if flag?(:without_http3) %}

private alias Qpack = Gori::Proxy::H3::Qpack
private alias Field = Gori::Proxy::H3::Qpack::Field

private def fields(*pairs : {String, String}) : Array(Field)
  pairs.map { |(name, value)| Field.new(name, value) }.to_a
end

private def decode(decoder : Qpack::Decoder, stream_id : Int64, section : Bytes, max : Int32 = 65536) : Qpack::Section
  out_section = decoder.section(stream_id, max)
  out_section.feed(section, true).should eq(section.size)
  out_section
end

describe Gori::Proxy::H3::Qpack do
  it "round-trips a field section with no dynamic table: nothing goes on the encoder stream" do
    encoder = Qpack::Encoder.new
    list = fields({":method", "GET"}, {":path", "/a?b=1"}, {":scheme", "https"},
      {":authority", "t.example"}, {"x-custom", "Value With Case"})
    section, instructions = encoder.encode(0_i64, list)
    instructions.should be_empty

    decoded = decode(Qpack::Decoder.new, 0_i64, section)
    decoded.done?.should be_true
    decoded.blocked?.should be_false
    decoded.fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
  end

  # P7: what the operator wrote is what the peer decodes. QPACK itself is indifferent to a
  # field name's case and to bytes HTTP forbids, so nothing in this layer may be either.
  it "carries names and values verbatim: uppercase, empty, repeated, and non-token bytes" do
    list = fields({"X-Upper", "1"}, {"empty", ""}, {"dup", "a"}, {"dup", "b"},
      {"bad name", "sp ace"}, {"ctl", "a\tb"}, {":method", "GET"}, {"utf", "héllo"})
    section, _ = Qpack::Encoder.new.encode(4_i64, list)
    decode(Qpack::Decoder.new, 4_i64, section).fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
  end

  it "carries the never-indexed bit across" do
    section, _ = Qpack::Encoder.new.encode(0_i64, [Field.new("authorization", "Bearer s3cret", true),
                                                    Field.new("accept", "*/*")])
    decoded = decode(Qpack::Decoder.new, 0_i64, section).fields
    decoded.map(&.never_indexed?).should eq([true, false])
  end

  it "decodes an empty field section to no fields" do
    section, _ = Qpack::Encoder.new.encode(0_i64, [] of Field)
    decoded = decode(Qpack::Decoder.new, 0_i64, section)
    decoded.done?.should be_true
    decoded.fields.should be_empty
  end

  it "decodes a section fed one byte at a time" do
    list = fields({":status", "200"}, {"content-type", "text/html; charset=utf-8"}, {"x-a", "b" * 300})
    section, _ = Qpack::Encoder.new.encode(0_i64, list)
    out_section = Qpack::Decoder.new.section(0_i64, 65536)
    section.each_with_index do |_, i|
      out_section.feed(section[i, 1], i == section.size - 1)
    end
    out_section.done?.should be_true
    out_section.fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
  end

  describe "with a dynamic table" do
    # nghttp3 decides per field name what is worth a table entry; `user-agent` is, and a
    # long constant value is the case a dynamic table exists for.
    agent = "gori-spec-agent/1.0 with a long constant tail"

    it "moves insertions over the encoder stream and acknowledges them on the decoder stream" do
      encoder = Qpack::Encoder.new(4096_u64)
      encoder.configure(4096_u64, 16_u64)
      decoder = Qpack::Decoder.new(4096_u64, 16_u64)
      list = fields({":method", "GET"}, {"user-agent", agent})
      literal, _ = Qpack::Encoder.new.encode(0_i64, list)

      first, instructions = encoder.encode(0_i64, list)
      instructions.should_not be_empty
      first.size.should be < literal.size
      decoder.read_encoder(instructions)
      decode(decoder, 0_i64, first).fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
      ack = decoder.pending_decoder_stream
      ack.should_not be_empty
      encoder.read_decoder(ack)
      decoder.pending_decoder_stream.should be_empty

      # The same fields again: the value is in the table, so nothing new is inserted.
      second, more = encoder.encode(4_i64, list)
      more.should be_empty
      second.size.should be < literal.size
      decode(decoder, 4_i64, second).fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
    end

    it "reports a section that arrived before the insertions it references as blocked" do
      encoder = Qpack::Encoder.new(4096_u64)
      encoder.configure(4096_u64, 16_u64)
      decoder = Qpack::Decoder.new(4096_u64, 16_u64)
      list = fields({"user-agent", agent})
      section, instructions = encoder.encode(0_i64, list)
      instructions.should_not be_empty

      out_section = decoder.section(0_i64, 65536)
      taken = out_section.feed(section, true)
      out_section.blocked?.should be_true
      out_section.done?.should be_false
      out_section.fields.should be_empty

      decoder.read_encoder(instructions)
      out_section.feed(section + taken, true)
      out_section.done?.should be_true
      out_section.fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
    end

    it "never references an unacknowledged entry when the peer allows no blocked streams" do
      encoder = Qpack::Encoder.new(4096_u64)
      encoder.configure(4096_u64, 0_u64)
      list = fields({"user-agent", agent})
      section, _ = encoder.encode(0_i64, list)
      # Decodable by a decoder that has seen no encoder-stream bytes at all.
      decoded = decode(Qpack::Decoder.new(4096_u64, 0_u64), 0_i64, section)
      decoded.blocked?.should be_false
      decoded.fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
    end
  end

  describe "limits and errors" do
    it "stops a field section that grows past the size it was given" do
      list = fields({"a", "x" * 400}, {"b", "y" * 400}, {"c", "z" * 400})
      section, _ = Qpack::Encoder.new.encode(0_i64, list)
      out_section = Qpack::Decoder.new.section(0_i64, 1000)
      error = expect_raises(Qpack::Error, "larger than 1000 bytes") { out_section.feed(section, true) }
      error.code.should eq(Qpack::EXCESSIVE_LOAD)
      # What was decoded before the limit is kept for the caller to report.
      out_section.fields.map(&.name).should eq(["a", "b"])
    end

    it "counts each field at name + value + 32, as RFC 9114 §4.2.2 sizes a section" do
      section, _ = Qpack::Encoder.new.encode(0_i64, fields({"ab", "cde"}, {"f", ""}))
      decode(Qpack::Decoder.new, 0_i64, section).size.should eq(2 + 3 + 32 + 1 + 0 + 32)
    end

    it "raises QPACK_DECOMPRESSION_FAILED on a section that references a missing static entry" do
      # Required Insert Count 0, base 0, then an indexed field line naming static index 127:
      # the static table has 99 entries.
      error = expect_raises(Qpack::Error) do
        Qpack::Decoder.new.section(0_i64, 65536).feed("0000ff40".hexbytes, true)
      end
      error.code.should eq(Qpack::DECOMPRESSION_FAILED)
    end

    it "raises QPACK_ENCODER_STREAM_ERROR on a malformed encoder instruction" do
      decoder = Qpack::Decoder.new(4096_u64, 16_u64)
      # "Set Dynamic Table Capacity" to a value far above the maximum this decoder declared.
      error = expect_raises(Qpack::Error) { decoder.read_encoder("3fffffff7f".hexbytes) }
      error.code.should eq(Qpack::ENCODER_STREAM_ERROR)
    end

    it "treats empty input on either unidirectional stream as nothing to do" do
      Qpack::Decoder.new.read_encoder(Bytes.empty)
      Qpack::Encoder.new.read_decoder(Bytes.empty)
      Qpack::Decoder.new.pending_decoder_stream.should be_empty
    end
  end

  it "stays correct across many sections on one connection's coders" do
    encoder = Qpack::Encoder.new(4096_u64)
    encoder.configure(4096_u64, 16_u64)
    decoder = Qpack::Decoder.new(4096_u64, 16_u64)
    200.times do |i|
      list = fields({":method", "GET"}, {":path", "/item/#{i % 7}"}, {"cookie", "sid=#{i % 3}"},
        {"user-agent", "agent-#{i % 5}-with-a-long-constant-tail"}, {"x-n", i.to_s})
      section, instructions = encoder.encode((i * 4).to_i64, list)
      decoder.read_encoder(instructions)
      decode(decoder, (i * 4).to_i64, section).fields.map(&.to_tuple).should eq(list.map(&.to_tuple))
      encoder.read_decoder(decoder.pending_decoder_stream)
    end
  end
end
