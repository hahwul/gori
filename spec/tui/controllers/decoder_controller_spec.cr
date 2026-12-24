require "../../spec_helper"
require "../../support/fake_host"
require "file_utils"

include Gori::Tui

private DECODER_CTL_CA = File.tempname("gori-decoder-ctl-ca")
Spec.after_suite { FileUtils.rm_rf(DECODER_CTL_CA) }

private def with_decoder_controller(&)
  root = File.tempname("gori-decoder-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("decoder")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(DECODER_CTL_CA), Gori::Verbs.registry, project)
  begin
    yield DecoderController.new(FakeHost.new(session))
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# `Send selection to → Decoder` appended a conversion beside the blank one the tab opens
# with, and a conversion with text and no chain was labelled `empty`: the strip read
# `1:empty  2:empty` with 35 bytes in the second.
describe "DecoderController#decoder_from_text" do
  it "fills the blank conversion instead of leaving it behind" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("Date: Wed, 11 Nov 2026")
      ctl.subtab_labels.should eq(["1:Date: Wed, 11 Nov 2…"])
      ctl.decoder_from_text("second")
      ctl.subtab_labels.should eq(["1:Date: Wed, 11 Nov 2…", "2:second"])
    end
  end

  it "appends beside a conversion that holds a chain or a name" do
    with_decoder_controller do |ctl|
      ctl.load_chain("b64", "base64")
      ctl.decoder_from_text("abc")
      ctl.subtab_labels.size.should eq(2)
    end
  end

  it "appends beside whitespace the operator typed, and beside an input they can undo back to" do
    with_decoder_controller do |ctl|
      ctl.editor_enter_insert.should be_true
      ctl.paste_text("  ").should be_true
      ctl.decoder_from_text("abc")
      ctl.subtab_labels.should eq(["1:empty", "2:abc"])

      ctl.decoder_new
      ctl.editor_enter_insert.should be_true
      ctl.paste_text("x").should be_true
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace))
      ctl.decoder_from_text("def")
      ctl.subtab_labels.should eq(["1:empty", "2:abc", "3:empty", "4:def"])
    end
  end

  it "reads only the front of a long line, and draws control bytes as spaces" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("  a\tb\u0001c" + "x" * 50_000)
      ctl.subtab_labels.should eq(["1:a b c#{"x" * 14}…"])
    end
  end

  it "labels a conversion by its chain first, then its input, then empty" do
    with_decoder_controller do |ctl|
      ctl.subtab_labels.should eq(["1:empty"])
      ctl.decoder_from_text("\n  hello  \nworld")
      ctl.subtab_labels.should eq(["1:hello"])
      ctl.load_chain("b64", "base64")
      ctl.subtab_labels.last.should_not contain("hello")
    end
  end
end

describe "DecoderController undo in READ" do
  it "lets the keymap undo an input replacement" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("before")
      ctl.input_replace_matches("before", "after").should eq(1)
      ctl.input_area.text.should eq("after")

      ctrl_z = Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, Termisu::Input::Modifier::Ctrl)
      ctl.handle_body_key(ctrl_z).should be_false
      ctl.editor_undo.should be_true
      ctl.input_area.text.should eq("before")
    end
  end
end

# CHAIN has no READ mode, so a re-entry that kept it there turned the next letter into a chain
# edit (L#3). A resume lands on INPUT, in READ.
describe "DecoderController#focus_resume" do
  it "leaves CHAIN for INPUT, where a letter is a key and not text" do
    with_decoder_controller do |ctl|
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)) # INPUT → CHAIN
      ctl.body_badge.should eq(:editor)
      ctl.focus_resume
      ctl.body_badge.should eq(:body)
    end
  end
end

# The INPUT editor's READ Home/End ignored ⌃/⌥ and stopped at the line's edge, while INS
# jumped the buffer.
describe "DecoderController ⌃Home/⌃End on the READ input" do
  it "jumps the buffer and extends the READ selection to its end, ⌥ alike" do
    {Termisu::Input::Modifier::Ctrl, Termisu::Input::Modifier::Alt}.each do |mod|
      with_decoder_controller do |ctl|
        ctl.decoder_from_text("first\nmiddle\nlast")
        s = ctl.@sessions[ctl.@idx]
        s.pane.should eq(:input)
        s.input_mode.should eq(InputMode::Read)
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)).should be_true
        2.times { ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Right)) }
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End, mod | Termisu::Input::Modifier::Shift)).should be_true
        ctl.selection_text.should eq("ddle\nlast")

        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Home, mod)).should be_true
        ctl.selection_active?.should be_false
        {s.input.cy, s.input.cx}.should eq({0, 0})
      end
    end
  end
end

# The row holds every window's sub-tabs, and each window read it when the project opened.
describe "DecoderController in two windows on one project" do
  it "saves its own sub-tabs without erasing the other window's" do
    with_decoder_controller do |first|
      second = DecoderController.new(first.@host)
      first.decoder_from_text("work of A")
      first.commit.should be_true
      second.decoder_from_text("work of B")
      second.commit.should be_true
      second.decoder_from_text("more of B")
      second.commit.should be_true
      DecoderController.new(first.@host).@sessions.map(&.input.text).should eq(["work of A", "work of B", "more of B"])
    end
  end

  it "does not bring back a sub-tab the other window closed" do
    with_decoder_controller do |first|
      first.decoder_from_text("keep")
      first.decoder_from_text("close me")
      first.commit.should be_true
      second = DecoderController.new(first.@host)
      first.@host.session.store.set_setting(Gori::Store::DECODER_SESSIONS_KEY, %([{"input":"keep"}])).should be_true
      second.decoder_from_text("new")
      second.commit.should be_true
      DecoderController.new(first.@host).@sessions.map(&.input.text).should eq(["keep", "new"])
    end
  end
end

describe "DecoderController non-editing keys" do
  it "keeps the current output on empty paste, boundary deletes and unavailable undo" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("line\nlast")
      s = ctl.@sessions[ctl.@idx]
      ctl.commit.should be_true
      s.view.goto_output_line(2, s.result)
      ctl.editor_undo.should be_false
      ctl.editor_enter_insert
      ctl.paste_text("").should be_true
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, Termisu::Input::Modifier::Ctrl))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End, Termisu::Input::Modifier::Ctrl))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Delete))
      ctl.@dirty.should be_false
      s.view.output_copy_text(s.result).should eq("last")
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace))
      ctl.@dirty.should be_true
      s.view.output_copy(s.result).should eq("line\nlas")
    end
  end

  it "asks before clearing a blank buffer with undo history" do
    with_decoder_controller do |ctl|
      ctl.editor_enter_insert
      ctl.paste_text("x")
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace))
      ctl.input_area.undoable?.should be_true
      ctl.clear_all
      ctl.@host.as(FakeHost).confirms.last[0].should eq("CLEAR INPUT")
      ctl.input_area.undoable?.should be_false
      ctl.clear_all
      ctl.@host.as(FakeHost).confirms.size.should eq(1)
    end
  end

  it "keeps Shift-Up inside OUTPUT at the top and allows ordinary Up to leave" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("line")
      ctl.focus_last
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up, Termisu::Input::Modifier::Shift))
      ctl.@sessions[ctl.@idx].pane.should eq(:output)
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Up))
      ctl.@sessions[ctl.@idx].pane.should eq(:chain)
    end
  end
end

describe "DecoderController input modes" do
  it "hands an insert selection to READ once and retires it on re-entry" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("abc")
      ctl.editor_enter_insert
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Right, Termisu::Input::Modifier::Shift))
      ctl.set_preedit("한")
      ctl.editor_exit_insert
      ctl.selection_text.should eq("a")
      ctl.input_area.selection?.should be_false
      ctl.input_area.@preedit.should be_empty
      ctl.editor_enter_insert
      ctl.selection_active?.should be_false
      ctl.selection_text.should eq("abc")
    end
  end

  it "clears the insert selection without deleting it on the next keystroke" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("abc")
      ctl.editor_enter_insert
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Right, Termisu::Input::Modifier::Shift))
      ctl.clear_selection
      ctl.selection_active?.should be_false
      ctl.paste_text("X")
      ctl.input_area.text.should eq("aXbc")
    end
  end

  it "drops pending input and field composition on pane changes" do
    with_decoder_controller do |ctl|
      ctl.editor_enter_insert
      ctl.set_preedit("한")
      ctl.pane_advance(1)
      ctl.input_area.@preedit.should be_empty
      ctl.set_preedit("글")
      ctl.focus_last
      ctl.@chain_pre.should be_empty
    end
  end
end

describe "DecoderController field editing" do
  it "moves and erases whole displayed glyphs in both directions" do
    with_decoder_controller do |ctl|
      ctl.load_chain("example", "가e\u0301👩‍💻")
      ctl.pane_advance(1)
      s = ctl.@sessions[ctl.@idx]
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Left))
      s.chain_cx.should eq(3)
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace))
      s.chain.should eq("가👩‍💻")
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Right))
      s.chain_cx.should eq(s.chain.size)
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Left))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Delete))
      s.chain.should eq("가")
    end
  end

  it "honours modified motion and word deletion in the field" do
    with_decoder_controller do |ctl|
      ctl.load_chain("example", "first second")
      ctl.pane_advance(1)
      s = ctl.@sessions[ctl.@idx]
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Left, Termisu::Input::Modifier::Alt))
      s.chain_cx.should eq(6)
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End))
      ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
      s.chain.should eq("first ")
    end
  end

  it "uses character offsets for completion between Unicode neighbours" do
    with_decoder_controller do |ctl|
      ctl.load_chain("example", "한글 | upp, 끝")
      ctl.pane_advance(1)
      3.times { ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Left)) }
      ctl.completing?.should be_true
      ctl.handle_complete_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter))
      ctl.chain_spec.should eq("한글 | upper > 끝")
    end
  end
end

describe "DecoderController session boundaries" do
  it "keeps the picker budget in characters and retains line separators" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("한\n\n" + "글" * 3000)
      extra = ctl.subtab_search_extras.first
      extra.valid_encoding?.should be_true
      extra.size.should eq(TabController::SEARCH_EXTRA_MAX)
      extra.should start_with("한\n\n글")
      extra.should end_with("글")
    end
  end

  it "discards composition when a new sub-tab takes focus" do
    with_decoder_controller do |ctl|
      ctl.editor_enter_insert
      ctl.set_preedit("한")
      ctl.decoder_new
      ctl.jump_subtab(0)
      ctl.input_area.@preedit.should be_empty
    end
  end

  it "clears the confirmed session even if focus changes under the dialog" do
    with_decoder_controller do |ctl|
      ctl.decoder_from_text("first")
      ctl.decoder_from_text("second")
      ctl.@host.as(FakeHost).under_modal = -> { ctl.jump_subtab(0) }
      ctl.clear_all
      ctl.input_area.text.should eq("first")
      ctl.focus_last
      ctl.selection_text.should eq("first")
      ctl.jump_subtab(1)
      ctl.focus_last
      ctl.selection_text.should be_empty
    end
  end
end
