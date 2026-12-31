require "../support/unit"
require "../../src/gori/tui/screen"

# Exercises the production TermisuBackend (the double-buffered cell diff in
# src/gori/tui/screen.cr) against a recording terminal double. Guards two contracts:
#   1. Correctness: the cells the backend forwards leave termisu's buffer byte-identical
#      to eagerly forwarding EVERY drawn cell — including wide (CJK) graphemes and the
#      fill-then-draw double write, across scroll + resize.
#   2. Efficiency: an unchanged frame forwards zero cells; a partial change forwards only
#      the changed cells (never the whole screen).
# Termisu.new needs a live /dev/tty (absent in CI), so the backend is generic over the
# terminal type and driven here through a Termisu::Buffer-backed double.
module Gori::Tui
  # Minimal terminal double satisfying the backend's duck-typed `T`: records forwarded
  # cells into a real Termisu::Buffer (so cells can be inspected) and counts set_cell calls.
  private class FakeTerm
    getter buffer : Termisu::Buffer
    getter set_calls : Int32 = 0
    getter char_calls : Int32 = 0
    getter renders : Int32 = 0
    getter syncs : Int32 = 0
    getter scrolls = [] of {Int32, Int32, Int32}
    property? reject = false
    property reject_column : Int32?

    def initialize(@w : Int32, @h : Int32)
      @buffer = Termisu::Buffer.new(@w, @h)
    end

    def set_cell(x : Int32, y : Int32, g : Char | String, *, fg : Color, bg : Color, attr : Attribute) : Bool
      @set_calls += 1
      @char_calls += 1 if g.is_a?(Char)
      return false if @reject || @reject_column == x
      @buffer.set_cell(x, y, g, fg: fg, bg: bg, attr: attr)
    end

    def scroll_rows(*, top : Int32, bottom : Int32, lines : Int32) : Nil
      @scrolls << {top, bottom, lines}
      @buffer.scroll_rows(top: top, bottom: bottom, lines: lines)
    end

    def render : Nil
      @renders += 1
    end

    def sync : Nil
      @syncs += 1
    end

    def size : {Int32, Int32}
      {@w, @h}
    end

    # Mirror termisu's prepare_event, which resizes its own buffer to the Resize event's
    # dims BEFORE the app's handler (which then calls backend#resize) runs.
    def resize(w : Int32, h : Int32) : Nil
      @w, @h = w, h
      @buffer.resize(w, h)
    end

    def reset_counts : Nil
      @set_calls = 0
      @char_calls = 0
    end
  end

  # Eager reference: forwards every drawn cell straight to a Termisu::Buffer (the old
  # behaviour), so a test can compare the diffed buffer against the ground truth.
  private class EagerRefBackend < Backend
    getter buffer : Termisu::Buffer

    def initialize(@w : Int32, @h : Int32)
      @buffer = Termisu::Buffer.new(@w, @h)
    end

    def put(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color, attr : Attribute) : Nil
      g = grapheme.is_a?(String) ? grapheme : grapheme.to_s
      @buffer.set_cell(x, y, g, fg: fg, bg: bg, attr: attr)
    end

    def size : {Int32, Int32}
      {@w, @h}
    end
  end

  def self.buffers_identical(a : Termisu::Buffer, b : Termisu::Buffer, w : Int32, h : Int32) : String?
    (0...h).each do |y|
      (0...w).each do |x|
        ca = a.get_cell(x, y)
        cb = b.get_cell(x, y)
        return "cell (#{x},#{y}) differs: eager=#{ca.inspect} diffed=#{cb.inspect}" if ca != cb
      end
    end
    nil
  end

  # Draw a frame into a screen: a full-screen fill (as runner#render does) then `lines`
  # left-aligned from row 0 — the canonical gori immediate-mode frame shape.
  def self.draw_frame(screen : Screen, lines : Array(String)) : Nil
    w, h = screen.width, screen.height
    screen.fill(Rect.new(0, 0, w, h), Theme.bg)
    lines.each_with_index do |line, y|
      break if y >= h
      screen.text(0, y, line, Theme.text)
    end
  end

  describe TermisuBackend do
    it "moves whole rows both ways and repairs wide text, margins and overlapping panes" do
      w, h = 72, 16
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      backend = TermisuBackend.new(fake)
      screen = Screen.new(backend)
      region = Rect.new(1, 2, w - 2, 12)
      {0, 1, 3, 2, 0}.each do |offset|
        lines = Array.new(h) { |y| "fixed #{y}" }
        region.h.times do |i|
          glyph = (65 + offset + i).chr
          lines[region.y + i] = "│#{glyph.to_s * 54} 한글 #{i} │"
        end
        lines[5] = "popup 👩‍💻" if offset == 3
        previous = fake.scrolls.sum(0) { |s| s[2] }
        screen.hint_scroll(region, offset - previous)
        Gori::Tui.draw_frame(screen, lines)
        Gori::Tui.draw_frame(Screen.new(eager), lines)
        fake.reset_counts
        backend.flush
        Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
      end
      fake.scrolls.should eq([{2, 13, 1}, {2, 13, 2}, {2, 13, -1}, {2, 13, -2}])
      fake.set_calls.should be < w * region.h // 2
    end

    it "ignores unhelpful scroll hints and drops them on a sync or resize" do
      term = FakeTerm.new(60, 12)
      backend = TermisuBackend.new(term)
      screen = Screen.new(backend)
      lines = Array.new(12) { |y| (65 + y).chr.to_s * 60 }
      region = Rect.new(0, 0, 60, 12)
      Gori::Tui.draw_frame(screen, lines)
      backend.flush
      term.reset_counts
      screen.hint_scroll(region, 1)
      Gori::Tui.draw_frame(screen, lines)
      backend.flush
      term.set_calls.should eq(0)
      screen.hint_scroll(region, 1)
      Gori::Tui.draw_frame(screen, lines.rotate)
      backend.flush(sync: true)
      screen.hint_scroll(region, 1)
      term.resize(42, 8)
      backend.resize(42, 8)
      backend.flush
      backend.flush
      term.scrolls.should be_empty
    end

    it "skips only unselected characters before a mixed selection" do
      ["봄날에는하늘이맑다", "AB春C가나D가\u11a8안녕", "한글ABC漢字か\u3099끝", "A日B月C水D金E木", "봄날에는👩🏿‍🎤노래를"].each do |line|
        [-2, 0, 1].each do |left|
          [2, 5, 9, 13, 26].each do |width|
            (0..line.size).each do |first|
              actual = EagerRefBackend.new(28, 1)
              expected = EagerRefBackend.new(28, 1)
              Screen.new(actual).char_span_bg(left, 0, line, first, first + 3, Theme.panel, width)
              reference = Screen.new(expected)
              col = pos = 0
              line.each_grapheme do |g|
                glyph = g.to_s
                w = Screen.grapheme_cols(glyph)
                break if col + w > width
                if pos < first + 3 && pos + glyph.size > first
                  reference.cell(left + col, 0, glyph, Theme.text, Theme.panel)
                end
                pos += glyph.size
                col += w
              end
              Gori::Tui.buffers_identical(actual.buffer, expected.buffer, 28, 1).should be_nil
            end
          end
        end
      end
    end

    it "keeps a partial selection aligned across printable words and a combining mark" do
      [1, 7, 8, 15, 16, 31, 32, 65].each do |n|
        line = "S" * n + "e\u0301春x"
        [-4, 0, 2].each do |left|
          actual = EagerRefBackend.new(80, 1)
          expected = EagerRefBackend.new(80, 1)
          a = Screen.new(actual)
          b = Screen.new(expected)
          start = {0, n - 3}.max
          a.char_span_bg(left, 0, line, start, n + 2, Theme.panel, 80)
          (start...n).each { |i| b.cell(left + i, 0, 'S', Theme.text, Theme.panel) }
          b.cell(left + n, 0, "e\u0301", Theme.text, Theme.panel)
          Gori::Tui.buffers_identical(actual.buffer, expected.buffer, 80, 1).should be_nil
        end
      end
    end

    it "redraws measured emoji, combining clusters and cut selections like eager cells" do
      term = FakeTerm.new(14, 3)
      backend = TermisuBackend.new(term, ascii: false)
      eager = EagerRefBackend.new(14, 3)
      ["e\u0301A한🇰🇷", "👩‍💻一❤️B", "a\u034f一☀️", "う\u3099🙂1️⃣", "✍️\r\n"].each do |line|
        [backend, eager].each do |sink|
          screen = Screen.new(sink)
          screen.fill(Rect.new(0, 0, 14, 3), Theme.bg)
          screen.text(1, 0, line, Theme.text, Theme.bg, Attribute::Bold)
          screen.char_span_bg(0, 1, line, 1, 6, Theme.panel)
          screen.text(9, 2, line, Theme.accent)
        end
        backend.flush
        Gori::Tui.buffers_identical(term.buffer, eager.buffer, 14, 3).should be_nil
      end
    end

    it "uses original character offsets for styled text after a compound glyph and resize" do
      term = FakeTerm.new(12, 2)
      backend = TermisuBackend.new(term, ascii: false)
      screen = Screen.new(backend)
      term.resize(7, 2)
      backend.resize(7, 2)
      colors = [Theme.accent, Theme.accent, Theme.text, Theme.accent, Theme.text, Theme.text]
      screen.styled_text(0, 0, "e\u0301한A中한", colors, Theme.text)
      backend.flush
      term.buffer.get_cell(1, 0).not_nil!.fg.should eq(Theme.text)
      term.buffer.get_cell(2, 0).not_nil!.continuation?.should be_true
      term.buffer.get_cell(3, 0).not_nil!.fg.should eq(Theme.accent)
      term.buffer.get_cell(5, 0).not_nil!.continuation?.should be_true
      term.buffer.get_cell(6, 0).not_nil!.grapheme.should eq(" ")
    end

    it "watches only occupied columns and observes a changed watch rectangle" do
      screen = Screen.new(TermisuBackend.new(FakeTerm.new(24, 2), ascii: false))
      spots = [Rect.new(18, 0, 3, 1)]
      screen.watch = spots
      screen.text(0, 0, "한글 e\u0301", Theme.text)
      screen.inked?.should be_false
      spots[0] = Rect.new(1, 0, 1, 1)
      screen.text(0, 0, "e\u0301 ", Theme.text)
      screen.inked?.should be_false
      screen.text(0, 0, "한", Theme.text)
      screen.inked?.should be_true
    end

    it "repaints a wide letter after its replacement failed but its neighbour changed" do
      term = FakeTerm.new(3, 1)
      backend = TermisuBackend.new(term, ascii: false)
      screen = Screen.new(backend)
      screen.cell(0, 0, '한', Theme.text)
      backend.flush

      # The second write displaces the wide letter even if the first fails.
      term.reject_column = 0
      screen.text(0, 0, "AB", Theme.text)
      backend.flush
      term.buffer.get_cell(1, 0).not_nil!.grapheme.should eq("B")

      term.reject_column = nil
      screen.cell(0, 0, '한', Theme.text)
      backend.flush
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq("한")
      term.buffer.get_cell(1, 0).not_nil!.continuation?.should be_true
      term.reset_counts
      backend.flush
      term.set_calls.should eq(0)
    end

    it "keeps trailing, cleared and unconfirmed cells distinct during a rejected repaint" do
      term = FakeTerm.new(8, 2)
      backend = TermisuBackend.new(term, ascii: false)
      view = Screen.new(backend)
      view.text(0, 0, "한中", Theme.text)
      backend.flush
      term.reject = true
      view.cell(1, 0, 'z', Theme.text)
      view.cell(2, 0, 'a', Theme.text)
      backend.flush(sync: true)
      term.reset_counts
      term.reject = false
      backend.flush
      term.set_calls.should eq(16)
      4.times do |x|
        cell = term.buffer.get_cell(x, 0).not_nil!
        cell.continuation?.should be_false
        cell.grapheme.should eq([" ", "z", "a", " "][x])
      end
      term.reset_counts
      backend.flush
      term.set_calls.should eq(0)
    end

    it "preserves three-byte scalar widths, composite clusters and right-edge clipping" do
      term = FakeTerm.new(8, 1)
      backend = TermisuBackend.new(term, ascii: false)
      eager = EagerRefBackend.new(8, 1)
      ["\u0800", "┊", "⣿", "한", "힣", "中", "\uE000", "\uFFFF", "e\u0301", "☀️", "春"].each do |glyph|
        [backend, eager].each do |surface|
          surface.fill_span(0, 0, 8, Theme.text, Theme.bg)
          [0, 4, 7].each { |x| surface.put(x, 0, glyph, Theme.text, Theme.bg, Attribute::Bold) }
        end
        backend.flush
        Gori::Tui.buffers_identical(term.buffer, eager.buffer, 8, 1).should be_nil
      end
    end

    it "clips runs of repeated ASCII without discarding raw attribute bits" do
      term = FakeTerm.new(12, 1)
      backend = TermisuBackend.new(term, ascii: false)
      eager = EagerRefBackend.new(12, 1)
      [0x100, 0xa001, 0xffff, 0x101, 1].each do |bits|
        [backend, eager].each do |surface|
          surface.put(0, 0, "한", Theme.text, Theme.bg, Attribute::None)
          surface.put(10, 0, "中", Theme.text, Theme.bg, Attribute::None)
          surface.ascii_span(1, 0, "aac  bbbcc".to_slice, Theme.text, Theme.bg, Attribute.new(bits.to_u16))
          surface.ascii_span(-2, 0, "12333".to_slice, Theme.accent, Theme.bg, Attribute.new(bits.to_u16))
        end
        backend.flush
        Gori::Tui.buffers_identical(term.buffer, eager.buffer, 12, 1).should be_nil
        term.buffer.get_cell(6, 0).not_nil!.attr.value.should eq(bits)
      end
    end

    it "clips a tall panel to its resized grid and repairs both cut glyphs on every row" do
      term = FakeTerm.new(20, 12)
      backend = TermisuBackend.new(term, ascii: false)
      old_view = Screen.new(backend)
      term.resize(10, 6)
      backend.resize(10, 6)
      eager = EagerRefBackend.new(10, 6)
      [backend, eager].each do |surface|
        6.times do |y|
          [0, 6, 8].each { |x| surface.put(x, y, "한", Theme.text, Theme.bg, Attribute::Bold) }
        end
      end
      old_view.fill(Rect.new(1, 1, 6, 11), Theme.panel)
      eager.fill_rect(1, 1, 6, 5, Theme.text, Theme.panel)
      backend.flush
      Gori::Tui.buffers_identical(term.buffer, eager.buffer, 10, 6).should be_nil
      term.reset_counts
      backend.fill_rect(1, 1, 6, 256, Theme.text, Theme.panel)
      backend.flush
      term.set_calls.should eq(0)
    end

    it "clips short and tall vertical rules without losing the neighbouring column" do
      term = FakeTerm.new(9, 6)
      backend = TermisuBackend.new(term, ascii: false)
      eager = EagerRefBackend.new(9, 6)
      [backend, eager].each do |surface|
        6.times { |y| surface.put(4, y, "중", Theme.accent, Theme.bg, Attribute::None) }
        surface.rule_column(5, -24, 64, true, Theme.text, Theme.panel)
        surface.rule_column(5, 1, 1, false, Theme.accent, Theme.bg)
        surface.rule_column(8, 4, 6, false, Theme.accent, Theme.panel)
        surface.rule_column(9, 0, 3, true, Theme.text, Theme.panel)
      end
      backend.flush
      Gori::Tui.buffers_identical(term.buffer, eager.buffer, 9, 6).should be_nil
    end

    it "writes only the clipped part of each band and leaves the rest of the grid untouched" do
      term = FakeTerm.new(21, 7)
      backend = TermisuBackend.new(term, ascii: false)
      eager = EagerRefBackend.new(21, 7)
      [{-6, -3, 10, 5}, {2, 1, 18, 6}, {20, 3, 10, 8}, {1, 2, 16, 1}, {-3, 1, 2, 5}, {12, 4, 1, 2}].each_with_index do |rect, i|
        x, y, w, h = rect
        bg = i.even? ? Theme.panel : Theme.bg
        [backend, eager].each(&.fill_rect(x, y, w, h, Theme.accent, bg))
        backend.flush
        Gori::Tui.buffers_identical(term.buffer, eager.buffer, 21, 7).should be_nil
      end
    end

    it "keeps each text attribute separate from both colours and the wide trailing column" do
      term = FakeTerm.new(4, 1)
      backend = TermisuBackend.new(term, ascii: false)
      fg = Color.rgb(255, 255, 255)
      bg = Color.rgb(128, 255, 1)
      [0, 1, 2, 4, 8, 16, 32, 64, 128, 255, 256, 0x8001, 0xffff, 255].each do |raw|
        attr = Attribute.new(raw.to_u16)
        backend.put(0, 0, "春", fg, bg, attr)
        backend.ascii_span(2, 0, "Aa".to_slice, bg, fg, attr)
        backend.flush
        [0, 2, 3].each do |x|
          cell = term.buffer.get_cell(x, 0).not_nil!
          cell.attr.should eq(attr)
          {cell.fg, cell.bg}.should eq(x == 0 ? {fg, bg} : {bg, fg})
        end
        term.buffer.get_cell(1, 0).not_nil!.continuation?.should be_true
        term.reset_counts
        backend.put(0, 0, "春", fg, bg, attr)
        backend.ascii_span(2, 0, "Aa".to_slice, bg, fg, attr)
        backend.flush
        term.set_calls.should eq(0)
      end
    end

    it "compares equal graphemes from different strings and detects a style-only change" do
      term = FakeTerm.new(4, 1)
      backend = TermisuBackend.new(term, ascii: false)
      ["e\u0301", "가", "👩‍💻"].each do |letter|
        first = String.new(letter.to_slice)
        second = String.new(letter.to_slice)
        first.same?(second).should be_false
        backend.put(0, 0, first, Color.ansi256(-1), Color.ansi8(-1), Attribute::Bold)
        backend.flush
        term.reset_counts
        backend.put(0, 0, second, Color.ansi256(-1), Color.ansi8(-1), Attribute::Bold)
        backend.flush
        term.set_calls.should eq(0)
        backend.put(0, 0, first, Color.ansi256(-1), Color.ansi8(-1), Attribute::Dim)
        backend.flush
        term.set_calls.should eq(1)
        term.buffer.get_cell(0, 0).not_nil!.attr.should eq(Attribute::Dim)
      end
    end

    it "rechecks a rejected identical row and always forwards explicit syncs" do
      term = FakeTerm.new(128, 3)
      backend = TermisuBackend.new(term, ascii: false)
      line = "music   " * 16
      ink = Color.ansi256(255)
      bg = Color.rgb(255, 254, 255)
      screen = Screen.new(backend)
      3.times { |y| screen.text(0, y, line, ink, bg) }
      backend.flush
      term.reset_counts
      3.times { |y| screen.text(0, y, line, ink, bg) }
      backend.flush
      term.set_calls.should eq(0)
      term.reject = true
      backend.flush(sync: true)
      term.set_calls.should eq(384)
      term.reject = false
      term.reset_counts
      backend.flush
      term.set_calls.should eq(384)
      term.reset_counts
      backend.flush
      term.set_calls.should eq(0)
      backend.flush(sync: true)
      term.set_calls.should eq(384)
    end

    it "finds a single changed column in otherwise identical rows at either edge" do
      [15, 16, 17, 31, 32, 33, 132].each do |w|
        term = FakeTerm.new(w, 3)
        backend = TermisuBackend.new(term, ascii: false)
        screen = Screen.new(backend)
        line = "a" * w
        3.times { |y| screen.text(0, y, line, Theme.text) }
        backend.flush
        [0, w // 2, w - 1].each do |x|
          term.reset_counts
          3.times { |y| screen.text(0, y, line, Theme.text) }
          screen.cell(x, 1, 'Z', Theme.text)
          backend.flush
          term.set_calls.should eq(1)
          term.buffer.get_cell(x, 1).not_nil!.grapheme.should eq("Z")
          screen.text(0, 1, line, Theme.text)
          backend.flush
          term.set_calls.should eq(2)
        end
      end
    end

    it "tracks clipped foreground changes independently of the encoded background" do
      term = FakeTerm.new(46, 2)
      backend = TermisuBackend.new(term, ascii: false)
      palette = [Color.ansi8(-1), Color.ansi256(-1), Color.ansi256(255), Color.rgb(255, 255, 255), Color.rgb(0, 0, 0)]
      colors = Array.new(42) { |i| palette[i % palette.size] }
      palette.each do |bg|
        backend.styled_ascii_span(-3, 1, ("p" * 56).to_slice, Color.ansi8(7), bg, colors, 2)
        backend.flush
        46.times do |x|
          cell = term.buffer.get_cell(x, 1).not_nil!
          {cell.grapheme, cell.fg, cell.bg, cell.attr}.should eq({"p", colors[x + 5]? || Color.ansi8(7), bg, Attribute::None})
        end
      end
    end

    it "clears retained rows, wide continuations and retry spans when sizes oscillate" do
      term = FakeTerm.new(12, 4)
      backend = TermisuBackend.new(term)
      [{11, 4}, {12, 4}, {10, 4}, {8, 6}, {12, 4}].each do |(w, h)|
        screen = Screen.new(backend)
        screen.cell(screen.width - 2, screen.height - 1, "👨‍💻", Theme.text)
        backend.flush
        term.resize(w, h)
        backend.resize(w, h)
        term.reset_counts
        backend.flush
        term.set_calls.should eq(w * h)
        Gori::Tui.buffers_identical(term.buffer, Termisu::Buffer.new(w, h), w, h).should be_nil
        backend.flush
        term.set_calls.should eq(w * h)
      end
    end

    it "clips bands to the tracked grid even when the screen predates a resize" do
      term = FakeTerm.new(16, 8)
      backend = TermisuBackend.new(term)
      stale = Screen.new(backend)
      term.resize(12, 6)
      backend.resize(12, 6)
      eager = EagerRefBackend.new(12, 6)
      stale.fill(Rect.new(-3, -3, 25, 16), Theme.bg)
      Screen.new(eager).fill(Rect.new(0, 0, 12, 6), Theme.bg)
      backend.flush
      [backend, eager].each do |target|
        screen = Screen.new(target)
        screen.cell(0, 0, '界', Theme.text)
        screen.cell(0, 3, '界', Theme.accent)
        screen.cell(9, 3, '한', Theme.text)
        screen.cell(10, 5, '界', Theme.accent)
        screen.fill(Rect.new(-2, 1, 18, 2), Theme.panel)
        screen.fill(Rect.new(1, 3, 9, 2), Theme.bg)
      end
      backend.flush
      Gori::Tui.buffers_identical(term.buffer, eager.buffer, 12, 6).should be_nil
    end

    it "keeps single scalars, clusters and right-edge width checks in step with Termisu" do
      term = FakeTerm.new(8, 4)
      backend = TermisuBackend.new(term)
      eager = EagerRefBackend.new(8, 4)
      [backend, eager].each do |target|
        ["가", "⚠️", "⚠︎", "e\u0301"].each_with_index do |g, y|
          [1, 7].each { |x| target.put(x, y, g, Theme.text, Theme.bg, Attribute::None) }
          target.put(4, y, "", Theme.text, Theme.bg, Attribute::None)
        end
      end
      backend.flush
      Gori::Tui.buffers_identical(term.buffer, eager.buffer, 8, 4).should be_nil
    end

    it "retries rejected blanks on the initial frame until the terminal accepts them" do
      term = FakeTerm.new(5, 2)
      backend = TermisuBackend.new(term)
      term.reject = true
      2.times do
        term.reset_counts
        backend.flush
        term.set_calls.should eq(10)
      end
      term.reject = false
      term.reset_counts
      backend.flush
      term.set_calls.should eq(10)
      backend.flush
      term.set_calls.should eq(10)
    end

    it "repairs a failed sync even when its contents match the previous frame" do
      term = FakeTerm.new(5, 2)
      backend = TermisuBackend.new(term)
      Screen.new(backend).cell(2, 0, '界', Theme.text)
      backend.flush
      term.reject = true
      backend.flush(sync: true)
      term.reject = false
      term.reset_counts
      backend.flush
      term.set_calls.should eq(9) # the trailing column is implicit
      backend.flush
      term.set_calls.should eq(9)
    end

    it "keeps strings for full repaints and forwards changed ASCII characters directly" do
      term = FakeTerm.new(6, 2)
      backend = TermisuBackend.new(term)
      screen = Screen.new(backend)
      screen.text(0, 0, "start", Theme.text)
      backend.flush
      {term.set_calls, term.char_calls}.should eq({12, 0})
      term.reset_counts
      screen.cell(0, 0, 'S', Theme.text)
      backend.flush
      {term.set_calls, term.char_calls}.should eq({1, 1})
      term.reset_counts
      backend.flush(sync: true)
      {term.set_calls, term.char_calls}.should eq({12, 0})
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq("S")
    end

    it "forwards isolated ASCII and multi-codepoint changes with the correct colours" do
      term = FakeTerm.new(12, 2)
      backend = TermisuBackend.new(term)
      screen = Screen.new(backend)
      backend.flush
      fg = Color.rgb(13, 120, 251)
      bg = Color.ansi256(91)
      screen.text(0, 0, "abcd", fg, bg)
      screen.text(4, 0, "가e\u0301", fg, bg)
      screen.text(0, 1, "ABCD", fg, bg, Attribute::Bold)
      term.reject = true
      backend.flush
      term.reject = false
      backend.flush
      term.buffer.get_cell(4, 0).not_nil!.grapheme.should eq("가")
      term.buffer.get_cell(6, 0).not_nil!.grapheme.should eq("e\u0301")
      screen.cell(2, 0, 'Z', fg, bg)
      screen.cell(2, 1, 'z', fg, Color.default, Attribute::Bold)
      term.reset_counts
      backend.flush
      term.set_calls.should eq(2)
      cell = term.buffer.get_cell(2, 0).not_nil!
      {cell.grapheme, cell.fg, cell.bg}.should eq({"Z", fg, bg})
      cell = term.buffer.get_cell(2, 1).not_nil!
      {cell.grapheme, cell.fg, cell.bg, cell.attr}.should eq({"z", fg, Color.default, Attribute::Bold})
    end

    it "keeps ANSI modes, default indices and RGB channels distinct across colour-only changes" do
      fake = FakeTerm.new(3, 1)
      backend = TermisuBackend.new(fake)
      screen = Screen.new(backend)
      palette = [Color.default, Color.ansi256(-1), Color.ansi8(7), Color.ansi256(7),
                 Color.ansi256(255), Color.rgb(0, 0, 0), Color.rgb(255, 0, 255), Color.rgb(0, 255, 1)]
      palette.each_with_index do |fg, i|
        bg = palette[-1 - i]
        screen.cell(1, 0, 'x', fg, bg, Attribute::Bold)
        backend.flush
        cell = fake.buffer.get_cell(1, 0).not_nil!
        {cell.fg, cell.bg, cell.attr}.should eq({fg, bg, Attribute::Bold})
        fake.reset_counts
        screen.cell(1, 0, 'x', fg, bg, Attribute::Bold)
        backend.flush
        fake.set_calls.should eq(0)
      end
    end

    it "preserves colour runs across rows, attribute changes and repeated syncs" do
      term = FakeTerm.new(6, 2)
      backend = TermisuBackend.new(term)
      eager = EagerRefBackend.new(6, 2)
      [Color.rgb(221, 7, 64), Color.ansi256(0), Color.white].each do |fg|
        [backend, eager].each do |target|
          screen = Screen.new(target)
          screen.text(0, 0, "ab中cd", fg, Color.default)
          screen.cell(0, 1, 'X', fg, Color.default, Attribute::Bold)
          screen.text(1, 1, "e fg", fg, Color.ansi256(127))
        end
        backend.flush(sync: true)
        Gori::Tui.buffers_identical(eager.buffer, term.buffer, 6, 2).should be_nil
      end
    end

    it "starts a resized grid with clean independent cells and no stale retries" do
      term = FakeTerm.new(7, 3)
      backend = TermisuBackend.new(term)
      backend.flush
      term.reject = true
      Screen.new(backend).cell(4, 2, '界', Theme.accent)
      backend.flush
      term.reject = false
      term.resize(3, 2)
      backend.resize(3, 2)
      term.reset_counts
      Screen.new(backend).cell(2, 1, 'X', Theme.text)
      backend.flush
      term.set_calls.should eq(6)
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq(" ")
      term.buffer.get_cell(2, 1).not_nil!.grapheme.should eq("X")
      backend.flush
      term.set_calls.should eq(6)
    end

    it "retries disjoint updates on distant rows and clears both edges of a wide overlap" do
      term = FakeTerm.new(8, 30)
      backend = TermisuBackend.new(term)
      s = Screen.new(backend)
      s.text(1, 0, "한글", Theme.text)
      backend.flush
      term.reject = true
      term.reset_counts
      s.cell(2, 0, '界', Theme.accent)
      s.cell(0, 29, 'X', Theme.text)
      s.cell(7, 29, 'Y', Theme.text)
      backend.flush
      term.set_calls.should eq(5)
      term.reject = false
      backend.flush
      term.set_calls.should eq(10)
      {1, 4}.each { |col| term.buffer.get_cell(col, 0).not_nil!.grapheme.should eq(" ") }
      term.buffer.get_cell(2, 0).not_nil!.grapheme.should eq("界")
      term.buffer.get_cell(7, 29).not_nil!.grapheme.should eq("Y")
    end

    it "clips uniform ASCII on wide boundaries without bypassing watches or styled cells" do
      term = FakeTerm.new(8, 2)
      backend = TermisuBackend.new(term)
      s = Screen.new(backend)
      s.text(0, 0, "한 글", Theme.text)
      s.text(0, 1, "한 글", Theme.text)
      backend.flush
      s.text(1, 0, "abc", Theme.red, Theme.panel, Attribute::Underline).should eq(4)
      s.text(-2, 1, "abcdef", Theme.accent, width: 5).should eq(3)
      s.watch = [Rect.new(5, 0, 1, 1)]
      s.text(4, 0, " W", Theme.green)
      s.inked?.should be_true
      s.styled_text(6, 1, "DE", [Theme.red, Theme.green], Theme.text)
      backend.flush
      (0..5).map { |x| term.buffer.get_cell(x, 0).not_nil!.grapheme }.join.should eq(" abc W")
      term.buffer.get_cell(1, 0).not_nil!.attr.should eq(Attribute::Underline)
      (0..2).map { |x| term.buffer.get_cell(x, 1).not_nil!.grapheme }.join.should eq("cd…")
      term.buffer.get_cell(7, 1).not_nil!.fg.should eq(Theme.green)
    end

    it "retries rejected rows and still presents idle frames" do
      term = FakeTerm.new(6, 10)
      backend = TermisuBackend.new(term)
      s = Screen.new(backend)
      backend.flush
      term.reset_counts
      term.reject = true
      s.cell(4, 7, 'A', Theme.text)
      s.fill(Rect.new(0, 2, 1, 1), Theme.panel)
      backend.flush
      term.set_calls.should eq(2)
      term.reject = false
      backend.flush
      term.set_calls.should eq(4)
      term.buffer.get_cell(4, 7).not_nil!.grapheme.should eq("A")
      backend.flush
      term.set_calls.should eq(4)
      term.renders.should eq(4)
      backend.flush(sync: true)
      term.set_calls.should eq(64)
    end

    it "clears both wide edges of a horizontal rule and honors verbatim mode" do
      term = FakeTerm.new(8, 2)
      backend = TermisuBackend.new(term, ascii: true)
      screen = Screen.new(backend)
      screen.text(0, 0, "한  글", Theme.text)
      backend.flush
      screen.hline(1, 0, 4)
      screen.verbatim { screen.hline(1, 1, 4) }
      backend.flush
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq(" ")
      term.buffer.get_cell(5, 0).not_nil!.grapheme.should eq(" ")
      (1..4).each do |col|
        term.buffer.get_cell(col, 0).not_nil!.grapheme.should eq("-")
        term.buffer.get_cell(col, 1).not_nil!.grapheme.should eq("─")
      end
    end

    it "keeps the layout when classic console chrome is drawn as ASCII" do
      fake = FakeTerm.new(40, 8)
      backend = TermisuBackend.new(fake, ascii: true)
      screen = Screen.new(backend)
      draw_frame(screen, ["╭─𝓰𝓸𝓻𝓲─╮│⣾안⏎"])
      backend.flush

      expected = "+-gori-+||안"
      x = 0
      expected.each_char do |char|
        fake.buffer.get_cell(x, 0).not_nil!.grapheme.should eq(char.to_s)
        x += Screen.display_width(char.to_s)
      end
      fake.buffer.get_cell(x, 0).not_nil!.grapheme.should eq(">")
      ConsoleGlyphs::ASCII.each_key { |glyph| Screen.display_width(glyph).should eq(1) }
    end

    it "selects ASCII for visible classic console windows" do
      ConsoleGlyphs.classic_window?("ConsoleWindowClass", visible: true).should be_true
      ConsoleGlyphs.classic_window?("ConsoleWindowClass", visible: false).should be_false
      ConsoleGlyphs.classic_window?("PseudoConsoleWindow", visible: true).should be_false
    end

    it "supports a launch-time override for console glyphs" do
      ConsoleGlyphs.ascii?("1").should be_true
      ConsoleGlyphs.ascii?("0").should be_false
    end

    it "leaves captured symbols in place while classic console chrome stays ASCII" do
      fake = FakeTerm.new(8, 3)
      backend = TermisuBackend.new(fake, ascii: true)
      screen = Screen.new(backend)
      screen.text(0, 0, "→┌…▎⌁", Theme.text)
      screen.verbatim { screen.text(0, 1, "→┌…▎⌁", Theme.text) }
      screen.text(0, 2, "→", Theme.text)
      backend.flush

      %w[> + … | ~].each_with_index do |glyph, x|
        fake.buffer.get_cell(x, 0).not_nil!.grapheme.should eq(glyph)
      end
      %w[→ ┌ … ▎ ⌁].each_with_index do |glyph, x|
        fake.buffer.get_cell(x, 1).not_nil!.grapheme.should eq(glyph)
      end
      fake.buffer.get_cell(0, 2).not_nil!.grapheme.should eq(">")
    end

    it "switches only a known Latin console face" do
      ConsoleGlyphs.narrow_console_face?("Consolas").should be_true
      ConsoleGlyphs.narrow_console_face?("Cascadia Mono").should be_true
      ConsoleGlyphs.narrow_console_face?("Malgun Gothic").should be_false
      ConsoleGlyphs.narrow_console_face?("").should be_false
      ConsoleGlyphs::FULLWIDTH_FACES.first.should eq("Malgun Gothic")
    end

    it "leaves termisu's buffer identical to eager forwarding (ASCII + CJK + scroll)" do
      w, h = 40, 12
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      bscreen = Screen.new(buffered)
      escreen = Screen.new(eager)

      frames = [
        ["GET /api HTTP/1.1", "Host: example.com", "안녕하세요 中文 test", "body line one"],
        ["GET /api HTTP/1.1", "Host: example.com", "안녕하세요 中文 test", "body line two"], # 1 line changed
        ["POST /x HTTP/1.1", "다른 줄 wide 文字", "narrow now", ""],                       # width transitions
        ["POST /x HTTP/1.1", "다른 줄 wide 文字", "narrow now", ""],                       # identical repaint
      ]

      frames.each do |lines|
        Gori::Tui.draw_frame(bscreen, lines)
        buffered.flush
        Gori::Tui.draw_frame(escreen, lines)
        # (eager buffer accumulates; comparing after each frame is fine — both hold the frame)
        diff = Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h)
        diff.should be_nil
      end
    end

    it "releases the far half of a wide glyph covered from the left" do
      fake = FakeTerm.new(4, 1)
      backend = TermisuBackend.new(fake)
      screen = Screen.new(backend)
      draw_frame(screen, ["abcd"])
      backend.flush

      # The second glyph covers the lead of the first. Its former tail
      # must clear the previous frame's 'd', even on a diff flush.
      screen.cell(2, 0, '한', Theme.text)
      screen.cell(1, 0, '글', Theme.text)
      backend.flush
      fake.buffer.get_cell(3, 0).should eq(Termisu::Cell.default)

      screen.cell(3, 0, '!', Theme.text)
      backend.flush
      fake.buffer.get_cell(1, 0).not_nil!.grapheme.should eq("글")
      fake.buffer.get_cell(3, 0).not_nil!.grapheme.should eq("!")
    end

    it "matches eager drawing across overlapping writes, clears and resizes" do
      fake = FakeTerm.new(8, 2)
      backend = TermisuBackend.new(fake)
      [8, 3, 1, 6].each do |width|
        fake.resize(width, 2)
        backend.resize(width, 2)
        eager = EagerRefBackend.new(width, 2)
        screens = [Screen.new(backend), Screen.new(eager)]
        width.times do |a|
          width.times do |b|
            screens.each do |screen|
              screen.fill(Rect.new(0, 0, width, 2), Theme.panel)
              screen.cell(a, 0, '한', Theme.text)
              screen.cell(b, 0, "👩‍💻", Theme.accent)
              screen.cell(b, 1, '글', Theme.text)
              screen.fill(Rect.new(a, 1, 1, 1), Theme.accent_bg)
            end
            backend.flush
            Gori::Tui.buffers_identical(eager.buffer, fake.buffer, width, 2).should be_nil
            fake.reset_counts
            backend.flush
            fake.set_calls.should eq(0)
          end
        end
      end
    end

    it "forwards zero cells on an unchanged repaint" do
      w, h = 40, 10
      fake = FakeTerm.new(w, h)
      buffered = TermisuBackend.new(fake)
      screen = Screen.new(buffered)
      lines = ["line one", "line two", "안녕 wide 中"]

      Gori::Tui.draw_frame(screen, lines)
      buffered.flush # first frame forwards everything
      first = fake.set_calls
      first.should be > 0

      fake.reset_counts
      Gori::Tui.draw_frame(screen, lines)
      buffered.flush # identical frame → nothing to forward
      fake.set_calls.should eq(0)
      fake.renders.should be > 0 # still calls render (termisu no-ops its own diff)
    end

    it "forwards only the changed cells on a partial update" do
      w, h = 40, 10
      fake = FakeTerm.new(w, h)
      buffered = TermisuBackend.new(fake)
      screen = Screen.new(buffered)

      Gori::Tui.draw_frame(screen, ["hello world", "second line"])
      buffered.flush
      fake.reset_counts

      # Change only the first line's last word.
      Gori::Tui.draw_frame(screen, ["hello there", "second line"])
      buffered.flush
      # Only the differing tail cells forward — far fewer than a full 40*10 = 400 repaint.
      fake.set_calls.should be > 0
      fake.set_calls.should be < 20
    end

    it "full-forwards after a sync (resize / external clear) and matches eager" do
      w, h = 30, 8
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      bscreen = Screen.new(buffered)
      escreen = Screen.new(eager)
      lines = ["alpha", "beta gamma", "wide 한글 中"]

      Gori::Tui.draw_frame(bscreen, lines)
      buffered.flush
      Gori::Tui.draw_frame(escreen, lines)

      # A sync repaint (as after a resize) must re-forward every cell even though the
      # frame is unchanged, so a corrupted/cleared terminal is fully restored.
      fake.reset_counts
      Gori::Tui.draw_frame(bscreen, lines)
      buffered.flush(sync: true)
      fake.set_calls.should be > 0
      fake.syncs.should be > 0
      Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
    end

    # An overlay (popup / prompt) drawn over CJK body text overwrites the continuation
    # column of a wide glyph. termisu clears the orphaned lead; the backend must too, or
    # @front caches a phantom lead that the diff never repairs (persistent corruption).
    it "keeps an overlay over CJK body identical to eager across repaints (continuation orphan)" do
      w, h = 24, 6
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      bscreen = Screen.new(buffered)
      escreen = Screen.new(eager)
      body = ["가나다라마 abcde", "wide 中文 text here", "한글 body 中 line"]

      # Frame 1: just the CJK body. Frame 2: an overlay bar over the middle of each row
      # (its left edge deliberately lands mid-glyph). Frame 3: back to body only. Every
      # frame must match eager — a cached phantom lead would surface on frame 3.
      3.times do |n|
        Gori::Tui.draw_frame(bscreen, body)
        Gori::Tui.draw_frame(escreen, body)
        if n == 1
          (0...h).each do |y|
            bscreen.text(3, y, "[OVERLAY]", Theme.text_bright, Theme.accent_bg)
            escreen.text(3, y, "[OVERLAY]", Theme.text_bright, Theme.accent_bg)
          end
        end
        buffered.flush
        Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
      end
    end

    # A width-2 glyph with no room at the last column: termisu rejects it and keeps the
    # previous cell; the backend must store the space termisu shows, not the phantom lead.
    it "matches eager for a wide glyph at the last column (no room)" do
      w, h = 8, 2
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      # Fill both, then force a wide glyph into the final column.
      (0...w).each { |x| eager.put(x, 0, " ", Theme.text, Theme.bg, Attribute::None); buffered.put(x, 0, " ", Theme.text, Theme.bg, Attribute::None) }
      eager.put(w - 1, 0, "中", Theme.text, Theme.bg, Attribute::None)
      buffered.put(w - 1, 0, "中", Theme.text, Theme.bg, Attribute::None)
      buffered.flush
      Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
    end

    # A standalone width-0 combining mark (e.g. malformed proxied body): termisu rejects
    # it; the backend must substitute a space so its grid matches what termisu holds.
    it "matches eager for a standalone width-0 combining mark" do
      w, h = 6, 2
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      (0...w).each { |x| eager.put(x, 0, " ", Theme.text, Theme.bg, Attribute::None); buffered.put(x, 0, " ", Theme.text, Theme.bg, Attribute::None) }
      eager.put(2, 0, "́", Theme.text, Theme.bg, Attribute::None) # combining acute, no base
      buffered.put(2, 0, "́", Theme.text, Theme.bg, Attribute::None)
      buffered.flush
      Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
    end

    # Resize is driven by the event (backend#resize), NOT a live ioctl: after a resize the
    # grid re-fits and the next flush full-repaints at the new dims, matching eager.
    it "re-fits its grid on resize and full-forwards at the new size" do
      fake = FakeTerm.new(20, 5)
      buffered = TermisuBackend.new(fake)
      screen = Screen.new(buffered)
      Gori::Tui.draw_frame(screen, ["hello", "world"])
      buffered.flush
      buffered.size.should eq({20, 5})

      # Grow to 30x8. In the real runner, termisu resizes its buffer (prepare_event) THEN the
      # event handler calls backend#resize with the same dims — mirror that order here.
      fake.resize(30, 8)     # prepare_event
      buffered.resize(30, 8) # event handler
      buffered.size.should eq({30, 8})
      screen2 = Screen.new(buffered) # picks up the new dims from backend#size
      screen2.width.should eq(30)

      eager = EagerRefBackend.new(30, 8)
      escreen = Screen.new(eager)
      Gori::Tui.draw_frame(screen2, ["resized", "wider frame now"])
      Gori::Tui.draw_frame(escreen, ["resized", "wider frame now"])
      buffered.flush(sync: true)
      fake.syncs.should be > 0
      Gori::Tui.buffers_identical(eager.buffer, fake.buffer, 30, 8).should be_nil
    end

    # `fill_span` is the bulk path `Screen#fill` takes now; it must leave the grid exactly as
    # the per-cell path did, and the only place the two can disagree is a wide glyph the span
    # touches: its lead just outside the span's left edge, its continuation just past the
    # right edge, or both halves inside. Each is drawn, then filled over, then compared
    # against eager forwarding of the same sequence.
    it "fills over a wide glyph at either edge and inside a span identically to eager" do
      w, h = 20, 4
      fake = FakeTerm.new(w, h)
      eager = EagerRefBackend.new(w, h)
      buffered = TermisuBackend.new(fake)
      bscreen = Screen.new(buffered)
      escreen = Screen.new(eager)
      [bscreen, escreen].each do |sc|
        sc.fill(Rect.new(0, 0, w, h), Theme.bg)
        sc.text(4, 0, "中", Theme.text)                 # lead at 4, continuation at 5
        sc.fill(Rect.new(5, 0, 6, 1), Theme.accent_bg) # span starts ON the continuation → lead orphaned
        sc.text(4, 1, "中", Theme.text)
        sc.fill(Rect.new(0, 1, 5, 1), Theme.accent_bg) # span ends ON the lead → continuation orphaned
        sc.text(4, 2, "中文", Theme.text)
        sc.fill(Rect.new(2, 2, 8, 1), Theme.accent_bg) # both halves inside
        sc.text(w - 2, 3, "中", Theme.text)
        sc.fill(Rect.new(w - 4, 3, 40, 1), Theme.accent_bg) # clipped at the right edge
        sc.fill(Rect.new(-3, 3, 5, 1), Theme.selection_dim) # clipped at the left edge
      end
      buffered.flush
      Gori::Tui.buffers_identical(eager.buffer, fake.buffer, w, h).should be_nil
    end

    it "clips a fill that leaves the screen entirely without writing anything" do
      w, h = 10, 3
      fake = FakeTerm.new(w, h)
      buffered = TermisuBackend.new(fake)
      screen = Screen.new(buffered)
      screen.fill(Rect.new(0, 0, w, h), Theme.bg)
      buffered.flush
      fake.reset_counts
      screen.fill(Rect.new(w, 0, 5, h), Theme.accent_bg)  # off the right
      screen.fill(Rect.new(0, h, w, 2), Theme.accent_bg)  # off the bottom
      screen.fill(Rect.new(-5, 0, 5, h), Theme.accent_bg) # off the left
      buffered.flush
      fake.set_calls.should eq(0)
    end
  end
end

module Gori::Tui
  describe TermisuBackend do
    it "releases wide glyphs on both sides of a rule and keeps verbatim strokes" do
      [true, false].each do |ascii|
        term = FakeTerm.new(8, 3)
        backend = TermisuBackend.new(term, ascii: ascii)
        view = Screen.new(backend)
        3.times { |y| view.text(0, y, "한한한한", Theme.text) }
        backend.flush
        view.rule_column(1, -1, 5, Theme.text, Theme.bg)
        view.verbatim { view.rule_column(4, 0, 3, Theme.text, Theme.bg, heavy: true) }
        view.hline(1, 1, 6, '█', Theme.text, Theme.bg, Attribute::Bold)
        backend.flush
        expected = Termisu::Buffer.new(8, 3)
        3.times do |y|
          4.times { |x| expected.set_cell(2 * x, y, "한", fg: Theme.text, bg: Theme.bg) }
          expected.set_cell(1, y, ascii ? "|" : "│", fg: Theme.text, bg: Theme.bg)
          expected.set_cell(4, y, "┃", fg: Theme.text, bg: Theme.bg)
        end
        6.times { |x| expected.set_cell(1 + x, 1, "█", fg: Theme.text, bg: Theme.bg, attr: Attribute::Bold) }
        Gori::Tui.buffers_identical(term.buffer, expected, 8, 3).should be_nil
        term.reset_counts
        backend.flush
        term.set_calls.should eq(0)
      end
    end

    it "preserves both wide-cell edges and colour offsets on a styled span" do
      term = FakeTerm.new(9, 1)
      backend = TermisuBackend.new(term, ascii: false)
      view = Screen.new(backend)
      view.text(0, 0, "가나다라", Theme.text)
      backend.flush
      colors = [Theme.text, Theme.muted, Theme.accent]
      view.styled_text(1, 0, "ABCDEZ", colors, Theme.text, Theme.panel)
      backend.flush
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq(" ")
      term.buffer.get_cell(2, 0).not_nil!.fg.should eq(Theme.muted)
      term.buffer.get_cell(3, 0).not_nil!.fg.should eq(Theme.accent)
      term.buffer.get_cell(6, 0).not_nil!.grapheme.should eq("Z")
      term.buffer.get_cell(7, 0).not_nil!.grapheme.should eq(" ")
      calls = term.set_calls
      backend.flush
      term.set_calls.should eq(calls)
    end

    it "accepts a single wide letter only when its continuation fits" do
      term = FakeTerm.new(4, 2)
      backend = TermisuBackend.new(term, ascii: false)
      view = Screen.new(backend)
      view.cell(2, 0, '힣', Theme.text)
      view.cell(3, 1, '一', Theme.accent)
      backend.flush
      term.buffer.get_cell(2, 0).not_nil!.grapheme.should eq("힣")
      term.buffer.get_cell(3, 1).not_nil!.grapheme.should eq(" ")
    end

    it "tracks partial writes and failed flushes after a full canvas" do
      term = FakeTerm.new(8, 3)
      backend = TermisuBackend.new(term, ascii: false)
      view = Screen.new(backend)
      view.fill(Rect.new(0, 0, 8, 3), Theme.bg)
      view.text(0, 0, "abc", Theme.text)
      backend.flush
      view.fill(Rect.new(0, 0, 8, 1), Theme.panel)
      view.cell(7, 2, 'z', Theme.text)
      term.reject = true
      backend.flush
      term.reject = false
      backend.flush
      term.buffer.get_cell(7, 2).not_nil!.grapheme.should eq("z")
      view.cell(3, 1, 'Y', Theme.accent)
      backend.flush
      term.buffer.get_cell(3, 1).not_nil!.grapheme.should eq("Y")
    end

    it "matches Termisu at both edges of clipped plain ASCII spans" do
      term = FakeTerm.new(4, 2)
      backend = TermisuBackend.new(term, ascii: false)
      backend.ascii_span(-3, 0, "01234567".to_slice, Theme.accent, Theme.panel, Attribute::Bold)
      backend.ascii_span(2, 1, "ABCD".to_slice, Theme.text, Theme.bg, Attribute::Underline)
      backend.flush
      "3456".each_char_with_index do |ch, i|
        cell = term.buffer.get_cell(i, 0).not_nil!
        {cell.grapheme, cell.attr}.should eq({ch.to_s, Attribute::Bold})
      end
      term.buffer.get_cell(2, 1).not_nil!.grapheme.should eq("A")
      term.buffer.get_cell(3, 1).not_nil!.grapheme.should eq("B")
    end

    it "keeps box, block and Braille scalars narrow and measures extensions separately" do
      term = FakeTerm.new(3, 1)
      backend = TermisuBackend.new(term, ascii: false)
      [0x2500..0x259f, 0x2800..0x28ff].each do |range|
        range.each do |cp|
          Termisu::UnicodeWidth.codepoint_width(cp).should eq(1)
          backend.put(2, 0, cp.chr, Theme.text, Theme.bg, Attribute::None)
          backend.flush
          term.buffer.get_cell(2, 0).not_nil!.grapheme.should eq(cp.chr.to_s)
        end
      end
      backend.put(0, 0, "─\u0301", Theme.text, Theme.bg, Attribute::None)
      backend.flush
      term.buffer.get_cell(0, 0).not_nil!.grapheme.should eq("─\u0301")
    end

    it "preserves styles and clears adjacent continuations when writing a label" do
      term = FakeTerm.new(8, 1)
      backend = TermisuBackend.new(term, ascii: false)
      view = Screen.new(backend)
      view.text(0, 0, "가나다라", Theme.text)
      backend.flush
      view.cell(1, 0, '\u200b', Theme.accent, Theme.panel, Attribute::Bold)
      backend.flush
      " ⟨ZWSP⟩ ".each_char_with_index do |ch, x|
        cell = term.buffer.get_cell(x, 0).not_nil!
        cell.grapheme.should eq(ch.to_s)
        cell.attr.should eq(Attribute::Bold) if 1 <= x <= 6
      end
    end
  end
end
