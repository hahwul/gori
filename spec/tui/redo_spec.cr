require "../support/tui_contract"

include Gori::Tui

# Redo, and the inputs `^Z` did not reach: TARGET, the one-line fields and the byte editor.

private CTRL       = Termisu::Input::Modifier::Ctrl
private CTRL_SHIFT = Termisu::Input::Modifier::Ctrl | Termisu::Input::Modifier::Shift

private def undo_key : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, CTRL)
end

private def redo_key : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, CTRL_SHIFT)
end

private def char_key(c : Char) : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), Termisu::Input::Modifier::None, c)
end

private def body_request : RepeaterView
  view = RepeaterView.new
  view.restore("https://h.test", "POST /x HTTP/1.1\r\nHost: h.test\r\nContent-Length: 2\r\n\r\nhi", false, true)
  view.focus_pane(:request)
  view.goto_request_line(5)
  view.edit_end
  view
end

describe "TextArea redo" do
  it "puts back each edit undo took, bytes and caret, until a new edit" do
    area = TextArea.new("a\r\nb\nc")
    states = [area.wire_text]
    area.place_cursor(1, 1)
    area.insert('x')
    states << area.wire_text
    area.insert_newline
    states << area.wire_text
    area.replace_from_outside("whole\r\nnew")
    states << area.wire_text

    3.downto(1) do |i|
      area.undo.should be_true
      area.wire_text.should eq(states[i - 1])
    end
    area.undo.should be_false
    1.upto(3) do |i|
      area.redo.should be_true
      area.wire_text.should eq(states[i])
    end
    area.redo.should be_false

    area.undo
    area.insert('!')
    area.redoable?.should be_false
    area.redo.should be_false
  end

  it "has nothing to redo in a document loaded over the old one" do
    area = TextArea.new("one")
    area.insert('x')
    area.undo
    area.set_text("two")
    area.redo.should be_false
    area.wire_text.should eq("two")
  end

  # The Content-Length a body edit reflects is folded into that edit's step, on both ways.
  it "redoes a body edit with its Content-Length" do
    view = body_request
    view.edit_insert('!')
    view.edit_home
    view.edit_end
    view.edit_insert('?')
    after = view.request_text
    after.should contain("Content-Length: 4")
    2.times { view.edit_undo.should be_true }
    view.request_text.should contain("Content-Length: 2")
    view.edit_undo(redo: true).should be_true
    view.request_text.should contain("Content-Length: 3")
    view.edit_undo(redo: true).should be_true
    view.request_text.should eq(after)
    view.edit_undo(redo: true).should be_false
  end
end

describe "TARGET undo" do
  it "steps the URL and the SNI apart, in INSERT and in READ" do
    [RepeaterView.new, FuzzerView.new].each do |view|
      view.is_a?(RepeaterView) ? view.restore("https://a.test", "GET / HTTP/1.1\r\n\r\n", false, true) : view.load_request("https://a.test", "GET / HTTP/1.1\r\n\r\n", false, "")
      view.focus_pane(:target)
      "/api".each_char { |c| view.target_insert(c) }
      view.target.should eq("https://a.test/api")
      view.target_undo.should be_true
      view.target.should eq("https://a.test")
      view.target_undo.should be_false
      view.target_undo(redo: true).should be_true
      view.target.should eq("https://a.test/api")
      view.target_undo(redo: true).should be_false
      view.dirty?.should be_true
    end
  end
end

describe "HexEdit undo" do
  it "takes back a whole typed byte, a deletion and an insertion, and redoes them" do
    h = HexEdit.new("AB".to_slice)
    "48".each_char { |c| h.handle_key(char_key(c)).should be_true }
    h.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Delete)).should be_true
    h.insert_byte
    h.to_bytes.should eq(Bytes[0x48, 0x00])
    states = [Bytes[0x48], "HB".to_slice, "AB".to_slice]
    states.each do |bytes|
      h.handle_key(undo_key).should be_true
      h.to_bytes.should eq(bytes)
    end
    h.nib.should eq(0)
    h.handle_key(undo_key).should be_false
    3.times { h.handle_key(redo_key).should be_true }
    h.to_bytes.should eq(Bytes[0x48, 0x00])
    h.handle_key(redo_key).should be_false
  end

  it "takes back a byte typed at the end, and keeps two halves apart after a move" do
    h = HexEdit.new(Bytes.empty)
    "4142".each_char { |c| h.handle_key(char_key(c)) }
    String.new(h.to_bytes).should eq("AB")
    h.undo
    String.new(h.to_bytes).should eq("A")
    h.undo
    h.len.should eq(0)

    h = HexEdit.new("A".to_slice)
    h.set_nibble(5)
    h.move_left
    h.move_right
    h.set_nibble(2)
    h.undo
    h.to_bytes.should eq(Bytes[0x51])
  end
end

describe "editor.redo" do
  it "reaches every editor pane through the shell's one route" do
    TuiContract.with_session("editor-redo") do |session|
      host = TuiContract::Host.new(session)
      host.tab = :repeater
      rep = RepeaterController.new(host)
      rep.repeater_new
      view = rep.current_view.not_nil!
      view.focus_pane(:request)
      before = view.request_text
      rep.editor_undo.should be_false
      view.edit_insert('Z')
      after = view.request_text
      rep.editor_undo.should be_true
      view.request_text.should eq(before)
      rep.editor_undo(redo: true).should be_true
      view.request_text.should eq(after)
      rep.editor_undo(redo: true).should be_false
    end
  end

  # ^Z over the REQUEST pane used to step the text editor hidden under the byte dump.
  it "keeps ^Z in the pane that is drawn when the request shows bytes" do
    TuiContract.with_session("editor-redo-hex") do |session|
      host = TuiContract::Host.new(session)
      host.tab = :repeater
      rep = RepeaterController.new(host)
      rep.repeater_new
      view = rep.current_view.not_nil!
      view.focus_pane(:request)
      view.edit_insert('Z')
      view.toggle_request_hex
      view.request_hex?.should be_true
      bytes = -> { view.@req_hex_edit.not_nil!.to_bytes }
      before = bytes.call
      rep.handle_body_key(undo_key).should be_true
      bytes.call.should eq(before)
      rep.handle_body_key(char_key('4'))
      bytes.call.should_not eq(before)
      rep.handle_body_key(undo_key)
      bytes.call.should eq(before)
      rep.handle_body_key(redo_key).should be_true
      bytes.call.should_not eq(before)
    end
  end

  it "leaves ^⇧Z in INSERT to the keymap, where editor.redo answers it" do
    TuiContract.with_session("editor-redo-ins") do |session|
      host = TuiContract::Host.new(session)
      host.tab = :notes
      notes = NotesController.new(host)
      notes.editor_enter_insert
      "ab".each_char { |c| notes.handle_body_key(char_key(c)) }
      notes.handle_body_key(undo_key).should be_true
      notes.view.current_text.should eq("")
      notes.handle_body_key(redo_key).should be_false
      notes.editor_undo(redo: true).should be_true
      notes.view.current_text.should eq("ab")
    end
  end
end

describe "one-line inputs" do
  it "undoes the sub-tab filter, a completion included" do
    TuiContract.with_session("filter-undo") do |session|
      host = TuiContract::Host.new(session)
      host.tab = :repeater
      rep = RepeaterController.new(host)
      2.times { rep.repeater_new }
      rep.start_subtab_filter
      "ho".each_char { |c| rep.handle_subtab_filter_key(char_key(c)) }
      rep.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key::Tab))
      rep.@subtab_filter.should eq("host:")
      rep.handle_subtab_filter_key(undo_key)
      rep.@subtab_filter.should eq("ho")
      rep.handle_subtab_filter_key(undo_key)
      rep.@subtab_filter.should eq("")
      2.times { rep.handle_subtab_filter_key(redo_key) }
      rep.@subtab_filter.should eq("host:")
    end
  end

  it "undoes the marker CHAIN, a completion included" do
    pane = ChainPane.new
    pane.load("")
    "ba".each_char { |c| pane.handle_key(char_key(c)) }
    pane.handle_key(undo_key).should be_true
    pane.chain.should eq("")
    pane.handle_key(redo_key).should be_true
    pane.chain.should eq("ba")
  end

  it "undoes a Settings text field, and leaves a toggle alone" do
    form = SettingsView.new
    form.reload(:editor)
    seed = form.@values[0]
    "zz".each_char { |c| form.insert(c) }
    form.edit(:undo)
    form.@values[0].should eq(seed)
    form.edit(:redo)
    form.@values[0].should eq(seed + "zz")
    form.set_field(1)
    toggled = form.@values[1]
    form.edit(:undo)
    form.@values[1].should eq(toggled)
  end

  it "undoes the Help search" do
    help = HelpView.new
    help.handle_search_key(char_key('/'), :shortcuts)
    "send".each_char { |c| help.handle_search_key(char_key(c)) }
    help.handle_search_key(undo_key).should be_true
    help.@search_query.should eq("")
    help.handle_search_key(redo_key).should be_true
    help.@search_query.should eq("send")
  end
end
