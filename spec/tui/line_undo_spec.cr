require "../support/settings"
require "../../src/gori/tui/line_edit"

include Gori::Tui

private def typed(history : LineUndo, text : String, from = "") : {String, Int32}
  text.each_char.reduce({from, from.size}) { |(t, cx), c| LineEdit.insert(c, t, cx, history) }
end

describe Gori::Tui::LineUndo do
  it "steps a word at a time, both ways, with the caret where it was" do
    h = LineUndo.new
    text, cx = typed(h, "host acme")
    text, cx = LineEdit.apply(:undo, text, cx, h)
    {text, cx}.should eq({"host ", 5})
    text, cx = LineEdit.apply(:undo, text, cx, h)
    {text, cx}.should eq({"", 0})
    LineEdit.apply(:undo, text, cx, h).should eq({"", 0}) # nothing left
    2.times { text, cx = LineEdit.apply(:redo, text, cx, h) }
    {text, cx}.should eq({"host acme", 9})
    LineEdit.apply(:redo, text, cx, h).should eq({"host acme", 9})
  end

  it "drops redo on a new edit, and keeps it across a caret motion" do
    h = LineUndo.new
    text, cx = typed(h, "one two")
    text, cx = LineEdit.apply(:undo, text, cx, h)
    text, cx = LineEdit.apply(:home, text, cx, h)
    LineEdit.apply(:redo, text, cx, h).first.should eq("one two")
    text, cx = LineEdit.apply(:undo, "one two", 7, h)
    text, cx = LineEdit.insert('!', text, cx, h)
    LineEdit.apply(:redo, text, cx, h).should eq({text, cx})
  end

  it "makes a deletion its own step" do
    h = LineUndo.new
    text, cx = typed(h, "abc")
    text, cx = LineEdit.apply(:delete_to_start, text, cx, h)
    text.should eq("")
    LineEdit.apply(:undo, text, cx, h).should eq({"abc", 3})
  end

  # A session restored or a filter picked puts another text in the input. A step about the old
  # one must not come back over it.
  it "forgets its steps when the owner loaded another text" do
    h = LineUndo.new
    typed(h, "old")
    LineEdit.apply(:undo, "loaded", 6, h).should eq({"loaded", 6})
    text, cx = typed(h, "!", "loaded")
    LineEdit.apply(:undo, text, cx, h).should eq({"loaded", 6})
  end

  it "reads ^Z as undo and ^⇧Z as redo, however the terminal spells the letter" do
    z = Termisu::Input::Key::LowerZ
    ctrl = Termisu::Input::Modifier::Ctrl
    shift = Termisu::Input::Modifier::Shift
    alt = Termisu::Input::Modifier::Alt
    ev = ->(key : Termisu::Input::Key, mods : Termisu::Input::Modifier) { LineEdit.history_action(Termisu::Event::Key.new(key, mods)) }
    ev.call(z, ctrl).should eq(:undo)
    ev.call(z, ctrl | shift).should eq(:redo)
    ev.call(Termisu::Input::Key::UpperZ, ctrl).should eq(:redo)
    ev.call(z, ctrl | alt).should be_nil
    ev.call(z, Termisu::Input::Modifier::None).should be_nil
  end
end
