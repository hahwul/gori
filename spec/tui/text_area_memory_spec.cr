require "../support/settings"
require "../../src/gori/bindings"
require "../../src/gori/tui/text_area"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::TextArea do
  it "shares a single immutable line when loading a document" do
    line = "가" * 4096
    TextArea.new(line).each_line.first.same?(line).should be_true
  end

  it "agrees with split and rstrip for mixed endings, empty lines and invalid text" do
    rng = Random.new(811)
    pieces = ["\r", "\r\n", "\n", "\r\r\n", "abc", "다", "\xff", "\x00"]
    200.times do
      input = Array.new(rng.rand(0..60)) { pieces.sample(rng) }.join
      parts = input.split('\n')
      expected = parts.map_with_index { |part, i| i == parts.size - 1 ? part : part.rstrip('\r') }.join('\n')
      area = TextArea.new(input)
      area.wire_text.should eq(input)
      area.wire_is?(input.to_slice).should be_true
      area.wire_is?("#{input}x".to_slice).should be_false
      area.wire_is?(input.to_slice[0...-1]).should be_false unless input.empty?
      area.text.should eq(expected)
      TextArea.normalize_lf(input).should eq(expected)
    end
  end
end

describe "TextArea find and replace" do
  it "reads a single line without joining it into a second string" do
    area = TextArea.new("x" * 100_000)
    area.text.same?(area.each_line.first).should be_true
    area.insert_newline
    area.text.should eq("\n" + "x" * 100_000)
  end

  it "validates every line independently, even across a broken codepoint" do
    area = TextArea.new("가\r\n\xe2\n\x82\xac")
    area.searchable?.should be_false
    area.match_count("가").should eq(-1)
    area.replace_matches("가", "나").should eq(0)
    area.set_text("가\r\n€")
    area.searchable?.should be_true
  end

  it "counts dense, nonoverlapping matches and preserves cross-line matching" do
    area = TextArea.new("aA" * 20_000 + "\r\nb")
    area.match_count("aa").should eq(20_000)
    area.match_count("a\nB").should eq(1)
  end
end

describe "TextArea line search" do
  it "skips lowercasing for empty queries and keeps occurrence search complete" do
    area = TextArea.new("aAa\n\nA")
    area.search_hits("").should be_empty
    area.search_lines("").should be_empty
    area.@lc_lines.should be_nil
    area.search_lines("A").should eq([0, 2])
    area.search_hits("a").should eq([{0, 0}, {0, 1}, {0, 2}, {2, 0}])
  end
end

describe "TextArea cache ownership" do
  it "drops search data on close and keeps it across incremental searches" do
    area = TextArea.new("a" * 8192)
    area.search_hl = "a"
    area.search_lines("a")
    lines = area.@lc_lines.not_nil!
    area.search_hits("aa")
    area.@lc_lines.should be(lines)
    area.render(Screen.new(MemoryBackend.new(40, 4)), Rect.new(0, 0, 40, 4), true)
    area.@search_memo.@big.should_not be_nil
    area.search_hl = ""
    area.@lc_lines.should be_nil
    area.@search_memo.@big.should be_nil
  end

  it "releases scans, styled rows and layout before another frame after a document switch" do
    area = TextArea.new("a" * 8192)
    area.wrap = true
    area.search_hl = "a"
    area.search_lines("a")
    area.conceal_spans = [{2, 3}]
    area.render(Screen.new(MemoryBackend.new(40, 4)), Rect.new(0, 0, 40, 4), true, highlight: :markdown)
    area.@search_memo.@big.should_not be_nil
    area.@styled_line.should_not be_nil
    area.@wrap_cache.should_not be_empty
    area.@line_offs.should_not be_nil

    area.set_text("ba")
    area.@search_memo.@big.should be_nil
    area.@lc_lines.should be_nil
    area.@styled_line.should be_nil
    area.@styled.should be_nil
    area.@wrap_cache.should be_empty
    area.@line_offs.should be_nil
    area.search_hits("a").should eq([{0, 1}])
  end

  it "refreshes search results after typing, undo, and external replacement" do
    area = TextArea.new("xa")
    area.search_hits("a").should eq([{0, 1}])
    area.insert('a')
    area.search_hits("a").should eq([{0, 0}, {0, 2}])
    area.undo
    area.search_hits("a").should eq([{0, 1}])
    area.replace_from_outside("zzz")
    area.search_hits("a").should be_empty
  end
end

describe Gori::Tui::TextArea do
  it "starts at the same revision and position as a fresh load" do
    area = TextArea.new("a\r\nb\n")
    {area.cy, area.cx, area.edits}.should eq({0, 0, 1})
    area.wire_text.should eq("a\r\nb\n")
    area.undoable?.should be_false
    area.set_text("")
    area.edits.should eq(2)
  end

  it "counts breaks beside incomplete characters without decoding them" do
    area = TextArea.new("\xc3\n\xa9\n끝\n")
    area.lines_snapshot.should eq(["\xc3", "\xa9", "끝", ""])
  end

  it "keeps LF-only text by reference and normalizes long mixed documents" do
    text = "한\n" * 5000
    TextArea.normalize_lf(text).same?(text).should be_true
    TextArea.normalize_lf(text + "끝\r\r\n").should eq(text + "끝\n")
  end

  it "copies the snapshot array while sharing immutable lines" do
    area = TextArea.new("hello\n한글")
    copy = area.lines_snapshot
    copy.first.same?(area.each_line.first).should be_true
    copy[0] = "changed"
    area.replace_line(1, "edited")
    area.text.should eq("hello\nedited")
    copy.should eq(["changed", "한글"])
  end

  it "counts replaced characters in either direction including each LF once" do
    area = TextArea.new("한글\r\n\r\r\né끝")
    area.select_span(2, 1, 0, 1)
    area.insert('x')
    area.last_replaced.should eq(4)
    area.text.should eq("한x끝")
    area.insert('y')
    area.last_replaced.should eq(0)
  end

  it "copies a reverse selection without moving the editor caret" do
    area = TextArea.new("가나다\r\n끝")
    area.select_span(1, 1, 0, 1)
    area.selection_text.should eq("나다\n끝")
    {area.cy, area.cx}.should eq({0, 1})
  end

  it "inserts single and paired characters between intact byte runs" do
    area = TextArea.new("한\xff끝")
    area.place_cursor(0, 1)
    area.insert('다')
    area.insert_pair('é')
    area.text.should eq("한다éé\xff끝")
    area.cx.should eq(4)
    area.undo
    area.text.should eq("한다\xff끝")
  end

  it "shares a plain paste and still joins incomplete pasted characters" do
    area = TextArea.new
    value = "가" * 4096
    area.insert_text(value)
    area.text.same?(value).should be_true
    area.cx.should eq(4096)
    area.set_text("\xc3")
    area.end_of_line
    area.insert_text("\xa9")
    area.text.should eq("é")
    area.cx.should eq(1)
  end

  it "reuses the surviving line when joining an empty neighbour" do
    area = TextArea.new("\n" + "a" * 5000 + "\n")
    original = area.lines_snapshot[1]
    area.delete
    area.each_line.first.same?(original).should be_true
    area.end_of_line
    area.delete
    area.text.same?(original).should be_true
    area.cx.should eq(5000)
  end

  it "recounts the caret after cutting a glyph between partial characters" do
    area = TextArea.new("한\xe2x\x82\xac!")
    area.place_cursor(0, 3)
    area.backspace
    area.text.should eq("한€!")
    area.cx.should eq(2)
    area.undo
    area.place_cursor(0, 2)
    area.delete
    area.text.should eq("한€!")
    area.cx.should eq(2)
  end

  it "cuts within one line without disturbing adjacent terminators" do
    area = TextArea.new("one\r\n한abc글\r\r\nthree")
    area.select_span(1, 4, 1, 1)
    area.delete_selection.should be_true
    area.wire_text.should eq("one\r\n한글\r\r\nthree")
    area.undo
    area.wire_text.should eq("one\r\n한abc글\r\r\nthree")
  end

  it "uses character offsets before and after a cached prefix changes" do
    area = TextArea.new("한글\r\nab\n끝")
    area.place_cursor(2, 1)
    area.cursor_offset.should eq(7)
    area.@line_offs.should be_nil
    area.conceal_spans = [{0, 1}]
    area.conceal_of(1)
    area.@line_offs.should_not be_nil
    area.cursor_offset.should eq(7)
    area.replace_line(0, "a")
    area.cursor_offset.should eq(6)
  end

  it "keeps unrelated wraps on typing and drops them when indices shift" do
    area = TextArea.new("abc\n한글\nthird")
    area.wrap = true
    screen = Screen.new(MemoryBackend.new(12, 5))
    rect = Rect.new(0, 0, 12, 5)
    area.render(screen, rect, true)
    area.insert('a')
    area.@wrap_cache.has_key?(0).should be_false
    area.@wrap_cache.has_key?(1).should be_true
    area.backspace
    area.@wrap_cache.has_key?(1).should be_true
    area.end_of_line
    area.delete
    area.@wrap_cache.should be_empty
    area.render(screen, rect, true)
    area.last_rows.first.b.should eq(5)
  end

  it "uses the same row boundaries for plain and styled prose" do
    area = TextArea.new("abcd한글xyz")
    area.wrap = true
    screen = Screen.new(MemoryBackend.new(5, 5))
    rect = Rect.new(0, 0, 5, 5)
    area.render(screen, rect, false)
    rows = area.last_rows
    rows.size.should eq(3)
    area.render(screen, rect, true, highlight: :markdown)
    area.last_rows.should eq(rows)
  end

  it "discards a composing preview before the next caret move or resize" do
    area = TextArea.new("abcdef")
    area.wrap = true
    screen = Screen.new(MemoryBackend.new(8, 5))
    area.set_preedit("한글")
    area.render(screen, Rect.new(0, 0, 4, 5), true)
    area.last_rows.first.b.should eq(2)
    area.@frame_preview.should be_nil
    area.@frame_layout.should be_nil
    area.end_of_line
    area.set_preedit("가")
    area.render(screen, Rect.new(0, 0, 8, 5), true)
    area.last_rows.size.should eq(1)
    area.last_rows.first.b.should eq(7)
    area.text.should eq("abcdef")
  end
end

describe Gori::Tui::TextArea do
  it "checks multibyte breaks before replace without changing malformed text" do
    prefix = "a" * 63
    area = TextArea.new(prefix + "😀\n한글")
    area.searchable?.should be_true
    broken = prefix + "\xf0\x9f\n\x98\x80"
    area.set_text(broken)
    area.searchable?.should be_false
    area.match_count("a").should eq(-1)
    area.text.should eq(broken)
  end
end

describe "Sparse editor line endings" do
  it "skips unchanged lines but counts every CR immediately before an LF" do
    prefix = "기록\n" * 4096
    text = prefix + "\r\r\nX\rY\r\n\xff\r"
    normalized = prefix + "\nX\rY\n\xff\r"
    TextArea.normalize_lf(text).should eq(normalized)
    TextArea.new(text).wire_text.should eq(text)
    (-1..4).each do |delta|
      TextArea.normalized_lf_fits?(text, normalized.bytesize + delta).should eq(delta >= 0)
    end
    TextArea.normalize_lf(prefix) { raise "unnecessary cache lookup" }.same?(prefix).should be_true
    TextArea.normalize_lf(text) { normalized }.same?(normalized).should be_true
  end
end
