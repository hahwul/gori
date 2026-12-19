require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Screen do
  it "keeps one column of lookahead for scrolled styled input, selections and pointer hits" do
    line = "0123456789" * 500
    backend = MemoryBackend.new(7, 1)
    screen = Screen.new(backend)
    colors = Array.new(15, Theme.accent)
    screen.input_line(1, 0, line, 12, "", Theme.text, width: 5, colors: colors, prev_start: 10).should eq(10)
    backend.row(0).should eq(" 0123… ")
    backend.fg_at(5, 0).should eq(Theme.accent)
    Screen.input_pointer(line, 10, 4, 5).should eq(Screen::PointerHit.new(14, nil))
    Screen.input_pointer(line, 10, 4, 5, 14..14).character.should eq(14)
    Screen.input_pointer(line, line.size - 5, 4, 5).character.should eq(line.size - 1)
    Screen.input_click(line, 10, Int32::MAX).should eq(line.size)
    Screen.input_click(line, 10, -1).should eq(10)

    screen.input_line(1, 0, line, 12, "", Theme.text, width: 5, sel: {13, line.size}, prev_start: 10)
    backend.row(0).should eq(" 01234 ")
    backend.bg_at(5, 0).should eq(Theme.accent_bg)
    screen.char_span_bg(1, 0, line, 2000, 3000, Theme.accent, width: 5)
    backend.row(0).should eq(" 01234 ")
    backend.bg_at(5, 0).should eq(Theme.accent_bg)
  end

  it "uses source colours for a clipped run and falls back past the palette" do
    backend = MemoryBackend.new(4, 1)
    screen = Screen.new(backend)
    colors = [Theme.accent]
    screen.styled_text(0, 0, "abcd", colors, Theme.text, width: 1).should eq(1)
    screen.styled_text(1, 0, "abcd", colors, Theme.text, Theme.accent_bg, width: 8).should eq(4)
    backend.row(0).should eq("aab…")
    backend.bg_grid[0].should eq([Theme.bg, Theme.accent_bg, Theme.accent_bg, Theme.accent_bg])
    backend.fg_grid[0].should eq([Theme.accent, Theme.accent, Theme.text, Theme.text])
  end

  it "drops only whole leading clusters when fitting a mixed field" do
    line = "ab한e\u{301}👩‍💻끝"
    Screen.input_start(line, line.size, "", 6).should eq(3)
    Screen.input_start(line, line.size, "", 5).should eq(5)
    Screen.input_start(line, line.size, "한", 6).should eq(8)
    Screen.input_pointer(line, 3, 2, 5).should eq(Screen::PointerHit.new(8, 5))
  end

  it "clears both displaced cells when one wide glyph covers two others" do
    backend = MemoryBackend.new(4, 1)
    screen = Screen.new(backend)
    screen.text(0, 0, "한글", Theme.text)
    screen.cell(1, 0, "👩‍💻", Theme.text)
    backend.cont_grid[0].should eq([false, false, true, false])
    backend.cluster_grid[0].should eq([" ", "👩‍💻", " ", " "])
    screen.cell(3, 0, '!', Theme.text)
    backend.cont_grid[0][2].should be_true
  end

  it "notices the right half of wide ink touching the companion's area" do
    screen = Screen.new(MemoryBackend.new(6, 1))
    screen.watch = [Rect.new(3, 0, 2, 1)]
    screen.cell(2, 0, 'a', Theme.text)
    screen.cell(3, 0, ' ', Theme.text)
    screen.inked?.should be_false
    screen.cell(2, 0, '한', Theme.text)
    screen.inked?.should be_true
  end

  it "fits explicit widths to the last physical cell just like styled text" do
    backend = MemoryBackend.new(5, 3)
    screen = Screen.new(backend)
    ["abcdef", "a한글", "a\tb"].each_with_index do |text, y|
      screen.text(3, y, text, Theme.text, width: 20).should eq(5)
      backend.row(y).should eq("   a…")
    end
  end

  it "hides an off-screen IME cursor even when an underlying field requested one" do
    screen = Screen.new(MemoryBackend.new(5, 2))
    [{-1, 0}, {0, -1}, {5, 1}, {4, 2}].each do |x, y|
      screen.cursor(4, 1)
      screen.desired_cursor.should eq({4, 1})
      screen.cursor(x, y)
      screen.desired_cursor.should be_nil
    end
  end

  it "fits and draws a bounded prefix with the same ellipsis and one-cell rules" do
    line = "abcdef" + "한" * 1000
    backend = MemoryBackend.new(8, 1)
    screen = Screen.new(backend)
    {0 => "", 1 => "a", 2 => "a…", 5 => "abcd…"}.each do |width, expected|
      Screen.fit(line, width).should eq(expected)
      screen.text(0, 0, line, Theme.text, width: width).should eq(width)
      backend.row(0)[0, width].should eq(expected)
    end
    Screen.fit("abc", 3).should eq("abc")
    Screen.fit("abc", Int32::MAX).should eq("abc")
  end

  it "checks for a grapheme extension just past the last printable byte" do
    keycap = "1\u{fe0f}\u{20e3}"
    Screen.fit(keycap, 1).should eq("…")
    Screen.fit("a#{keycap}", 2).should eq("a…")
    Screen.fit("ae\u{301}", 2).should eq("ae\u{301}")
    Screen.draw_width_upto("a#{keycap}", 2).should eq(3)
    Screen.column_for("a#{keycap}", 2).should eq(1)
    Screen.pointer_hit("a#{keycap}", 1, width: 2).character.should be_nil
    Screen.pointer_hit("ae\u{301}", 1, width: 2).character.should eq(1)
    backend = MemoryBackend.new(2, 1)
    Screen.new(backend).text(0, 0, "ae\u{301}", Theme.text)
    backend.cluster_grid[0][1].should eq("e\u{301}")
  end

  it "retains clipping, painted edges and out-of-range clicks on long lines" do
    line = "abcdef한"
    Screen.pointer_hit(line, 2, left: 3, width: 3).character.should be_nil
    Screen.pointer_hit(line, 3, width: 4).character.should be_nil
    Screen.pointer_hit(line, 3, width: 4, painted: 2..3).character.should eq(3)
    Screen.pointer_hit("abc", Int32::MAX).should eq(Screen::PointerHit.new(3, nil))
    Screen.column_for("abc", Int32::MAX).should eq(3)
  end

  it "scrolls by the available field width, reserving the caret and composition" do
    line = "x" * 1000
    Screen.input_start(line, 1000, "", 10).should eq(991)
    Screen.input_window(line, 1000, "", 10, 991).should eq(991)
    Screen.input_start(line, 1000, "한", 10).should eq(993)
    Screen.input_start(line, 1000, "한", 2).should eq(1000)
    Screen.input_start("ab\tcd", 5, "", 5).should eq(3)
    Screen.input_start("a\tbcd", 5, "", 4).should eq(2)
  end
end
