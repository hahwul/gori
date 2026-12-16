require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# Records the exact String object handed to `put`, so a spec can prove Screen#cell
# reuses one interned String for a repeated non-ASCII glyph instead of allocating per cell.
private class CaptureBackend < Gori::Tui::Backend
  getter drawn = [] of String

  def initialize(@w : Int32, @h : Int32)
  end

  def put(x : Int32, y : Int32, grapheme : Char | String, fg : Gori::Tui::Color, bg : Gori::Tui::Color, attr : Gori::Tui::Attribute) : Nil
    @drawn << (grapheme.is_a?(String) ? grapheme : grapheme.to_s)
  end

  def size : {Int32, Int32}
    {@w, @h}
  end
end

describe Gori::Tui::Rect do
  it "computes edges and containment" do
    r = Rect.new(2, 3, 10, 5)
    r.right.should eq(12)
    r.bottom.should eq(8)
    r.contains?(2, 3).should be_true
    r.contains?(12, 3).should be_false
    r.inset(1, 1).should eq(Rect.new(3, 4, 8, 3))
  end
end

describe Gori::Tui::Screen do
  it "draw_width counts a raw control char as 1 column (inverse of column_for)" do
    line = "ab\rc" # a lone CR between visible characters
    # CR is shown as a named badge in both the display and the caret measure.
    Screen.display_width(line).should eq(7)
    Screen.draw_width(line).should eq(7)
    Screen.column_for(line, Screen.draw_width(line)).should eq(line.size) # round-trips
  end

  it "draw_width equals display_width for plain text and doubles wide glyphs" do
    Screen.draw_width("hello").should eq(5)
    Screen.draw_width("日本").should eq(4) # CJK: 2 columns each, same as display_width
  end

  it "measures a tab by the visible TAB badge in display and caret paths" do
    Screen.display_width("\t").should eq(5)
    Screen.grapheme_cols("\t").should eq(5)
    Screen.draw_width("a\tb").should eq(7)
    Screen.draw_width_upto("a\tb", 10).should eq(7)
    Screen.draw_width_upto("a\tb", 2).should eq(6)
  end

  # The two measures, pinned side by side. Both render unsafe codepoints as named badges;
  # draw_width retains its ≥1-per-cluster floor for any remaining zero-width grapheme.
  #
  # `column_width` used to sit between them, flooring every CODEPOINT to ≥1 to serve a
  # per-codepoint caret. The `was` column below is what it returned. draw_width SUBSUMES
  # it: identical wherever column_width mattered (control chars, zero-width chars — each
  # its own cluster, still floored to ≥1) and different only where column_width was wrong
  # against the screen, which is what painted a duplicate glyph past any cluster.
  describe "display_width vs draw_width" do
    skin = "\u{1F44D}\u{1F3FD}"                                             # 👍🏽 thumbs-up + skin-tone modifier (2 cps)
    zwj = "\u{1F468}\u{200D}\u{1F4BB}"                                      # 👨‍💻 man + ZWJ + laptop (3 cps)
    family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}" # 👨‍👩‍👧‍👦 4 people + 3 ZWJ (7 cps)
    nfd_han = "\u{1112}\u{1161}\u{11ab}"                                    # 한 as 3 conjoining jamo

    # {label, string, display_width, draw_width, what column_width used to return}
    cases = [
      {"tab", "a\tb", 7, 7, 7},        # TAB expands to its five-column badge
      {"ZWSP", "a\u{200B}b", 8, 8, 8}, # ZWSP expands to its six-column badge
      {"BOM", "a\u{FEFF}b", 7, 7, 7},  # BOM expands to its five-column badge
      {"skin tone", skin, 2, 2, 11},   # one emoji cluster; isolated modifier is named
      {"ZWJ", zwj, 2, 2, 9},           # family shaping stays one two-column glyph
      {"family", family, 2, 2, 23},    # visible emoji cluster, isolated ZWJs are named
      {"keycap", "1\u{FE0F}\u{20E3}", 2, 2, 15},
      {"CJK", "한글", 4, 4, 4},              # wide but single-codepoint: both agree
      {"NFD Hangul", nfd_han, 2, 2, 4},    # 3 jamo in ONE cluster
      {"combining", "e\u{0301}", 1, 1, 9}, # attached mark stays with its visible base
    ]

    cases.each do |(label, str, dw, gw, was_cw)|
      it "measures #{label} as display=#{dw} draw=#{gw} (column_width was #{was_cw})" do
        Screen.display_width(str).should eq(dw)
        Screen.draw_width(str).should eq(gw)
        # Per-codepoint measurement differs from the intact display of composed graphemes.
        str.each_char.sum { |c| {Screen.display_width(c.to_s), 1}.max }.should eq(was_cw)
      end
    end

    it "draw_width equals the columns Screen#text actually advances" do
      # The authoritative check: whatever `text` returns as its end-x IS the drawn width.
      cases.each do |(label, str, _, gw, _)|
        b = MemoryBackend.new(40, 1)
        Screen.new(b).text(0, 0, str, Theme.text).should eq(gw) # (#{label})
      end
    end

    # THE invariant the collapse buys: draw_width and column_for are exact inverses at
    # every cluster boundary, so the caret column and the click that maps back to it can
    # no longer disagree. Two similar-but-different floored measures is what let #278
    # (tabs) and #285 (emoji) trade off against each other; there is now only one.
    it "column_for inverts draw_width at every cluster boundary" do
      strings = [
        "hello world",                    # ASCII (the fast path on both sides)
        "a\tb\tc",                        # tabs — the #278 case
        "ab\rc",                          # raw control
        "한글",                             # NFC CJK, wide, 1 cp per cluster
        nfd_han + "글",                    # NFD Hangul — jamo cluster next to a precomposed one
        "cafe\u{0301} au lait",           # NFD Latin, combining mark mid-word
        "x#{skin}y",                      # skin tone
        "x#{zwj}y",                       # ZWJ pair
        "x#{family}y",                    # 4-person ZWJ family — 9 columns of old drift
        "1\u{FE0F}\u{20E3}!",             # keycap
        "a\u{200B}b\u{FEFF}c",            # zero-width chars, each its own cluster
        "a\t한#{skin}e\u{0301}#{family}z", # everything at once
      ]
      strings.each do |s|
        # Walk the cluster boundaries: at each, the column is draw_width of the prefix and
        # column_for must map that column back to exactly that character index.
        i = 0
        s.each_grapheme do |g|
          col = Screen.draw_width(s[0, i])
          Screen.column_for(s, col).should eq(i) # (#{s.inspect} @ #{i})
          i += g.size
        end
        # …including the end of the string.
        Screen.column_for(s, Screen.draw_width(s)).should eq(s.size) # (#{s.inspect} end)
      end
    end

    # `column_for_click` is the POINTER's inverse: same cluster grid, but a column in the FAR
    # half of a cluster resolves to the boundary AFTER it. Flooring made the whole 2-cell
    # footprint of a Hangul syllable resolve to the position before it, so half of every
    # pointer position over such text landed a character short — a drag ending on the right
    # half of `트` copied one glyph less than it covered, and a click on the right half of `한`
    # put the caret in front of it.
    it "column_for_click rounds a pointer to the NEAREST cluster boundary" do
      s = "한글 선택"                                # 한 0-1, 글 2-3, space 4, 선 5-6, 택 7-8
      Screen.column_for_click(s, 0).should eq(0) # near half of 한 → before it
      Screen.column_for_click(s, 1).should eq(1) # FAR half of 한 → after it
      Screen.column_for_click(s, 2).should eq(1)
      Screen.column_for_click(s, 3).should eq(2) # far half of 글
      Screen.column_for_click(s, 4).should eq(2) # the space (1 cell — no far half)
      Screen.column_for_click(s, 8).should eq(5) # far half of 택 → end of string
    end

    # The ASCII half of the same rule, and the reason it could be adopted at every hit test at
    # once: a 1-column cluster has no far half, so the two agree everywhere on ASCII and no
    # existing click behaviour moved.
    it "column_for_click is identical to column_for on 1-column clusters" do
      ["hello world", "GET /x?a=1 HTTP/1.1"].each do |s|
        (-2..Screen.draw_width(s) + 2).each do |col|
          Screen.column_for_click(s, col).should eq(Screen.column_for(s, col)) # (#{s.inspect} @ #{col})
        end
      end
    end

    it "distinguishes the glyph under the pointer from the rounded caret" do
      text = "한 /"
      Screen.pointer_hit(text, 1).should eq(Screen::PointerHit.new(1, 0))
      Screen.pointer_hit(text, 2).should eq(Screen::PointerHit.new(1, 1))
      Screen.pointer_hit(text, 3).should eq(Screen::PointerHit.new(2, 2))
      Screen.pointer_hit(text, 4).should eq(Screen::PointerHit.new(3, nil))
    end

    it "does not report clipped glyphs or ellipses as word hits" do
      Screen.pointer_hit("x한abc", 2, left: 2, width: 3).character.should be_nil
      Screen.pointer_hit("x한abc", 4, left: 2, width: 3).character.should be_nil
      Screen.pointer_hit("x한abc", 3, left: 2, width: 3).character.should eq(2)
    end

    it "column_for never returns an index inside a cluster" do
      # Every column a click can produce must resolve to a cluster START, so a click can
      # never drop the caret between the `e` and the combining acute of `é`.
      s = "a\t한#{skin}e\u{0301}#{family}z"
      starts = [] of Int32
      i = 0
      s.each_grapheme { |g| starts << i; i += g.size }
      starts << s.size
      (-3..Screen.draw_width(s) + 3).each do |col|
        starts.should contain(Screen.column_for(s, col)) # (col #{col})
      end
    end

    it "cannot be summed per CHARACTER — that re-creates the retired measure" do
      # The trap eight duplicated selection-tint helpers fell into. draw_width of a SINGLE
      # char is identical to the old per-codepoint measure (one char is always one
      # cluster), so summing it char-by-char silently rebuilds column_width and drifts
      # right by each cluster's inflation — while the caret and base draw in the same view
      # measure per cluster. Drawing char-by-char is worse still: it shreds a cluster
      # across cells. Any new copy of that helper must iterate CLUSTERS.
      [{"cafe\u{0301}xyz", 7, 15}, {family, 2, 23}, {nfd_han, 2, 4}].each do |(s, whole, per_char)|
        Screen.draw_width(s).should eq(whole)
        s.each_char.sum { |c| Screen.draw_width(c.to_s) }.should eq(per_char)
      end
    end

    it "treats the LF of a CRLF pair as cluster interior, not a boundary" do
      # boundary?, the O(1) fast path in front of the grapheme walk, must not answer "yes"
      # here. An `ascii_only?` short-circuit did: "a\r\nb" is all-ASCII, so index 2 (the
      # \n, which UAX #29 GB3 binds to the \r) looked like a fresh cluster. That is the
      # UNSAFE direction — a false "already a boundary" skips the snap and strands the
      # caret mid-cluster. No caller can reach it today (every line producer splits on
      # '\n' first) but the predicate must be right on its own terms.
      s = "a\r\nb"
      s.ascii_only?.should be_true # the trap: the short-circuit used to stop here
      s.graphemes.size.should eq(3)
      Screen.cluster_start(s, 2).should eq(1) # into the \r\n cluster, not 2
      Screen.cluster_end(s, 2).should eq(3)
    end

    it "cluster_start / cluster_end snap to boundaries and are identity on them" do
      s = "a#{skin}e\u{0301}\u{0600}7z"
      starts = [] of Int32
      i = 0
      s.each_grapheme { |g| starts << i; i += g.size }
      starts << s.size
      starts.each do |b|
        Screen.cluster_start(s, b).should eq(b) # already a boundary → unchanged
        Screen.cluster_end(s, b).should eq(b)
      end
      (0..s.size).each do |j|
        st = Screen.cluster_start(s, j)
        en = Screen.cluster_end(s, j)
        starts.should contain(st)
        starts.should contain(en)
        st.should be <= j
        en.should be >= j
      end
    end

    it "draw_width_upto early-exits without walking the rest of the line" do
      # Same contract as display_width_upto / column_width_upto: returns a value >= limit
      # once reached, exact below it. The h-scroll clamps run per frame, so a minified
      # multi-MB line must never be measured in full.
      Screen.draw_width_upto(zwj + "abcdefgh", 100).should eq(10) # exact under the limit
      Screen.draw_width_upto(zwj + "abcdefgh", 4).should be >= 4  # stopped early
      Screen.draw_width_upto("", 5).should eq(0)
      Screen.draw_width_upto("abc", 0).should eq(0)
      # ASCII fast path stays exact and capped
      Screen.draw_width_upto("abcdef", 3).should eq(3)
      Screen.draw_width_upto("abcdef", 99).should eq(6)
    end

    it "draw_width keeps the printable ASCII fast path exact" do
      # Control bytes leave the ASCII shortcut because their named badges span several cells.
      Screen.draw_width("hello").should eq(5)
      Screen.draw_width("a\tb").should eq(7)
      Screen.draw_width("ab\rc").should eq(7)
      Screen.draw_width("").should eq(0)
    end
  end

  # Screen#input_line is the shared single-line field renderer (~30 call sites: Scope,
  # Rules, Palette, the History query bar, every TextField overlay). Its caret and its
  # click inverse have to be exact inverses of each other, or the block caret paints over
  # the neighbouring glyph and a click lands off by the same amount. They drifted: the
  # caret was measured with display_width (a zero-width char = 0 columns) while every
  # field's click-to-cursor goes through Screen.column_for, which floors each CODEPOINT to
  # ≥1. `parse_printable` accepts U+200B / U+FEFF / a combining mark unfiltered, and a URL
  # carrying a zero-width char is a stock filter-bypass payload — reachable input here.
  it "scrolls enough to show the whole glyph under a wide caret" do
    {"한", "👩‍💻"}.each do |glyph|
      backend = MemoryBackend.new(8, 1)
      screen = Screen.new(backend)
      screen.cell(5, 0, '│', Theme.border)
      value = "abcd#{glyph}z"
      start = screen.input_line(0, 0, value, 4, "", Theme.text, width: 5, prev_start: 0)
      screen.desired_cursor.should eq({3, 0})
      backend.cluster_grid[0][3].should eq(glyph)
      backend.grid[0][5].should eq('│')
      Screen.input_click(value, start, 3).should eq(4)
    end
  end

  it "never opens an input_line window on a combining mark" do
    value = "ab" + "e\u0301" * 10 # ten é, each a base + combining acute
    start = Screen.input_start(value, value.size, "", 6)
    start.should be > 0
    Screen.cluster_start(value, start).should eq(start)
  end

  it "draws the caret on an intact grapheme even when a caller supplies an interior index" do
    glyph = "👩‍💻"
    backend = MemoryBackend.new(12, 1)
    screen = Screen.new(backend)
    screen.input_line(0, 0, "a#{glyph}b", 2, "", Theme.text)

    screen.desired_cursor.should eq({1, 0})
    backend.cluster_grid[0][1].should eq(glyph)
    backend.bg_at(1, 0).should eq(Theme.accent)
    backend.grid[0][3].should eq('b')
  end

  it "keeps a filter grapheme intact across a syntax color boundary" do
    query = "(\u0301x)"
    colors = Highlight.filter_query(query)
    colors[0].should_not eq(colors[1])
    backend = MemoryBackend.new(12, 1)
    screen = Screen.new(backend)

    screen.styled_text(0, 0, query, colors, Theme.text).should eq(3)
    backend.cluster_grid[0][0].should eq("(\u0301")
    backend.fg_at(0, 0).should eq(colors[0])
    backend.grid[0][1].should eq('x')
  end

  it "clips a highlighted filter as one line, even when a color run ends at the edge" do
    query = "(alpha)"
    colors = Highlight.filter_query(query)
    backend = MemoryBackend.new(12, 1)
    screen = Screen.new(backend)

    screen.styled_text(0, 0, query, colors, Theme.text, width: 6).should eq(6)
    backend.row(0).should eq("(alph…      ")
    backend.fg_at(1, 0).should eq(colors[1])
  end

  it "input_line uses the named badge width for the caret and click inverse" do
    value = "ab\u{200B}cd" # ZWSP at index 2 is drawn as a six-column badge
    (0..value.size).each do |cx|
      b = MemoryBackend.new(40, 3)
      Screen.new(b).input_line(0, 1, value, cx, "", Theme.text)
      # The block caret covers its visible grapheme: a badge can span several cells.
      col = (0...40).select { |x| b.bg_at(x, 1) == Theme.accent }
      cursor_width = cx < value.size ? Screen.grapheme_cols(value[cx].to_s) : 1
      cursor_x = Screen.draw_width(value[0, cx])
      col.should eq((cursor_x...cursor_x + cursor_width).to_a)
      Screen.column_for(value, col[0]).should eq(cx)
      Screen.display_width(value[0, cx]).should eq(cursor_x)
    end
    Screen.display_width(value[0, 3]).should eq(8)
    Screen.draw_width(value[0, 3]).should eq(8)
  end

  # The field never scrolled: a caret past the right edge drew no caret cell and set no
  # cursor, so a long issue title or QL query was typed blind and an IME preedit vanished.
  it "input_line scrolls a value wider than the field so the caret and cursor stay visible" do
    value = "0123456789" * 3 # 30 chars into a 10-column field
    b = MemoryBackend.new(40, 1)
    screen = Screen.new(b)
    start = screen.input_line(2, 0, value, value.size, "", Theme.text, width: 10)
    start.should eq(21) # nine chars of tail + the caret cell
    b.row(0)[2, 9].should eq("123456789")
    b.bg_at(11, 0).should eq(Theme.accent) # caret on the field's last cell
    screen.desired_cursor.should eq({11, 0})
    Screen.input_click(value, start, 0).should eq(21) # a click rebases by the drawn window

    # A preedit keeps its own cells AND the caret inside the field.
    b2 = MemoryBackend.new(40, 1)
    s2 = Screen.new(b2)
    s2.input_line(0, 0, value, value.size, "가나", Theme.text, width: 10)
    b2.row(0).should start_with("56789가") # a wide glyph's second cell reads as a blank
    s2.desired_cursor.should eq({9, 0})
  end

  it "reserves a cursor cell when IME composition is wider than the field" do
    backend = MemoryBackend.new(8, 1)
    screen = Screen.new(backend)
    screen.cell(6, 0, '│', Theme.border)

    screen.input_line(1, 0, "abc", 3, "가나다라마", Theme.text, width: 5)

    backend.grid[0][3].should eq('…')
    screen.desired_cursor.should eq({4, 0})
    backend.bg_at(4, 0).should eq(Theme.accent)
    backend.grid[0][6].should eq('│')
  end

  it "leaves the committed suffix intact beside an IME caret" do
    backend = MemoryBackend.new(10, 1)
    screen = Screen.new(backend)

    screen.input_line(0, 0, "a한b", 1, "나", Theme.text)

    screen.desired_cursor.should eq({3, 0})
    backend.bg_at(3, 0).should eq(Theme.accent)
    backend.cluster_grid[0][4].should eq("한")
    backend.cont_grid[0][5].should be_true
    backend.grid[0][6].should eq('b')
  end

  it "text draws a named tab badge in ASCII and mixed paths" do
    b1 = MemoryBackend.new(10, 1)
    Screen.new(b1).text(0, 0, "a\tb", Theme.text)
    b1.row(0).rstrip.should eq("a⟨TAB⟩b")
    b2 = MemoryBackend.new(10, 1)
    Screen.new(b2).text(0, 0, "a\t가", Theme.text)
    b2.row(0).rstrip.should eq("a⟨TAB⟩가")
  end

  it "fit truncates a too-wide string with an ellipsis and returns a fitting one whole" do
    screen = Screen.new(MemoryBackend.new(10, 1))
    screen.fit("hello", 10).should eq("hello")   # fits → unchanged
    screen.fit("hello", 5).should eq("hello")    # exactly fits → no ellipsis
    screen.fit("abcdefgh", 5).should eq("abcd…") # overflows → 4 chars + ellipsis = width 5
    screen.fit("日本語テスト", 5).should eq("日本…")     # wide glyphs (2 cols): 2+2+ellipsis = 5
    screen.fit("x", 0).should eq("")
  end

  it "interns non-ASCII glyph cells so a repeated glyph reuses one String (no per-cell alloc)" do
    cap = CaptureBackend.new(10, 2)
    screen = Screen.new(cap)
    screen.cell(0, 0, '┃', Theme.text) # box-drawing glyph — the scroll gauge thumb
    screen.cell(1, 0, '┃', Theme.text)
    cap.drawn.size.should eq(2)
    cap.drawn[0].should eq("┃")                     # renders the correct glyph
    cap.drawn[0].same?(cap.drawn[1]).should be_true # …and the SAME interned instance, not a fresh String
  end
end

describe Gori::Tui::Layout do
  it "splits the screen into topbar / menu / rule / body (inset with padding) / status" do
    l = Layout.compute(100, 30)
    hpad = Layout::H_PADDING
    vpad = Layout::V_PADDING
    iw = 100 - 2 * hpad
    ih = 30 - 2 * vpad
    l.topbar.should eq(Rect.new(hpad, vpad + 0, iw, 1))
    l.rule.should eq(Rect.new(hpad, vpad + 1, iw, 1)) # header hairline under the logo row
    l.menu.should eq(Rect.new(hpad, vpad + 2, iw, 1))
    l.status.should eq(Rect.new(hpad, vpad + ih - 1, iw, 1))
    l.body.should eq(Rect.new(hpad, vpad + 3, iw, ih - 4)) # inset vertically and horizontally
  end

  it "still accepts the original min size in usable? (padding handled inside)" do
    Layout.usable?(40, 8).should be_true
    Layout.usable?(39, 8).should be_false
    Layout.usable?(40, 7).should be_false
  end

  it "flags too-small terminals" do
    Layout.usable?(30, 5).should be_false
    Layout.usable?(120, 40).should be_true
  end
end

describe Gori::Tui::Screen do
  it "writes text and truncates with an ellipsis past the width" do
    backend = MemoryBackend.new(20, 3)
    screen = Screen.new(backend)
    screen.text(0, 0, "hello", Theme.text)
    backend.row(0).rstrip.should eq("hello")

    screen.text(0, 1, "abcdefghij", Theme.text, width: 5)
    backend.row(1)[0, 5].should eq("abcd…")
  end

  it "clips text to the right edge" do
    backend = MemoryBackend.new(5, 2)
    screen = Screen.new(backend)
    screen.text(3, 0, "overflowing", Theme.text) # only 2 columns left (x=3,4)
    backend.row(0).should eq("   o…")            # cols 0-2 blank, then fit("...",2)
  end
end

describe Gori::Tui::Chrome do
  it "renders the segmented tab menu and brightens the active one when focused" do
    backend = MemoryBackend.new(90, 2)
    screen = Screen.new(backend)
    Chrome.render_menu(screen, Rect.new(0, 1, 90, 1),
      active_tab: :project, focused: true, intercept_count: 3)

    backend.contains?("Project").should be_true
    backend.contains?("History").should be_true
    backend.contains?("Intercept").should be_true
    backend.contains?("Target").should be_true
    backend.contains?("(3)").should be_true      # held-message badge on Intercept (the only tab-bar count)
    backend.contains?("Issues(").should be_false # issues/repeater/notes carry no count badge
    # active segment ` Project ` (now first tab) starts at col 2 (rect.x+1 fill, +1 pad); FOCUS_GOLD pill.
    backend.fg_at(2, 1).should eq(Theme.ink_on(Theme.focus_gold))
    backend.bg_at(2, 1).should eq(Theme.focus_gold)
    backend.fg_at(12, 1).should eq(Theme.muted) # an inactive label (History) is muted
  end

  it "settles the active segment to bold TEXT (no gold pill) when the menu is unfocused" do
    backend = MemoryBackend.new(90, 2)
    Chrome.render_menu(Screen.new(backend), Rect.new(0, 1, 90, 1),
      active_tab: :project, focused: false)
    backend.fg_at(2, 1).should eq(Theme.text) # active but body-focused: present, not lit
    backend.bg_at(2, 1).should eq(Theme.selection_dim)
    backend.bg_at(2, 1).should_not eq(Theme.focus_gold)
  end

  it "windows the tab strip so the active tab stays visible when the row is too narrow" do
    backend = MemoryBackend.new(30, 2)
    Chrome.render_menu(Screen.new(backend), Rect.new(0, 1, 30, 1),
      active_tab: :help, focused: true)      # last tab — can't all fit in 30 cols
    backend.contains?("Help").should be_true # scrolled into view, not dropped
    backend.row(1).should contain("‹")       # indicator that earlier tabs are hidden
  end

  it "renders the focus-area badge at the far left of the status bar" do
    backend = MemoryBackend.new(90, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
      focus: "BODY", hints: "↹ pane · esc tabs", activity: {"scanning", Theme.accent})
    backend.contains?("BODY").should be_true
    backend.fg_at(1, 0).should eq(Theme.text_bright) # badge text is bright (col 0 is the leading pad)
    backend.contains?("↹ pane").should be_true       # hints still render to the right of the badge
    backend.contains?("scanning").should be_true     # the activity chip renders on the right
  end

  it "keeps the focus badge intact when a chip would otherwise overflow a narrow bar" do
    # 36-col status rect ≈ a 40-col terminal (the minimum supported size). The activity
    # label here is wide enough (>27 cols) that its natural right-aligned x falls left of
    # the hint start, so the min_x floor MUST clamp it — proving the clamp protects the
    # persistent focus badge rather than the chip merely happening to fit.
    backend = MemoryBackend.new(36, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 36, 1),
      focus: "ISSUE", hints: "type title · esc cancel",
      activity: {"scanning a very long-running background job", Theme.accent})
    backend.row(0)[0, 7].should eq(" ISSUE ") # badge survives, no chip bled into it
    backend.fg_at(1, 0).should eq(Theme.text_bright)
    backend.contains?("scanning").should be_true # chip still present (floored at the hint start, truncated at the right edge)
  end

  it "anchors the resource readout to the right of the activity chip" do
    # The resource chip is fixed-width and drawn LAST so it owns the right edge: a job
    # starting or ending must not slide the readout around under the operator's eye.
    backend = MemoryBackend.new(90, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
      focus: "BODY", hints: "↹ pane · esc tabs",
      activity: {"scanning", Theme.accent}, resource: "CPU 12% MEM 48M")
    row = backend.row(0)
    res_x = row.index("CPU 12%").not_nil!
    row.index("scanning").not_nil!.should be < res_x # activity sits to its left
    # …and the readout ends flush against render_chips' one-column right pad.
    (res_x + "CPU 12% MEM 48M".size).should eq(90 - 1)
    backend.fg_at(res_x, 0).should eq(Theme.muted) # a passive readout, not an alert
  end

  it "retains command access and the exit as whole pairs before optional navigation" do
    hints = HintRow.new
    hints.arrows("Tabs", :secondary, horizontal: true)
    hints.enter("Open")
    hints.add("Ctrl+P", "Palette", :essential, compact: "^P")
    hints.escape("Back")
    backend = MemoryBackend.new(80, 3)
    screen = Screen.new(backend)
    [80, 28, 19].each_with_index { |w, i| hints.draw(screen, 0, i, w) }
    backend.row(0).rstrip.should eq("←→:Tabs  Enter:Open  Ctrl+P:Palette  Esc:Back")
    backend.row(1).rstrip.should eq("↵:Open  ^P:Palette  Esc:Back")
    backend.row(2).rstrip.should eq("^P:Palette Esc:Back")
  end

  it "makes the CPU/MEM meter, then the clock, yield their room to overflowing hints" do
    hints = "←/→ panes · ↓/↵ enter · ⇧N/⇧P flow · ↑/← list · ^R repeater · ↹ pane · space cmds"
    backend = MemoryBackend.new(100, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 100, 1),
      focus: "DETAIL", hints: hints, resource: "CPU 1% MEM 54M", time: "02:30 PM")
    row = backend.row(0)
    row.should contain("space cmds") # the whole hint fits once the meter steps aside
    row.should_not contain("CPU")
    row.should contain("02:30 PM") # the clock only goes when the meter was not enough
    row.should_not contain("…")
  end

  it "leaves the status bar chip-free when the resource meter is off" do
    backend = MemoryBackend.new(90, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
      focus: "BODY", hints: "↹ pane · esc tabs", resource: nil)
    backend.contains?("CPU").should be_false
    backend.contains?("MEM").should be_false
  end

  it "anchors the clock at the far right of the status bar, right of the resource readout" do
    backend = MemoryBackend.new(90, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
      focus: "BODY", hints: "↹ pane · esc tabs", resource: "CPU 12% MEM 48M", time: "01:37 PM")
    row = backend.row(0)
    tx = row.index("01:37 PM").not_nil!
    row.index("CPU 12%").not_nil!.should be < tx # the readout stays left of the clock
    (tx + "01:37 PM".size).should eq(90 - 1)     # flush against the one-column right pad
    backend.fg_at(tx, 0).should eq(Theme.muted)
    backend.bg_at(tx, 0).should eq(Theme.panel) # nothing on this bar is a button
  end

  # Miss Ring in "bar" placement sits PAST the clock, on the edge of the bar. She can do
  # that only because she is the one animated thing here that never changes width; if she
  # ever did, she would drag the clock and the readout left on every blink. So the width
  # claim is asserted the way it is actually relied on — as the clock not moving.
  it "seats the companion chip at the far right, past the clock, without moving it" do
    # The resource readout varies too: it is the one chip here that genuinely breathes
    # (`CPU 9%` → `CPU 12%`), and it sits LEFT of the clock, so in a right-aligned run its
    # width must not reach the clock or the companion either.
    xs = [] of Int32
    ["CPU 9% MEM 48M", "CPU 12% MEM 48M", "CPU 100% MEM 1.4G"].each do |resource|
      Mascot::POSES.each do |pose|
        backend = MemoryBackend.new(90, 1)
        frame = Mascot::Frame.new(pose: pose)
        Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
          focus: "BODY", hints: "↹ pane · esc tabs",
          resource: resource, time: "01:37 PM", companion: frame)
        row = backend.row(0)
        label = Mascot.bar_label(frame)
        px = row.index(label).not_nil!
        row.index("01:37 PM").not_nil!.should be < px # she is right of the clock
        (px + label.size).should eq(90 - 1)           # …and flush against the right pad
        xs << row.index("01:37 PM").not_nil!
      end
    end
    xs.uniq.size.should eq(1) # the clock never budged, for any pose or any readout width
  end

  it "gilds the shell only for single-pane body focus" do
    BodyChrome.shell_focused(:body, multi_pane: false).should be_true
    BodyChrome.shell_focused(:body, multi_pane: true).should be_false
    BodyChrome.shell_focused(:subtabs, multi_pane: false).should be_false
  end

  it "carves the sub-tab strip inside a framed body" do
    outer = Rect.new(0, 0, 80, 20)
    strip = BodyChrome.strip_rect(outer, strip: true).not_nil!
    content = BodyChrome.content_rect(outer, strip: true)
    strip.y.should eq(1) # inside the frame, not on the canvas
    strip.h.should eq(BodyChrome::STRIP_H)
    content.y.should eq(strip.y + strip.h)
    content.h.should eq(outer.h - 2 - BodyChrome::STRIP_H) # frame inset + strip
  end

  it "carves chips-only when strip_divider is false (Repeater filter owns the hairline)" do
    outer = Rect.new(0, 0, 80, 20)
    strip = BodyChrome.strip_rect(outer, strip: true, strip_divider: false).not_nil!
    content = BodyChrome.content_rect(outer, strip: true, strip_divider: false)
    strip.h.should eq(BodyChrome::CHIPS_H)
    content.y.should eq(strip.y + strip.h)
    content.h.should eq(outer.h - 2 - BodyChrome::CHIPS_H)
  end

  it "renders the active sub-tab chip as a filled pill with a divider hairline" do
    backend = MemoryBackend.new(60, 2)
    screen = Screen.new(backend)
    BodyChrome.render_subtab_strip(screen, Rect.new(0, 0, 60, 2),
      ["1:alpha", "2:beta"], 0, focused: true)

    backend.bg_at(13, 0).should eq(Theme.bg) # inactive label sits on the canvas, no pill
    backend.bg_at(13, 0).should_not eq(Theme.elevated)
    backend.bg_at(2, 0).should eq(Theme.focus_gold) # active pill when focused
    backend.row(1).should contain("─")              # hairline under the chips
  end

  it "skips the hairline when the strip is chips-only (h=1)" do
    backend = MemoryBackend.new(60, 1)
    screen = Screen.new(backend)
    BodyChrome.render_subtab_strip(screen, Rect.new(0, 0, 60, 1),
      ["1:alpha", "2:beta"], 0, focused: true)
    # Chips still render; rect.h < 2 means no hline is drawn (Repeater filter owns it).
    backend.bg_at(2, 0).should eq(Theme.focus_gold)
    backend.row(0).should_not contain("─")
  end

  it "settles the active sub-tab chip to a calmer receded gold when the strip is unfocused" do
    backend = MemoryBackend.new(60, 1)
    Chrome.render_tab_strip(Screen.new(backend), Rect.new(0, 0, 60, 1),
      ["one", "two"], 1, focused: false)
    dim_gold = Theme.blend(Theme.focus_gold, Theme.bg, Chrome::SUBTAB_DIM_GOLD)
    backend.bg_at(8, 0).should eq(dim_gold)             # the whole chip fills the receded gold, edge to edge
    backend.bg_at(9, 0).should eq(dim_gold)             # band body under the label
    backend.bg_at(9, 0).should_not eq(Theme.focus_gold) # a step below the bright focus pill
    backend.fg_at(9, 0).should eq(Theme.text_bright)    # active label ink on the band
  end

  it "renders the top bar with project and scope, and no clock (it moved to the status bar)" do
    backend = MemoryBackend.new(80, 1)
    screen = Screen.new(backend)
    Chrome.render_top_bar(screen, Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2")
    backend.row(0).should contain("𝓰𝓸𝓻𝓲")
    backend.row(0).should contain("acme")
    backend.row(0).should contain("scope:2")
    backend.row(0).should contain("⌘")              # far-right palette affordance
    backend.row(0).should contain("127.0.0.1:8080") # listen address always shown, capture state rides its colour
    backend.row(0).should_not contain("notify")     # no unread → badge omitted
    # The bar is actions-only now; a wall clock isn't pressable, so it lives on the status bar.
    backend.contains?("PM").should be_false
  end

  it "leaves every top-bar chip flush on the bar background (no button tint)" do
    # A lifted band on the clickable chips was tried and dropped — it only pays for itself
    # alongside a hover highlight, which termisu can't report. Clickability is metadata for
    # the hit-test, not a paint. This pins that so the tint doesn't creep back.
    backend = MemoryBackend.new(80, 1)
    Chrome.render_top_bar(Screen.new(backend), Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2", probe: "probe:passive",
      sandbox: "sandbox")
    row = backend.row(0)
    {"scope:2", "probe:passive", "127.0.0.1:8080", "⌘", "⚙", "sandbox"}.each do |label|
      x = row.index(label).not_nil!
      backend.bg_at(x, 0).should eq(Theme.bg)
    end
  end

  it "colours the probe chip by mode, mirroring the Probe tab's mode band" do
    {"probe:off" => Theme.muted, "probe:passive" => Theme.accent, "probe:active" => Theme.orange}.each do |label, want|
      backend = MemoryBackend.new(80, 1)
      Chrome.render_top_bar(Screen.new(backend), Rect.new(0, 0, 80, 1),
        project: "acme", listen: "127.0.0.1:8080", scope: "scope:2", probe: label)
      x = backend.row(0).index(label).not_nil!
      backend.fg_at(x, 0).should eq(want)
    end
  end

  it "shows the unread notify badge on the top bar, left of scope" do
    backend = MemoryBackend.new(80, 1)
    screen = Screen.new(backend)
    Chrome.render_top_bar(screen, Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2", unread: 3)
    backend.row(0).should contain("notify:3")
    row = backend.row(0)
    row.index("notify:3").not_nil!.should be < row.index("scope:2").not_nil!
    fx = row.index("notify:3").not_nil!
    backend.fg_at(fx, 0).should eq(Theme.accent)
  end

  it "omits the notify badge from the bottom status bar (it moved to the top bar)" do
    backend = MemoryBackend.new(90, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 90, 1),
      focus: "BODY", hints: "↹ pane · esc tabs")
    backend.contains?("notify").should be_false
  end

  it "colours the top-bar listen chip green while capturing (address text unchanged)" do
    backend = MemoryBackend.new(80, 1)
    Chrome.render_top_bar(Screen.new(backend), Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2", capturing: true)
    backend.row(0).should contain("127.0.0.1:8080")
    fx = backend.row(0).index("127.0.0.1:8080").not_nil!
    backend.fg_at(fx, 0).should eq(Theme.green)
    backend.contains?("capture:on").should be_false # merged into the listen chip, not a separate label
  end

  it "marks the top-bar listen chip yellow and says OFF when capture is paused" do
    backend = MemoryBackend.new(80, 1)
    Chrome.render_top_bar(Screen.new(backend), Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2", capturing: false)
    backend.row(0).should contain("OFF")
    fx = backend.row(0).index("127.0.0.1:8080").not_nil!
    backend.fg_at(fx, 0).should eq(Theme.yellow)
  end

  it "turns the top-bar listen chip red with the drop count when writes are failing" do
    backend = MemoryBackend.new(80, 1)
    Chrome.render_top_bar(Screen.new(backend), Rect.new(0, 0, 80, 1),
      project: "acme", listen: "127.0.0.1:8080", scope: "scope:2",
      capturing: true, write_failures: 4)
    backend.row(0).should contain("127.0.0.1:8080 (4)")
    fx = backend.row(0).index("127.0.0.1:8080").not_nil!
    backend.fg_at(fx, 0).should eq(Theme.red)
  end
end

describe Gori::Tui::Frame do
  it "frames a rounded card with corners and an embedded title" do
    backend = MemoryBackend.new(30, 6)
    screen = Screen.new(backend)
    Frame.card(screen, Rect.new(0, 0, 20, 5), "SCOPE")

    backend.row(0).should contain("╭")     # rounded top-left
    backend.row(0).should contain("╮")     # rounded top-right
    backend.row(0).should contain("SCOPE") # title rides the top edge
    backend.row(4).should contain("╰")     # rounded bottom-left
    backend.row(4).should contain("╯")     # rounded bottom-right
    backend.grid[2][0].should eq('│')      # left edge
    backend.grid[2][19].should eq('│')     # right edge
  end

  it "draws a tee divider that joins the side borders" do
    backend = MemoryBackend.new(30, 6)
    screen = Screen.new(backend)
    box = Rect.new(0, 0, 20, 5)
    Frame.card(screen, box)
    Frame.tee_divider(screen, box, 2)

    backend.grid[2][0].should eq('├')
    backend.grid[2][19].should eq('┤')
    backend.row(2).should contain("─")
  end

  it "rides a right-border scroll gauge whose thumb tracks the scroll offset" do
    box = Rect.new(0, 0, 20, 10)
    inner = box.inset(1, 1) # interior height 8; border column 19
    col = 19

    top_b = MemoryBackend.new(30, 12)
    Frame.card(Screen.new(top_b), box)
    Frame.scroll_gauge(Screen.new(top_b), inner, total: 100, top: 0, focused: true)
    top_b.grid[1][col].should eq('┃')                           # thumb sits at the top
    top_b.grid[8][col].should eq('│')                           # track below it
    (1..8).count { |y| top_b.grid[y][col] == '┃' }.should eq(2) # keep long lists grabbable
    top_b.bg_grid[1][col].should eq(Theme.focus_gold)
    top_b.bg_grid[3][col].should eq(Theme.bg)

    bot_b = MemoryBackend.new(30, 12)
    Frame.card(Screen.new(bot_b), box)
    Frame.scroll_gauge(Screen.new(bot_b), inner, total: 100, top: 92, focused: true) # max scroll
    bot_b.grid[8][col].should eq('┃')                                                # thumb has ridden to the bottom
    bot_b.grid[1][col].should eq('│')

    # A body that fits the viewport draws no gauge — the plain hairline stays.
    fit_b = MemoryBackend.new(30, 12)
    Frame.card(Screen.new(fit_b), box)
    Frame.scroll_gauge(Screen.new(fit_b), inner, total: 5, top: 0, focused: true)
    (1..8).count { |y| fit_b.grid[y][col] == '┃' }.should eq(0)
  end
end
