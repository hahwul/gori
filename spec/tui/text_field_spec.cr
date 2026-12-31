require "../support/settings"
require "../../src/gori/tui/text_field"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::TextField do
  it "bounds undo by UTF-8 bytes and keeps the most recent edits" do
    # Fill the exact byte budget with references to one immutable UTF-8 value.
    chunk = "é" * (UndoHistory::MAX_BYTES // 64 // 2).to_i
    field = TextField.new(chunk)
    # A space ends the word, so every press is a step of its own.
    70.times { field.insert(' ') }
    70.times { field.undo }
    (6..8).should contain(field.value.size - chunk.size)
    field.set("")
    101.times { field.insert(' ') }
    101.times { field.undo }
    field.value.should eq(" ")
  end

  it "replaces a selected cluster in one undo step and preserves the untouched bytes" do
    field = TextField.new("a👩‍💻끝\xff")
    field.home
    field.move(1)
    field.move(1, selecting: true)
    field.set_preedit("ㅎ")
    field.insert('한')
    field.value.should eq("a한끝\xff")
    field.caret.should eq(2)
    field.selection?.should be_false
    field.preedit.should be_empty
    field.undo
    field.value.should eq("a👩‍💻끝\xff")
    field.caret.should eq(4)
  end

  it "keeps the original insertion offset when a stale anchor is inside a glyph" do
    field = TextField.new("abc")
    field.move(-2, selecting: true)
    field.value = "e\u{301}xyz"
    field.insert('!')
    field.value.should eq("y!z")
    field.caret.should eq(2)
  end

  it "appends the next keystroke after completing a longer path" do
    field = TextField.new("/tmp/imp/")
    field.caret.should eq(9)
    # Clamping the previous offset left the next keystroke inside the path.
    field.set("/tmp/imp/sample.har")
    field.caret.should eq("/tmp/imp/sample.har".size)
    field.insert('.')
    field.value.should eq("/tmp/imp/sample.har.")
  end

  it "moves a caret at Home to the end of a shorter replacement" do
    field = TextField.new("abcdef")
    field.home
    field.caret.should eq(0)
    field.set("xyz")
    field.caret.should eq(3)
  end

  it "draws the IME preedit at the caret" do
    # The field STORED composing text but rendered with a plain `text` call, so every
    # TextField overlay dropped it: a Hangul/CJK name typed into the import popup was
    # invisible until each syllable committed.
    f = TextField.new("ab")
    f.set_preedit("\uD55C")
    backend = MemoryBackend.new(40, 3)
    f.render(Screen.new(backend), 0, 0, 20, true, Theme.text, Theme.bg)
    backend.contains?("ab\uD55C").should be_true
  end

  it "waits for a fresh frame before mapping a click that cancels IME composition" do
    field = TextField.new("abc def")
    field.move(-6)
    field.set_preedit("한글")
    screen = Screen.new(MemoryBackend.new(20, 1))
    field.render(screen, 0, 0, 18, true, Theme.text, Theme.bg)

    field.set_preedit("") # The runner cancels composition before dispatching the click.
    field.click_to_cursor(3, 0).should be_true
    field.caret.should eq(1)
    field.select_word_at(3, 0).should be_false

    field.render(screen, 0, 0, 18, true, Theme.text, Theme.bg)
    field.click_to_cursor(3, 0).should be_true
    field.caret.should eq(3)
  end

  it "scrolls horizontally to keep the caret visible" do
    # The import card's field is at most 64 columns; an absolute path easily exceeds it.
    # Rendering always started at index 0, so past the width the tail, the caret and the
    # hardware-cursor sync all disappeared.
    long = "/very/long/path/segment/that/exceeds/the/field/width/file.har"
    f = TextField.new(long)
    backend = MemoryBackend.new(40, 3)
    f.render(Screen.new(backend), 0, 0, 20, true, Theme.text, Theme.bg)
    backend.contains?("file.har").should be_true # the caret end, not the "/very/long" head
    backend.contains?("/very/long").should be_false
  end

  it "does not scroll while the value still fits" do
    f = TextField.new("/tmp/x")
    backend = MemoryBackend.new(40, 3)
    f.render(Screen.new(backend), 0, 0, 20, true, Theme.text, Theme.bg)
    backend.contains?("/tmp/x").should be_true
  end

  it "still scrolls to keep the caret visible when the value holds zero-width chars" do
    # Each ZWSP now occupies the width of its named badge in drawing and caret geometry.
    value = "#{"a" * 6}#{"\u{200B}" * 5}b" # 12 source chars, 37 display columns
    Screen.display_width(value).should eq(37)
    Screen.draw_width(value).should eq(37)
    f = TextField.new(value) # TextField.new parks the caret at the end
    f.caret.should eq(12)
    backend = MemoryBackend.new(40, 3)
    f.render(Screen.new(backend), 0, 1, 12, true, Theme.text, Theme.bg)
    # The caret cell is the one on the ACCENT background; it must exist and be in-field.
    caret = (0...40).select { |x| backend.bg_at(x, 1) == Theme.accent }
    caret.size.should eq(1)
    caret[0].should be < 12 # inside the 12-column field, not off its right edge
  end

  it "starts an empty field at offset zero" do
    TextField.new.caret.should eq(0)
  end
end

private def shell_key(key : Termisu::Input::Key, shift : Bool = false, alt : Bool = false) : Termisu::Event::Key
  mods = Termisu::Input::Modifier::Ctrl
  mods |= Termisu::Input::Modifier::Shift if shift
  mods |= Termisu::Input::Modifier::Alt if alt
  Termisu::Event::Key.new(key, mods)
end

describe "TextField shell editing" do
  it "moves to either end with Ctrl-A and Ctrl-E" do
    field = TextField.new("한글 /tmp/file.har")
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerA)).should be_true
    field.caret.should eq(0)
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerE)).should be_true
    field.caret.should eq(field.value.size)
  end

  it "deletes the prefix at the caret as one undo step, preserving the suffix" do
    field = TextField.new("한글 /tmp/file.har")
    field.move(-4)
    caret = field.caret
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerU)).should be_true
    field.value.should eq(".har")
    field.caret.should eq(0)
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerZ))
    field.value.should eq("한글 /tmp/file.har")
    field.caret.should eq(caret)
  end

  it "deletes the previous word or selection and can undo either" do
    field = TextField.new("alpha beta")
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerW)).should be_true
    field.value.should eq("alpha ")
    field.undo
    field.home
    field.move(5, selecting: true)
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerW)).should be_true
    field.value.should eq(" beta")
    field.undo
    field.value.should eq("alpha beta")
  end

  it "extends the selection for shifted shell motions" do
    field = TextField.new("alpha")
    field.move(-2)
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerA, shift: true)).should be_true
    field.delete_selection.should be_true
    field.value.should eq("ha")
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerE, shift: true)).should be_true
    field.delete_selection.should be_true
    field.value.should be_empty
  end

  it "consumes shell keys even on an empty field and leaves other chords alone" do
    field = TextField.new
    {Termisu::Input::Key::LowerA, Termisu::Input::Key::LowerE,
     Termisu::Input::Key::LowerU, Termisu::Input::Key::LowerW}.each do |key|
      field.handle_edit_key(shell_key(key)).should be_true
      field.handle_edit_key(shell_key(key, alt: true)).should be_false
    end
    field.handle_edit_key(shell_key(Termisu::Input::Key::LowerP)).should be_false
    field.value.should be_empty
  end
end

describe "TextField grapheme boundaries" do
  it "moves and deletes whole committed glyphs in either direction" do
    {"e\u0301", "한", "👩‍💻", "👨‍👩‍👧‍👦", "🇰🇷", "\u{0600}7"}.each do |glyph|
      field = TextField.new("a#{glyph}b")
      field.home
      field.move(1)
      field.move(1)
      field.caret.should eq(1 + glyph.size)
      field.move(-1)
      field.caret.should eq(1)
      field.delete
      field.value.should eq("ab")
      field.undo
      field.end_of_line
      field.move(-1)
      field.backspace
      field.value.should eq("ab")
      field.undo
      field.value.should eq("a#{glyph}b")
    end
  end

  it "selects and replaces a whole glyph with shifted arrows" do
    field = TextField.new("a👩‍💻b")
    field.home
    field.move(1)
    field.move(1, selecting: true)
    field.selection_text.should eq("👩‍💻")
    field.insert('Z')
    field.value.should eq("aZb")
    field.undo
    field.value.should eq("a👩‍💻b")
    field.set("🇦X🇧")
    field.home
    field.move(1)
    field.move(1, selecting: true)
    field.insert('Y')
    field.value.should eq("🇦Y🇧")
    field.selection?.should be_false
  end

  it "does not leave an accent behind after a word deletion" do
    field = TextField.new("cafe\u0301")
    field.delete_word_left.should be_true
    field.value.should eq("caf")
    field.undo
    field.value.should eq("cafe\u0301")
  end

  it "snaps a supplied caret and follows a cluster formed by insertion" do
    field = TextField.new
    field.set("e\u0301", caret: 1)
    field.caret.should eq(0)
    field.set("\u0301x")
    field.home
    field.insert('e')
    field.caret.should eq(2)
    field.insert('Z')
    field.value.should eq("eZ\u0301x")
  end

  it "keeps the caret outside clusters joined by deletion" do
    field = TextField.new("🇦X🇧")
    field.home
    field.move(1)
    field.delete
    field.value.should eq("🇦🇧")
    field.caret.should eq(2)
    field.undo
    field.move(1)
    field.backspace
    field.value.should eq("🇦🇧")
    field.caret.should eq(2)
  end

  it "includes a word's combining marks in a double-click selection" do
    field = TextField.new("cafe\u0301")
    field.home
    field.render(Screen.new(MemoryBackend.new(20, 2)), 0, 0, 20, true, Theme.text, Theme.bg)
    field.select_word_at(0, 0).should be_true
    field.selection_text.should eq("cafe\u0301")
  end
end

describe "TextField streamed insertion" do
  it "keeps consecutive inserted characters before an untouched combining suffix" do
    field = TextField.new("🇧")
    field.home
    "🇦X".each_char { |char| field.insert(char) }
    field.value.should eq("🇦X🇧")
    field.undo
    "🇦Y".each_char { |char| field.insert(char) }
    field.value.should eq("🇦Y🇧")
    field.set("\u0301")
    field.home
    "eX".each_char { |char| field.insert(char) }
    field.value.should eq("eX\u0301")
    field.caret.should eq(3)
    field.backspace
    field.value.should eq("e")
    field.undo
    field.value.should eq("eX\u0301")
    field.home
    field.caret.should eq(0)
  end
end

describe "TextField resolved caret" do
  it "resolves Home and pointer selection before using an insertion offset" do
    field = TextField.new("long 🇧x")
    field.home
    field.move(5)
    field.insert('🇦')
    field.caret.should eq(7)
    field.home
    field.caret.should eq(0)

    field.set("🇧")
    field.home
    field.insert('🇦')
    backend = MemoryBackend.new(20, 2)
    field.render(Screen.new(backend), 0, 0, 20, true, Theme.text, Theme.bg)
    backend.cluster_row(0).should contain("🇦🇧")
    field.click_to_cursor(0, 0, selecting: true).should be_true
    field.selection_text.should eq("🇦🇧")
  end
end

describe "TextField pointer geometry after scrolling out of view" do
  it "stops accepting pointer input until the field is drawn again" do
    field = TextField.new("authored value")
    screen = Screen.new(MemoryBackend.new(40, 4))
    field.render(screen, 3, 1, 20, true, Theme.text, Theme.bg)
    field.click_to_cursor(5, 1).should be_true
    caret = field.caret
    field.forget_geometry
    field.hit?(5, 1).should be_false
    field.select_word_at(5, 1).should be_false
    field.selection?.should be_false
    field.click_to_cursor(5, 1).should be_false
    field.caret.should eq(caret)
    field.render(screen, 3, 2, 20, true, Theme.text, Theme.bg)
    field.click_to_cursor(5, 2).should be_true
    field.render(screen, 3, 2, 0, true, Theme.text, Theme.bg)
    field.hit?(5, 2).should be_false
    field.select_word_at(5, 2).should be_false
  end
end

describe "TextField pointer state" do
  it "drops the previous word hit on replacement, edits and undo" do
    field = TextField.new("old value")
    screen = Screen.new(MemoryBackend.new(20, 2))
    press = -> {
      field.render(screen, 0, 0, 20, false, Theme.text, Theme.bg)
      field.click_to_cursor(1, 0).should be_true
      field.@word_press.should_not be_nil
    }
    press.call
    field.set("new value")
    field.@word_press.should be_nil
    press.call
    field.insert('x')
    field.@word_press.should be_nil
    press.call
    field.undo
    field.@word_press.should be_nil
    field.value.should eq("new value")
    press.call
    field.value = "a b"
    field.select_word_at(1, 0).should be_false
  end
end

describe Gori::Tui::TextField do
  it "checks blank values without trimming a long field" do
    field = TextField.new("\t\u3000 ")
    field.blank?.should be_true
    field.value = " " + "a" * 50_000 + " "
    field.blank?.should be_false
  end

  it "keeps a snapped selection anchor across word and endpoint motions" do
    field = TextField.new("\u0301 다")
    field.home
    field.insert('a')
    field.end_of_line(selecting: true)
    field.selection_text.should eq(" 다")
    field.word_left(selecting: true)
    field.selection_text.should eq(" ")
    field.home(selecting: true)
    field.selection_text.should eq("a\u0301")
  end

  it "selects complete accented words on double click" do
    field = TextField.new("e\u0301cho tail")
    field.render(Screen.new(MemoryBackend.new(20, 1)), 0, 0, 20, false, Theme.text, Theme.bg)
    field.select_word_at(1, 0).should be_true
    field.selection_text.should eq("e\u0301cho")
  end
end

describe Gori::Tui::TextField do
  it "ignores history commands until the current value has been edited" do
    field = TextField.new("original")
    field.undo
    field.insert('x')
    field.undo
    field.set("new")
    field.redo
    field.undo
    field.value.should eq("new")
    field.insert('!')
    field.undo
    field.value.should eq("new")
  end
end

describe Gori::Tui::TextField do
  it "resnaps the same caret after the field value changes" do
    field = TextField.new("한글")
    field.home
    field.move(1)
    field.caret.should eq(1)
    field.value = "e\u0301x"
    field.caret.should eq(2)
    field.caret.should eq(2)
    field.value = "가나"
    field.caret.should eq(1)
  end
end
