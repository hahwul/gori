require "../support/unit"
require "../../src/gori/tui/decoder_output"

describe Gori::Tui::DecoderOutput do
  it "preserves empty lines, CR, multibyte characters and the final line" do
    ["", "\n", "a\r\n\n한글\n", "one", "a\0b\r"].each do |text|
      output = Gori::Tui::DecoderOutput.new(text)
      Array.new(output.size) { |i| output.raw(i) }.should eq(text.split('\n'))
      output.raw(-1).should be_empty
      output.raw(output.size).should be_empty
    end
  end

  it "locates lines on both sides of checkpoints in either direction" do
    lines = Array.new(257) { |i| i.even? ? "" : "줄 #{i}" }
    output = Gori::Tui::DecoderOutput.new(lines.join("\n"))
    output.size.should eq(lines.size)
    lines.size.times { |i| output.raw(i).should eq(lines[i]) }
    (lines.size - 1).downto(0) { |i| output.raw(i).should eq(lines[i]) }
  end

  it "reuses a single output line without making a second full-size string" do
    text = "긴줄" * 100_000
    output = Gori::Tui::DecoderOutput.new(text)
    output.raw(0).same?(text).should be_true
  end

  it "keeps raw and visible offsets aligned across control characters" do
    text = "하\t\0이\u0085\r\n끝"
    output = Gori::Tui::DecoderOutput.new(text)
    output.line(0).should eq("하··이··")
    output.line(0).size.should eq(output.raw(0).size)
    Gori::Tui::DecoderOutput.sanitize(text).should eq("하··이··\n끝")
    Gori::Tui::DecoderOutput.sanitize(text, row: true).should eq("하··이···끝")
    plain = "hello 한글"
    Gori::Tui::DecoderOutput.sanitize(plain).same?(plain).should be_true
  end

  it "matches the character renderer for all ASCII bytes and both newline modes" do
    text = String.new(Bytes.new(128, &.to_u8))
    {true, false}.each do |row|
      expected = text.gsub { |c| (row || c != '\n') && c.control? ? '·' : c }
      Gori::Tui::DecoderOutput.sanitize(text, row: row).should eq(expected)
    end
    plain = "a\nb\n"
    Gori::Tui::DecoderOutput.sanitize(plain).same?(plain).should be_true
  end

  it "evicts just the colliding row when scrolling past the cache limit" do
    count = Gori::Tui::DecoderOutput::CACHE_LINES
    lines = Array.new(count + 1) { |i| "line\t#{i}" }
    output = Gori::Tui::DecoderOutput.new(lines.join('\n'))
    count.times { |i| output.line(i) }
    retained = output.line(1)
    output.line(count).should eq("line·#{count}")
    output.line(1).same?(retained).should be_true
    output.line(0).should eq("line·0")
    output.line(-1).should be_empty
    output.line(output.size).should be_empty
  end

  it "bounds retained rows when reading through a large document" do
    output = Gori::Tui::DecoderOutput.new("a\tb\n" * 1000)
    output.line(5).same?(output.line(5)).should be_true
    1000.times { |i| output.line(i).should eq("a·b") }
    output.@visible.size.should be <= Gori::Tui::DecoderOutput::CACHE_LINES
    output.raw(5).should eq("a\tb")
  end
end
