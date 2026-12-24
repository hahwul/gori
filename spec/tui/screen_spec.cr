require "../support/unit"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Screen do
  # A long line's offsets come from a table walked once (`CharSeek`), and have to be the ones
  # `String` counts itself, invalid bytes included.
  it "maps every depth of a long non-ASCII line as String does" do
    r = Random.new(2356)
    lines = ["한글 abc🙂 " * 4_000, "x" * 20_000 + "é", "é" + "x" * 20_000]
    lines << String.new(Bytes.new(40_000) { [0x61_u8, 0x80_u8, 0xE2_u8, 0x82_u8, 0xAC_u8, 0xED_u8, 0xF0_u8].sample(r) })
    2.times do # the second pass answers from the table
      lines.each do |line|
        depths = [0, 1, line.size, line.size - 1, line.size // 2, CharSeek::STEP * 3] + Array.new(30) { r.rand(line.size) }
        depths.each do |i|
          Screen.byte_offset(line, i).should eq(line[0, i].bytesize)
          CharSeek.byte_offset(line, i).should eq(line[0, i].bytesize)
          stop = {i + 90, line.size}.min
          next unless i < stop
          span = [Highlight::Span.new(line, Theme.text)]
          Highlight.plain(Highlight.slice_chars(span, i, stop)).should eq(line[i...stop])
        end
      end
    end
    # More long lines than it remembers: each still gets its own answers.
    many = (1..CharSeek::SLOTS + 3).map { |n| "가" * n + "나a" * 9_000 }
    2.times { many.each { |s| Screen.byte_offset(s, 9_000).should eq(s[0, 9_000].bytesize) } }
    expect_raises(IndexError) { CharSeek.byte_offset(many[0], many[0].size + 1) }
  end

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
