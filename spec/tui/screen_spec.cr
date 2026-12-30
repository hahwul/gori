require "../support/settings"
require "../../src/gori/tui/highlight"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Screen do
  it "restarts at the original cluster even inside a flag run or a joined emoji" do
    ["한글\r\n🇰🇷🇯🇵🇺🇸e\u0301👩‍💻", "a\u0600\xff\x80é\u0301", "abc\r\ndef"].each do |line|
      ends = [] of Int32
      pos = 0
      line.scrub.each_grapheme { |g| ends << (pos += g.size) }
      (0..line.size).each do |start|
        offset = Screen.byte_offset(line, start)
        offset.should eq(line[0, start].bytesize)
        got = [] of Int32
        Screen.each_cluster_boundary(line, start, offset) { |stop| got << stop }
        got.should eq(ends.select { |stop| stop > start })
      end
    end
  end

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

  it "tints intersecting clusters even when both selection edges split glyphs" do
    backend = MemoryBackend.new(8, 1)
    screen = Screen.new(backend)
    line = "ab e\u{301}👩‍💻한" + "글" * 5000
    screen.char_span_bg(1, 0, line, 4, 6, Theme.accent, fg: Theme.muted)
    backend.cluster_row(0).should eq("    e\u{301}👩‍💻  ")
    backend.bg_at(3, 0).should eq(Color.default)
    backend.bg_at(4, 0).should eq(Theme.accent)
    backend.fg_at(5, 0).should eq(Theme.muted)
    backend.bg_at(7, 0).should eq(Color.default)
  end

  it "keeps partial wide glyphs and badges out of the selection at the right edge" do
    backend = MemoryBackend.new(8, 2)
    screen = Screen.new(backend)
    screen.char_span_bg(0, 0, "a한글", -1, 99, Theme.accent, width: 2)
    screen.char_span_bg(0, 1, "a\t글", 0, 99, Theme.accent, width: 5)
    backend.row(0).should eq("a       ")
    backend.row(1).should eq("a       ")
    screen.char_span_bg(0, 1, "a\t글", 1, 2, Theme.accent, width: 6)
    backend.row(1).should eq("a⟨TAB⟩  ")
  end

  it "matches a full suffix for scrolled clicks across compound glyphs and clipped cells" do
    prefix = "한글"
    ["e\u{301}👩‍💻말", "🇰🇷🇫🇷!", "a\t글", "ab1️⃣", "한글", "한글!"].each do |suffix|
      line = prefix + suffix
      [1, 2, 3, 4, 6].each do |width|
        (-1..8).each do |dx|
          hit = Screen.pointer_hit(suffix, dx, width: width)
          expected = Screen::PointerHit.new(prefix.size + hit.caret, hit.character.try { |i| prefix.size + i })
          Screen.input_pointer(line, prefix.size, dx, width).should eq(expected)
          Screen.input_click(line, prefix.size, dx).should eq(prefix.size + Screen.column_for_click(suffix, dx))
        end
      end
      Screen.input_click(line, prefix.size, Int32::MAX).should eq(line.size)
    end
  end

  it "retains complete graphemes when a scrolled field paints over the ellipsis" do
    backend = MemoryBackend.new(5, 2)
    screen = Screen.new(backend)
    line = "한글" + "e\u{301}" * 3 + "👩‍💻" + "글" * 5000
    screen.input_line(0, 0, line, 2, "", Theme.text, prev_start: 2).should eq(2)
    backend.cluster_row(0).should eq("e\u{301}e\u{301}e\u{301}… ")
    screen.input_line(0, 1, line, 2, "", Theme.text, prev_start: 2, sel: {8, line.size}).should eq(2)
    backend.cluster_row(1).should eq("e\u{301}e\u{301}e\u{301}👩‍💻 ")
    backend.bg_at(3, 1).should eq(Theme.accent_bg)
  end

  it "keeps a scrolled mixed window until deletion leaves room to pull it left" do
    value = "한글" + "e\u{301}" * 20
    Screen.input_window(value, 3, "", 6, 2).should eq(2)
    # Many characters can occupy very few columns. The end clamp must
    # still run when only two clusters remain after the previous start.
    short = "한글" + "e\u{301}\u{301}\u{301}" * 2
    Screen.input_window(short, 2, "", 6, 2).should eq(1)
    Screen.input_window(short, 2, "한", 6, 2).should eq(2)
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

  it "clips whole mixed clusters and colours the ellipsis by source character" do
    line = "e\u{301}한👩‍💻!"
    colors = [Theme.accent, Theme.muted, Theme.text, Theme.border_focus]
    {
      1 => {"e\u{301}", 1, "e\u{301}     "},
      2 => {"e\u{301}…", 2, "e\u{301}…    "},
      3 => {"e\u{301}…", 2, "e\u{301}…    "},
      4 => {"e\u{301}한…", 4, "e\u{301}한 …  "},
      5 => {"e\u{301}한…", 4, "e\u{301}한 …  "},
      6 => {line, 6, "e\u{301}한 👩‍💻 !"},
    }.each do |width, (fitted, stop, row)|
      backend = MemoryBackend.new(6, 2)
      screen = Screen.new(backend)
      Screen.fit(line, width).should eq(fitted)
      screen.text(0, 0, line, Theme.text, width: width).should eq(stop)
      screen.styled_text(0, 1, line, colors, Theme.text, width: width).should eq(stop)
      backend.cluster_row(0).should eq(row)
      backend.cluster_row(1).should eq(row)
      backend.fg_at(0, 1).should eq(Theme.accent)
      backend.fg_at(1, 1).should eq(Theme.text) if stop >= 2
      backend.fg_at(3, 1).should eq(Theme.border_focus) if stop >= 4
    end
  end

  it "keeps the preceding colour when clipping joins the ellipsis to a Prepend character" do
    line = "\u{600}\t"
    backend = MemoryBackend.new(9, 1)
    screen = Screen.new(backend)
    Screen.fit(line, 9).should eq("\u{600}…")
    screen.styled_text(0, 0, line, [Theme.accent, Theme.muted], Theme.text).should eq(9)
    backend.row(0).should eq("⟨U+0600⟩…")
    backend.fg_at(8, 0).should eq(Theme.accent)
  end

  it "draws a visible Prepend run and the ellipsis as one cluster with its final width" do
    prefix = "\u{d4e}\u{d4e}"
    line = prefix + "\t"
    backend = MemoryBackend.new(3, 2)
    screen = Screen.new(backend)
    Screen.fit(line, 3).should eq("#{prefix}…")
    screen.text(0, 0, line, Theme.text).should eq(2)
    screen.styled_text(0, 1, line, [Theme.accent], Theme.text).should eq(2)
    expected = ["#{prefix}…", " ", " "]
    backend.cluster_grid.should eq([expected, expected])
    backend.fg_at(0, 1).should eq(Theme.accent)
  end

  it "measures standalone labels at the width of their rendered badges" do
    ["\t", "\u{200b}", "\u{a0}", "\u{301}", "\u{fe0f}", "\u{e0041}", "\u{e0100}"].each do |glyph|
      badge = Gori::UnicodeReveal.visible(glyph).not_nil!
      Screen.display_width(glyph).should eq(Screen.display_width(badge))
      Screen.draw_width(glyph).should eq(Screen.draw_width(badge))
    end
  end

  it "clips a directly painted badge at the edge and tracks ink inside the label" do
    backend = MemoryBackend.new(4, 1)
    screen = Screen.new(backend)
    screen.watch = [Rect.new(3, 0, 1, 1)]
    screen.cell(1, 0, '\t', Theme.accent, Theme.accent_bg)
    backend.row(0).should eq(" ⟨TA")
    backend.fg_at(3, 0).should eq(Theme.accent)
    backend.bg_at(3, 0).should eq(Theme.accent_bg)
    screen.inked?.should be_true
  end

  it "keeps the source bytes when a one-column fit shows a replacement glyph" do
    line = String.new(Bytes[0xff, 0x61])
    Screen.fit(line, 1).to_slice.should eq(Bytes[0xff])
  end

  it "measures and draws a control badge as a single clipping unit" do
    line = "한\t"
    Screen.display_width(line).should eq(7)
    Screen.draw_width(line).should eq(7)
    Screen.draw_width_upto(line, 3).should eq(7)
    Screen.fit(line, 7).should be(line)
    backend = MemoryBackend.new(7, 3)
    screen = Screen.new(backend)
    screen.text(0, 0, line, Theme.text).should eq(7)
    screen.text(0, 1, line + "x", Theme.text).should eq(3)
    screen.text(0, 2, "한", Theme.text, width: 1).should eq(1)
    backend.row(0).should eq("한 ⟨TAB⟩")
    backend.row(1).should eq("한 …    ")
    backend.row(2).should eq("…      ")
  end

  it "counts pointer positions in characters and detects clipping at a byte boundary" do
    line = "e\u{301}한"
    Screen.pointer_hit(line, 2, width: 3).should eq(Screen::PointerHit.new(3, 2))
    Screen.pointer_hit(line + "글", 2, width: 3).should eq(Screen::PointerHit.new(3, nil))
    Screen.pointer_hit(line, 3).should eq(Screen::PointerHit.new(3, nil))
    Screen.column_for(line, 2).should eq(2)
    Screen.column_for(line, 3).should eq(3)
  end

  it "agrees with a full grapheme walk when snapping deep character offsets" do
    prefix = "한글" * 256
    # Odd and even runs of regional indicators, a joined emoji and a ZWJ
    # without a preceding pictograph all need context to place the caret.
    tail = "🇰🇷🇫🇷🇯👩\u{fe0f}\u{200d}💻a\u{200d}💻\u{600}b\r\n한e\u{301}!"
    line = prefix + tail
    pos = prefix.size
    tail.each_grapheme do |g|
      Screen.caret_glyph(line, pos).to_s.should eq(g.to_s)
      g.size.times do |j|
        Screen.cluster_start(line, pos + j).should eq(pos)
        Screen.cluster_end(line, pos + j).should eq(j == 0 ? pos : pos + g.size)
      end
      pos += g.size
    end
  end

  it "fits whole flags and joined emoji at the tail even when the restart point is far away" do
    prefix = "가나다" * 500
    line = prefix + "🇰🇷" * 100 + "👩‍💻e\u{301}"
    # Seven available columns hold two flags, one emoji and one accent.
    start = line.size - 9
    Screen.input_start(line, line.size, "", 8).should eq(start)
    Screen.input_start(line, line.size, "한", 10).should eq(start)
    Screen.input_pointer(line, start, 5, 8).should eq(Screen::PointerHit.new(start + 7, start + 4))
    Screen.input_click(line, start, 7).should eq(line.size)
  end

  it "uses source byte boundaries near invalid UTF-8 at the end of a mixed field" do
    line = "한글" * 50 + String.new(Bytes[0xff, 0xe2, 0x82]) + "e\u{301}"
    Screen.cluster_start(line, line.size - 1).should eq(line.size - 2)
    Screen.caret_glyph(line, line.size - 3).should eq(Char::REPLACEMENT)
    Screen.input_click(line, line.size - 4, 2).should eq(line.size - 2)
  end

  it "counts invalid bytes following Prepend as part of the source cluster" do
    line = "\u{600}" + String.new(Bytes[0x82]) + "한"
    metrics = [] of {Int32, Int32}
    Screen.each_measured_grapheme(line) { |_, _, stop, chars| metrics << {stop, chars} }
    metrics.should eq([{3, 2}, {6, 1}])
    Screen.cluster_start(line, 1).should eq(0)
    Screen.cluster_end(line, 1).should eq(2)
    Screen.cluster_start(line, 2).should eq(2)
    Screen.caret_glyph(line, 0).should eq("\u{600}�")
    Screen.draw_width(line).should eq(Screen.draw_width(line.scrub))
    Screen.fit(line, Screen.draw_width(line)).to_slice.should eq(line.to_slice)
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

  it "checks every byte value in unaligned ASCII words and their trailing bytes" do
    # Two words and a seven-byte tail, with controls outside the slice.
    bytes = Bytes.new(25, 0_u8)[1, 23]
    bytes.fill(0x20_u8)
    (0..bytes.size).each { |size| Screen.printable_ascii?(bytes[0, size]).should be_true }
    bytes.size.times do |i|
      256.times do |value|
        bytes[i] = value.to_u8
        Screen.printable_ascii?(bytes).should eq(0x20 <= value <= 0x7e)
      end
      bytes[i] = 0x7e_u8
    end
  end

  it "keeps the lookahead byte on either side of an eight-byte boundary" do
    [7, 8, 15, 16].each do |width|
      line = "x" * (width - 1) + "e\u{301}"
      Screen.printable_prefix?(line, width - 1).should be_true
      Screen.printable_prefix?(line, width).should be_false
      Screen.fit(line, width).should eq(line)
    end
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

describe Gori::Tui::Screen do
  it "yields source byte boundaries and character counts alongside widths" do
    text = "a한e\u0301"
    metrics = [] of {Int32, Int32, Int32}
    Screen.each_measured_grapheme(text) { |_, w, stop, n| metrics << {w, stop, n} }
    metrics.should eq([{1, 1, 1}, {2, 4, 1}, {1, 7, 2}])
  end

  it "clips horizontal lines at the viewport before drawing" do
    b = MemoryBackend.new(5, 2)
    s = Screen.new(b)
    s.hline(-100_000, 0, 100_002)
    s.hline(2, 1, Int32::MAX, '=')
    s.hline(0, -1, Int32::MAX)
    b.row(0).should eq("──   ")
    b.row(1).should eq("  ===")
  end

  it "counts a horizontal stroke inside a watched box as ink" do
    s = Screen.new(MemoryBackend.new(5, 1))
    s.watch = [Rect.new(2, 0, 1, 1)]
    s.hline(0, 0, 2)
    s.inked?.should be_false
    s.hline(1, 0, 4)
    s.inked?.should be_true
  end

  it "keeps ASCII offsets and ink tracking when the left edge is clipped" do
    b = MemoryBackend.new(4, 1)
    s = Screen.new(b)
    s.watch = [Rect.new(0, 0, 1, 1)]
    s.text(-2, 2, "abcdefgh", Theme.text).should eq(4)
    s.inked?.should be_false
    s.text(-2, 0, "abcdefgh", Theme.text).should eq(4)
    s.inked?.should be_true
    b.row(0).should eq("cde…")
  end

  # A body can be one letter with a million accents: one glyph, which used to reach the terminal
  # whole.
  it "gives no cell more than a glyph's worth of one endless grapheme" do
    line = "a" + "\u{0301}" * 200_000
    [false, true].each do |styled|
      b = MemoryBackend.new(20, 1)
      if styled
        Highlight.draw(Screen.new(b), 0, 0, [Highlight::Span.new(line, Theme.text)])
      else
        Screen.new(b).text(0, 0, line, Theme.text)
      end
      b.cluster_grid[0].max_of(&.size).should eq(Gori::UnicodeReveal::GLYPH_MAX)
      b.row(0).rstrip.should end_with("⟨…⟩")
    end
    Screen.draw_width(line).should eq(4)
  end
end

describe Gori::Tui::Screen do
  it "measures a segmented character exactly like the corresponding string" do
    (0..255).each do |cp|
      Screen.grapheme_cols(cp.chr).should eq(Screen.grapheme_cols(cp.chr.to_s))
    end
    "한👩�\u{301}\u{200d}\u{202e}\u{fe0f}".each_char do |ch|
      Screen.grapheme_cols(ch).should eq(Screen.grapheme_cols(ch.to_s))
    end
  end
end

describe Screen do
  it "counts only visible, nonblank cells in a watched ASCII run" do
    backend = MemoryBackend.new(8, 2)
    view = Screen.new(backend)
    view.watch = [Rect.new(1, 0, 2, 1), Rect.new(6, 1, 2, 1)]
    view.text(-2, 0, "xxa  bcde", Theme.text)
    view.text(4, 1, "ab  ", Theme.text)
    view.inked?.should be_false
    view.text(4, 1, "ab  xyz", Theme.text)
    backend.row(1).should eq("    ab …")
    view.inked?.should be_true
  end

  it "clips watched horizontal and vertical rules before checking for ink" do
    view = Screen.new(MemoryBackend.new(8, 4))
    view.watch = [Rect.new(0, 1, 0, 2), Rect.new(7, 2, 1, 1), Rect.new(8, 0, 4, 3)]
    view.hline(-3, 1, 16)
    view.hline(-1, 2, 8)
    view.rule_column(7, -2, 4, Theme.border, Theme.panel)
    view.rule_column(8, 0, 4, Theme.border, Theme.panel)
    view.inked?.should be_false
    view.rule_column(7, 2, Int32::MAX, Theme.accent, Theme.bg, heavy: true)
    view.inked?.should be_true
  end

  it "reports a clipped stroke only when it meets a watched box" do
    backend = MemoryBackend.new(8, 2)
    view = Screen.new(backend)
    view.watch = [Rect.new(2, 0, 1, 1)]
    view.hline(-2, 0, 4, '█', attr: Attribute::Bold)
    view.inked?.should be_false
    view.hline(2, 0, 2, '█', attr: Attribute::Bold)
    view.inked?.should be_true
    backend.row(0).should eq("████    ")
  end

  it "renders all printable ASCII chars and one-byte strings with their own colours" do
    grid = MemoryBackend.new(95, 2)
    screen = Screen.new(grid)
    (32..126).each do |o|
      x = o - 32
      screen.cell(x, 0, o.chr, Theme.text, Theme.bg)
      screen.cell(x, 1, o.chr.to_s, Theme.accent, Theme.panel)
      grid.grid[0][x].should eq(o.chr)
      grid.grid[1][x].should eq(o.chr)
      grid.fg_at(x, 0).should eq(Theme.text)
      grid.bg_at(x, 1).should eq(Theme.panel)
    end
  end

  it "keeps nonempty Braille patterns exact across screens and palette changes" do
    2.times do |i|
      grid = MemoryBackend.new(85, 3)
      screen = Screen.new(grid)
      fg = i == 0 ? Theme.accent : Theme.muted
      255.times do |j|
        ch = (0x2801 + j).chr
        x, y = j % 85, j // 85
        screen.cell(x, y, i == 0 ? ch : ch.to_s, fg)
        grid.grid[y][x].should eq(ch)
        grid.fg_at(x, y).should eq(fg)
      end
    end
  end

  it "preserves wide-cell ink and visible labels after replacing a cacheful of glyphs" do
    grid = MemoryBackend.new(28, 3)
    screen = Screen.new(grid)
    screen.watch = [Rect.new(1, 1, 1, 1)]
    (Screen::GLYPH_CELL_CAP + 17).times do |i|
      ch = (0x4e00 + i).chr
      screen.cell(0, 0, ch, Theme.text)
      grid.grid[0][0].should eq(ch)
    end
    screen.inked?.should be_false
    screen.cell(0, 1, "一", Theme.accent)
    screen.inked?.should be_true
    screen.cell(4, 2, '\u007f', Theme.text)
    screen.cell(12, 2, "\u0000", Theme.text)
    grid.row(2).should contain("⟨DEL⟩")
    grid.row(2).should contain("⟨NUL⟩")
  end

  it "never handles a compound or a standalone invisible character as a cached letter" do
    grid = MemoryBackend.new(38, 3)
    screen = Screen.new(grid)
    ["a", "한", "🌍", "a\u0301", "👨‍👩‍👧", "🇰🇷"].each_with_index do |glyph, x|
      screen.cell(x * 3, 0, glyph, Theme.text)
      screen.cell(x * 3, 1, glyph, Theme.accent)
      grid.cluster_grid[0][x * 3].should eq(glyph)
      grid.cluster_grid[1][x * 3].should eq(glyph)
    end
    2.times do |i|
      screen.cell(i * 12, 2, "\u200b", Theme.text)
    end
    grid.row(2).scan("⟨ZWSP⟩").size.should eq(2)
  end

  it "tracks ink for a printable Char without counting spaces or clipped glyphs" do
    grid = MemoryBackend.new(4, 1)
    screen = Screen.new(grid)
    screen.watch = [Rect.new(1, 0, 1, 1)]
    screen.cell(1, 0, ' ', Theme.accent)
    screen.cell(0, 0, '!', Theme.accent)
    screen.cell(1, 1, '~', Theme.accent)
    screen.inked?.should be_false
    screen.cell(1, 0, '~', Theme.accent)
    screen.inked?.should be_true
    grid.row(0).should eq("!~  ")
  end

  it "keeps the original bytes for incomplete and malformed standalone strings" do
    grid = MemoryBackend.new(24, 1)
    screen = Screen.new(grid)
    ["\xe1\x80", "\xed\xa0\x80", "\xf0\x9f\x92", "\xf4\x90\x80\x80", "é", "한", "🌿"].each_with_index do |g, i|
      screen.cell(i * 3, 0, g, Theme.accent)
      grid.cluster_grid[0][i * 3].should eq(g)
    end
  end

  it "keeps a measured label with its own cluster and source colour" do
    grid = MemoryBackend.new(36, 1)
    screen = Screen.new(grid)
    text = "a\u034fe\u0301b\u034f"
    colors = [Theme.accent, Theme.text, Theme.muted, Theme.text, Theme.panel]
    screen.styled_text(0, 0, text, colors, Theme.text).should eq(13)
    grid.cluster_row(0).should start_with("a⟨CGJ⟩e\u0301b⟨CGJ⟩")
    grid.fg_at(5, 0).should eq(Theme.accent)
    grid.fg_at(6, 0).should eq(Theme.muted)
    grid.fg_at(7, 0).should eq(Theme.panel)
  end

  it "respects the display cap while keeping the full source offsets" do
    [63, 64, 4096].each do |count|
      glyph = "e" + "\u0301" * count
      grid = MemoryBackend.new(12, 1)
      screen = Screen.new(grid)
      width = count < 64 ? 1 : 4
      screen.text(0, 0, glyph + "x", Theme.text).should eq(width + 1)
      grid.cluster_grid[0][0].should eq("e" + "\u0301" * 63)
      grid.grid[0][width].should eq('x')
      Screen.column_for(glyph + "x", width).should eq(count + 1)
    end
  end

  it "retains the base of a keycap when the plain prefix ends at the clipping edge" do
    grid = MemoryBackend.new(9, 2)
    screen = Screen.new(grid)
    line = "Title 1️⃣!"
    screen.text(0, 0, line, Theme.text, width: 7).should eq(7)
    grid.row(0).should eq("Title …  ")
    screen.text(0, 1, line, Theme.text, width: 9).should eq(9)
    grid.cluster_grid[1][6].should eq("1️⃣")
    grid.cont_grid[1][7].should be_true
    grid.grid[1][8].should eq('!')
  end

  it "clips a plain prefix on the left before checking the watched region" do
    grid = MemoryBackend.new(12, 2)
    screen = Screen.new(grid)
    screen.watch = [Rect.new(0, 0, 2, 2)]
    screen.text(-3, 0, "ABC  de한", Theme.text).should eq(6)
    screen.inked?.should be_false
    screen.text(-3, 1, "ABC Zde한", Theme.accent).should eq(6)
    screen.inked?.should be_true
    grid.row(1).should start_with(" Zde한")
    grid.fg_at(1, 1).should eq(Theme.accent)
  end

  it "agrees with the Unicode table for all basic Han ideographs and Hangul syllables" do
    [0x4e00..0x9fff, 0xac00..0xd7a3].each do |range|
      range.each do |cp|
        Gori::UnicodeReveal.label(cp).should be_nil
        Termisu::UnicodeWidth.codepoint_width(cp).should eq(2)
        Screen.grapheme_cols(cp.chr).should eq(2)
      end
    end
  end

  it "keeps controls and selectors beside wide letters visible" do
    grid = MemoryBackend.new(40, 1)
    view = Screen.new(grid)
    text = "가\u034f漢\ufe0f\u200b"
    view.text(0, 0, text, Theme.text).should eq(Screen.draw_width(text))
    grid.cluster_row(0).should start_with("가 ⟨CGJ⟩漢 ⟨VS16⟩⟨ZWSP⟩")
  end

  it "clips ASCII selections before recording overlap and background colour" do
    grid = MemoryBackend.new(8, 1)
    view = Screen.new(grid)
    view.watch = [Rect.new(0, 0, 2, 1)]
    view.char_span_bg(-3, 0, "ABC  title", 1, 8, Theme.panel)
    grid.row(0).should eq("  tit   ")
    view.inked?.should be_false
    grid.bg_at(0, 0).should eq(Theme.panel)
    grid.bg_at(5, 0).should eq(Color.default)
    view.char_span_bg(-3, 0, "ABCD title", 0, 4, Theme.panel)
    view.inked?.should be_true
  end

  it "paints a whole selected cluster with its own label at a partial character boundary" do
    grid = MemoryBackend.new(32, 1)
    view = Screen.new(grid)
    text = "abce\u0301x\u034fz"
    view.char_span_bg(0, 0, text, 4, 6, Theme.panel)
    grid.cluster_row(0).should start_with("   e\u0301x⟨CGJ⟩ ")
    grid.bg_at(2, 0).should eq(Color.default)
    grid.bg_at(9, 0).should eq(Theme.panel)
    grid.bg_at(10, 0).should eq(Color.default)
  end

  it "indexes clipped style runs by source position and falls back when colours run out" do
    grid = MemoryBackend.new(9, 2)
    view = Screen.new(grid)
    colors = [Theme.accent, Theme.text, Theme.muted, Theme.accent]
    view.styled_text(-2, 0, "ABCDEFGHI", colors, Theme.panel, width: 6).should eq(4)
    grid.row(0).should eq("CDE…     ")
    grid.fg_at(0, 0).should eq(Theme.muted)
    grid.fg_at(1, 0).should eq(Theme.accent)
    grid.fg_at(2, 0).should eq(Theme.panel)
    grid.fg_at(3, 0).should eq(Theme.panel)
    view.styled_text(0, 1, "ABCDEF", colors, Theme.panel, width: 4)
    grid.fg_at(3, 1).should eq(Theme.accent)
  end

  it "preserves colour ownership at the last ASCII base before a combining mark" do
    grid = MemoryBackend.new(18, 1)
    view = Screen.new(grid)
    colors = [Theme.text, Theme.muted, Theme.accent, Theme.text, Theme.muted]
    view.styled_text(0, 0, "ABe\u0301한", colors, Theme.panel).should eq(5)
    grid.cluster_grid[0][2].should eq("e\u0301")
    grid.fg_at(2, 0).should eq(Theme.accent)
    grid.fg_at(3, 0).should eq(Theme.muted)
  end

  it "measures a printable lead before keycaps, CRLF and zero-width labels" do
    prefix = "album " * 20
    ["1️⃣a", "Z\u0301\r\n", "e\u034f漢", "가\u200b", "\u0600\xff"].each do |ending|
      line = prefix + ending
      Screen.display_width(line).should eq(prefix.size + Screen.display_width(ending))
      Screen.draw_width(line).should eq(prefix.size + Screen.draw_width(ending))
      Screen.draw_width_upto(line, prefix.size + 1).should eq(prefix.size + Screen.draw_width_upto(ending, 1))
    end
  end

  it "distinguishes caret and selected character after a printable lead" do
    text = "Title 1️⃣漢"
    Screen.column_for(text, 7).should eq(6)
    Screen.pointer_hit(text, 7).should eq(Screen::PointerHit.new(9, 6))
    Screen.pointer_hit(text, 7, width: 8).character.should be_nil
    Screen.pointer_hit(text, 9).should eq(Screen::PointerHit.new(10, 9))
    Screen.pointer_hit(text, Int32::MAX).character.should be_nil
  end

  it "fits a mixed title without orphaning the final ASCII base" do
    Screen.fit("Title 1️⃣B", 7).should eq("Title …")
    Screen.fit("Title 1️⃣B", 8).should eq("Title …")
    Screen.fit("Title 1️⃣B", 9).should eq("Title 1️⃣B")
    Screen.fit("Title e\u0301BB", 8).should eq("Title e\u0301…")
    Screen.fit("Hello\u0600\t", 14).should eq("Hello\u0600…")
  end

  it "measures a compound badge literally across narrow and wide letters" do
    ["e\u034f", "한\ufe0f", "o\u0301\u034f", "👩‍🎓\u034f", "a\u034f\u0301"].each do |glyph|
      visible = Gori::UnicodeReveal.visible(glyph).not_nil!
      expected = visible.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i }
      Screen.display_width(glyph).should eq(expected)
      Screen.draw_width(glyph).should eq(expected)
    end
  end

  it "draws badge punctuation and keeps combining marks on the closing bracket" do
    grid = MemoryBackend.new(24, 1)
    view = Screen.new(grid)
    view.cell(1, 0, "e\u034f\u0301", Theme.accent, Theme.panel)
    grid.cluster_row(0).should start_with(" e⟨CGJ⟩\u0301")
    grid.cluster_grid[0][6].should eq("⟩\u0301")
    grid.fg_at(6, 0).should eq(Theme.accent)
    grid.bg_at(6, 0).should eq(Theme.panel)
  end

  it "clips a named character at both bracket positions and keeps the visible ink" do
    grid = MemoryBackend.new(6, 3)
    view = Screen.new(grid)
    view.watch = [Rect.new(4, 0, 1, 3)]
    view.cell(5, 0, '\u200b', Theme.accent, Theme.panel)
    grid.row(0).should eq("     ⟨")
    view.inked?.should be_false
    view.cell(2, 1, '\u200b', Theme.accent, Theme.panel)
    grid.row(1).should eq("  ⟨ZWS")
    view.inked?.should be_true
    view.cell(0, 2, '\u200b', Theme.muted)
    grid.row(2).should eq("⟨ZWSP⟩")
  end

  it "does not mark the blank inside a multiword badge as ink" do
    grid = MemoryBackend.new(28, 1)
    view = Screen.new(grid)
    view.watch = [Rect.new(12, 0, 1, 1)]
    view.cell(0, 0, '\u3000', Theme.accent, Theme.panel)
    grid.row(0).should start_with("⟨IDEOGRAPHIC SPACE⟩")
    view.inked?.should be_false
    grid.bg_at(12, 0).should eq(Theme.panel)
  end

  it "keeps a trailing jamo with its Hangul syllable across every final consonant" do
    [0xac00, 0xac1c, 0xd788].each do |first|
      28.times do |offset|
        letter = (first + offset).chr.to_s
        text = letter + "\u11a8" + "X"
        Screen.cluster_end(text, 1).should eq(2)
        Screen.cluster_start(text, 1).should eq(0)
        Screen.caret_glyph(text, 0).should eq(letter + "\u11a8")
        vowel = letter + "\u1161"
        Screen.cluster_end(vowel, 1).should eq(offset == 0 ? 2 : 1)
      end
    end
  end

  it "agrees with Unicode grapheme breaks at both ends of each wide letter range" do
    [0x4dff, 0x4e00, 0x9fff, 0xa000, 0xabff, 0xac00, 0xd7a3, 0xd7a4].each do |cp|
      ["\u1161", "\u11a8", "\u0301", "\ufe0f", "春"].each do |next_char|
        text = cp.chr.to_s + next_char + " 옆"
        Screen.cluster_end(text, 1).should eq(text.graphemes.first.size)
      end
    end
  end

  it "retains the final ASCII base at either side of a block boundary" do
    [0, 1, 30, 31, 32, 33, 62, 63, 64, 65, 95, 96, 127].each do |size|
      prefix = "a" * size
      keycap = prefix + "1️⃣한"
      Screen.draw_width(keycap).should eq(size + 4)
      Screen.column_for(keycap, size + 1).should eq(size)
      Screen.column_for_click(keycap, size + 1).should eq(size + 3)
      Screen.draw_width_upto(keycap, size + 1).should eq(size + 2)
      Screen.fit(prefix + "e\u0301XYZ", size + 2).should eq(prefix + "e\u0301…")
    end
  end

  it "does not skip named controls or adjacent combining marks inside an ASCII block" do
    65.times do |i|
      prefix = "B" * i
      line = prefix + "\t" + "C" * (64 - i) + "끝"
      Screen.display_width(line).should eq(71)
      Screen.display_width(prefix + "e\u0301").should eq(i + 1)
      Screen.display_width(prefix + "\u007f").should eq(i + 5)
    end
  end

  it "clips a coloured run without consuming an unseen continuation in the next block" do
    grid = MemoryBackend.new(8, 2)
    view = Screen.new(grid)
    prefix = "x" * 63
    source = prefix + "1️⃣한"
    colours = Array.new(source.size, Theme.text)
    colours[63] = Theme.accent
    view.styled_text(-60, 0, source, colours, Theme.muted, Theme.panel)
    grid.cluster_grid[0][3].should eq("1️⃣")
    grid.fg_at(3, 0).should eq(Theme.accent)
    view.text(-60, 1, source, Theme.text, width: 64)
    grid.row(1).should start_with("xxx…")
  end
end
