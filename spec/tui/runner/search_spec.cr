require "../../spec_helper"
require "../../support/memory_backend"

include Gori::Tui

describe "find prompt layout" do
  it "keeps the query and replacement inputs visible at compact terminal widths" do
    {40, 55, 80}.each do |width|
      row = Layout.compute(width, 24).status
      {"find › ", "find    › ", "replace › ", "rename tab: ", "tags ×4: ", "go to line: "}.each do |label|
        hints = HintRow.new
        hints.enter("Save", :essential)
        hints.add("Esc", "Cancel", :essential)
        field, fitted = Runner.prompt_row_layout(row, label, hints)
        field.w.should be >= Runner::PROMPT_INPUT_MIN
        (field.right + 1 + fitted.width).should be <= row.right
        backend = MemoryBackend.new(width, 24)
        screen = Screen.new(backend)
        screen.input_line(field.x, field.y, "needle123", 9, "한", Theme.text_bright, Theme.panel, width: field.w)
        hints.draw(screen, field.right + 1, field.y, fitted)
        backend.row(field.y).should contain("needle123한")
        backend.row(field.y).should contain(":Save")
        backend.row(field.y).should contain("Esc:Cancel") if width >= 55
      end
    end
  end
end

# The prompt normally runs inside a terminal-backed Runner. Keep its rendering, event funnel,
# and prompt dispatch while providing a memory screen and only the prompt's initial state.
private class FindPromptRunner < Runner
  getter search_cx : Int32
  getter search_replace_cx : Int32
  property match_buffer = TextArea.new

  def prepare(value : String, caret : Int32, *, replace : Bool = false) : Nil
    @tab_history = TabHistory.new
    @active_tab = :notes
    @focus = :body
    @backend = MemoryBackend.new(40, 24)
    @paste_newline = PasteNewline.new
    @paste_stall = PasteStall.new
    @overlay = OverlayKind::None
    @search_open = true
    @search_target = :notes
    @search_buffer = value
    @search_cx = caret
    @search_replace = replace
    @search_replace_buffer = value
    @search_replace_cx = caret
    @search_preedit = ""
    @search_hits = [] of {Int32, Int32}
  end

  def paint : String
    layout = Layout.compute(40, 24)
    render_search_prompt(Screen.new(@backend), layout.status)
    @backend.as(MemoryBackend).row(layout.status.y)
  end

  def feed(ev : Termisu::Event::Any) : Nil
    handle(ev)
  end

  def press(key : Termisu::Input::Key) : Nil
    handle_search_key(Termisu::Event::Key.new(key))
  end

  private def set_search_hl(q : String) : Nil
    @match_buffer.search_hl = q
  end

  private def search_match_count : Int32
    @match_buffer.match_count(@search_buffer)
  end

  private def handle_mouse(ev : Termisu::Event::Mouse) : Nil
    dispatch_click(Layout.compute(40, 24), ev.x - 1, ev.y - 1)
  end
end

describe "closing the find prompt" do
  it "releases the match array and both input buffers on Escape" do
    runner = FindPromptRunner.allocate
    runner.prepare("x", 1, replace: true)
    runner.match_buffer = TextArea.new("x" * 10_000)
    runner.match_buffer.search_hl = "x"
    hits = runner.@search_hits
    hits.concat(runner.match_buffer.search_hits("x"))
    hits.size.should eq(10_000)

    runner.press(Termisu::Input::Key::Escape)
    runner.@search_hits.should be_empty
    runner.@search_hits.should_not be(hits)
    runner.@search_buffer.should be_empty
    runner.@search_replace_buffer.should be_empty
    runner.match_buffer.@lc_lines.should be_nil
  end
end

describe "find and replace feedback" do
  it "names a replacement refusal inside the visible prompt" do
    {
      {"needle", "needle\xFF", "invalid UTF-8"},
      {"a" * 60_000, "sample", "find too long"},
    }.each do |(query, text, message)|
      runner = FindPromptRunner.allocate
      runner.prepare(query, 0, replace: true)
      runner.match_buffer = TextArea.new(text)
      runner.press(Termisu::Input::Key::Enter)
      runner.paint.should contain(message)

      runner.press(Termisu::Input::Key::Left)
      runner.paint.should contain(":Replace all")
    end
  end
end

describe "replacement editing" do
  it "moves over a whole glyph and honors a modified Backspace" do
    runner = FindPromptRunner.allocate
    runner.prepare("abc ", 4, replace: true)
    "👩‍💻".each_char { |c| runner.feed(Termisu::Event::Key.new(Termisu::Input::Key::Unknown, char: c)) }
    runner.search_replace_cx.should eq(7)
    runner.press(Termisu::Input::Key::Left)
    runner.search_replace_cx.should eq(4)
    runner.feed(Termisu::Event::Key.new(Termisu::Input::Key::Backspace, Termisu::Input::Modifier::Alt))
    runner.search_replace_cx.should eq(0)
  end
end

describe "find prompt pointer input" do
  it "uses the painted scroll offset to position the caret in the query and replacement" do
    value = "0123456789abcdefghijklmnopqrstuvwxyz"
    [false, true].each do |replace|
      runner = FindPromptRunner.allocate
      runner.prepare(value, value.size, replace: replace)
      row = runner.paint
      x = row.index('z').not_nil!
      runner.feed(Termisu::Event::Mouse.new(x + 1, 23, Termisu::Event::Mouse::Button::Left))
      (replace ? runner.search_replace_cx : runner.search_cx).should eq(value.size - 1)
    end
  end

  it "does not remap a click on IME composition to an unrelated committed character" do
    runner = FindPromptRunner.allocate
    runner.prepare("abcdef", 2)
    runner.paint.should contain("no matches")
    runner.feed(Termisu::Event::Preedit.new("한"))
    row = runner.paint
    row.should contain("ab한")
    x = row.index('c').not_nil!
    runner.feed(Termisu::Event::Mouse.new(x + 1, 23, Termisu::Event::Mouse::Button::Left))
    runner.search_cx.should eq(2)
    row = runner.paint
    x = row.index('e', row.index("abcdef").not_nil!).not_nil!
    runner.feed(Termisu::Event::Mouse.new(x + 1, 23, Termisu::Event::Mouse::Button::Left))
    runner.search_cx.should eq(4)
  end
end
