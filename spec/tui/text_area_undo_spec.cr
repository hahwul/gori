require "../support/settings"
require "../../src/gori/bindings"
require "../../src/gori/tui/text_area"

include Gori::Tui

# Each retained line counts toward the undo budget. Share the line's storage
# so reaching that budget takes one allocation for the contents.
private def replace_with_rows(area : TextArea, count : Int32, line : String)
  area.replace_from_outside("\r\r\n" * (count - 1))
  count.times { |i| area.replace_line(i, line, fold: true) }
end

describe "TextArea undo spans" do
  it "retains just the edited rows and keeps the most recent 100 steps" do
    area = TextArea.new("abc\r\n" * 10_000)
    105.times do |i|
      area.place_cursor(i * 90, 1)
      area.insert('x')
    end

    history = area.@undo_stack
    history.size.should eq(100)
    history.sum { |step| step.@lines.size }.should eq(100)
    history.sum { |step| step.@eols.size }.should eq(100)
    100.times { area.undo }
    area.undoable?.should be_false
    area.wire_text.should eq(("axbc\r\n" + "abc\r\n" * 89) * 5 + "abc\r\n" * 9550)
  end

  it "evicts old edits by bytes and keeps a whole oversized replacement undoable" do
    row = "a" * (UndoHistory::MAX_BYTES // 64).to_i
    area = TextArea.new("first")
    replace_with_rows(area, 32, row)
    replace_with_rows(area, 33, row)
    area.replace_from_outside("last")
    area.@undo_stack.size.should eq(1)
    area.undo
    area.each_line.to_a.should eq(Array.new(33, row))
    area.undoable?.should be_false

    replace_with_rows(area, 65, row)
    area.replace_from_outside("new")
    area.@undo_stack.last.retained_bytes.should be > UndoHistory::MAX_BYTES
    area.undo
    area.each_line.to_a.should eq(Array.new(65, row))
    area.@eols.should eq(Array.new(64, "\r\r\n") << "")
    area.undoable?.should be_false
  end

  it "counts the first folded value once and trims older steps when it grows" do
    row = "a" * (UndoHistory::MAX_BYTES // 64).to_i
    area = TextArea.new
    replace_with_rows(area, 63, row)
    area.clear_undo
    area.replace_from_outside("top\r\nsmall\n" + row)
    area.replace_line(1, "edit")
    area.@undo_stack.size.should eq(2)
    area.replace_line(2, "derived", fold: true)
    area.@undo_stack.size.should eq(1)
    weight = area.@undo_stack.last.retained_bytes
    area.replace_line(2, "again", fold: true)
    area.@undo_stack.last.retained_bytes.should eq(weight)
    area.undo
    area.wire_text.should eq("top\r\nsmall\n" + row)
  end

  it "charges line slots and exact terminators even for blank rows" do
    area = TextArea.new("\r\r\n\n")
    area.replace_from_outside("new")
    area.@undo_stack.last.retained_bytes.should eq(6 * sizeof(String) + 4)
  end

  it "undoes a paste over an upward selection with changes on both sides" do
    original = "one\r\ntwo\nthree\r\r\nfour\r\nfive"
    area = TextArea.new(original)
    area.select_span(2, 2, 1, 1)
    area.insert_text("한\n글\n")
    area.wire_text.should eq("one\r\nt한\n글\nree\r\r\nfour\r\nfive")
    area.replace_line(0, "prefix", fold: true)
    area.replace_line(4, "suffix", fold: true)
    area.replace_line(4, "new suffix", fold: true)
    area.replace_line(2, "inside paste", fold: true)
    area.undo
    area.wire_text.should eq(original)
    {area.cy, area.cx}.should eq({1, 1})
    area.undoable?.should be_false
  end

  it "restores both rows after joins from either direction" do
    original = "before\r\na\r\r\nb\nafter"
    area = TextArea.new(original)
    area.place_cursor(2, 0)
    area.backspace
    area.wire_text.should eq("before\r\nab\nafter")
    area.replace_line(2, "different", fold: true)
    area.undo
    area.wire_text.should eq(original)
    {area.cy, area.cx}.should eq({2, 0})
    area.place_cursor(1, 1)
    area.delete
    area.wire_text.should eq("before\r\nab\nafter")
    area.undo
    area.wire_text.should eq(original)
    {area.cy, area.cx}.should eq({1, 1})
  end

  it "keeps the caret independent of a replaced row and a folded edit after undo" do
    area = TextArea.new("top\nmiddle\nbottom")
    area.place_cursor(1, 3)
    area.replace_line(2, "new bottom")
    area.insert_newline
    area.undo
    area.replace_line(0, "changed", fold: true)
    area.undo
    area.text.should eq("top\nmiddle\nbottom")
    {area.cy, area.cx}.should eq({1, 3})
  end

  it "transfers whole documents to history and preserves earlier local edits" do
    area = TextArea.new("a\r\nb\nc")
    area.place_cursor(1, 1)
    area.insert('x')
    lines = area.@lines
    area.replace_from_outside("outside")
    area.@undo_stack.last.@lines.should be(lines)
    area.replace_all("other\ntext", 2)
    area.insert('z')
    area.undo
    area.undo
    area.text.should eq("outside")
    area.undo
    area.wire_text.should eq("a\r\nbx\nc")
    area.undo
    area.wire_text.should eq("a\r\nb\nc")
  end

  it "releases excess capacity on both arrays after a large cut" do
    area = TextArea.new("a\r\n" * 10_000)
    area.select_span(0, 0, 9998, 0)
    area.delete_selection
    area.wire_text.should eq("a\r\na\r\n")
    area.@lines.@capacity.should be < 100
    area.@eols.@capacity.should be < 100
    area.undo
    area.wire_text.should eq("a\r\n" * 10_000)
  end

  it "can discard a large paste and then start a new document without stale steps" do
    area = TextArea.new("a\r\nb\r\nc")
    area.place_cursor(1, 0)
    area.insert_text("x\n" * 10_000)
    area.line_count.should eq(10_003)
    area.@undo_stack.last.@lines.size.should eq(1)
    area.undo
    area.wire_text.should eq("a\r\nb\r\nc")
    area.@lines.@capacity.should be < 100
    area.@eols.@capacity.should be < 100
    area.insert('x')
    area.clear_undo
    area.insert('y')
    area.undo
    area.wire_text.should eq("a\r\nxb\r\nc")
    area.set_text("fresh")
    area.replace_line(0, "latest", fold: true)
    area.undo
    area.text.should eq("latest")
  end
end
