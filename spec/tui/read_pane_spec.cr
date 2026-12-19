require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# `ReadPane` is the one home for a scrollable read-only text pane: the ReadCursor, both scroll
# axes, the last drawn height, the draw (gutter / h-slice / selection band / block caret / scroll
# gauge) and every gesture. It was extracted from three hand-rolled copies (Decoder OUTPUT,
# Fuzzer RESULT detail, History detail) whose drift was already a bug — see the class comment —
# and it is what six read-only-but-unselectable panes are being built on.
private def pane_source(n : Int32) : Array(String)
  (0...n).map { |i| i == 3 ? "LONG#{"." * 60}TAIL" : "line#{i} word#{i}" }
end

# The backend is one column WIDER than the rect: `Frame.scroll_gauge` rides the border column
# immediately right of the content (real callers pass `card.inset(1, 1)`), so a rect flush to the
# backend's edge would push the gauge off-grid and silently drop it from every assertion.
private def render_pane(pane : ReadPane, w = 40, h = 6, focused = true,
                        styled_at : (Int32 -> Highlight::Line)? = nil) : MemoryBackend
  b = MemoryBackend.new(w + 1, h)
  pane.render(Screen.new(b), Rect.new(0, 0, w, h), focused, styled_at)
  b
end

describe Gori::Tui::ReadPane do
  describe "source" do
    # The whole reason the API is `(size, line_at)` and not `Array(String)`: the Intercept
    # preview reads through a `Highlight::Windowed` over a multi-MiB body, and a render that
    # touched every line would stall the UI fiber. Pin that a frame is viewport-bounded.
    it "only asks for the lines it draws" do
      asked = [] of Int32
      pane = ReadPane.new
      pane.source(5_000, ->(i : Int32) { asked << i; "line#{i}" })
      render_pane(pane, h: 6)
      asked.uniq.size.should be <= 12 # 6 drawn rows, each read for the draw + the width clamp
      asked.max.should be < 20        # never walks past the window
    end

    it "reports its size and answers out-of-range lines as empty" do
      pane = ReadPane.new
      pane.source(pane_source(4))
      pane.size.should eq(4)
      pane.empty?.should be_false
      pane.line(-1).should eq("")
      pane.line(9).should eq("")
      ReadPane.new.empty?.should be_true
    end
  end

  describe "render" do
    it "draws the window from the scroll offset, with numbers when the gutter is on" do
      pane = ReadPane.new(gutter: true)
      pane.source(pane_source(20))
      b = render_pane(pane, h: 4)
      b.row(0).should contain("1") # 1-based gutter for line index 0
      b.contains?("line0").should be_true
      b.contains?("line3").should be_false # below the 4-row fold (line 3 is the long one)

      12.times { pane.scroll_view(1) }
      pane.scroll.should eq(12)
      b2 = render_pane(pane, h: 4)
      b2.contains?("line0").should be_false
      b2.contains?("line15").should be_true # window 12..15, clamped at size - h = 16
    end

    # `styled_at` is colour ONLY: `Highlight`'s cardinal rule is that a styled line's span texts
    # concatenate back to the plain line, and the component leans on that — the block caret paints
    # `plain[cx]`, which is the glyph on screen precisely because the two agree.
    it "colours the row from styled_at while the caret and the copy read the plain line" do
      pane = ReadPane.new
      pane.source(["plain text here"])
      styled = ->(_i : Int32) {
        [Highlight::Span.new("plain ", Theme.red), Highlight::Span.new("text here", Theme.green)] of Highlight::Span
      }
      b = render_pane(pane, styled_at: styled)
      b.contains?("plain text here").should be_true
      b.fg_grid[0][8].should eq(Theme.green) # inside the second span
      b.fg_grid[0][2].should eq(Theme.red)   # inside the first, minus the caret cell at 0
      pane.copy_text.should eq("plain text here")
    end

    it "leaves the gauge off a pane that fits and on one that overflows" do
      short = ReadPane.new
      short.source(pane_source(3))
      render_pane(short, h: 8).contains?("┃").should be_false

      tall = ReadPane.new
      tall.source(pane_source(80))
      render_pane(tall, h: 8).contains?("┃").should be_true
    end
  end

  describe "keyboard" do
    # A ⇧step keeps the column, so one press takes exactly one line (caret from (1,0) to (2,0))
    # — the same place a plain ↓ lands. See `ReadCursor#move`: the EOL snap this replaced took
    # TWO lines per press going down and NOTHING at all going up.
    it "moves the caret and grows a selection on ⇧ vertical steps" do
      pane = ReadPane.new
      pane.source(pane_source(10))
      pane.move(1, 0)
      pane.copy_text.should eq("line1 word1") # no selection → the caret's line
      pane.move(1, 0, selecting: true)
      pane.selection?.should be_true
      pane.copy_text.should eq("line1 word1\n")
      pane.move(1, 0, selecting: true)
      pane.copy_text.should eq("line1 word1\nline2 word2\n")
    end

    # ⇧↑ used to select nothing at all here: no band was painted and `y` copied one newline.
    it "grows a selection UPWARD on a ⇧ vertical step" do
      pane = ReadPane.new
      pane.source(pane_source(10))
      3.times { pane.move(1, 0) }
      pane.move(-1, 0, selecting: true)
      pane.selection?.should be_true
      pane.copy_text.should eq("line2 word2\n")
      pane.cursor.highlight_spans(pane_source(10)).should_not be_empty
    end

    it "selects the current line and clears it" do
      pane = ReadPane.new
      pane.source(pane_source(5))
      pane.move(2, 0)
      pane.select_line
      pane.selection?.should be_true
      pane.copy_text.should eq("line2 word2")
      pane.clear_selection
      pane.selection?.should be_false
    end

    it "handles Home / End / PageUp / PageDown, with ⇧ extending" do
      pane = ReadPane.new
      pane.source(pane_source(40))
      render_pane(pane, h: 6) # the pane learns its height, so a page is a real screenful

      pane.motion_key(key(Termisu::Input::Key::PageDown)).should be_true
      pane.cursor.cy.should be > 0
      pane.motion_key(key(Termisu::Input::Key::PageUp)).should be_true
      pane.cursor.cy.should eq(0)

      pane.motion_key(key(Termisu::Input::Key::End)).should be_true
      pane.cursor.cx.should eq("line0 word0".size)
      pane.motion_key(key(Termisu::Input::Key::Home, shift: true)).should be_true
      pane.selection?.should be_true # ⇧Home from EOL selects the line's text
      pane.copy_text.should eq("line0 word0")

      pane.motion_key(key(Termisu::Input::Key::LowerA)).should be_false # not a motion key
    end

    # ⌃/⌥ + Home/End stopped at the line's edge, as in every READ editor before; the editors and
    # the Repeater's response take the buffer's.
    it "jumps the buffer on a modified Home / End, with ⇧ extending" do
      {Termisu::Input::Modifier::Ctrl, Termisu::Input::Modifier::Alt}.each do |mod|
        pane = ReadPane.new
        pane.source(pane_source(5))
        render_pane(pane, h: 6)
        pane.cursor.move_to(1, 0)
        pane.motion_key(Termisu::Event::Key.new(Termisu::Input::Key::End, mod | Termisu::Input::Modifier::Shift)).should be_true
        {pane.cursor.cy, pane.cursor.cx}.should eq({4, "line4 word4".size})
        pane.copy_text.should start_with("line1 word1\n")
        pane.motion_key(Termisu::Event::Key.new(Termisu::Input::Key::Home, mod)).should be_true
        {pane.cursor.cy, pane.cursor.cx}.should eq({0, 0})
        pane.selection?.should be_false
      end
    end

    it "copies every line for the whole-pane fallback" do
      pane = ReadPane.new
      pane.source(["a", "b", "c"])
      pane.copy_all.should eq("a\nb\nc")
      ReadPane.new.copy_all.should eq("")
    end
  end

  describe "#scroll_view" do
    # The drift the extraction closed: the two hand-rolled copies disagreed about WHICH line the
    # column is clamped against, and the one that read the line the caret was leaving indexed a
    # position its own `cy` clamp had just ruled out of range.
    it "clamps the caret into the new window and measures the column against the line it lands on" do
      pane = ReadPane.new
      pane.source(pane_source(40))
      render_pane(pane, h: 6)
      pane.motion_key(key(Termisu::Input::Key::End)) # caret at EOL of a long-ish line
      long_cx = pane.cursor.cx

      pane.scroll_view(20)
      pane.cursor.cy.should be >= pane.scroll
      pane.cursor.cy.should be < pane.scroll + 6
      pane.cursor.cx.should be <= pane.line(pane.cursor.cy).size
      pane.cursor.cx.should be <= long_cx
    end

    it "is inert before the first frame and on a pane that fits" do
      pane = ReadPane.new
      pane.source(pane_source(40))
      pane.scroll_view(5) # no height yet
      pane.scroll.should eq(0)

      fits = ReadPane.new
      fits.source(pane_source(3))
      render_pane(fits, h: 8)
      fits.scroll_view(5)
      fits.scroll.should eq(0)
    end
  end

  describe "mouse" do
    it "places the caret at a click and takes the word on a double-click" do
      pane = ReadPane.new(gutter: true)
      pane.source(pane_source(6))
      b = render_pane(pane)
      y = (0...6).find { |r| b.row(r).includes?("word2") }.not_nil!
      x = b.row(y).index("word2").not_nil!

      pane.click(Rect.new(0, 0, 40, 6), x + 1, y)
      pane.cursor.cy.should eq(2)
      pane.select_word(Rect.new(0, 0, 40, 6), x + 1, y).should be_true
      pane.copy_text.should eq("word2")
    end

    it "extends the selection to the pointer on a drag" do
      pane = ReadPane.new
      pane.source(pane_source(6))
      rect = Rect.new(0, 0, 40, 6)
      render_pane(pane)
      pane.click(rect, 0, 0)                  # press on line 0 col 0
      pane.click(rect, 5, 1, selecting: true) # drag into line 1
      pane.selection?.should be_true
      pane.copy_text.should start_with("line0 word0")
      pane.copy_text.should_not contain("line2")
    end

    it "takes nothing on a double-click over whitespace past the line" do
      pane = ReadPane.new
      pane.source(pane_source(6))
      render_pane(pane)
      pane.select_word(Rect.new(0, 0, 40, 6), 38, 0).should be_false
    end

    describe "double-click over wide glyphs" do
      # "한글 선택 테스트" — 한 at cols 0-1, 글 2-3, space 4, 선 5-6, 택 7-8, space 9, 테 10-11.
      it "takes the word from either half of a wide glyph" do
        pane = ReadPane.new
        pane.source(["한글 선택 테스트"])
        rect = Rect.new(0, 0, 40, 3)
        render_pane(pane, h: 3)
        pane.select_word(rect, 5, 0).should be_true # LEFT half of 선
        pane.copy_text.should eq("선택")
        pane.select_word(rect, 8, 0).should be_true # RIGHT half of 택 — the word's last glyph
        pane.copy_text.should eq("선택")
        pane.select_word(rect, 0, 0).should be_true # left half of the line's first glyph
        pane.copy_text.should eq("한글")
      end

      it "still takes nothing on a space, which no 1-column cell can be rounded past" do
        pane = ReadPane.new
        pane.source(["alpha bravo"])
        rect = Rect.new(0, 0, 40, 3)
        render_pane(pane, h: 3)
        pane.select_word(rect, 4, 0).should be_true # the 'a' that ends "alpha"
        pane.copy_text.should eq("alpha")
        pane.select_word(rect, 5, 0).should be_false # the space after it
      end

      it "selects a wide word before punctuation and skips the actual following space" do
        pane = ReadPane.new(wrap: true)
        pane.source(["서울/next", "서울 둘"])
        rect = Rect.new(0, 0, 40, 3)
        render_pane(pane, h: 3)
        pane.select_word(rect, 3, 0).should be_true
        pane.copy_text.should eq("서울")
        pane.select_word(rect, 4, 0).should be_true
        pane.copy_text.should eq("/")
        pane.select_word(rect, 4, 1).should be_false
        pane.selection?.should be_false
      end
    end

    # `line_select_only` (Comparer diff, Miner FINDING, Sequencer ANALYSIS/TOKEN): a drag used to
    # re-anchor on the row under the POINTER every motion event, so dragging across eight rows
    # selected — and `y` copied — only the last one. Keyboard ⇧↓ over the same rows worked, which
    # is how the asymmetry stayed hidden.
    it "grows whole lines from the PRESS row when dragging in line-select mode" do
      pane = ReadPane.new(line_select_only: true)
      pane.source(pane_source(10))
      rect = Rect.new(0, 0, 40, 8)
      render_pane(pane, h: 8)
      pane.click(rect, 2, 1) # press on row 1
      (2..4).each { |r| pane.click(rect, 2, r, selecting: true) }
      pane.cursor.selected_line_range.should eq({1, 4})
      (1..4).each { |li| pane.row_marked?(li).should be_true }
      pane.copy_text.should eq(pane_source(10)[1..4].join("\n"))
    end

    it "grows whole lines when the drag runs BACK above the press row" do
      pane = ReadPane.new(line_select_only: true)
      pane.source(pane_source(10))
      rect = Rect.new(0, 0, 40, 8)
      render_pane(pane, h: 8)
      pane.click(rect, 2, 5)
      pane.click(rect, 2, 2, selecting: true)
      pane.cursor.selected_line_range.should eq({2, 5})
      pane.copy_text.should eq(pane_source(10)[2..5].join("\n"))
    end

    # A drag that leaves the pane through the top now scrolls the view under it. It used to pin
    # to row 0 and stop, so a selection taller than the pane could only be dragged DOWNWARD.
    it "scrolls the view when a drag leaves the pane through the top" do
      pane = ReadPane.new
      pane.source(pane_source(100))
      rect = Rect.new(0, 0, 40, 10)
      render_pane(pane, h: 10)
      20.times { pane.scroll_view(1) }
      pane.scroll.should eq(20)
      pane.click(rect, 2, 5)                   # press mid-pane
      pane.click(rect, 2, -1, selecting: true) # …and drag out through the top
      pane.click(rect, 2, -1, selecting: true)
      pane.scroll.should eq(18)
      pane.cursor.cy.should eq(18)
      pane.cursor.selected_line_range.should eq({18, 25})
    end
  end

  # The hand-rolled copies painted the caret and the band at `x + draw_width(line[0, cx])` with
  # no `- xscroll` term, so with the pane scrolled sideways both landed that many cells right of
  # the glyph they addressed — or off the pane entirely, drawing over a neighbour. The component
  # subtracts the offset and clips to the content width.
  describe "horizontal scroll" do
    it "keeps the caret inside the pane when the content is scrolled sideways" do
      pane = ReadPane.new
      pane.source(pane_source(6))
      rect = Rect.new(0, 0, 40, 6)
      pane.move(3, 0) # the long line
      pane.motion_key(key(Termisu::Input::Key::End))
      render_pane(pane)

      b = MemoryBackend.new(40, 6)
      pane.render(Screen.new(b), rect, true)
      b.contains?("LONG").should be_true

      15.times { pane.hscroll(1) }
      b2 = MemoryBackend.new(40, 6)
      pane.render(Screen.new(b2), rect, true)
      b2.contains?("TAIL").should be_true
      b2.contains?("LONG").should be_false # scrolled off the left
      pane.xscroll.should be > 0
    end
  end

  # Wrap off, a ^F jump (goto_line with a column) seats the match mid-pane; past
  # `Wrap::FIND_PAN_MAX_CHARS` it lands on the line start instead of panning.
  describe "a ^F jump with wrap off" do
    it "seats the match whole in view, and skips the pan on a line over the ceiling" do
      Gori::Settings.wrap_lines = false
      pane = ReadPane.new(wrap: true)
      pane.source(["#{"a" * 1500}NEEDLE#{"b" * 500}"])
      render_pane(pane)
      pane.goto_line(0, 1500)
      xs, cw = pane.xscroll, pane.@last_cw
      (xs <= 1500 && 1500 + "NEEDLE".size <= xs + cw).should be_true

      cx = Wrap::FIND_PAN_MAX_CHARS
      big = ReadPane.new(wrap: true)
      big.source(["x", "#{"a" * cx}NEEDLE"])
      render_pane(big)
      big.goto_line(1, cx)
      big.xscroll.should eq(0)
      big.cursor.cy.should eq(1)
    ensure
      Gori::Settings.wrap_lines = true
    end
  end

  describe "line_select_only" do
    # For the Comparer: a screen row is TWO columns of a diff, so a char rectangle would address
    # cells that are not adjacent on screen. Selection is whole lines, and there is no word.
    it "selects whole lines and never a word" do
      pane = ReadPane.new(line_select_only: true)
      pane.source(pane_source(6))
      rect = Rect.new(0, 0, 40, 6)
      render_pane(pane)

      pane.select_word(rect, 3, 1).should be_false
      pane.move(1, 0, selecting: true)
      pane.selection?.should be_true
      # Whole first line, then the whole second — not a partial column span.
      pane.copy_text.should eq("line0 word0\nline1 word1")
    end
  end

  describe "#reset" do
    it "drops the caret, the selection and both scroll offsets" do
      pane = ReadPane.new
      pane.source(pane_source(40))
      render_pane(pane)
      pane.move(5, 0)
      pane.select_line
      10.times { pane.hscroll(1) }
      pane.scroll_view(10)

      pane.reset
      pane.cursor.cy.should eq(0)
      pane.cursor.cx.should eq(0)
      pane.selection?.should be_false
      pane.scroll.should eq(0)
      pane.xscroll.should eq(0)
    end
  end
end

private def key(k : Termisu::Input::Key, shift : Bool = false) : Termisu::Event::Key
  mods = shift ? Termisu::Input::Modifier::Shift : Termisu::Input::Modifier::None
  Termisu::Event::Key.new(k, mods, nil)
end

describe "ReadPane caret and selection cells" do
  it "preserves the entire glyph under a focused caret, including across style changes" do
    {"e\u0301", "한", "👩🏽‍💻", "🇰🇷", "1\uFE0F\u20E3"}.each do |glyph|
      pane = ReadPane.new
      pane.source(["a#{glyph}z"])
      pane.goto_line(0, 1)
      style = ->(_i : Int32) { [Highlight::Span.new("a#{glyph[0]}", Theme.text), Highlight::Span.new("#{glyph[1..]}z", Theme.green)] }
      {nil, style}.each do |styled|
        b = render_pane(pane, styled_at: styled)
        b.cluster_grid[0][1].should eq(glyph)
        b.bg_at(1, 0).should eq(Theme.accent_bg)
        b.grid[0][1 + Screen.draw_width(glyph)].should eq('z')
      end
    end
  end

  it "does not let a wide caret or control badge overwrite the neighbouring pane" do
    {"한", "👩‍💻", "\t", "\u200B"}.each do |glyph|
      {false, true}.each do |wrap|
        pane = ReadPane.new(wrap: wrap)
        pane.source([glyph])
        b = MemoryBackend.new(12, 1)
        screen = Screen.new(b)
        screen.text(3, 0, "│border", Theme.text)
        pane.render(screen, Rect.new(2, 0, 1, 1), true)
        b.row(0)[3, 7].should eq("│border")
        screen.desired_cursor.should eq({2, 0})
        b.bg_at(2, 0).should eq(Theme.accent_bg)
      end
    end
  end

  it "aligns a jump inside a match to the painted glyph and keeps the hit offset" do
    pane = ReadPane.new(wrap: true)
    pane.source(["ab👩‍💻z"])
    pane.search_hl = "💻"
    hit = pane.search_hits("💻").first
    hit.should eq({0, 4})
    pane.goto_line(*hit)
    b = render_pane(pane, w: 3)
    pane.cursor.cx.should eq(2)
    b.cluster_grid[1][0].should eq("👩‍💻")
    b.bg_at(0, 1).should eq(Theme.accent_bg)
    b.grid[1][2].should eq('z')
  end

  it "keeps a complete wide glyph visible when following the caret with wrap disabled" do
    old = Gori::Settings.wrap_lines?
    Gori::Settings.wrap_lines = false
    {"한", "한", "👩‍💻", "\t", "\u200B"}.each do |glyph|
      pane = ReadPane.new(wrap: true)
      pane.source(["abcdef#{glyph}z"])
      pane.cursor.move_to(0, 6)
      w = Screen.draw_width(glyph) + 1
      b = render_pane(pane, w: w)
      pane.xscroll.should eq(5)
      b.cluster_grid[0][1].should eq(glyph) unless glyph == "\t" || glyph == "\u200B"
      b.bg_at(1, 0).should eq(Theme.accent_bg)
      b.cont_grid[0][w].should be_false
    end
  ensure
    Gori::Settings.wrap_lines = old unless old.nil?
  end

  it "reveals the end caret across exact-fit, narrow and wider resizes" do
    old = Gori::Settings.wrap_lines?
    Gori::Settings.wrap_lines = false
    pane = ReadPane.new(wrap: true)
    pane.source(["ab한"])
    pane.goto_line(0, 3)
    {4, 1, 3, 5}.each do |w|
      screen = Screen.new(MemoryBackend.new(7, 1))
      pane.render(screen, Rect.new(1, 0, w, 1), true)
      pane.xscroll.should eq(5 - w)
      screen.desired_cursor.should eq({w, 0})
    end
  ensure
    Gori::Settings.wrap_lines = old unless old.nil?
  end

  it "snaps a wheel-induced line change to a cluster boundary" do
    pane = ReadPane.new
    pane.source(["abcd", "x👩‍💻z", "last"])
    pane.goto_line(0, 2)
    render_pane(pane, h: 1)
    pane.scroll_view(1)
    {pane.cursor.cy, pane.cursor.cx}.should eq({1, 1})
  end

  it "forgets drawn rows and viewport dimensions after a collapse" do
    pane = ReadPane.new(wrap: true)
    pane.source(["long text"])
    render_pane(pane, w: 4)
    pane.render(Screen.new(MemoryBackend.new(4, 2)), Rect.new(0, 0, 0, 2), true)
    pane.last_rows.should be_empty
    {pane.last_cw, pane.last_h}.should eq({0, 0})
  end

  it "paints only visible lines of a selection over a lazy document" do
    asked = [] of Int32
    pane = ReadPane.new
    pane.source(5000, ->(i : Int32) { asked << i; "row #{i}" })
    pane.cursor.select_range(4999, 2, 0, 1)
    b = render_pane(pane, h: 3)
    asked.max.should eq(2)
    b.bg_at(2, 0).should eq(Theme.accent_bg)
    b.bg_at(0, 2).should eq(Theme.accent_bg)
  end
end

describe "ReadPane relayout" do
  it "keeps a caret on a valid row after the document shrinks" do
    pane = ReadPane.new(wrap: true)
    pane.source(["abc", "def", "ghi"])
    pane.goto_line(2, 2)
    render_pane(pane, h: 1)
    pane.source(["x👩‍💻z"])
    b = render_pane(pane, h: 1)
    {pane.cursor.cy, pane.cursor.cx}.should eq({0, 1})
    b.bg_at(1, 0).should eq(Theme.accent_bg)
    b.cluster_grid[0][1].should eq("👩‍💻")
  end

  it "paints wrapped selections in both directions without touching neighbouring cells" do
    pane = ReadPane.new(wrap: true)
    pane.source(["ae\u0301👩‍💻한x"])
    { {1, 7}, {7, 1} }.each do |(a, b)|
      pane.cursor.select_range(0, a, 0, b)
      backend = render_pane(pane, w: 4, h: 2)
      backend.cluster_row(0).rstrip.should eq("ae\u0301👩‍💻")
      backend.cluster_row(1).rstrip.should eq("한 x")
      backend.bg_at(1, 0).should eq(Theme.accent_bg)
      backend.bg_at(2, 0).should eq(Theme.accent_bg)
      backend.bg_at(0, 1).should eq(Theme.accent_bg)
      pane.copy_text.should eq("e\u0301👩‍💻한")
    end
  end
end
