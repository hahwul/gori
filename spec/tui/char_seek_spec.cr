require "../support/unit"
require "../../src/gori/error"
require "../../src/gori/tui/highlight"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::CharSeek do
  # A long line's offsets come from a table walked once (`CharSeek`), and have to be the ones
  # `String` counts itself, invalid bytes included.
  it "maps every depth of a long non-ASCII line as String does" do
    r = Random.new(2356)
    lines = ["한글 abc🙂 " * 4_000, "x" * 20_000 + "é", "é" + "x" * 20_000]
    lines << String.new(Bytes.new(40_000) { [0x61_u8, 0x80_u8, 0xE2_u8, 0x82_u8, 0xAC_u8, 0xED_u8, 0xF0_u8].sample(r) })
    2.times do # the second pass answers from the table
      lines.each do |line|
        depths = [0, 1, line.size, line.size - 1, line.size // 2, CharSeek::STEP * 3] + Array.new(30) { r.rand(line.size) }
        depths.each do |i|
          Screen.byte_offset(line, i).should eq(line[0, i].bytesize)
          CharSeek.byte_offset(line, i).should eq(line[0, i].bytesize)
          stop = {i + 90, line.size}.min
          next unless i < stop
          span = [Highlight::Span.new(line, Theme.text)]
          Highlight.plain(Highlight.slice_chars(span, i, stop)).should eq(line[i...stop])
        end
      end
    end
    # More long lines than it remembers: each still gets its own answers.
    many = (1..CharSeek::SLOTS + 3).map { |n| "가" * n + "나a" * 9_000 }
    2.times { many.each { |s| Screen.byte_offset(s, 9_000).should eq(s[0, 9_000].bytesize) } }
    expect_raises(IndexError) { CharSeek.byte_offset(many[0], many[0].size + 1) }
  end
end

describe Gori::Tui::CharSeek do
  it "extends a partial table across consecutive requests and revisits earlier offsets" do
    line = "한글🙂x" * 8192 + "\xe2\x82"
    [2049, 2050, 3072, 1024, 16_383, line.size, 0, 3100].each do |i|
      CharSeek.byte_offset(line, i).should eq(line[0, i].bytesize)
    end
    expect_raises(IndexError) { CharSeek.byte_offset(line, -1) }
  end
end
