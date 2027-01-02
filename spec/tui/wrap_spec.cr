require "../support/settings"
require "../../src/gori/tui/wrap"
require "../support/memory_backend"

include Gori::Tui

# Every row of `line` under `width`, as text — the projection the render loop draws.
private def rows_of(line : String, width : Int32, conceal = nil) : Array(String)
  lay = Wrap.layout(line, width, conceal)
  (0...lay.rows).map { |r| line[lay.start_of(r)...lay.end_of(r)] }
end

describe Gori::Tui::Wrap do
  it "skips continuation rows with one layout lookup per crossed line" do
    layouts = [Wrap.layout("a" * 100_000, 10), Wrap.layout("", 10), Wrap.layout("abcd", 2)]
    calls = [] of Int32
    at = ->(i : Int32) { calls << i; layouts[i] }
    Wrap.step_forward(0, 3, 9996, 3, at).should eq({0, 9999})
    calls.should eq([0])
    calls.clear
    Wrap.step_forward(0, 3, 9998, 3, at).should eq({2, 0})
    calls.should eq([0, 1])
    Wrap.step_forward(0, 3, Int32::MAX, 3, at).should eq({2, 1})
    Wrap.step_forward(2, 1, 0, 3, at).should eq({2, 1})
  end

  it "maps clicks on continuation rows across clusters, markers and clipped edges" do
    line = "x" * 200 + "a한e\u{301}\tb"
    hit = Wrap.row_pointer(line, nil, 200, line.size, 2)
    hit.should eq(Screen::PointerHit.new(202, 201))
    Wrap.row_pointer(line, nil, 200, line.size, 3).character.should eq(202)
    Wrap.row_pointer(line, nil, 200, line.size, 5, reveal: true).character.should eq(205)
    Wrap.row_pointer(line, nil, 200, line.size, 5).character.should eq(204)
    Wrap.row_pointer("aaabc xyz", nil, 2, 6, 8).caret.should eq(5)
    Wrap.row_pointer("aaabc xyz", nil, 2, 6, 2, width: 3).character.should be_nil
  end

  # A reader that draws only the head of a line stops the walk there; those rows must be the
  # ones the whole line has.
  it "lays out the first `limit` rows exactly as the whole line does" do
    lines = ["가나다라마바사 abc " * 40, "plain ascii words " * 40, "a한e\u{301}\tb🙂 " * 40, "한", ""]
    lines.each do |line|
      {false, true}.each do |words|
        {1, 7, 20}.each do |width|
          whole = Wrap.layout(line, width, words: words)
          {1, 3, 10_000}.each do |limit|
            head = Wrap.layout(line, width, words: words, limit: limit)
            head.rows.should be <= whole.rows
            n = {limit, whole.rows}.min
            head.rows.should be >= n
            (0...n).each do |r|
              {head.start_of(r), head.end_of(r)}.should eq({whole.start_of(r), whole.end_of(r)})
            end
          end
        end
      end
    end
    Wrap.layout("한" * 100_000, 10, limit: 5).rows.should be <= 6
  end

  # The forward cursor answers char-index questions for callers that would otherwise re-walk
  # the prefix per cut. It has to count characters exactly as `String#[]` does, captured
  # binary lines included: a stray continuation byte is a character of its own there.
  describe "Offsets" do
    it "slices like String#[] over random invalid UTF-8" do
      r = Random.new(2028)
      alphabet = [0x61_u8, 0x80_u8, 0x82_u8, 0xA9_u8, 0xBF_u8, 0xC3_u8, 0xE2_u8, 0xED_u8,
                  0xF0_u8, 0xF4_u8, 0xF5_u8, 0xC0_u8, 0xED_u8, 0x9F_u8]
      500.times do
        s = String.new(Bytes.new(r.rand(1..12)) { alphabet.sample(r) })
        cuts = Array.new(3) { r.rand(0..s.size) }.sort!
        cur = Wrap::Offsets.new(s)
        prev = 0
        cuts.each do |c|
          Wrap::Offsets.at(s, prev).slice(s, prev, c).should eq(s[prev...c])
          cur.slice(s, prev, c).should eq(s[prev...c])
          prev = c
        end
        cur.slice(s, prev, s.size).should eq(s[prev..])
      end
    end
  end

  describe "each_cluster" do
    # The selection tint's walk: it must yield exactly the clusters the old
    # `cluster_end` + `line[i...e]` loop produced, raw invalid bytes included.
    it "yields the same raw clusters as the per-cluster char-index loop" do
      [String.new("cafe\u0301 👨‍👩‍👧 🇰🇷🇯🇵 \r\n\xC3x\x82é".to_slice), "plain ascii", "한글 텍스트"].each do |line|
        a = Screen.cluster_start(line, 1)
        b = line.size
        want = [] of String
        i = a
        while i < b
          e = Screen.cluster_end(line, i + 1)
          want << line[i...e]
          i = e
        end
        got = [] of String
        Wrap.each_cluster(line, a, b) { |seg| got << seg }
        got.map(&.to_slice).should eq(want.map(&.to_slice))
      end
    end

    # A long line's span is cut from a checkpoint, not from its first character.
    it "yields the span's own clusters deep in a long line, and row_col measures them" do
      unit = String.new("한글 cafe\u0301 👨‍👩‍👧 \xC3x\x82é\t".to_slice)
      line = unit * 2000
      line.bytesize.should be > CharSeek::MIN_BYTES * 2
      want = [] of String
      Wrap.each_cluster(unit, 0, unit.size) { |seg| want << seg }
      [3, 700, 1000, 1990].each do |n|
        a = unit.size * n
        b = a + unit.size
        got = [] of String
        Wrap.each_cluster(line, a, b) { |seg| got << seg }
        got.map(&.to_slice).should eq(want.map(&.to_slice))
        {false, true}.each do |reveal|
          width = Wrap.draw_width(unit, reveal)
          Wrap.row_col(line, nil, a, b, reveal: reveal).should eq(width)
          Wrap.row_col(line, [{a + 1, a + 2}], a, b, reveal: reveal).should eq(width - Wrap.draw_width("글", reveal))
        end
      end
    end
  end

  describe "layout" do
    it "keeps a line that fits on a single row" do
      lay = Wrap.layout("GET /x HTTP/1.1", 40)
      lay.rows.should eq(1)
      lay.start_of(0).should eq(0)
      lay.end_of(0).should eq(15)
    end

    # An empty line still occupies one row: it is where the caret goes, and every mapping
    # below (row_of, start_of) assumes row 0 exists.
    it "gives an empty line one row" do
      lay = Wrap.layout("", 40)
      lay.rows.should eq(1)
      lay.start_of(0).should eq(0)
      lay.end_of(0).should eq(0)
    end

    # `words:` is for prose panes: break at the last space that fits, never mid-word.
    it "breaks prose at a space under `words`, and wire text by column without it" do
      line = "Demo target for www.hahwul.com and Repeater"
      lay = Wrap.layout(line, 20, words: true)
      rows = (0...lay.rows).map { |r| line[lay.start_of(r)...lay.end_of(r)] }
      rows.should eq(["Demo target for ", "www.hahwul.com and ", "Repeater"])
      rows.join.should eq(line)
      rows_of(line, 20).first.should eq("Demo target for www.")
    end

    # The ASCII byte walk is a fast path, so it must break exactly where the cluster walk does.
    it "breaks ASCII prose exactly as the cluster walk does" do
      line = "Demo target for www.hahwul.com and Repeater (incl. a WS and a token-bound tab)/Fuzzer x"
      {5, 7, 11, 20, 33}.each do |w|
        fast = Wrap.layout(line, w, words: true)
        # An empty conceal run hides nothing but takes the line off the ASCII path.
        slow = Wrap.layout(line, w, [{line.size, line.size}], words: true)
        (0...fast.rows).map { |r| fast.start_of(r) }.should eq((0...slow.rows).map { |r| slow.start_of(r) })
      end
    end

    it "still breaks a word longer than the row under `words`, by column" do
      line = "a #{"x" * 25} b"
      lay = Wrap.layout(line, 10, words: true)
      rows = (0...lay.rows).map { |r| line[lay.start_of(r)...lay.end_of(r)] }
      rows.should eq(["a ", "x" * 10, "x" * 10, "xxxxx b"])
    end

    # A space that would overflow carries the word before it down: no row wider than `width`
    # (the drawer would end it in `…`). With no earlier space, the space opens the next row.
    it "never lets an overflowing space widen a row" do
      line = "hello world foo"
      lay = Wrap.layout(line, 11, words: true)
      rows = (0...lay.rows).map { |r| line[lay.start_of(r)...lay.end_of(r)] }
      rows.should eq(["hello ", "world foo"])
      rows.each { |r| Screen.display_width(r).should be <= 11 }
      rows_of_words = ->(l : String, w : Int32) do
        lw = Wrap.layout(l, w, words: true)
        (0...lw.rows).map { |r| l[lw.start_of(r)...lw.end_of(r)] }
      end
      rows_of_words.call("helloworld foo", 10).should eq(["helloworld", " foo"])
    end

    it "breaks an ASCII line every `width` columns and loses nothing" do
      line = ("abcdefghij" * 5) # 50 chars
      rows_of(line, 12).should eq(["abcdefghijab", "cdefghijabcd", "efghijabcdef", "ghijabcdefgh", "ij"])
      rows_of(line, 12).join.should eq(line)
    end

    it "uses the reveal marker width rather than the default tab badge" do
      line = "a\tb"
      Wrap.draw_width(line).should eq(7)
      Wrap.draw_width(line, reveal: true).should eq(3)
      Wrap.layout(line, 2).rows.should eq(3)
      revealed = Wrap.layout(line, 2, reveal: true)
      revealed.rows.should eq(2)
      revealed.start_of(1).should eq(2)
    end

    # The rows must always concatenate back to the source, at every width — a wrap that
    # drops or duplicates a character corrupts every offset downstream of it (caret,
    # click, selection, search).
    it "is a lossless partition at every width" do
      line = "a\t한글x#{"\u{1F44D}\u{1F3FD}"}e\u{0301},{\"k\":\"v\"}"
      (1..24).each do |w|
        rows_of(line, w).join.should eq(line) # (width #{w})
      end
    end

    it "never returns a start inside a grapheme cluster" do
      family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
      line = "ab#{family}cd#{family}ef"
      starts = [] of Int32
      i = 0
      line.each_grapheme { |g| starts << i; i += g.size }
      starts << line.size
      (1..20).each do |w|
        lay = Wrap.layout(line, w)
        (0...lay.rows).each { |r| starts.should contain(lay.start_of(r)) } # (width #{w})
      end
    end

    # The requirement that motivates measuring in DISPLAY COLUMNS rather than String#size:
    # a wide CJK glyph is two cells, so an odd width must push it whole to the next row
    # rather than leave half of it hanging over the edge.
    it "never lets a wide CJK glyph straddle the break" do
      line = "한글날abc"
      # width 5 fits 두 glyphs (4 cols); the third would need cols 5-6.
      rows_of(line, 5).should eq(["한글", "날abc"])
      (2..10).each do |w|
        lay = Wrap.layout(line, w)
        (0...lay.rows).each do |r|
          seg = line[lay.start_of(r)...lay.end_of(r)]
          # Either the row fits, or it holds exactly one cluster too wide for any row.
          (Screen.draw_width(seg) <= w || seg.each_grapheme.size == 1).should be_true # (w #{w} row #{r})
        end
      end
    end

    it "gives a cluster wider than the whole row a row of its own rather than splitting it" do
      rows_of("한글", 1).should eq(["한", "글"])
    end

    it "maps a char index back to the row that starts it" do
      lay = Wrap.layout("0123456789", 4)
      lay.rows.should eq(3)
      lay.row_of(0).should eq(0)
      lay.row_of(3).should eq(0)
      lay.row_of(4).should eq(1) # a break offset belongs to the row it STARTS
      lay.row_of(7).should eq(1)
      lay.row_of(8).should eq(2)
      lay.row_of(10).should eq(2) # end-of-line terminates the last row
    end

    it "round-trips row_of against start_of/end_of at every index, ASCII and not" do
      ["0123456789abcdefghij", "한글날abc한글날abc", "a\tb\u{0301}c한d"].each do |line|
        (1..9).each do |w|
          lay = Wrap.layout(line, w)
          (0..line.size).each do |cx|
            r = lay.row_of(cx)
            (lay.start_of(r) <= cx).should be_true                   # (#{line.inspect} w#{w} cx#{cx})
            (cx <= lay.end_of(r)).should be_true                     # (#{line.inspect} w#{w} cx#{cx})
            (r == lay.rows - 1 || cx < lay.end_of(r)).should be_true # (#{line.inspect} w#{w} cx#{cx})
          end
        end
      end
    end

    # Concealed chars (the hidden `¦chain` of a §…§ marker) draw no cells, so they must
    # buy no width: counting them shortens every row on the marked line by the chain's
    # length and the break lands left of the pane edge.
    it "gives concealed chars no width" do
      line = "§v¦chain§tail"
      conceal = [{3, 8}] # the "chain" run
      rows_of(line, 20, conceal).size.should eq(1)
      Wrap.layout(line, 20, conceal).rows.should eq(1)
      # Without the conceal the same line is 13 drawn columns and needs two rows at 8.
      Wrap.layout(line, 8).rows.should eq(2)
      Wrap.layout(line, 8, conceal).rows.should eq(1) # 8 visible columns exactly
    end
  end

  describe "row_col / row_index" do
    it "keeps pointer and column positions on a distant word-wrapped row" do
      prefix = "한글 👩‍💻 " * 400
      row = "가e\u0301\t🇰🇷 "
      line = prefix + row + "next"
      a = prefix.size
      b = a + row.size
      {false, true}.each do |reveal|
        Wrap.row_col(line, nil, a, b, reveal: reveal).should eq(Wrap.draw_width(row, reveal))
        Wrap.row_pointer(line, nil, a, b, 1, reveal: reveal).should eq(Screen::PointerHit.new(a + 1, a))
        Wrap.row_pointer(line, nil, a, b, Int32::MAX, reveal: reveal).caret.should eq(b - 1)
        Wrap.row_index(line, [{a + 1, a + 4}], a, b, 2, reveal: reveal).should eq(a + 4)
      end
    end

    it "keeps the source index after a Prepend character joined to an invalid byte" do
      line = "\u0600\xff한"
      col = Wrap.row_col(line, nil, 0, 2)
      Wrap.row_pointer(line, nil, 0, line.size, col).should eq(Screen::PointerHit.new(2, 2))
    end

    it "measures the original bytes when a prepend codepoint precedes invalid UTF-8" do
      line = String.new("xxxxxxxxb\u{600}\xFF\xFF한e\u{301}\x80 b".to_slice)
      hit = Wrap.row_pointer(line, nil, 0, line.size, 13, nearest: false, reveal: true, left: 4, width: 16)
      hit.should eq(Screen::PointerHit.new(9, 9))
    end

    it "keeps the caret at the break on a click beyond the row and reports no glyph" do
      hit = Wrap.row_pointer("서울/next", nil, 0, 2, 5, width: 8)
      hit.should eq(Screen::PointerHit.new(2, nil))
    end

    it "are exact inverses at every cluster boundary within a row" do
      line = "a\t한#{"\u{1F44D}\u{1F3FD}"}e\u{0301}z글"
      lay = Wrap.layout(line, 6)
      (0...lay.rows).each do |r|
        a = lay.start_of(r)
        b = lay.end_of(r)
        i = a
        while i <= b
          col = Wrap.row_col(line, nil, a, i)
          Wrap.row_index(line, nil, a, b, col).should eq(i) # (row #{r} idx #{i})
          i = i >= b ? b + 1 : Screen.cluster_end(line, i + 1)
        end
      end
    end

    it "clamps a click past the end of a wrapped row to the break, not into the next row" do
      line = "0123456789"
      lay = Wrap.layout(line, 4)
      a, b = lay.start_of(1), lay.end_of(1)
      Wrap.row_index(line, nil, a, b, 99).should eq(b)
      Wrap.row_index(line, nil, a, b, 0).should eq(a)
      Wrap.row_index(line, nil, a, b, 2).should eq(a + 2)
    end

    # `nearest` is the POINTER's rounding — the branch the Repeater request pane and the
    # History detail invert every click and drag through. Flooring made both cells of a
    # 2-column glyph resolve to the position BEFORE it, so half of every pointer position over
    # Hangul/CJK landed a character short: a drag ending on the right half of `트` copied one
    # glyph less than it had covered. See `Screen.column_for_click`, which this mirrors.
    it "rounds a POINTER to the nearest cluster boundary over wide glyphs" do
      line = "한글 선택" # 한 0-1, 글 2-3, space 4, 선 5-6, 택 7-8
      b = line.size
      {0 => 0, 1 => 1, 2 => 1, 3 => 2, 4 => 2, 5 => 3, 6 => 4, 7 => 4, 8 => 5}.each do |col, idx|
        Wrap.row_index(line, nil, 0, b, col, nearest: true).should eq(idx) # (col #{col})
      end
    end

    it "is identical to the floored form on 1-column clusters" do
      line = "GET /a?b=1 HTTP/1.1"
      (0..Screen.draw_width(line) + 2).each do |col|
        Wrap.row_index(line, nil, 0, line.size, col, nearest: true)
          .should eq(Wrap.row_index(line, nil, 0, line.size, col)) # (col #{col})
      end
    end

    # Rounding UP is the one exit that can land on a concealed run's first index (the loop's
    # skip only guards indices it is about to measure). A `¦chain` cell is not drawn, so no
    # click may resolve into one.
    it "never rounds up INTO a concealed run" do
      line = "한글¦hidden¦택"
      conceal = [{2, 10}] # the ¦hidden¦ run
      b = line.size
      (0..Screen.draw_width(line) + 2).each do |col|
        i = Wrap.row_index(line, conceal, 0, b, col, nearest: true)
        conceal.each { |(ra, rb)| (i >= ra && i < rb).should be_false } # (col #{col} → #{i})
      end
    end
  end

  describe "mark_search" do
    # A match straddling a wrap break used to be highlighted on NEITHER row when each row
    # was scanned in isolation (its head is an incomplete match, so is its tail). Both
    # halves must light up.
    it "highlights both halves of a match that crosses the break" do
      line = "aaaaNEEDLEaaaa"
      lay = Wrap.layout(line, 7) # break falls inside "NEEDLE" (cols 0-6 = "aaaaNEE")
      b = MemoryBackend.new(20, 2)
      s = Screen.new(b)
      (0...lay.rows).each do |r|
        a0, b0 = lay.start_of(r), lay.end_of(r)
        s.text(0, r, line[a0...b0], Theme.text)
        Wrap.mark_search(s, 0, r, line, a0, b0, "needle", 20)
      end
      # "NEE" on row 0 (cols 4-6), "DLE" on row 1 (cols 0-2), all yellow.
      (4..6).each { |x| b.bg_grid[0][x].should eq(Theme.yellow) }
      (0..2).each { |x| b.bg_grid[1][x].should eq(Theme.yellow) }
      b.bg_grid[0][3].should_not eq(Theme.yellow)
      b.bg_grid[1][3].should_not eq(Theme.yellow)
    end

    it "places a within-row match at the drawn column, not the char index" do
      line = "한글NEEDLE"
      b = MemoryBackend.new(20, 1)
      s = Screen.new(b)
      s.text(0, 0, line, Theme.text)
      Wrap.mark_search(s, 0, 0, line, 0, line.size, "needle", 20)
      b.bg_grid[0][3].should_not eq(Theme.yellow) # still the second CJK glyph's cells
      (4..9).each { |x| b.bg_grid[0][x].should eq(Theme.yellow) }
    end
  end

  it "folds ASCII at every position in a word and its trailing bytes" do
    16.times do |position|
      128.times do |code|
        prefix = ("." * position) + code.chr
        [prefix, prefix + "......."].each do |line|
          Wrap::SearchLine.new(line).includes?(line.downcase).should be_true
        end
      end
    end
  end

  it "lists each matching line once with the same lowercase semantics as occurrence search" do
    lines = ["İİi", "abc", "ABC" * 1000, "x\xff", "", "가나"]
    ["", "i", "\u0307", "bC", "가", "\xff", "missing"].each do |query|
      hits = Wrap.search_hits(lines.size, query) { |i| Wrap::SearchLine.new(lines[i]) }
      Wrap.search_lines(lines.size, query) { |i| Wrap::SearchLine.new(lines[i]) }.should eq(hits.map(&.[0]).uniq!)
    end
  end
end

describe Gori::Tui::Wrap do
  it "keeps fitting prose on the arithmetic grid" do
    {5, 80, Int32::MAX}.each do |width|
      layout = Wrap.layout("ab cd", width, words: true)
      layout.rows.should eq(1)
      layout.@starts.should be_nil
      layout.end_of(0).should eq(5)
    end
  end

  it "matches greedy word breaks across spaces and overlong words" do
    rng = Random.new(731)
    100.times do
      line = Array.new(80) { rng.rand(4) == 0 ? ' ' : 'a' }.join
      width = rng.rand(1..25)
      layout = Wrap.layout(line, width, words: true)
      expected = [0]
      last_space = 0
      line.each_char_with_index do |ch, i|
        if i - expected.last >= width
          expected << (last_space > expected.last ? last_space : i)
        end
        last_space = i + 1 if ch == ' '
      end
      Array.new(layout.rows) { |i| layout.start_of(i) }.should eq(expected)
    end
  end

  it "measures mixed word breaks with the same glyph widths as the screen" do
    line = "한 e\u0301👩‍💻\t끝"
    layout = Wrap.layout(line, 4, words: true)
    Array.new(layout.rows) { |i| line[layout.start_of(i)...layout.end_of(i)] }
      .should eq(["한 ", "e\u0301👩‍💻", "\t", "끝"])
  end

  it "measures only the requested printable span and still expands controls" do
    line = "\t" + "abc" * 1000 + "\t"
    Wrap.row_col(line, nil, 1, 3001).should eq(3000)
    Wrap.row_col(line, nil, 0, 3).should eq(Screen.draw_width("\tab"))
    Wrap.row_col(line, nil, 0, 3, reveal: true).should eq(Reveal.draw_width("\tab"))
  end
end

describe Gori::Tui::Wrap::SearchScan do
  it "uses the painted length for uniform matches, including partial graphemes" do
    scan = Wrap::SearchScan.new("e\u0301" * 4096, "e")
    scan.@ends.should be_nil
    scan.hit_chars.size.should eq(4096)
    scan.hit_end(4095).should eq(8192)
    scan.first_ending_after(8190).should eq(4095)
    scan.first_ending_after(8192).should be_nil
  end

  it "stores ends only from the first change in painted length" do
    scan = Wrap::SearchScan.new("한" + "a" * 4096 + "a\u0301a", "a")
    scan.@ends.should eq([4099, 4100])
    scan.hit_end(4095).should eq(4097)
    scan.first_ending_after(4096).should eq(4095)
    scan.first_ending_after(4097).should eq(4096)
    scan.first_ending_after(4098).should eq(4096)
    scan.first_ending_after(4099).should eq(4097)
    scan.first_ending_after(4100).should be_nil
  end

  it "merges overlapping graphemes without merging navigation stops" do
    line = "e\u0301a\u0301a"
    query = "\u0301a"
    scan = Wrap::SearchScan.new(line, query)
    scan.hit_chars.should eq([0])
    scan.hit_end(0).should eq(5)
    Wrap.search_hits(1, query) { Wrap::SearchLine.new(line) }.should eq([{0, 1}, {0, 3}])
  end

  it "resumes dense Unicode hits from bounded byte checkpoints" do
    line = "한éx" * 1024
    scan = Wrap::SearchScan.new(line, "x")
    scan.@byte_offsets.not_nil!.size.should eq(12)
    {1023, 85, 170, 0}.each do |index|
      cursor = Wrap::Offsets.new(line)
      scan.seat(cursor, index)
      cursor.byte_at(scan.hit_chars[index]).should eq(index * 6 + 5)
    end
  end

  it "keeps exact offsets for sparse hits and no byte table for ASCII or misses" do
    line = "한" * 4096 + "x"
    Wrap::SearchScan.new(line, "x").@byte_offsets.should eq([12288])
    Wrap::SearchScan.new(line, "?").@byte_offsets.should be_nil
    Wrap::SearchScan.new("x" * 4096, "x").@byte_offsets.should be_nil
  end
end

describe Gori::Tui::Wrap do
  it "bounds ASCII word wrapping while retaining the last visible row's end" do
    line = "long word and spaces " * 5000
    full = Wrap.layout(line, 15, words: true)
    head = Wrap.layout(line, 15, words: true, limit: 6)
    head.rows.should eq(7)
    6.times { |i| head.end_of(i).should eq(full.end_of(i)) }
  end
end

describe Gori::Tui::Wrap do
  it "keeps the last match after a malformed prepended cluster" do
    scan = Wrap::SearchScan.new("\u{0600}\xffa", "a")
    scan.hit_chars.should eq([2])
    scan.hit_end(0).should eq(3)
  end

  it "does not lay out unrelated lines when jumping several pages" do
    calls = [] of Int32
    layout = Wrap.layout("line", 12)
    lookup = ->(i : Int32) { calls << i; layout }
    Wrap.ensure_visible(0, 0, 60, 0, 3, lookup).should eq({58, 0})
    calls.should eq([59, 58])
    calls.clear
    Wrap.ensure_visible(60, 0, 60, 0, 3, lookup).should eq({60, 0})
    calls.should be_empty
  end

  it "keeps a zero-width row intact and bounds the plain viewport" do
    layout = Wrap.layout("한글", 0)
    layout.rows.should eq(1)
    layout.end_of(0).should eq(2)
    layout.row_of(1).should eq(0)
    Wrap.plain_rows(98, 300, 100, ->(_i : Int32) { "x" }).map(&.li).should eq([98, 99])
  end
end

describe Gori::Tui::Wrap do
  it "keeps the visible part of a match that starts before the pan" do
    line = "ab" * 10_000 + "XYZ"
    backend = MemoryBackend.new(8, 1)
    screen = Screen.new(backend)
    memo = Wrap::SearchMemo.new
    Wrap.mark_search(screen, 0, 0, line, 0, line.size, "ab", 5, xoff: 19_995, memo: memo)
    backend.row(0).should eq("babab   ")
    Wrap.mark_search(screen, 0, 0, line, 0, line.size, "X", 6, xoff: 19_995, memo: memo)
    backend.row(0).should eq("bababX  ")
  end
end
