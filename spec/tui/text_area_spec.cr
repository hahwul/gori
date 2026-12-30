require "../support/settings"
require "../../src/gori/bindings"
require "../../src/gori/tui/text_area"
require "../support/memory_backend"

include Gori::Tui

private def env_key(k : Termisu::Input::Key)
  Termisu::Event::Key.new(k)
end

# Render `text` with the caret parked `cx` columns in and env-peek enabled, then return
# the painted screen (cursor = INSERT mode, peek = the read-mode value-peek flag).
private def render_peek(text : String, cx : Int32, cursor : Bool, peek : Bool) : MemoryBackend
  ta = Gori::Tui::TextArea.new(text)
  ta.env_complete = true # enables the paired value peek too
  ta.move(0, cx)         # slide the caret into the token
  backend = MemoryBackend.new(60, 8)
  ta.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 60, 8),
    cursor: cursor, highlight: :request, peek: peek)
  backend
end

# Render `text` with the given conceal spans and caret column, returning the screen.
private def render_concealed(text : String, conceal : Array({Int32, Int32}), cx : Int32 = 0) : MemoryBackend
  ta = Gori::Tui::TextArea.new(text)
  ta.conceal_spans = conceal
  ta.move(0, cx)
  backend = MemoryBackend.new(60, 8)
  ta.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 60, 8),
    cursor: true, highlight: :request)
  backend
end

# Issue #278 helpers: request-highlighted TextArea (Repeater-style) at a given caret col.
private def render_req_tab(text : String, cx : Int32, cursor : Bool = true) : MemoryBackend
  ta = Gori::Tui::TextArea.new(text)
  ta.move(0, cx)
  b = MemoryBackend.new(40, 3)
  ta.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 40, 3),
    cursor: cursor, highlight: :request)
  b
end

# A key event for the shared-keymap examples: `Termisu::Event::Key` takes a modifier SET,
# so the flags are assembled here rather than at every call site.
private def motion_key(k : Termisu::Input::Key, *, shift = false, alt = false, ctrl = false, char : Char? = nil)
  mods = Termisu::Input::Modifier::None
  mods |= Termisu::Input::Modifier::Shift if shift
  mods |= Termisu::Input::Modifier::Alt if alt
  mods |= Termisu::Input::Modifier::Ctrl if ctrl
  Termisu::Event::Key.new(k, mods, char: char)
end

describe Gori::Tui::TextArea do
  # ^F steps occurrences, and its jump carries the match's column (^G keeps column 0).
  describe "^F hits and the column jump" do
    it "answers one hit per occurrence and parks the caret on the one asked for" do
      ta = Gori::Tui::TextArea.new
      ta.set_text("GET / HTTP/1.1\nX: tok tok\n")
      ta.search_hits("TOK").should eq([{1, 3}, {1, 7}])
      ta.search_lines("tok").should eq([1])
      ta.goto_line(2, 7)
      {ta.cy, ta.cx}.should eq({1, 7})
      ta.goto_line(1)
      {ta.cy, ta.cx}.should eq({0, 0})
    end
  end

  # Named control badges must take the same columns in plain and syntax-highlighted editors.
  describe "named control badges in text areas" do
    it "draws an embedded tab badge without collapsing neighbours" do
      b = render_req_tab("x,\ty", 0, cursor: false)
      b.row(0).rstrip.should eq("x,⟨TAB⟩y")
    end

    it "keeps the next glyph visible when the caret sits on the tab badge" do
      b = render_req_tab("x,\ty", 2, cursor: true) # cx on '\t'
      b.row(0).rstrip.should eq("x,⟨TAB⟩y")
      b.row(0)[2..].should start_with("⟨TAB⟩y")
    end

    it "does not double-paint the next glyph when the caret is just past the tab" do
      b = render_req_tab("x,\ty", 3, cursor: true) # cx on 'y'
      b.row(0).rstrip.should eq("x,⟨TAB⟩y")
      b.row(0)[0..].should start_with("x,⟨TAB⟩y")
    end

    it "handles a JSON body with a tab after a comma" do
      body = "{\"a\":1,\t\"b\":2}"
      tab_i = body.index('\t').not_nil!
      expected = "{\"a\":1,⟨TAB⟩\"b\":2}"
      render_req_tab(body, 0, cursor: false).row(0).rstrip.should eq(expected)
      on_tab = render_req_tab(body, tab_i, cursor: true)
      on_tab.row(0).rstrip.should eq(expected)
      after = render_req_tab(body, tab_i + 1, cursor: true)
      after.row(0).rstrip.should eq(expected)
    end
  end

  # Multi-codepoint grapheme clusters. The caret column was computed per CODEPOINT
  # (Screen.column_width) while the glyphs were drawn per CLUSTER (Highlight.draw /
  # Screen#text), so on any decomposed or combined text the caret landed N columns
  # right of its glyph — N being the cluster's "inflation", codepoints minus clusters —
  # and painted a DUPLICATE of value[@cx] there. Longstanding (reproduces at fe11895),
  # not a regression from #278/#285/#289.
  describe "multi-codepoint grapheme clusters (decomposed / ZWJ / skin tone)" do
    nfc = "\u{d55c}\u{ae00}"          # 한글, 2 precomposed syllables
    han = "\u{1112}\u{1161}\u{11ab}"  # 한, 3 conjoining jamo — ONE cluster, 2 columns
    geul = "\u{1100}\u{1173}\u{11af}" # 글, likewise
    nfd = han + geul                  # 한글, 6 codepoints / 2 clusters
    cafe = "cafe\u{301}"              # café, e + combining acute (5 codepoints / 4 clusters)

    it "keeps the caret on its own glyph for precomposed Hangul (the case that already worked)" do
      # 1 codepoint per cluster, so per-codepoint and per-cluster columns agree.
      render_req_tab(nfc + "X", nfc.size).row(0).rstrip.should eq("한 글 X")
    end

    it "does not paint a duplicate glyph past decomposed Hangul" do
      # 6 jamo collapse to 2 drawn syllables: the old per-codepoint caret column was 8 while
      # the draw advanced 4, so the caret stamped a second 'X' four cells right of the real
      # one ("ᄒ ᄀ X   X"). Each syllable is one wide cluster → glyph + pad cell.
      b = render_req_tab(nfd + "X", nfd.size)
      b.row(0).rstrip.should eq("ᄒ ᄀ X")
      # Built from the same codepoints, not an NFC literal: the two forms print identically
      # but are different strings, so a literal here would fail while looking correct.
      b.cluster_row(0).rstrip.should eq("#{han} #{geul} X") # wide cluster + its pad cell
    end

    it "does not paint a duplicate glyph past a combining acute" do
      # Caret column was 5 against a 4-column draw → the caret's 'X' landed one cell right
      # of the real one ("cafeXX"). cluster_row proves the acute is still on its base 'e'.
      b = render_req_tab(cafe + "X", cafe.size)
      b.row(0).rstrip.should eq("cafeX")            # @grid is Array(Char): the acute can't show here
      b.cluster_row(0).rstrip.should eq(cafe + "X") # every codepoint intact, none doubled
    end

    it "steps the caret over whole clusters, visiting only boundaries" do
      # @cx stays a CHARACTER index, so the boundaries are 0,3,6 for two 3-jamo syllables —
      # it just never RESTS between them. One → per syllable, no dead presses.
      ta = TextArea.new(nfd)
      ta.cx.should eq(0)
      ta.move(0, 1)
      ta.cx.should eq(han.size) # 3 — cleared the whole syllable, not one jamo
      ta.move(0, 1)
      ta.cx.should eq(nfd.size) # 6
      ta.move(0, -1)
      ta.cx.should eq(han.size)
      ta.move(0, -1)
      ta.cx.should eq(0)
    end

    it "renders no duplicate glyph at any caret position while stepping through" do
      # The bug appeared only at certain caret columns, so walk them all.
      text = "#{cafe}#{nfd}X"
      ta = TextArea.new(text)
      (0..text.size).each do |_|
        b = MemoryBackend.new(40, 3)
        ta.render(Screen.new(b), Rect.new(0, 0, 40, 3), cursor: true, highlight: :request)
        # Strip the caret's own cell by comparing against the no-caret render: the drawn
        # text must be identical either way — the caret may INVERT a cell, never add one.
        plain = MemoryBackend.new(40, 3)
        TextArea.new(text).render(Screen.new(plain), Rect.new(0, 0, 40, 3),
          cursor: false, highlight: :request)
        b.cluster_row(0).should eq(plain.cluster_row(0)) # (cx=#{ta.cx})
        ta.move(0, 1)
      end
    end

    it "backspaces a whole cluster rather than stranding a combining mark" do
      ta = TextArea.new(cafe)
      ta.move(0, 999) # end of line
      ta.cx.should eq(cafe.size)
      ta.backspace
      ta.text.should eq("caf") # NOT "cafe" with the acute silently dropped
      ta.cx.should eq(3)
    end

    it "backspaces a ZWJ family without leaving a dangling joiner" do
      family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
      ta = TextArea.new("a#{family}b")
      ta.move(0, 999)
      ta.backspace # the 'b'
      ta.backspace # the whole family
      ta.text.should eq("a")
    end

    it "forward-deletes a whole cluster too" do
      ta = TextArea.new(nfd + "X")
      ta.delete
      ta.text.should eq(geul + "X") # the first syllable went as a unit
      ta.delete
      ta.text.should eq("X")
    end

    it "keeps the caret on a boundary after inserting in front of a combining mark" do
      # Typing `e` before a lone U+0301 MERGES them into one cluster; the caret must end
      # past the whole thing rather than inside it.
      ta = TextArea.new("\u{0301}")
      ta.insert('e')
      ta.text.should eq("e\u{0301}")
      ta.cx.should eq(2) # past the merged cluster, not between its two codepoints
    end

    # A line JOIN re-clusters across the seam: `@cx = prev.size` / `@cx = cx` are assigned
    # against a string concatenation just built, so if the joined-on line opens with a
    # combining mark the seam is now cluster INTERIOR. Every other @cx mutation snapped;
    # these two did not, and no existing spec crossed them (the join specs join ASCII lines,
    # the cluster specs stay within one line).
    describe "line joins re-cluster across the seam" do
      # line 0 "cafe", line 1 U+0301 + "x" — the join fuses the acute onto the `e`.
      split = "cafe\n\u{0301}x"

      it "leaves the caret on a boundary after a backspace join" do
        ta = TextArea.new(split)
        ta.place_cursor(1, 0)
        ta.backspace
        ta.text.should eq("cafe\u{0301}x")
        ta.cx.should eq(5) # past the fused `é`, NOT 4 (between the e and its acute)
        line = ta.lines_snapshot[0]
        # The defining invariant: caret column and click invert each other.
        Screen.column_for(line, Screen.draw_width(line[0, ta.cx])).should eq(ta.cx)
      end

      it "leaves the caret on a boundary after a forward-delete join" do
        ta = TextArea.new(split)
        ta.place_cursor(0, 4)
        ta.delete
        ta.text.should eq("cafe\u{0301}x")
        ta.cx.should eq(5)
        line = ta.lines_snapshot[0]
        Screen.column_for(line, Screen.draw_width(line[0, ta.cx])).should eq(ta.cx)
      end

      it "does not lose the following glyph when rendering after a join" do
        ta = TextArea.new(split)
        ta.place_cursor(1, 0)
        ta.backspace
        b = MemoryBackend.new(20, 2)
        ta.render(Screen.new(b), Rect.new(0, 0, 20, 2), cursor: true, highlight: :request)
        b.cluster_row(0).rstrip.should eq("cafe\u{0301}x") # was "café" with the x painted over
      end

      it "inserts after the fused cluster rather than splicing into it" do
        ta = TextArea.new(split)
        ta.place_cursor(1, 0)
        ta.backspace
        ta.insert('Z')
        ta.text.should eq("cafe\u{0301}Zx") # was "cafeZ\u{0301}x" — Z between the e and its acute
      end

      it "does not strand the combining mark on the wrong base after a join" do
        ta = TextArea.new(split)
        ta.place_cursor(1, 0)
        ta.backspace
        ta.backspace              # removes the fused `é` as one cluster
        ta.text.should eq("cafx") # was "caf\u{0301}x" — the acute stranded on the `f`
      end
    end

    # The block caret used to paint its glyph and then a pad space at +1. For a WIDE glyph
    # that pad landed on the continuation cell the glyph itself had just claimed, and a
    # write there orphans the lead — which termisu (and TermisuBackend, mirroring it)
    # clears. So the caret erased the very glyph it was highlighting. Invisible to the
    # whole suite until MemoryBackend learned continuation cells.
    describe "wide-glyph caret (CJK / Hangul)" do
      it "does not erase the glyph it highlights" do
        ta = TextArea.new("한글")
        b = MemoryBackend.new(20, 2)
        ta.render(Screen.new(b), Rect.new(0, 0, 20, 2), cursor: true, highlight: :request)
        b.cluster_row(0).rstrip.should eq("한 글") # lead intact; " " is its continuation cell
        b.cont_grid[0][1].should be_true         # the caret's glyph still owns column 1
      end

      it "keeps the accent background on the caret's own cell" do
        ta = TextArea.new("한글")
        b = MemoryBackend.new(20, 2)
        ta.render(Screen.new(b), Rect.new(0, 0, 20, 2), cursor: true, highlight: :request)
        b.bg_at(0, 0).should eq(Theme.accent)
      end

      it "does not spill its continuation cell outside the pane" do
        # Caret on the wide glyph at the pane's LAST column: the continuation is claimed
        # during the glyph's own write, so a `break` afterwards was too late. Draw a space.
        ta = TextArea.new("ab한")
        ta.move(0, 2) # caret on the 한, which sits at column 2 = the pane's last column
        b = MemoryBackend.new(20, 2)
        ta.render(Screen.new(b), Rect.new(0, 0, 3, 2), cursor: true, highlight: :request)
        b.cont_grid[0][3].should be_false # column 3 is outside the 3-wide pane
      end
    end

    it "leaves the caret on a boundary when stepping out of a concealed run" do
      # snap_cx_out_of_conceal runs LAST (resting on a hidden byte corrupts the buffer,
      # which beats a mispaint) and lands on `b + 1`, just past the closing `§`. The
      # delimiters `¦` U+00A6 / `§` U+00A7 are NOT ASCII, but both are
      # Grapheme_Cluster_Break=Other so they always start a cluster — `a` is safe. `b + 1`
      # is not: a combining mark typed straight after the `§` binds to it, so the "legal
      # rest" was cluster interior until that edge got rounded up.
      text = "q=§data¦b64§\u{0301}x"
      ta = TextArea.new(text)
      ta.conceal_spans = [{7, 11}] # ¦b64, closing § at 11
      ta.move(0, 7)                # the run's left edge
      ta.cx.should eq(7)
      ta.move(0, 1) # cross the run: past the §, and past the mark bound to it
      line = ta.lines_snapshot[0]
      starts = [] of Int32
      i = 0
      line.each_grapheme { |g| starts << i; i += g.size }
      starts << line.size
      starts.should contain(ta.cx) # was 12, interior of the "§ + acute" cluster
    end

    it "lands a click on a cluster start, agreeing with where the caret paints" do
      rect = Rect.new(0, 0, 40, 3)
      ta = TextArea.new(cafe + "X")
      # Column 3 is the `é` cluster (c,a,f each 1 column).
      ta.click_to_cursor(rect, 3, 0)
      ta.cx.should eq(3) # the cluster START — never 4, between the e and the acute
      ta.click_to_cursor(rect, 4, 0)
      ta.cx.should eq(cafe.size) # past the cluster, on the X
    end
  end

  describe "display concealment (@conceal_spans)" do
    # "q=§data¦base64-encode§ x": open § at 2, ¦ at 7, closing § at 21.
    text = "q=§data¦base64-encode§ x"

    it "hides the concealed span inline while keeping it in the buffer" do
      backend = render_concealed(text, [{7, 21}])
      backend.row(0).rstrip.should eq("q=§data§ x") # ¦base64-encode gone from the screen
      # the buffer (and thus the wire bytes) still carry the full marker + chain
    end

    it "is a no-op with no conceal spans (full marker shows)" do
      backend = render_concealed(text, [] of {Int32, Int32})
      backend.row(0).rstrip.should eq(text)
    end

    it "treats a concealed run as atomic on horizontal move (one keypress each way, no hidden rest)" do
      # run [7,21) = ¦base64-encode; the closing § is at index 21, the trailing " x" after it.
      ta = TextArea.new(text)
      ta.conceal_spans = [{7, 21}]
      ta.move(0, 7) # left edge of the run (offset 7), on the visible value
      ta.cx.should eq(7)
      ta.move(0, 1)       # right: skips the whole run AND the closing § in one press
      ta.cx.should eq(22) # past the § (b+1) — NOT 21, where a backspace would hit a hidden byte
      ta.move(0, -1)      # left: back across it in one press
      ta.cx.should eq(7)
    end

    it "never lets an edit at the run boundary touch a hidden byte" do
      ta = TextArea.new(text)
      ta.conceal_spans = [{7, 21}]
      ta.move(0, 7) # the only legal rest at the value/chain seam is on the VISIBLE value side
      ta.backspace  # deletes the last value char, never a concealed chain byte
      ta.text.should eq("q=§dat¦base64-encode§ x")
    end

    it "keeps concealment from corrupting the buffer text" do
      ta = TextArea.new(text)
      ta.conceal_spans = [{7, 21}]
      ta.text.should eq(text) # concealment is display-only
    end

    it "bands the visible marker and accents the closing § (chain-attached signal)" do
      # Displayed "q=§data§ x": § at col 2, data 3..6, closing § at col 7.
      ta = TextArea.new(text)
      ta.conceal_spans = [{7, 21}]
      ta.bg_regions = [{2, 22, Theme.marker_bg(0)}] # whole marker; the conceal-aware paint skips hidden cells
      b = MemoryBackend.new(60, 8)
      ta.render(Screen.new(b), Rect.new(0, 0, 60, 8), cursor: false, highlight: :request)
      b.row(0).rstrip.should eq("q=§data§ x")
      # The band bg covers the visible marker cells only (cols 2..7), not the surrounding text.
      b.bg_at(2, 0).should eq(Theme.marker_bg(0))
      b.bg_at(7, 0).should eq(Theme.marker_bg(0))
      b.bg_at(0, 0).should_not eq(Theme.marker_bg(0)) # "q" before the marker
      b.bg_at(8, 0).should_not eq(Theme.marker_bg(0)) # space after the marker
      # The closing § is accented (chain attached); the opening § keeps plain marker_fg.
      b.fg_at(7, 0).should eq(Theme.marker_accent)
      b.fg_at(2, 0).should eq(Theme.marker_fg)
      # The accent MUST differ from marker_fg or the signal is invisible (in monochrome
      # palettes accent == text_bright == marker_fg, which is exactly the trap to avoid).
      Theme.marker_accent.should_not eq(Theme.marker_fg)
    end
  end

  describe "#insert_pair (marker escape §§/¦¦)" do
    it "inserts the char twice as one undoable unit, caret past both" do
      ta = TextArea.new("ab")
      ta.end_of_line
      ta.insert_pair('§')
      ta.text.should eq("ab§§")
      ta.cx.should eq(4)
      ta.undo # a single undo removes the whole pair
      ta.text.should eq("ab")
    end
  end

  describe "#replace_all (undoable full-buffer swap)" do
    it "swaps the buffer, places the caret, and stays undoable (unlike set_text)" do
      ta = TextArea.new("q=§secret¦base64-encode§")
      ta.insert('X') # a prior edit that must survive as undoable
      ta.replace_all("q=secretX", 9)
      ta.text.should eq("q=secretX")
      ta.cx.should eq(9)
      ta.undo # reverts the strip...
      ta.text.should eq("Xq=§secret¦base64-encode§")
      ta.undo # ...and the earlier insert is still on the stack
      ta.text.should eq("q=§secret¦base64-encode§")
    end
  end

  describe "#remark_keeping_eols (the marking helpers' write-back)" do
    it "is one undoable edit, carries the caret across added markers, and keeps CRLF" do
      ta = TextArea.new("GET / HTTP/1.1\r\nX: ab cd\r\n")
      ta.insert('!') # a prior edit that must survive as undoable
      ta.move(1, 0)
      ta.end_of_line
      ta.move(0, -1) # between c and d
      ta.remark_keeping_eols("!GET / HTTP/1.1\nX: ab §cd§\n")
      ta.wire_text.should eq("!GET / HTTP/1.1\r\nX: ab §cd§\r\n")
      ta.cy.should eq(1)
      ta.cx.should eq(8)                                    # still between c and d
      ta.remark_keeping_eols("!GET / HTTP/1.1\nX: ab cd\n") # unmark: the caret comes back
      ta.cx.should eq(7)
      ta.undo
      ta.text.should eq("!GET / HTTP/1.1\nX: ab §cd§\n")
      ta.undo
      ta.undo
      ta.text.should eq("GET / HTTP/1.1\nX: ab cd\n")
    end
  end

  describe "#replace_line" do
    it "is an undo step of its own by default" do
      ta = TextArea.new("CL: 1\nab")
      ta.replace_line(0, "CL: 9")
      ta.undo
      ta.text.should eq("CL: 1\nab")
    end

    # A derived line (the auto Content-Length) joins the step of the edit that caused it, and
    # does not end the typing run it rides along with (#1417).
    it "folds into the current step with fold: true" do
      ta = TextArea.new("CL: 2\nab")
      ta.move(1, 0)
      ta.end_of_line
      ta.insert('c')
      ta.replace_line(0, "CL: 3", fold: true)
      ta.insert('d')
      ta.replace_line(0, "CL: 4", fold: true)
      ta.text.should eq("CL: 4\nabcd")
      ta.undo # the whole run, reflection included
      ta.text.should eq("CL: 2\nab")
    end
  end

  describe "#match_count / #replace_matches (^F find&replace)" do
    it "counts and replaces every occurrence, case-insensitively like the search" do
      ta = TextArea.new("Admin admin\nADMIN x")
      ta.match_count("admin").should eq(3) # per occurrence, not per line
      ta.replace_matches("admin", "root").should eq(3)
      ta.text.should eq("root root\nroot x")
    end

    it "is one undo step" do
      ta = TextArea.new("a a a")
      ta.replace_matches("a", "b")
      ta.text.should eq("b b b")
      ta.undo
      ta.text.should eq("a a a")
    end

    it "treats the replacement literally (no backreference expansion)" do
      ta = TextArea.new("hello")
      ta.replace_matches("hello", "\\1$0").should eq(1)
      ta.text.should eq("\\1$0")
    end

    it "escapes regex metacharacters in the query" do
      ta = TextArea.new("a.c abc")
      ta.match_count("a.c").should eq(1) # the '.' is literal, so "abc" must not match
      ta.replace_matches("a.c", "z").should eq(1)
      ta.text.should eq("z abc")
    end

    it "deletes matches on an empty replacement, and no-ops when nothing matches" do
      ta = TextArea.new("foo bar foo baz")
      ta.replace_matches("foo ", "").should eq(2)
      ta.text.should eq("bar baz")
      ta.replace_matches("nope", "x").should eq(0)
      ta.match_count("").should eq(0) # an empty query never matches
      ta.text.should eq("bar baz")
    end

    # ^F replace-all reaches the Repeater's and the Intercept's request editors, and both send
    # `wire_text`. The gsub has to run over `#text` (the offsets index it), so the terminators
    # have to go back on afterwards — otherwise a captured multipart body came out bare-LF and
    # auto-Content-Length resynced DOWN behind it.
    it "keeps the buffer's wire terminators across a replace" do
      wire = "POST /u HTTP/1.1\r\nHost: h\r\nContent-Type: multipart/form-data; boundary=B\r\n\r\n" \
             "--B\r\nContent-Disposition: form-data; name=\"q\"\r\n\r\nadmin\r\n--B--\r\n"
      ta = TextArea.new(wire)
      ta.replace_matches("admin", "guest").should eq(1)
      ta.wire_text.should eq(wire.sub("admin\r\n--B--", "guest\r\n--B--"))
      ta.wire_text.count('\r').should eq(wire.count('\r'))
    end

    it "keeps a mixed-ending buffer's bare LFs bare" do
      ta = TextArea.new("POST /x HTTP/1.1\r\nHost: h\r\n\r\n0\r\n\r\nGET /a HTTP/1.1\nHost: h\n")
      ta.replace_matches("/a", "/b").should eq(1)
      ta.wire_text.should eq("POST /x HTTP/1.1\r\nHost: h\r\n\r\n0\r\n\r\nGET /b HTTP/1.1\nHost: h\n")
    end

    it "is still one undo step, back to the wire bytes" do
      wire = "a\r\nadmin\r\nb\n"
      ta = TextArea.new(wire)
      ta.replace_matches("admin", "root")
      ta.wire_text.should eq("a\r\nroot\r\nb\n")
      ta.undo
      ta.wire_text.should eq(wire)
    end
  end

  # Shared by the Fuzzer and Repeater editors: a transform computed over the LF projection
  # (every offset it works from indexes that string) must not write the projection back.
  describe "#set_text_keeping_eols / #replace_all_keeping_eols" do
    it "reattaches the original terminators line for line" do
      ta = TextArea.new("h1\r\nh2\r\n\r\nbo\r\ndy")
      ta.set_text_keeping_eols("h1\nh2X\n\nbo\ndy")
      ta.wire_text.should eq("h1\r\nh2X\r\n\r\nbo\r\ndy")
    end

    it "keeps the caret and one undo step through the replace_all form" do
      ta = TextArea.new("a\r\nbb\r\nc\r\n")
      ta.replace_all_keeping_eols("a\nbXb\nc\n", 4)
      ta.wire_text.should eq("a\r\nbXb\r\nc\r\n")
      ta.cursor_offset.should eq(4)
      ta.undo
      ta.wire_text.should eq("a\r\nbb\r\nc\r\n")
    end

    # Only a line-count change could reattach terminators to the WRONG lines; better a buffer
    # that lost its CRLFs than one whose body boundaries moved.
    it "falls back to the LF text unchanged when the line count moved" do
      ta = TextArea.new("a\r\nb\r\n")
      ta.set_text_keeping_eols("a\nb\nc\n")
      ta.wire_text.should eq("a\nb\nc\n")
    end

    it "keeps request head terminators when only the body line count moves" do
      ta = TextArea.new("POST /x HTTP/1.1\r\nHost: h\r\n\r\nold\r\nbody")
      ta.set_text_keeping_head_eols("POST /x HTTP/1.1\nHost: h\n\nnew\nbody\nexpanded")
      ta.wire_text.should start_with("POST /x HTTP/1.1\r\nHost: h\r\n\r\n")
      ta.wire_text.should eq("POST /x HTTP/1.1\r\nHost: h\r\n\r\nnew\nbody\nexpanded")
    end

    it "is a no-op on a buffer that had no CRs to restore" do
      ta = TextArea.new("a\nb\n")
      ta.set_text_keeping_eols("a\nbX\n")
      ta.wire_text.should eq("a\nbX\n")
    end
  end

  describe "#home / #end_of_line" do
    it "jumps the caret to the start / end of the current line (insert lands there)" do
      ta = TextArea.new("abc")
      ta.end_of_line
      ta.insert('X') # appended at end
      ta.home
      ta.insert('Y') # prepended at start
      ta.text.should eq("YabcX")
    end
  end

  describe "#delete" do
    it "removes the char under the caret" do
      ta = TextArea.new("abc") # caret at column 0 after construction
      ta.delete
      ta.text.should eq("bc")
    end

    it "joins the next line when the caret is at end-of-line" do
      ta = TextArea.new("ab\ncd")
      ta.end_of_line # caret at end of line 0
      ta.delete      # forward-delete across the line break
      ta.text.should eq("abcd")
    end

    it "is a no-op at the very end of the buffer (does not dirty)" do
      ta = TextArea.new("ab")
      ta.end_of_line
      before = ta.edits
      ta.delete
      ta.text.should eq("ab")
      ta.edits.should eq(before)
    end
  end

  describe "#undo (array-snapshot)" do
    it "reverts a single-char insert" do
      ta = TextArea.new("ab")
      ta.end_of_line
      ta.insert('c')
      ta.text.should eq("abc")
      ta.undo
      ta.text.should eq("ab")
    end

    it "reverts a newline split and a subsequent line-join independently (multi-line ops)" do
      ta = TextArea.new("hello world")
      ta.move(0, 5)     # caret after "hello"
      ta.insert_newline # -> "hello\n world"
      ta.text.should eq("hello\n world")
      ta.backspace # join back -> "hello world"
      ta.text.should eq("hello world")
      ta.undo # undo the join -> split again
      ta.text.should eq("hello\n world")
      ta.undo # undo the split -> original
      ta.text.should eq("hello world")
    end

    it "keeps earlier snapshots intact after editing a restored buffer (no shared-array corruption)" do
      ta = TextArea.new("a\nb\nc")
      ta.end_of_line
      ta.insert('X') # "aX\nb\nc"
      ta.end_of_line # a caret move ends the typing run, so Y is its own undo step
      ta.insert('Y') # "aXY\nb\nc"
      ta.undo        # back to "aX\nb\nc"
      ta.text.should eq("aX\nb\nc")
      ta.end_of_line
      ta.insert('Z') # edit the restored buffer -> "aXZ\nb\nc"
      ta.text.should eq("aXZ\nb\nc")
      ta.undo # the Z edit
      ta.text.should eq("aX\nb\nc")
      ta.undo # the X edit -> original
      ta.text.should eq("a\nb\nc")
    end

    # Typing is grouped, the way every GUI editor groups it: one ⌃Z takes back the run, not
    # one character of it. The old per-keystroke stack also meant the 100-entry cap held only
    # 100 CHARACTERS of history — two lines of typing and the state worth returning to had
    # already been shifted off the bottom.
    describe "typing-run coalescing" do
      it "takes back a typed word in one ⌃Z, and stops at a word break" do
        ta = TextArea.new("")
        "hello world".each_char { |c| ta.insert(c) }
        ta.text.should eq("hello world")
        ta.undo
        ta.text.should eq("hello ") # the second word, not the last letter
        ta.undo
        ta.text.should eq("")
      end

      it "opens a new step at a caret move, a newline and a delete" do
        ta = TextArea.new("")
        "ab".each_char { |c| ta.insert(c) }
        ta.insert_newline
        "cd".each_char { |c| ta.insert(c) }
        ta.text.should eq("ab\ncd")
        ta.undo
        ta.text.should eq("ab\n") # the run after the break
        ta.undo
        ta.text.should eq("ab") # the break itself
        ta.undo
        ta.text.should eq("")
      end

      it "does not fold a character typed after ⌃Z into the step it restored" do
        ta = TextArea.new("")
        "abc".each_char { |c| ta.insert(c) }
        ta.undo
        ta.text.should eq("")
        ta.insert('z')
        ta.undo # takes back only the 'z'
        ta.text.should eq("")
      end

      it "caps a run so one ⌃Z cannot swallow an arbitrarily long line" do
        ta = TextArea.new("")
        200.times { ta.insert('a') }
        ta.undo
        ta.text.size.should be < 200 # the run was closed at the cap…
        ta.text.size.should be > 0   # …and not the whole line
      end
    end
  end

  describe "#env_complete ($ENV autocomplete)" do
    before_each do
      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [{"HOST", "api.test"}, {"TOKEN", "s3cr3t-value"}, {"TOKEN2", "other"}]
      Gori::Settings.project_env_vars = [] of {String, String}
    end

    after_each do
      Gori::Settings.env_vars = [] of {String, String}
      Gori::Settings.project_env_vars = [] of {String, String}
      Gori::Settings.env_prefix = "$"
    end

    it "stays inert until enabled" do
      ta = TextArea.new
      ta.insert('$')
      ta.env_completing?.should be_false
    end

    it "opens on a bare prefix and offers every registered var" do
      ta = TextArea.new
      ta.env_complete = true
      ta.insert('$')
      ta.env_completing?.should be_true
    end

    it "filters as a partial key is typed and Tab accepts the selected var" do
      ta = TextArea.new
      ta.env_complete = true
      "$TO".each_char { |c| ta.insert(c) } # matches TOKEN + TOKEN2
      ta.env_completing?.should be_true
      ta.handle_env_complete_key(env_key(Termisu::Input::Key::Tab)).should be_true
      ta.text.should eq("$TOKEN") # first match (sorted), whole token rewritten
      ta.env_completing?.should be_false
    end

    it "closes once the sole match is fully typed (nothing to complete)" do
      ta = TextArea.new
      ta.env_complete = true
      "$HOST".each_char { |c| ta.insert(c) }
      ta.env_completing?.should be_false
    end

    it "does not treat a non-key partial as an env token ($1 is literal)" do
      ta = TextArea.new
      ta.env_complete = true
      "$1".each_char { |c| ta.insert(c) }
      ta.env_completing?.should be_false
    end

    it "closes when the caret leaves the token (Home/arrow)" do
      ta = TextArea.new
      ta.env_complete = true
      "$TOK".each_char { |c| ta.insert(c) }
      ta.env_completing?.should be_true
      ta.home
      ta.env_completing?.should be_false
    end

    it "↓ then Enter accepts the second match" do
      ta = TextArea.new
      ta.env_complete = true
      "$TO".each_char { |c| ta.insert(c) }
      ta.handle_env_complete_key(env_key(Termisu::Input::Key::Down)).should be_true
      ta.handle_env_complete_key(env_key(Termisu::Input::Key::Enter)).should be_true
      ta.text.should eq("$TOKEN2")
    end

    it "opens nothing when no vars are registered" do
      Gori::Settings.env_vars = [] of {String, String}
      ta = TextArea.new
      ta.env_complete = true
      ta.insert('$')
      ta.env_completing?.should be_false
    end
  end

  describe "#env_peek ($ENV value peek)" do
    before_each do
      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [{"HOST", "api.test"}, {"TOKEN", "s3cr3t-value"}]
      Gori::Settings.project_env_vars = [] of {String, String}
    end

    after_each do
      Gori::Settings.env_vars = [] of {String, String}
      Gori::Settings.project_env_vars = [] of {String, String}
      Gori::Settings.env_prefix = "$"
    end

    it "reveals a complete $KEY's resolved value under the caret in NORMAL mode (peek)" do
      # "k=$TOKEN" — caret at col 4 sits inside the TOKEN key run; not insert (cursor:false).
      render_peek("k=$TOKEN", 4, false, true).contains?("s3cr3t-value").should be_true
    end

    it "also reveals the value in INSERT mode when the autocomplete isn't offering matches" do
      # Caret at col 8 = end of a fully-typed unique $TOKEN → the dropdown closes, peek shows.
      render_peek("k=$TOKEN", 8, true, false).contains?("s3cr3t-value").should be_true
    end

    it "stays hidden for an unregistered $KEY (a literal $word is just text, not a var)" do
      # $NOPE isn't a registered var → no peek row; row 1 (below the caret) stays blank.
      # The literal "k=$NOPE" still paints on row 0 as ordinary editor text.
      render_peek("k=$NOPE", 4, false, true).row(1).strip.should be_empty
    end

    it "stays hidden when the pane is neither focused-insert nor peeking" do
      render_peek("k=$TOKEN", 4, false, false).contains?("s3cr3t-value").should be_false
    end

    it "stays hidden when the caret isn't on an env token" do
      render_peek("k=$TOKEN", 1, false, true).contains?("s3cr3t-value").should be_false
    end

    it "previews a value that is not valid UTF-8 instead of taking the TUI down" do
      # A binding value comes off the WIRE and an env var can be set from argv, so this
      # string is not guaranteed valid UTF-8 — and PCRE2 RAISES on such a subject rather
      # than failing to match. The preview collapses whitespace with a regex, on the render
      # path, where there is no rescue between here and Runner#run: one bound response byte
      # ended the session. Scrubbed rather than refused, because a preview is display-only.
      Gori::Settings.env_vars = [{"TOKEN", String.new(Bytes[0x61, 0xff, 0xfe, 0x62])}]
      row = render_peek("k=$TOKEN", 4, false, true).row(1)
      row.strip.should_not be_empty # a peek was drawn (cf. the unregistered-$KEY case above)
      row.valid_encoding?.should be_true
    end
  end

  describe "right-border scroll gauge (opt-in)" do
    it "rides a thumb on the border when the buffer overflows, and only when enabled" do
      ta = Gori::Tui::TextArea.new((0...50).map { |i| "line #{i}" }.join("\n"))
      col = 20 # rect.right of a 20-wide pane — where a framing card's hairline sits

      on = MemoryBackend.new(30, 10)
      ta.render(Screen.new(on), Rect.new(0, 0, 20, 8), cursor: false, gauge: true, gauge_focused: true)
      on.grid[0][col].should eq('┃') # 50 lines ≫ 8 rows → thumb pinned at the top (scroll 0)
      (0...8).count { |y| on.grid[y][col] == '┃' }.should be > 0

      off = MemoryBackend.new(30, 10)
      ta.render(Screen.new(off), Rect.new(0, 0, 20, 8), cursor: false) # gauge defaults off
      (0...8).count { |y| off.grid[y][col] == '┃' }.should eq(0)
    end
  end

  describe ".normalize_lf" do
    # The contract is exactly "what set_text would store", since every reconcile guard uses it
    # to decide whether set_text (caret/scroll/undo destroying) can be skipped.
    it "returns the text set_text would store, for CRLF, bare LF and lone CR" do
      {"a\r\nb\r\n\r\n", "a\nb\n\n", "plain", "", "a\rb", "tail\r"}.each do |s|
        TextArea.normalize_lf(s).should eq(TextArea.new(s).text)
      end
    end

    # A blanket \r→\n gsub would split "a\rb" into two lines and report a spurious mismatch;
    # set_text keeps the lone \r on the line, so normalize_lf must too.
    it "keeps a lone mid-line CR instead of splitting it into a new line" do
      TextArea.normalize_lf("a\rb").should eq("a\rb")
    end
  end

  # The editor holds an HTTP message whose HEAD is line-structured and whose BODY is opaque
  # bytes. `#text` (LF) is the document projection every column/search path uses; `#wire_text`
  # is what actually came in. Before this existed, `set_text` deleted every CR on load, so a
  # captured `line1\r\nline2` body left the editor as `line1\nline2` and the Repeater's
  # "byte-exact resend" was not.
  describe "#wire_text" do
    it "gives back exactly what set_text was given" do
      {
        "POST /x HTTP/1.1\r\nHost: h\r\n\r\nline1\r\nline2\r\n\r\ntail\r\n", # captured CRLF, body included
        "POST /x HTTP/1.1\nHost: h\n\nbare\nlf\n",                           # all bare LF
        "HEAD\r\nmixed\nendings\r\nhere",                                    # mixed, no trailing newline
        "a\rb",                                                              # lone mid-line CR is data
        "tail\r",                                                            # a CR terminating nothing
        "a\r\r\n",                                                           # TWO CRs before the LF
        "plain",
        "",
      }.each do |s|
        TextArea.new(s).wire_text.should eq(s)
        TextArea.new(s).wire_bytes.should eq(s.to_slice)
      end
    end

    it "keeps the CR-free projection for #text while wire_text holds the endings" do
      ta = TextArea.new("a\r\nb\r\n\r\nbody\r\n")
      ta.text.should eq("a\nb\n\nbody\n")                      # unchanged: what render/search/compare see
      ta.to_bytes.should eq("a\r\nb\r\n\r\nbody\r\n".to_slice) # unchanged: the "all head lines" join
      ta.wire_text.should eq("a\r\nb\r\n\r\nbody\r\n")
    end

    # The whole point: editing a HEADER must not rewrite the BODY. This is the intercept
    # "I only changed one header" case, which used to delete every CR in the body.
    it "leaves body terminators alone when a head line is edited" do
      ta = TextArea.new("GET / HTTP/1.1\r\nHost: h\r\n\r\nb1\r\nb2\r\n")
      ta.place_cursor(1, 7) # end of "Host: h"
      ta.insert('X')
      ta.wire_text.should eq("GET / HTTP/1.1\r\nHost: hX\r\n\r\nb1\r\nb2\r\n")
    end

    # A break the operator TYPES is LF: `Env.expand_wire` promotes the head to CRLF on send
    # and leaves the body alone, so LF is right in both halves.
    it "gives a newly typed line break an LF terminator" do
      ta = TextArea.new("a\r\nb\r\n")
      ta.place_cursor(0, 1)
      ta.insert_newline
      ta.wire_text.should eq("a\n\r\nb\r\n") # the tail keeps the CRLF it had; the new break is LF
    end

    it "drops the right terminator when backspace and delete join lines" do
      bs = TextArea.new("a\r\nb\nc\r\n")
      bs.place_cursor(1, 0)
      bs.backspace # join "a" + "b": the CRLF between them is what was deleted
      bs.wire_text.should eq("ab\nc\r\n")

      del = TextArea.new("a\r\nb\nc\r\n")
      del.place_cursor(0, 1)
      del.delete # same join, from the other side
      del.wire_text.should eq("ab\nc\r\n")
    end

    it "restores terminators through undo" do
      ta = TextArea.new("a\r\nb\r\n")
      ta.place_cursor(1, 0)
      ta.backspace
      ta.wire_text.should eq("ab\r\n")
      ta.undo
      ta.wire_text.should eq("a\r\nb\r\n") # not "a\nb\r\n" — @eols is snapshotted with @lines
    end

    it "round-trips through replace_all" do
      ta = TextArea.new("x\n")
      ta.replace_all("h1\r\nh2\r\n\r\nbo\r\ndy", 0)
      ta.wire_text.should eq("h1\r\nh2\r\n\r\nbo\r\ndy")
    end
  end

  # GUI-standard motion the editors had no key for at all: a page was one row at a time, a
  # word step did not exist, and ⇧Home/⇧End DROPPED a selection instead of extending it.
  describe "page / word / buffer motion" do
    private_text = "GET /api/v2/users?id=7 HTTP/1.1\r\nX-Request-Id: a.b.c\r\n\r\nbody"

    it "⇧Home and ⇧End extend the selection instead of collapsing it" do
      ta = TextArea.new("hello world\n")
      ta.place_cursor(0, 5)
      ta.end_of_line(true)
      ta.selection?.should be_true
      ta.selection_text.should eq(" world")

      ta.place_cursor(0, 5) # place_cursor clears, like a plain click
      ta.home(true)
      ta.selection_text.should eq("hello")

      ta.home # unshifted → collapses
      ta.selection?.should be_false
    end

    it "steps by word over a URL and keeps a hyphenated header name whole" do
      ta = TextArea.new(private_text)
      ta.place_cursor(0, 0)
      cols = [] of Int32
      6.times { ta.word_right; cols << ta.cx }
      # GET | / | api | / | v2 | / …  — every separator is its own stop, which is the point
      # for a URL, and the caret never runs past the line.
      cols.first.should eq(4) # past "GET" + the space
      cols.should eq(cols.sort)
      ta.cx.should be <= private_text.split("\r\n")[0].size

      # `X-Request-Id` is ONE word (the hyphen is inside a key), `a.b.c` is three.
      hdr = TextArea.new("X-Request-Id: a.b.c")
      hdr.place_cursor(0, 0)
      hdr.word_right
      hdr.cx.should eq(12) # the whole header name, not "X"
    end

    it "⌥⌫ removes the word behind the caret as one undo step" do
      ta = TextArea.new("Authorization: Bearer abc123")
      ta.end_of_line
      ta.delete_word_left.should be_true
      ta.text.should eq("Authorization: Bearer ")
      ta.undo
      ta.text.should eq("Authorization: Bearer abc123")
      # …and it is a no-op at the buffer start, so a caller can gate on the return.
      start = TextArea.new("x")
      start.place_cursor(0, 0)
      start.delete_word_left.should be_false
    end

    it "pages by whole screenfuls and clamps at both ends" do
      ta = TextArea.new((0...50).map { |i| "line #{i}" }.join("\n"))
      b = MemoryBackend.new(40, 10)
      ta.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 40, 10), cursor: true)
      rows = ta.page_rows
      rows.should eq(8) # viewport minus the overlap

      ta.page(rows)
      ta.cy.should eq(8)
      ta.page(-rows)
      ta.cy.should eq(0)
      ta.page(-rows) # already at the top — clamps, no wrap, no raise
      ta.cy.should eq(0)
      ta.page(rows * 100)
      ta.cy.should eq(49)
    end

    it "⌃Home / ⌃End reach the buffer ends and can select on the way" do
      ta = TextArea.new("a\nb\nc")
      ta.to_buffer_end
      ta.cy.should eq(2)
      ta.cx.should eq(1)
      ta.to_buffer_start(true)
      ta.selection_text.should eq("a\nb\nc")
    end
  end

  # A bracketed paste used to arrive as N keystrokes, each paying a full edit cycle (undo
  # snapshot, highlight rebuild, the owner's Content-Length resync, a frame). This is the
  # bulk form the Runner now hands the editor instead.
  describe "#insert_text (bulk paste)" do
    it "splices multi-line text at the caret and keeps the tail on the last line" do
      ta = TextArea.new("GET / HTTP/1.1\r\nHost: h\r\n")
      ta.place_cursor(0, 0)
      ta.insert_text("POST /a HTTP/1.1\nHost: x\n\nbody")
      ta.text.should eq("POST /a HTTP/1.1\nHost: x\n\nbodyGET / HTTP/1.1\nHost: h\n")
      ta.cy.should eq(3)
      ta.cx.should eq(4) # caret sits after "body", before the tail it pushed along
    end

    it "keeps the split line's terminator on the TAIL and gives every new break an LF" do
      ta = TextArea.new("a\r\nb\r\n")
      ta.place_cursor(0, 1) # end of "a", which is CRLF-terminated
      ta.insert_text("X\nY")
      # "a" now ends at a break the paste introduced (LF); the CRLF still terminates the line
      # that always carried it — the one holding the tail.
      ta.wire_text.should eq("aX\nY\r\nb\r\n")
    end

    it "is ONE undo step for the whole paste" do
      ta = TextArea.new("x")
      ta.end_of_line
      ta.insert_text("one\ntwo\nthree")
      ta.line_count.should eq(3)
      ta.undo
      ta.text.should eq("x")
    end

    it "replaces a selection, as typing over one does" do
      ta = TextArea.new("hello world")
      ta.place_cursor(0, 0)
      5.times { ta.move(0, 1, selecting: true) }
      ta.insert_text("bye")
      ta.text.should eq("bye world")
      ta.undo # the cut and the splice are one step
      ta.text.should eq("hello world")
    end

    it "single-line content behaves exactly like insert_string" do
      a = TextArea.new("ab")
      a.place_cursor(0, 1)
      a.insert_text("XY")
      b = TextArea.new("ab")
      b.place_cursor(0, 1)
      b.insert_string("XY")
      a.text.should eq(b.text)
      a.cx.should eq(b.cx)
    end
  end

  # The mouse half of selection. `handle_mouse` used to drop motion and release outright, so
  # a drag selected nothing and a double-click was two independent caret placements — with
  # the terminal's own drag-select taken over by mouse mode, there was no way to select text
  # with the pointer at all.
  describe "mouse selection" do
    rect = Gori::Tui::Rect.new(0, 0, 40, 6)

    it "a drag extends the selection from where the press landed" do
      ta = TextArea.new("hello world\nsecond line")
      ta.click_to_cursor(rect, 0, 0) # press on 'h'
      ta.selection?.should be_false
      ta.click_to_cursor(rect, 5, 0, selecting: true) # …drag to just past "hello"
      ta.selection_text.should eq("hello")
      ta.click_to_cursor(rect, 6, 1, selecting: true) # …and on into the next line
      ta.selection_text.should eq("hello world\nsecond")
    end

    it "a plain click collapses a selection a drag built" do
      ta = TextArea.new("hello world")
      ta.click_to_cursor(rect, 0, 0)
      ta.click_to_cursor(rect, 5, 0, selecting: true)
      ta.selection?.should be_true
      ta.click_to_cursor(rect, 2, 0)
      ta.selection?.should be_false
    end

    it "a drag above the pane pins to the first visible row instead of being dropped" do
      ta = TextArea.new("a\nb\nc")
      ta.place_cursor(2, 1)
      ta.click_to_cursor(rect, 1, -3, selecting: true) # pointer left the top edge, button held
      ta.selection?.should be_true
      ta.cy.should eq(0)
    end

    it "double-click selects the word under the pointer" do
      ta = TextArea.new("GET /api/v2?id=7 HTTP/1.1")
      ta.select_word_at(rect, 5, 0).should be_true # inside "api"
      ta.selection_text.should eq("api")
      ta.select_word_at(rect, 0, 0).should be_true # the method
      ta.selection_text.should eq("GET")
    end

    it "double-click on whitespace or past end-of-line selects nothing" do
      ta = TextArea.new("GET /x")
      ta.select_word_at(rect, 3, 0).should be_false  # the space
      ta.select_word_at(rect, 30, 0).should be_false # past the text
      ta.selection?.should be_false
    end

    it "double-click agrees with ⌥←/→ about where a word ends" do
      ta = TextArea.new("X-Request-Id: a.b.c")
      ta.select_word_at(rect, 3, 0).should be_true
      ta.selection_text.should eq("X-Request-Id") # the hyphen is inside a key, as word_left/right have it
    end

    it "double-click takes the word from EITHER half of a wide glyph" do
      ta = TextArea.new("한글 선택 테스트")               # 한 0-1, 글 2-3, sp 4, 선 5-6, 택 7-8
      ta.select_word_at(rect, 5, 0).should be_true # LEFT half of 선
      ta.selection_text.should eq("선택")
      ta.select_word_at(rect, 8, 0).should be_true # RIGHT half of 택 — the word's last glyph
      ta.selection_text.should eq("선택")
      ta.select_word_at(rect, 3, 0).should be_true # right half of 글
      ta.selection_text.should eq("한글")
    end

    it "distinguishes a wide glyph's right half from punctuation and the space after it" do
      ta = TextArea.new("서울/next\n서울 둘")
      ta.click_to_cursor(rect, 3, 0)
      ta.cx.should eq(2) # a single click still takes the nearest caret edge
      ta.select_word_at(rect, 3, 0).should be_true
      ta.selection_text.should eq("서울")
      ta.select_word_at(rect, 4, 0).should be_true
      ta.selection_text.should eq("/")
      ta.select_word_at(rect, 4, 1).should be_false
      ta.selection?.should be_false
    end
  end

  # ONE definition of "what do the arrow keys do in a text box", shared by every editor in
  # the app. It replaced eight divergent copies: the Repeater had ⇧arrows and the Fuzzer did
  # not, Notes had them in READ but not INSERT, the Intercept editor had no selection at all,
  # and nothing anywhere paged or stepped by word.
  describe "#handle_motion_key (the shared editor keymap)" do
    it "moves the caret and reports the key consumed" do
      ta = TextArea.new("hello world")
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Right)).should be_true
      ta.cx.should eq(1)
    end

    it "⇧arrow extends, plain arrow collapses" do
      ta = TextArea.new("hello world")
      3.times { ta.handle_motion_key(motion_key(Termisu::Input::Key::Right, shift: true)) }
      ta.selection_text.should eq("hel")
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Right))
      ta.selection?.should be_false
    end

    it "⌥←/→ and ⌃←/→ both step a word" do
      ta = TextArea.new("alpha beta gamma")
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Right, alt: true))
      alt_cx = ta.cx
      ta.place_cursor(0, 0)
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Right, ctrl: true))
      ta.cx.should eq(alt_cx)
      alt_cx.should eq(6) # past "alpha" and its space
    end

    it "⌥⌫ deletes a word, and is recognised as ESC+DEL (Key::Unknown + Alt)" do
      ta = TextArea.new("alpha beta")
      ta.end_of_line
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Unknown, alt: true, char: '\u{7F}')).should be_true
      ta.text.should eq("alpha ")
    end

    it "⇧Home/⇧End extend and Page keys move a screenful" do
      ta = TextArea.new((0...50).map { |i| "line #{i}" }.join("\n"))
      b = MemoryBackend.new(40, 10)
      ta.render(Gori::Tui::Screen.new(b), Gori::Tui::Rect.new(0, 0, 40, 10), cursor: true)
      ta.handle_motion_key(motion_key(Termisu::Input::Key::PageDown))
      ta.cy.should eq(8)
      ta.handle_motion_key(motion_key(Termisu::Input::Key::End, shift: true))
      ta.selection_text.should eq("line 8")
    end

    it "returns false for a key it does not own, so the caller can keep handling it" do
      ta = TextArea.new("x")
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Enter)).should be_false
      ta.handle_motion_key(motion_key(Termisu::Input::Key::Delete)).should be_false
    end
  end
end

describe "TextArea wrapped Unicode rows" do
  it "starts a fresh byte cursor for each visible line and frame" do
    area = TextArea.new(("한e\u0301" * 201) + "\n가1나2")
    area.wrap = true
    backend = MemoryBackend.new(3, 4)
    screen = Screen.new(backend)
    {false, true}.each do |reveal|
      area.reveal = reveal
      area.place_cursor(1, 3)
      area.render(screen, Rect.new(0, 0, 3, 4), cursor: false)
      (0...4).map { |y| backend.cluster_row(y) }.should eq(["한 e\u0301", "한 e\u0301", "가 1", "나 2"])
      area.place_cursor(0, 0)
      area.render(screen, Rect.new(0, 0, 3, 4), cursor: false)
      backend.cluster_row(3).should eq("한 e\u0301")
    end
  end
end

describe "TextArea IME preview rendering" do
  it "keeps reveal markers aligned while composing, including horizontal scroll" do
    {false, true}.each do |wrapped|
      {"A\t", "A" * 20 + "\t"}.each do |prefix|
        area = TextArea.new(prefix + "Z")
        area.wrap = wrapped
        area.follow_x = true
        area.reveal = true
        area.move(0, prefix.size)
        area.set_preedit("한")
        backend = MemoryBackend.new(8, 8)
        area.render(Screen.new(backend), Rect.new(0, 0, 8, 8), cursor: true, highlight: :request)
        rows = (0...8).map { |y| backend.cluster_row(y) }.join
        rows.should contain("→한 Z")
        rows.should_not contain("⟨TAB⟩")
        rows.scan(/한/).size.should eq(1)
        area.text.should eq(prefix + "Z")
      end
    end
  end

  it "draws a composing syllable once at the end of a wrapped or unwrapped line" do
    {false, true}.each do |wrapped|
      area = TextArea.new("A")
      area.wrap = wrapped
      area.end_of_line
      area.set_preedit("한")
      backend = MemoryBackend.new(20, 4)
      area.render(Screen.new(backend), Rect.new(0, 0, 20, 4), cursor: true)
      backend.cluster_row(0).rstrip.should eq("A한")
      area.text.should eq("A")
    end
  end

  it "keeps the suffix glyph under the block caret with highlighting and reveal" do
    {false, true}.each do |wrapped|
      {nil, :request}.each do |highlight|
        {false, true}.each do |reveal|
          { {"한", "한 "}, {"한", "한 "}, {"👩‍💻", "👩‍💻 "}, {"가나", "가 나 "} }.each do |(preedit, cells)|
            area = TextArea.new("AZ")
            area.wrap = wrapped
            area.reveal = reveal
            area.move(0, 1)
            area.set_preedit(preedit)
            backend = MemoryBackend.new(20, 4)
            area.render(Screen.new(backend), Rect.new(0, 0, 20, 4), cursor: true, highlight: highlight)
            backend.cluster_row(0).rstrip.should eq("A#{cells}Z")
            backend.bg_at(1 + Screen.draw_width(preedit), 0).should eq(Theme.accent)
            area.text.should eq("AZ")
          end
        end
      end
    end
  end

  it "draws composing text once when it wraps across a row boundary" do
    area = TextArea.new("ABZ")
    area.wrap = true
    area.move(0, 2)
    area.set_preedit("한글")
    backend = MemoryBackend.new(4, 4)
    area.render(Screen.new(backend), Rect.new(0, 0, 4, 4), cursor: true)
    backend.cluster_row(0).should eq("AB한 ")
    backend.cluster_row(1).rstrip.should eq("글 Z")
    backend.bg_at(2, 1).should eq(Theme.accent)
    area.text.should eq("ABZ")
  end

  it "keeps the preview and suffix visible in a horizontally scrolled editor" do
    {nil, :request}.each do |highlight|
      area = TextArea.new("A" * 20 + "Z")
      area.follow_x = true
      area.move(0, 20)
      area.set_preedit("한")
      backend = MemoryBackend.new(8, 3)
      area.render(Screen.new(backend), Rect.new(0, 0, 8, 3), cursor: true, highlight: highlight)
      backend.cluster_row(0).rstrip.should eq("AAAAA한 Z")
      backend.bg_at(7, 0).should eq(Theme.accent)
      area.text.should eq("A" * 20 + "Z")
    end
  end
end

describe "TextArea caret at the pane edge" do
  it "keeps a multi-cell whitespace badge inside the pane in INSERT mode" do
    ed = TextArea.new("abc\u200B")
    ed.place_cursor(0, 3)
    rect = Rect.new(2, 0, 4, 2)
    b = MemoryBackend.new(12, 2)
    screen = Screen.new(b)
    screen.cell(rect.right, 0, '│', Theme.text)
    ed.render(screen, rect, cursor: true)
    screen.desired_cursor.should eq({5, 0})
    b.bg_at(5, 0).should eq(Theme.accent)
    b.grid[0][rect.right].should eq('│')
  end
end

describe "Gori::Tui::TextArea#goto_line onto a concealed match" do
  # ^F scans the raw line, so a hit can sit inside a hidden `¦chain`; the caret must not rest
  # there, or the next INS keystroke edits text the operator cannot see.
  it "steps the caret off the hidden chain" do
    ta = Gori::Tui::TextArea.new("q=§data¦base64§")
    ta.conceal_spans = [{7, 14}]
    hit = ta.search_hits("base64").first
    ta.goto_line(hit[0], hit[1])
    ta.insert('Z')
    ta.text.should_not contain("¦Zbase64")
    ta.text.should contain("¦base64§")
  end
end

describe "Gori::Tui::TextArea#goto_line with wrap off" do
  # A ^F jump seats the match mid-pane (caret-follow would leave it on the right edge); past
  # `Wrap::FIND_PAN_MAX_CHARS` the caret lands on the line start instead of panning.
  it "seats the match whole in view, and skips the pan on a line over the ceiling" do
    area = Gori::Tui::TextArea.new("#{"a" * 1500}NEEDLE#{"b" * 500}")
    area.follow_x = true
    area.goto_line(1, 1500)
    area.render(Screen.new(MemoryBackend.new(80, 10)), Rect.new(0, 0, 80, 10), cursor: true)
    xs, cw = area.@xscroll, area.@last_cw
    (xs <= 1500 && 1500 + "NEEDLE".size <= xs + cw).should be_true
    area.move(0, 1) # ordinary caret-follow afterwards: no re-centre
    area.render(Screen.new(MemoryBackend.new(80, 10)), Rect.new(0, 0, 80, 10), cursor: true)
    area.@xscroll.should eq(xs)

    cx = Gori::Tui::Wrap::FIND_PAN_MAX_CHARS
    big = Gori::Tui::TextArea.new("x\n#{"a" * cx}NEEDLE")
    big.follow_x = true
    big.goto_line(2, cx)
    big.render(Screen.new(MemoryBackend.new(80, 10)), Rect.new(0, 0, 80, 10), cursor: true)
    big.@xscroll.should eq(0)
    big.cy.should eq(1)
  end
end

describe Gori::Tui::TextArea do
  it "jumps to the original characters when searching a cached lowercase line" do
    area = Gori::Tui::TextArea.new("İ漢字字")
    area.search_hits("字").should eq([{0, 2}, {0, 3}])
    area.search_hits("漢").should eq([{0, 1}])
  end
end

# A captured Latin-1 or binary body can put a lone UTF-8 lead byte at the end of one run and a
# continuation byte at the start of the next. Every edit that brings two runs together (a join,
# a delete, a cut) must leave a line whose `size` is true, or the next caret move indexes past
# its end and raises out of the input loop.
describe "Gori::Tui::TextArea splices over invalid UTF-8" do
  raw = ->(s : String) { String.new(s.to_slice) }
  # The editor caches every line's size as it draws; the overcount needs both halves cached.
  area = ->(s : String) do
    ta = Gori::Tui::TextArea.new(raw.call(s))
    ta.lines_snapshot.each(&.size)
    ta
  end
  check = ->(ta : Gori::Tui::TextArea) do
    ta.lines_snapshot.each { |l| l.size.should eq(String.new(l.to_slice).size) }
    screen = Gori::Tui::Screen.new(MemoryBackend.new(40, 6))
    rect = Gori::Tui::Rect.new(0, 0, 40, 6)
    ta.end_of_line
    ta.move(0, -1)
    ta.move(0, 1)
    ta.backspace
    ta.render(screen, rect, true)
    ta.lines_snapshot.each { |l| l.size.should eq(String.new(l.to_slice).size) }
  end

  it "joins lines with backspace at a line start" do
    ta = area.call("é\xC3\n\x82bc")
    ta.place_cursor(1, 0)
    ta.backspace
    ta.lines_snapshot.should eq([raw.call("é\xC3\x82bc")])
    ta.cx.should eq(2) # after the fused Â, where the seam visually is
    check.call(ta)
  end

  it "joins lines with forward delete at a line end" do
    ta = area.call("ab\xC3\n\x82cd")
    ta.place_cursor(0, 3)
    ta.delete
    ta.lines_snapshot.should eq([raw.call("ab\xC3\x82cd")])
    ta.cx.should eq(3)
    check.call(ta)
  end

  it "closes the gap an in-line backspace or delete leaves" do
    ta = area.call("é\xC3a\x82bc")
    ta.place_cursor(0, 3)
    ta.backspace # drops the 'a' between the lead and the continuation byte
    ta.lines_snapshot.should eq([raw.call("é\xC3\x82bc")])
    check.call(ta)

    ta = area.call("é\xC3a\x82bc")
    ta.place_cursor(0, 2)
    ta.delete
    ta.lines_snapshot.should eq([raw.call("é\xC3\x82bc")])
    check.call(ta)
  end

  it "cuts a selection that spans the seam" do
    ta = area.call("x\xC3\nmid\n\x82yz")
    ta.place_cursor(0, 2)
    ta.move(2, -2, selecting: true)
    ta.backspace
    ta.lines_snapshot.should eq([raw.call("x\xC3\x82yz")])
    check.call(ta)
  end
end

# PCRE2 refuses a pattern past its size limit with ArgumentError, and a pasted find string of
# about 35k characters reached it through `search_regex`: the raise escaped the input loop.
describe "Gori::Tui::TextArea find&replace with an oversized query" do
  it "reports QUERY_TOO_LONG and replaces nothing instead of raising" do
    body = "x" * 10 + "a" * 60_000
    ta = Gori::Tui::TextArea.new(body)
    query = "a" * 60_000
    ta.match_count(query).should eq(Gori::Tui::TextArea::QUERY_TOO_LONG)
    ta.replace_matches(query, "b").should eq(0)
    ta.text.should eq(body)
    ta.match_count("xa").should eq(1) # an ordinary query still counts
  end
end

describe "TextArea horizontal caret and reveal cells" do
  it "keeps the insertion cell after an exact fit and restores the origin on resize" do
    area = TextArea.new("abcd")
    area.follow_x = true
    area.end_of_line
    {4, 5, 1, 3, 4}.each do |width|
      screen = Screen.new(MemoryBackend.new(6, 1))
      area.render(screen, Rect.new(0, 0, width, 1), cursor: true)
      screen.desired_cursor.should eq({width - 1, 0})
      area.@xscroll.should eq(5 - width)
    end
  end

  it "pans far enough for the whole wide caret without touching the border" do
    {"한", "한", "👩‍💻"}.each do |glyph|
      area = TextArea.new("abc#{glyph}z")
      area.follow_x = true
      area.place_cursor(0, 3)
      b = MemoryBackend.new(6, 1)
      screen = Screen.new(b)
      screen.cell(4, 0, '│', Theme.text)
      area.render(screen, Rect.new(0, 0, 4, 1), cursor: true)
      screen.desired_cursor.should eq({2, 0})
      b.cluster_grid[0][2].should eq(glyph)
      b.cont_grid[0][3].should be_true
      b.grid[0][4].should eq('│')
    end
  end

  it "keeps the revealed tab under the INSERT caret" do
    area = TextArea.new("a\tb")
    area.reveal = true
    area.place_cursor(0, 1)
    b = MemoryBackend.new(10, 1)
    area.render(Screen.new(b), Rect.new(0, 0, 10, 1), cursor: true)
    b.row(0).rstrip.should eq("a→b")
    b.bg_at(1, 0).should eq(Theme.accent)
  end

  it "expands a named badge into cells and leaves the insertion cell blank" do
    area = TextArea.new("a\u200Bb")
    area.reveal = true
    area.place_cursor(0, 1)
    b = MemoryBackend.new(10, 1)
    area.render(Screen.new(b), Rect.new(0, 0, 10, 1), cursor: true)
    b.cluster_row(0).rstrip.should eq("a⟨ZWSP⟩b")
    (1..6).each { |x| b.bg_at(x, 0).should eq(Theme.accent) }
    area.read_caret_cell(0, 3, 0, 10).should eq({8, ' '})
  end

  it "measures the revealed preedit in the same columns as the suffix" do
    area = TextArea.new("abcZ")
    area.follow_x = true
    area.reveal = true
    area.place_cursor(0, 3)
    area.set_preedit("\t")
    b = MemoryBackend.new(4, 1)
    area.render(Screen.new(b), Rect.new(0, 0, 4, 1), cursor: true)
    b.row(0).should eq("bc→Z")
    b.bg_at(3, 0).should eq(Theme.accent)
    area.text.should eq("abcZ")
  end

  it "keeps suffix matches off the IME preview with wrap disabled" do
    {false, true}.each do |reveal|
      area = TextArea.new("abcZxy")
      area.follow_x = true
      area.reveal = reveal
      area.place_cursor(0, 3)
      area.set_preedit("한")
      area.search_hl = "xy"
      b = MemoryBackend.new(8, 1)
      area.render(Screen.new(b), Rect.new(0, 0, 8, 1), cursor: true)
      b.cluster_row(0).should eq("abc한 Zxy")
      b.bg_at(6, 0).should eq(Theme.yellow)
      b.bg_at(7, 0).should eq(Theme.yellow)
      area.text.should eq("abcZxy")
    end
  end

  it "distinguishes scroll padding from selected spaces" do
    area = TextArea.new("한 abcd")
    area.reveal = true
    area.follow_x = true
    3.times { area.move(0, 1, selecting: true) }
    b = MemoryBackend.new(4, 1)
    area.render(Screen.new(b), Rect.new(0, 0, 4, 1), cursor: true)
    b.row(0).should eq(" ·ab")
    b.bg_at(0, 0).should eq(Theme.accent_bg)
  end
end

describe Gori::Tui::TextArea do
  it "preserves mixed terminators and malformed bytes through an edit with a trailing empty line" do
    editor = Gori::Tui::TextArea.new("a\r\nb\nc\r\r\n")
    editor.set_text_keeping_eols("한글\n\n\xff\n")
    editor.wire_text.should eq("한글\r\n\n\xff\r\r\n")
    editor.set_text_keeping_eols("one\nline")
    editor.wire_text.should eq("one\nline")
  end
end
