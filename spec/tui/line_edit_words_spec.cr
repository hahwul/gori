require "../support/settings"
require "../../src/gori/tui/line_edit"

include Gori::Tui

describe LineEdit do
  it "finds short runs deep in a long line" do
    prefix = "한글 " * 12000
    line = prefix + "편집!! 마침"
    LineEdit.word_left(line, prefix.size + 2).should eq(prefix.size)
    LineEdit.word_right(line, prefix.size + 2).should eq(prefix.size + 5)
  end
end

describe LineEdit do
  it "skips trailing control whitespace but keeps punctuation together" do
    LineEdit.word_left("abc-xy_9!?\t\r\n", 99).should eq(8)
    LineEdit.word_left("a!\xff \t", 5).should eq(1)
    LineEdit.word_left(" \n ", 3).should eq(0)
  end
end
