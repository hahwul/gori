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

describe LineEdit do
  it "stops word movement before a different class" do
    line = "abc-xy_9!?\t\r\n A"
    LineEdit.word_right(line, -1).should eq(8)
    LineEdit.word_right(line, 8).should eq(14)
    LineEdit.word_right(line, 10).should eq(14)
    LineEdit.word_right(line, 99).should eq(15)
  end
end

describe LineEdit do
  it "treats isolated invalid bytes as punctuation in a single-byte value" do
    line = "abc\xff!\r\nword"
    LineEdit.word_span(line, 3).should eq({3, 5})
    LineEdit.word_span(line, 6).should be_nil
    LineEdit.word_span(line, 7).should eq({7, 11})
  end
end

describe LineEdit do
  it "selects a whole joined cluster and keeps the base letter of an accent" do
    line = "e\u0301👩‍💻🍎 가나다"
    LineEdit.word_span(line, 1).should eq({0, 2})
    LineEdit.word_span(line, 3).should eq({2, 6})
    LineEdit.word_span(line, 7).should eq({7, 10})
  end
end

describe LineEdit do
  it "cuts either edge at whole character offsets" do
    text = "안녕하세요" * 2000
    LineEdit.cut(text, 0, text.size - 2).should eq("세요")
    LineEdit.cut(text, text.size - 2, text.size).should eq(text[0...-2])
    LineEdit.cut(text, 0, text.size).should be_empty
  end
end

describe LineEdit do
  it "recounts joined bytes in a multibyte line after deletion" do
    before = "한글" * 4000
    line = before + "\xc3-\xa9!"
    edited = LineEdit.cut(line, before.size + 1, before.size + 2)
    edited.should eq(before + "é!")
    edited.size.should eq(before.size + 2)
  end
end

describe LineEdit do
  it "deletes through a composed prefix in one command" do
    LineEdit.apply(:delete_to_start, "e\u0301x", 1).should eq({"x", 0})
  end
end

describe LineEdit do
  it "uses source grapheme lengths for malformed prepend sequences" do
    line = "!한⽇🍃\t\x80a \xc3\u0600\xffa\u200d한\u0600가"
    LineEdit.word_span(line, 11).should eq({8, 13})
  end
end
