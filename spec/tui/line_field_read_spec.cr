require "../support/settings"
require "../../src/gori/tui/text_field"

include Gori::Tui

describe LineFieldRead do
  it "selects complete accented words on a double click" do
    line = "e\u0301cole 오늘"
    field = LineFieldRead.new
    field.click_to_cursor(line, 0, 1, 20, false)
    caret = field.select_word_at_press(line).not_nil!
    field.selection_text(line, caret).should eq("e\u0301cole")
  end
end
