require "../support/tui_contract"

include Gori::Tui

# `LineEdit` — the caret edits the six `/` bars and the issue-form title share: ⌃/⌥←→ by word,
# Home/End, Delete, ⌥⌫. Each bar used to answer the modified arrows with a one-character
# step and the rest with nothing.

private def key(k : Termisu::Input::Key, mods = Termisu::Input::Modifier::None, char : Char? = nil)
  Termisu::Event::Key.new(k, mods, char)
end

private def type_c0_then_a(controller) : String
  "\u001C\u001D\u001E\u001F".each_char do |c|
    controller.handle_query_key(key(Termisu::Input::Key::Unknown, char: c))
  end
  controller.handle_query_key(key(Termisu::Input::Key::LowerA, char: 'a'))
  controller.view.query
end

describe Gori::Tui::LineEdit do
  it "recounts characters when a deletion joins two partial UTF-8 sequences" do
    edited, caret = LineEdit.apply(:delete, "\xc3-\xa9", 1)
    edited.should eq("é")
    edited.size.should eq(1)
    caret.should eq(1)
  end

  it "keeps character indices while crossing multibyte words, spaces and punctuation" do
    word = "한글_a-" * 100
    text = "😀." + word + "　 " + "끝"
    stop = 2 + word.size
    LineEdit.word_left(text, stop + 2).should eq(2)
    LineEdit.word_right(text, 2).should eq(stop + 2)
    LineEdit.word_span(text, 200).should eq({2, stop})
    LineEdit.word_span(text, 0).should eq({0, 2})
    LineEdit.word_span(text, stop).should be_nil
    LineEdit.word_right(text, Int32::MAX).should eq(text.size)
    LineEdit.word_left("", 0).should eq(0)
    LineEdit.word_span("a\xff.끝", 1).should eq({1, 3})
  end

  it "reads the word chords, the line ends, forward delete and the modified backspace" do
    LineEdit.action(key(Termisu::Input::Key::Left, Termisu::Input::Modifier::Ctrl)).should eq(:word_left)
    LineEdit.action(key(Termisu::Input::Key::Right, Termisu::Input::Modifier::Alt)).should eq(:word_right)
    LineEdit.action(key(Termisu::Input::Key::Home)).should eq(:home)
    LineEdit.action(key(Termisu::Input::Key::End)).should eq(:end)
    LineEdit.action(key(Termisu::Input::Key::Delete)).should eq(:delete)
    LineEdit.action(key(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt)).should eq(:delete_word)
    LineEdit.action(key(Termisu::Input::Key::Unknown, Termisu::Input::Modifier::Alt, '\u{7F}')).should eq(:delete_word)
    LineEdit.action(key(Termisu::Input::Key::Left)).should be_nil # the bare arrow is the bar's own
    LineEdit.action(key(Termisu::Input::Key::Backspace)).should be_nil
    LineEdit.action(key(Termisu::Input::Key::LowerA, Termisu::Input::Modifier::None, 'a')).should be_nil
  end

  it "moves by TextField's word rule and edits in place" do
    text = "status:200 host:a.test"
    LineEdit.apply(:word_left, text, text.size).should eq({text, 18}) # before `test`
    LineEdit.apply(:word_left, text, 18).should eq({text, 17})        # the `.` is its own run
    LineEdit.apply(:word_right, text, 0).should eq({text, 6})         # after `status`
    LineEdit.apply(:home, text, 9).should eq({text, 0})
    LineEdit.apply(:end, text, 9).should eq({text, text.size})
    LineEdit.apply(:delete, "abc", 1).should eq({"ac", 1})
    LineEdit.apply(:delete, "abc", 3).should eq({"abc", 3}) # nothing after the caret
    LineEdit.apply(:delete_word, "status:200 host", 15).should eq({"status:200 ", 11})
    LineEdit.apply(:delete_word, "abc", 0).should eq({"abc", 0})
  end

  it "selects whole graphemes without borrowing letters from adjacent punctuation" do
    text = "x\u0301y! 한글"
    (0..2).each { |i| LineEdit.word_span(text, i).should eq({0, 3}) }
    LineEdit.word_span(text, 3).should eq({3, 4})
    LineEdit.word_span(text, 4).should be_nil
    LineEdit.word_span(text, 5).should eq({5, 7})
    LineEdit.word_span(text, 7).should be_nil
    LineEdit.word_span("👩‍💻", 1).should eq({0, 3})
  end

  it "deletes whole glyphs and keeps word motions on their boundaries" do
    glyph = "e\u0301"
    text = "#{glyph}!"
    LineEdit.apply(:delete, text, 0).should eq({"!", 0})
    LineEdit.apply(:word_right, text, 0).should eq({text, glyph.size})
    LineEdit.apply(:word_left, glyph, glyph.size).should eq({glyph, 0})
    LineEdit.apply(:delete_word, glyph, glyph.size).should eq({"", 0})
  end

  it "keeps the caret outside a cluster formed by deleting its separator" do
    LineEdit.apply(:backspace, "🇰x🇷", 2).should eq({"🇰🇷", 2})
    LineEdit.apply(:delete, "🇰x🇷", 1).should eq({"🇰🇷", 2})
  end

  it "distinguishes mutations from motions" do
    LineEdit.mutating?(:backspace).should be_true
    LineEdit.mutating?(:delete).should be_true
    LineEdit.mutating?(:delete_word).should be_true
    LineEdit.mutating?(:delete_to_start).should be_true
    LineEdit.mutating?(:word_left).should be_false
    LineEdit.mutating?(:home).should be_false
  end
end

# #1379: the shell's line keys. A bar that is editing takes every key ahead of the keymap, so
# these shadow no tab chord while it has the caret.
describe "LineEdit shell keys" do
  ctrl = Termisu::Input::Modifier::Ctrl

  it "reads ^A ^E ^U ^W as line start, line end, delete to start and delete word" do
    LineEdit.action(key(Termisu::Input::Key::LowerA, ctrl)).should eq(:home)
    LineEdit.action(key(Termisu::Input::Key::LowerE, ctrl)).should eq(:end)
    LineEdit.action(key(Termisu::Input::Key::LowerU, ctrl)).should eq(:delete_to_start)
    LineEdit.action(key(Termisu::Input::Key::LowerW, ctrl)).should eq(:delete_word)
    LineEdit.action(key(Termisu::Input::Key::LowerU, Termisu::Input::Modifier::Alt)).should be_nil
    LineEdit.action(key(Termisu::Input::Key::LowerU, Termisu::Input::Modifier::None, 'u')).should be_nil
  end

  it "deletes from the caret back to the start of the line" do
    LineEdit.apply(:delete_to_start, "status:200 host:a", 11).should eq({"host:a", 0})
    LineEdit.apply(:delete_to_start, "abc", 0).should eq({"abc", 0})
  end

  it "edits the History bar, and keeps ^W off the sub-tab close while it does" do
    TuiContract.with_session("line-edit-shell") do |session|
      TuiContract.each_controller(session) do |controller, _host|
        next unless controller.is_a?(HistoryController)
        view = controller.view
        view.start_query
        "status:200 host:a".each_char { |c| view.query_insert(c) }
        controller.handle_query_key(key(Termisu::Input::Key::LowerW, ctrl)).should be_true
        view.query.should eq("status:200 host:")
        controller.handle_query_key(key(Termisu::Input::Key::LowerA, ctrl))
        controller.handle_query_key(key(Termisu::Input::Key::Delete))
        view.query.should eq("tatus:200 host:")
        controller.handle_query_key(key(Termisu::Input::Key::LowerE, ctrl))
        controller.handle_query_key(key(Termisu::Input::Key::LowerU, ctrl))
        view.query.should eq("")
        view.querying?.should be_true
      end
    end
  end
end

describe "the `/` bars take LineEdit" do
  it "moves and erases by the same glyphs the filter bar draws" do
    {"한", "👩‍💻", "e\u0301"}.each do |glyph|
      view = SitemapView.new
      view.start_query
      "a#{glyph}b".each_char { |c| view.query_insert(c) }
      2.times { view.query_move(-1) }
      view.query_insert('x')
      view.query.should eq("ax#{glyph}b")
      view.query_move(1)
      view.query_backspace
      view.query.should eq("axb")
    end
  end

  it "moves the History bar's caret by word, jumps to its ends, and deletes forward" do
    TuiContract.with_session("line-edit-history") do |session|
      TuiContract.each_controller(session) do |controller, _host|
        next unless controller.is_a?(HistoryController)
        view = controller.view
        view.start_query
        "status:200 host:a".each_char { |c| view.query_insert(c) }
        controller.handle_query_key(key(Termisu::Input::Key::Left, Termisu::Input::Modifier::Ctrl)).should be_true
        view.query.should eq("status:200 host:a")
        controller.handle_query_key(key(Termisu::Input::Key::Home))
        controller.handle_query_key(key(Termisu::Input::Key::Delete))
        view.query.should eq("tatus:200 host:a")
        controller.handle_query_key(key(Termisu::Input::Key::End))
        controller.handle_query_key(key(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
        view.query.should eq("tatus:200 host:")
      end
    end
  end

  it "edits the Issues, Probe and Intercept bars the same way" do
    TuiContract.with_session("line-edit-bars") do |session|
      TuiContract.each_controller(session) do |controller, _host|
        case controller
        when IssuesController, ProbeController
          v = controller.view
          v.start_query
          "sev:high title".each_char { |c| v.query_insert(c) }
          controller.handle_query_key(key(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
          v.query.should eq("sev:high ")
          controller.handle_query_key(key(Termisu::Input::Key::Home))
          controller.handle_query_key(key(Termisu::Input::Key::Delete))
          v.query.should eq("ev:high ")
        when InterceptController
          v = controller.view
          v.start_query(session.store)
          "host:a method:GET".each_char { |c| v.query_insert(c) }
          controller.handle_query_key(key(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
          v.query.should eq("host:a method:")
        end
      end
    end
  end

  # ^\ ^] ^^ ^_ (and ^/ on xterm, 0x1F) reach the bars as `Key::Unknown` carrying the raw C0
  # char and NO ctrl flag, so a `!ev.ctrl?` guard alone typed them into the query.
  it "refuses a raw C0 control char that arrives without a ctrl flag" do
    TuiContract.with_session("line-edit-c0") do |session|
      seen = 0
      TuiContract.each_controller(session) do |controller, _host|
        case controller
        when HistoryController, IssuesController, ProbeController
          controller.view.start_query
          type_c0_then_a(controller).should eq("a")
          seen += 1
        when InterceptController
          controller.view.start_query(session.store)
          type_c0_then_a(controller).should eq("a")
          seen += 1
        end
      end
      seen.should eq(4)
    end
  end
end

describe "LineEdit.typed_char" do
  it "refuses C0 and DEL but types a C1 char such as NEL" do
    ev = ->(c : Char) { Termisu::Event::Key.new(Termisu::Input::Key::Unknown, Termisu::Input::Modifier::None, c) }
    LineEdit.typed_char(ev.call('\u{1F}')).should be_nil
    LineEdit.typed_char(ev.call('\u{7F}')).should be_nil
    LineEdit.typed_char(ev.call('\u{85}')).should eq('\u{85}')
    LineEdit.typed_char(ev.call('한')).should eq('한')
  end
end

# `QueryBarEdit` owns the plumbing of all six bars; what an edit SETTLES stays each bar's own,
# through the hooks. These pin the settle differences no other spec reaches.
describe "QueryBarEdit's per-bar hooks" do
  it "leaves Sitemap's and Intercept's open dropdown alone on a LineEdit action, unlike a caret move" do
    [SitemapView.new, InterceptView.new].each do |v|
      v.start_query
      "zzz met".each_char { |c| v.query_insert(c) }
      v.popup_down
      v.popup_open?.should be_true # offering `method:`
      v.query_edit(:home)          # caret now on `zzz`, which completes to nothing
      v.popup_open?.should be_true
      v.query_move(0) # a bare caret step re-syncs, and an empty candidate set shuts it
      v.popup_open?.should be_false
    end
  end

  it "completes Sitemap's bar over the space-delimited word, not the QL cursor" do
    v = SitemapView.new
    v.start_query
    %(host:"a me).each_char { |c| v.query_insert(c) }
    v.query_complete.should be_true
    v.query.should eq(%(host:"a method:))
  end

  it "drops Evidence's IME composition on Enter" do
    v = EvidenceView.new
    v.start_query
    v.set_preedit("zq")
    shown = MemoryBackend.new(60, 6)
    v.render(Screen.new(shown), Rect.new(0, 0, 60, 6), true)
    shown.contains?("zq").should be_true
    v.stop_query
    v.start_query
    back = MemoryBackend.new(60, 6)
    v.render(Screen.new(back), Rect.new(0, 0, 60, 6), true)
    back.contains?("zq").should be_false
  end

  it "reopens History's query with its committed text and no old composition" do
    v = HistoryView.new
    v.start_query
    "example".each_char { |c| v.query_insert(c) }
    v.set_preedit("zq")
    area = Rect.new(0, 0, 80, 10)
    shown = MemoryBackend.new(area.w, area.h)
    v.render_list(Screen.new(shown), area)
    shown.contains?("examplezq").should be_true

    v.stop_query
    v.start_query
    back = MemoryBackend.new(area.w, area.h)
    v.render_list(Screen.new(back), area)
    v.query.should eq("example")
    back.contains?("example").should be_true
    back.contains?("zq").should be_false
  end
end

describe Gori::Tui::LineEdit do
  it "steps from the far edge of a compound glyph" do
    line = "한e\u0301글"
    LineEdit.apply(:left, line, 2).should eq({line, 1})
    LineEdit.apply(:right, line, 2).should eq({line, 4})
    LineEdit.apply(:home, line, 2).should eq({line, 0})
    LineEdit.apply(:end, line, 2).should eq({line, 4})
  end
end

private class RecallBar
  include Gori::Tui::QueryBarEdit

  getter edits = 0
  getter query : String = ""
  @qcx = 0
  @querying = false
  @preedit = ""

  def query_edited : Nil
    @edits += 1
  end

  def query_caret_moved : Nil
  end
end

describe Gori::Tui::QueryBarEdit do
  it "brings back the filter Esc dropped, into an empty bar only" do
    bar = RecallBar.new
    bar.start_query
    bar.recall_query.should be_false # nothing yet
    "host:a".each_char { |c| bar.query_insert(c) }
    bar.recall_query.should be_false # not over text
    bar.cancel_query
    bar.query.should eq("")

    bar.start_query
    edits = bar.edits
    bar.recall_query?.should be_true
    bar.recall_query.should be_true
    bar.query.should eq("host:a")
    bar.edits.should eq(edits + 1) # the bar settles it as any edit
    bar.query_insert('b')          # the caret is at its end
    bar.query.should eq("host:ab")
  end

  it "keeps the applied filter when the bar was emptied by hand first" do
    bar = RecallBar.new
    bar.start_query
    "x".each_char { |c| bar.query_insert(c) }
    bar.stop_query
    bar.start_query
    bar.query_backspace
    bar.cancel_query
    bar.start_query
    bar.recall_query
    bar.query.should eq("x")
  end
end
