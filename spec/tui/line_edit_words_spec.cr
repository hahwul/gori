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
