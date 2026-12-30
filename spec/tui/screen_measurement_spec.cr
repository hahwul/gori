require "../support/unit"
require "../../src/gori/tui/screen"

module Gori::Tui
  describe Screen, "text measurement and cursor positions" do
    it "measures a run of wide letters after a long English title up to either cell" do
      first = "序 " + "x" * 73
      ["夕", "한", "い", "ア", "一", "\u9fff", "힣"].each do |letter|
        [3, 4, 5, 16, 127].each do |n|
          text = first + letter * n + "!"
          Screen.display_width(text).should eq(77 + n * 2)
          n.times do |i|
            col = 76 + i * 2
            Screen.draw_width_upto(text, col + 1).should eq(col + 2)
            Screen.column_for(text, col + 1).should eq(first.size + i)
            Screen.column_for_click(text, col + 1).should eq(first.size + i + 1)
            Screen.fit(text, col + 2).should eq(first + letter * i + "…")
          end
        end
      end
    end

    it "keeps the last wide letter with a mark at the end of a long run" do
      first = "春 " + "Album " * 16
      [4, 5, 6, 15, 16, 17].each do |n|
        prefix = first + "夏" * n
        limit = Screen.draw_width(prefix)
        ["夜\u0301", "空\ufe0e", "아\u11ab", "月\u034f"].each do |tail|
          line = prefix + tail
          width = limit + Screen.draw_width(tail)
          Screen.fit(line, width).should be(line)
          Screen.fit(line + "曲", width).should eq(prefix + "…")
          Screen.fit(line + "曲", width + 1).should eq(line + "…")
        end
      end
    end

    it "counts CRLF as one cluster with both visible labels and both source positions" do
      single = "a\r\nb"
      Screen.display_width(single).should eq(10)
      Screen.fit(single, 9).should eq("a…")
      Screen.fit(single + "c", 10).should eq("a\r\n…")
      Screen.column_for(single, 8).should eq(1)
      Screen.column_for(single, 9).should eq(3)
      input = "a\r\n\r\n\r!\n" * 8
      seen = [] of {String, Int32, Int32, Int32}
      Screen.each_measured_grapheme(input) do |g, width, stop, chars|
        seen << {g.to_s, width, stop, chars}
      end
      seen.size.should eq(48)
      seen[0, 6].should eq([{"a", 1, 1, 1}, {"\r\n", 8, 3, 2}, {"\r\n", 8, 5, 2}, {"\r", 4, 6, 1}, {"!", 1, 7, 1}, {"\n", 4, 8, 1}])
      seen.last[2].should eq(input.bytesize)
    end

    it "keeps grapheme boundaries on both sides of an English run after a complex glyph" do
      ["\r\n", "\t", "👩‍🎤", "한", "🇰🇷", "e\u0301", "\u0600"].each do |head|
        [1, 2, 7, 8, 63, 64, 65, 127].each do |n|
          ["\u0301", "\u034f", "\ufe0f", "\r\n", "🇳🇿", "👩‍🎤"].each do |tail|
            text = head + "a" * n + tail + " 끝"
            expected = text.graphemes.map(&.to_s)
            actual = [] of String
            Screen.each_measured_grapheme(text) { |g| actual << g.to_s }
            actual.should eq(expected)
            Screen.fit(text, Screen.draw_width(text)).should be(text)
          end
        end
      end
    end

    it "counts columns across separate ASCII runs with a wide letter between them" do
      [16, 24, 72, 128].each do |span|
        line = ("音楽 " + "a" * span) * 8
        block_width = span + 5
        block_size = span + 3
        Screen.draw_width(line).should eq(block_width * 8)
        (1...8).each do |i|
          col = i * block_width
          index = i * block_size
          Screen.draw_width_upto(line, col + 1).should eq(col + 2)
          Screen.column_for(line, col + 1).should eq(index)
          Screen.column_for_click(line, col + 1).should eq(index + 1)
          Screen.pointer_hit(line, col + 2).character.should eq(index + 1)
        end
      end
    end

    it "fits whole wide letters and gives the ellipsis the correct character count" do
      ["曲A", "朝 B", "하늘 3 ", "A月B星", "曲" + "x" * 72].each do |block|
        line = block * 9
        chars = line.chars
        cols = chars.map { |ch| ch.ascii? ? 1 : 2 }
        width = cols.sum
        Screen.fit(line, width).should be(line)
        (2...width).each do |cap|
          used = 0
          prefix = String.build do |io|
            chars.each_with_index do |ch, i|
              break if used + cols[i] >= cap
              used += cols[i]
              io << ch
            end
          end
          expected = prefix + "…"
          got = Screen.fit(line, cap)
          got.should eq(expected)
          got.size.should eq(expected.size)
          got[-1].should eq('…')
        end
      end
    end

    it "leaves the boundary letter available for the last accent or selector" do
      prefix = ("夜 " + "solo " * 16) * 4
      w = 83 * 4
      ["e\u0301", "春\u0301", "☀\ufe0f", "音\u034f"].each do |tail|
        total = w + Screen.draw_width(tail)
        line = prefix + tail
        Screen.fit(line, total).should be(line)
        Screen.fit(line + "曲", total + 1).should eq(line + "…")
        Screen.fit(line + "曲", total).should eq(prefix + "…")
      end
    end

    it "rechecks the exact bytes of glyphs sharing cache slots across many runs" do
      bases = ["🇰🇷", "🇳🇿", "🇮🇪", "🇵🇹", "☔\ufe0e", "☀\ufe0f", "☁\ufe0e", "✈\ufe0f"]
      marks = Array.new(32) { |i| (0x4e00 + i).chr.to_s + (i.even? ? "\u034f" : "\u0301") }
      items = (bases + marks + bases.reverse + marks.reverse) * 4
      idx = 0
      Screen.each_measured_grapheme(items.join) do |glyph, cols|
        text = items[idx]
        glyph.to_s.should eq(text)
        visible = UnicodeReveal.visible(text) || text
        cols.should eq(visible.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i })
        idx += 1
      end
      idx.should eq(items.size)
    end

    it "keeps the caret and click aligned after a wide heading and a long ASCII run" do
      [62, 63, 64, 65, 127, 128, 512].each do |count|
        text = "별 " + "a" * count + "月"
        col = count + 3
        Screen.draw_width_upto(text, col).should eq(col)
        Screen.draw_width_upto(text, col + 1).should eq(col + 2)
        Screen.column_for(text, col).should eq(count + 2)
        Screen.column_for_click(text, col + 1).should eq(count + 3)
        Screen.pointer_hit(text, col - 1).character.should eq(count + 1)
        Screen.pointer_hit(text, col + 1).character.should eq(count + 2)
      end
    end

    it "rechecks the last letter at a combining mark after a long printable tail" do
      [63, 64, 130, 511].each do |count|
        text = "朝" + "e" * count + "\u0301z"
        col = count + 2
        Screen.column_for(text, col - 1).should eq(count)
        Screen.column_for(text, col).should eq(count + 2)
        Screen.pointer_hit(text, col - 1).character.should eq(count)
        Screen.pointer_hit(text, col).character.should eq(count + 2)
        Screen.draw_width_upto(text, col).should eq(col)
        Screen.draw_width(text).should eq(col + 1)
      end
    end

    it "fits an ASCII tail after a wide title with and without space for an ellipsis" do
      title = "오늘은 "
      tail = "Vinyl   " * 64
      text = title + tail
      [519, 525, Int32::MAX].each { |cap| Screen.fit(text, cap).should be(text) }
      [64, 65, 66, 79, 80, 81, 128, 518].each do |cap|
        Screen.fit(text, cap).should eq(title + tail.byte_slice(0, cap - 8) + "…")
      end
    end

    it "keeps the pending ASCII letter when a mark follows a long printable span" do
      ["밤", "서울", "a" + "雪" * 9, "A" * 11 + "夜"].each do |title|
        text = title + "e" * 80
        width = Screen.draw_width(text)
        marked = text + "\u0301"
        Screen.fit(marked, width).should be(marked)
        Screen.fit(marked + "字", width + 1).should eq(marked + "…")
        Screen.fit(marked + "字", width).should eq(title + "e" * 79 + "…")
      end
    end

    it "falls back to whole glyphs for exceptions inside and beyond the ASCII tail" do
      [15, 16, 23, 24, 31, 32, 63, 64, 65].each do |count|
        prefix = "今日" + "b" * count
        text = prefix + "界" + "a" * 150
        Screen.fit(text, count + 6).should eq(prefix + "…")
        Screen.fit(text, count + 7).should eq(prefix + "界…")
        line = prefix + "\xff" + "a" * 150
        Screen.fit(line, count + 6).to_slice.should eq((prefix + "\xff…").to_slice)
      end
    end

    it "distinguishes cached flags that share an indicator and letters that share an accent" do
      items = ["🇯🇵", "🇰🇵", "🇲🇵", "🇫🇷", "🇬🇵", "🇳🇵", "字\u0301", "古\u0301", "a\u0302", "a\u0300"]
      seen = [] of String
      Screen.each_measured_grapheme(items.join * 4) do |glyph, width|
        seen << glyph.to_s
        width.should eq(Termisu::UnicodeWidth.grapheme_width(glyph.to_s))
      end
      seen.should eq(items * 4)
    end

    it "checks the original bytes even on repeated collisions between labelled clusters" do
      text = String.build do |io|
        3.times do
          25.times { |i| io << (0x4e00 + i).chr << (i.even? ? '\u034f' : '\u0301') }
        end
      end
      index = 0
      Screen.each_measured_grapheme(text) do |glyph, width|
        glyph.to_s[0].ord.should eq(0x4e00 + index % 25)
        width.should eq((index % 25).even? ? 7 : 2)
        index += 1
      end
      index.should eq(75)
    end

    it "measures a single visible label after a narrow or wide base" do
      {"A\u034f" => 6, "字\u034f" => 7, "あ\u200d" => 7, "z\ufe0f" => 7, "家\u{e01ef}" => 9}.each do |text, expected|
        Screen.display_width(text).should eq(expected)
        Screen.draw_width(text).should eq(expected)
        Screen.fit(text, expected).should be(text)
        Screen.fit(text, expected - 1).should eq("…")
      end
    end

    it "keeps the full width rules for labels with marks or more labels" do
      ["a\u034f\u0301", "古\u034f\u200d", "古\u034f\ufe0e", "☆\ufe0f\ufe0f", "👨‍🎤\u034f"].each do |text|
        shown = UnicodeReveal.visible(text) || text
        expected = shown.each_grapheme.sum { |glyph| Termisu::UnicodeWidth.grapheme_width(glyph.to_s).to_i }
        Screen.display_width(text).should eq(expected)
      end
    end

    it "preserves both caret edges at the last decomposed Hangul syllable" do
      line = "a" + "가난" * 80 + "!"
      Screen.column_for(line, 320).should eq(398)
      Screen.column_for_click(line, 320).should eq(401)
      Screen.column_for(line, 321).should eq(401)
      Screen.column_for_click(line, 322).should eq(402)
    end

    it "keeps the two halves of modern Hangul initials distinct from incomplete input" do
      (0x1100..0x1112).each do |initial|
        syllable = initial.chr.to_s + "\u1161\u11a8"
        line = "a" + syllable + "\u0301" + "Z"
        Screen.column_for(line, 2).should eq(1)
        Screen.column_for_click(line, 2).should eq(5)
        Screen.column_for(line, 3).should eq(5)
      end
      ["\xe1", "\xe1\x84", "\xe1\x84!", "\u1113", "\u10ff"].each do |tail|
        text = "가" + tail
        Screen.column_for(text, 2).should eq(2)
        Screen.column_for_click(text, 2).should eq(2)
      end
    end

    it "measures simple accents on narrow and wide letters during a glyph walk" do
      glyphs = ["ö\u0301", "a\u0302\u0301", "字\u0308", "日\u0323\u0301", "か\u3099", "가\u11a8\u0300"]
      widths = [] of Int32
      Screen.each_measured_grapheme(glyphs.join) do |glyph, width|
        glyph.to_s.should eq(glyphs[widths.size])
        widths << width
      end
      widths.should eq([1, 1, 2, 2, 2, 2])
    end

    it "keeps the label and cap rules on accented letters during a glyph walk" do
      ["A", "日", "하"].each do |base|
        ["\u0301\u034f", "\u0301\ufe0f", "\u0301" * 63, "\u0301" * 64].each do |tail|
          text = base + tail
          shown = UnicodeReveal.visible(text) || text
          expected = shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i }
          widths = [] of Int32
          Screen.each_measured_grapheme(text) { |_, width| widths << width }
          widths.should eq([expected])
        end
      end
    end

    it "uses original offsets for partial scalars with accents and labels" do
      line = "X\xff\u0301\xe2\x82\u034f\u0600\x80\u0300�\u0301!"
      start = 0
      Screen.each_measured_grapheme(line) do |glyph, width, stop, chars|
        raw = line.byte_slice(start, stop - start)
        expected = raw.scrub
        glyph.to_s.should eq(expected)
        chars.should eq(expected.size)
        shown = UnicodeReveal.visible(expected) || expected
        width.should eq(shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i })
        start = stop
      end
      start.should eq(line.bytesize)
    end

    it "caps the decoded display copy while consuming the entire malformed cluster" do
      marks = "\u0308" * UnicodeReveal::SCREEN_MAX
      text = "\xff" + marks
      stops = [] of Int32
      Screen.each_measured_grapheme(text + "!") do |glyph, _, stop, count|
        if stops.empty?
          glyph.to_s.should eq("�" + "\u0308" * (UnicodeReveal::SCREEN_MAX - 1))
          count.should eq(UnicodeReveal::SCREEN_MAX + 1)
        end
        stops << stop
      end
      stops.should eq([text.bytesize, text.bytesize + 1])
    end

    it "measures paired accents across narrow and wide letters" do
      title = "a\u0306\u0301 e\u0323\u0302 字\u0300\u0301 か\u3099\u309a"
      Screen.display_width(title).should eq(9)
      Screen.draw_width(title).should eq(9)
      Screen.draw_width_upto(title, 8).should eq(9)
    end

    it "counts the base and displays a single marker for excess marks" do
      [62, 63, 64, 65, 4097].each do |count|
        text = "A" + "\u0308" * count
        width = count < 64 ? 1 : 4
        Screen.display_width(text).should eq(width)
        Screen.draw_width_upto(text + "!", 3).should eq(count < 64 ? 2 : 4)
      end
    end

    it "restarts the mark count at each new letter" do
      marks = "\u0301" * 63
      text = "A#{marks}B#{marks}C#{marks}\u0301D#{marks}"
      Screen.display_width(text).should eq(7)
      Screen.draw_width(text).should eq(7)
    end

    it "reconsiders the entire marked cluster when a selector or label follows" do
      ["字", "가", "🇦🇷", "가"].each do |base|
        ["\ufe0e", "\ufe0f", "\u034f", "\xff"].each do |tail|
          text = "a" + base + "\u0308" * 65 + tail + "z"
          width = 0
          Screen.each_measured_grapheme(text) { |_, cols| width += cols }
          Screen.display_width(text).should eq(width)
          Screen.draw_width_upto(text, Int32::MAX).should eq(width)
        end
      end
    end

    it "does not attach a trailing jamo across an accent" do
      ["가\u0301\u0300\u11a8", "각\u11a8\u0300\u11a8", "가\u11a8\u11a9"].each do |text|
        width = 0
        Screen.each_measured_grapheme(text) { |_, cols| width += cols }
        Screen.display_width(text).should eq(width)
      end
    end

    it "preserves distinct labels and original offsets on repeated glyphs" do
      glyphs = ["a\u034f", "q\u034f", "a\u200d", "a\u034f\ufe0f", "a\u0301"] * 4
      offset = 0
      seen = [] of String
      Screen.each_measured_grapheme(glyphs.join) do |glyph, width, stop, chars|
        expected = glyphs[seen.size]
        shown = UnicodeReveal.visible(expected) || expected
        width.should eq(shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i })
        offset += expected.bytesize
        stop.should eq(offset)
        chars.should eq(expected.size)
        seen << glyph.to_s
      end
      seen.should eq(glyphs)
    end

    it "positions modern decomposed vowels and final consonants at the edge of a viewport" do
      [0x1161, 0x1175].each do |vowel|
        [nil, 0x11a8, 0x11bf, 0x11c0, 0x11c2].each do |tail|
          syllable = "ᄀ" + vowel.chr
          syllable += tail.chr if tail
          line = "a" + syllable + "히" + "z"
          Screen.draw_width_upto(line, 2).should eq(3)
          Screen.draw_width_upto(line, 4).should eq(5)
          Screen.display_width(line).should eq(6)
          Screen.column_for(line, 3).should eq(1 + syllable.size)
          Screen.column_for_click(line, 2).should eq(1 + syllable.size)
        end
      end
    end

    it "keeps nonmodern, incomplete and invalid jamo sequences on the grapheme path" do
      ["ᄀ\u1160", "ᄀ\u1176", "가\u11a7", "가\u11c3", "가\xe1\x86\xc0", "가\xe1\x87\x7f", "ᄀ\xe1\x85", "가\xe1\x86"].each do |seq|
        line = "A" + seq
        widths = [] of Int32
        Screen.each_measured_grapheme(line) { |_, w| widths << w }
        Screen.display_width(line).should eq(widths.sum)
        Screen.draw_width_upto(line, Int32::MAX).should eq(widths.sum { |w| {w, 1}.max })
      end
    end

    it "uses single-cell widths only for printable single bytes" do
      256.times do |byte|
        text = String.new(Bytes[byte.to_u8])
        width = 0
        Screen.each_measured_grapheme(text) { |_, w| width += w }
        Screen.display_width(text).should eq(width)
        Screen.draw_width(text).should eq({width, 1}.max)
        Screen.column_for(text, Int32::MAX).should eq(1)
      end
    end

    it "handles an empty prefix and the endpoints of printable ASCII" do
      Screen.display_width("").should eq(0)
      Screen.draw_width("").should eq(0)
      [" ", "~"].each do |text|
        Screen.draw_width_upto(text, 0).should eq(0)
        Screen.draw_width_upto(text, 1).should eq(1)
        Screen.column_for_click(text, 1).should eq(1)
      end
    end

    it "respects combining marks and wide glyphs around ASCII block boundaries" do
      (30..66).each do |n|
        line = "x" * (n - 1) + "e\u0301봄!"
        Screen.column_for(line, n).should eq(n + 1)
        Screen.column_for(line, n + 1).should eq(n + 1)
        Screen.column_for_click(line, n + 1).should eq(n + 2)
        Screen.draw_width_upto(line, n + 1).should eq(n + 2)
      end
    end

    it "stops at a non-printable byte anywhere in two ASCII blocks" do
      [0x1f, 0x7f, 0x80].each do |byte|
        (0...64).each do |i|
          text = "a" * i + String.new(Bytes[byte.to_u8]) + "b" * (63 - i)
          width = 0
          Screen.each_measured_grapheme(text) { |_, w| width += w }
          Screen.display_width(text).should eq(width)
        end
      end
    end

    it "maps clicks inside a short ASCII prefix before a wide glyph" do
      (1..20).each do |n|
        line = "a" * n + "가"
        Screen.column_for_click(line, n - 1).should eq(n - 1)
        Screen.column_for_click(line, n).should eq(n)
        Screen.column_for_click(line, n + 1).should eq(n + 1)
      end
    end

    it "measures a run of digits between wide letters at both boundaries" do
      line = "가" + "12345678" * 128 + "봄"
      Screen.display_width(line).should eq(1028)
      Screen.draw_width(line).should eq(1028)
      Screen.column_for(line, 2).should eq(1)
      Screen.column_for(line, 1027).should eq(1025)
      Screen.column_for_click(line, 1027).should eq(1026)
    end

    it "counts adjacent wide letters and short digit runs at every width limit" do
      ["音", "樂", "春", "라", "あ", "カ", "힣"].each do |letter|
        line = (letter + "1") * 32
        Screen.display_width(line).should eq(96)
        Screen.draw_width(line).should eq(96)
        (0..96).each do |limit|
          expected = limit % 3 == 1 ? limit + 1 : limit
          Screen.draw_width_upto(line, limit).should eq(expected)
        end
      end
    end

    it "requires both continuation bytes before accepting a wide letter" do
      ["\xe5\x9b\x9b", "\xe5\x5b\x9b", "\xe5\x9b\x5b", "\xe5\xdb\x9b", "\xe5\x9b\xdb", "\xe5", "\xe5\x9b"].each do |tail|
        ["", "1春", "\u0301"].each do |suffix|
          text = "가2字" + tail + suffix
          widths = [] of Int32
          Screen.each_measured_grapheme(text) { |_, w| widths << w }
          Screen.display_width(text).should eq(widths.sum)
          Screen.draw_width(text).should eq(widths.sum { |w| {w, 1}.max })
        end
      end
    end

    it "keeps combining marks with their bases between flag pairs and Korean syllables" do
      ["a\u0301", "か\u3099", "ガ\u309a", "가\u11a8", "각"].each do |unit|
        text = "🇦🇿" + unit + "🇧🇷"
        width = unit.starts_with?('a') ? 1 : 2
        Screen.display_width(text).should eq(4 + width)
        Screen.draw_width(text).should eq(4 + width)
        Screen.draw_width_upto(text, 3).should eq(2 + width)
        Screen.draw_width_upto(text, 3 + width).should eq(4 + width)
      end
    end

    it "rechecks extensions after a mark at every clipping boundary" do
      ["a\u0300\u0301", "か\u3099\u034f", "가\u11a8\ufe0e", "🇺\u0301", "🇦🇿\u0300", "🇧\xf0\x9f\x87"].each do |part|
        text = "e\u0301" + part + "🇿🇦Z"
        widths = [] of Int32
        Screen.each_measured_grapheme(text) { |_, w| widths << w }
        Screen.display_width(text).should eq(widths.sum)
        cells = widths.map { |w| {w, 1}.max }
        Screen.draw_width(text).should eq(cells.sum)
        (0..cells.sum + 1).each do |cap|
          expected = 0
          cells.each do |width|
            break if expected >= cap
            expected += width
          end
          Screen.draw_width_upto(text, cap).should eq(expected)
        end
      end
    end

    it "tracks bytes and cells separately across runs of letters and digits" do
      unit = "곡01 春あ"
      [1, 3, 12, 80].each do |n|
        text = unit * n
        Screen.display_width(text).should eq(9 * n)
        Screen.draw_width(text).should eq(9 * n)
        Screen.draw_width_upto(text, Int32::MAX).should eq(9 * n)
        Screen.column_for(text, 9 * n - 1).should eq(6 * n - 1)
        Screen.column_for_click(text, 9 * n - 1).should eq(6 * n)
      end
    end

    it "reserves the last ASCII letter for a possible mark while clipping" do
      [1, 7, 8, 30, 31, 32, 33, 63, 64, 4096].each do |n|
        prefix = "a" * n
        text = prefix + "e\u0301봄!"
        Screen.display_width(text).should eq(n + 4)
        Screen.draw_width(text).should eq(n + 4)
        Screen.fit(text, n + 2).should eq(prefix + "e\u0301…")
        Screen.fit(text, n + 1).should eq(prefix + "…")
        Screen.fit(text, Int32::MAX).should eq(text)
      end
    end

    it "maps the two cells of each decomposed syllable to its source characters" do
      text = "A가한한Z"
      [0, 1, 1, 3, 3, 4, 4, 7, 8].each_with_index do |index, col|
        Screen.column_for(text, col).should eq(index)
      end
      [0, 1, 3, 3, 4, 4, 7, 7, 8].each_with_index do |index, col|
        Screen.column_for_click(text, col).should eq(index)
      end
      Screen.pointer_hit(text, 6).character.should eq(4)
      Screen.pointer_hit(text, 6, width: 7).character.should be_nil
      Screen.pointer_hit(text, 6, width: 7, painted: 4..7).character.should eq(4)
    end

    it "leaves extended syllables intact when locating the next letter" do
      ["각ᆨ", "가ᅡ", "가\u0301", "각\ufe0e", "한\u034f"].each do |part|
        text = "한" + part + "Z"
        widths = [] of Int32
        Screen.each_measured_grapheme(text) { |_, w| widths << w }
        right = 2 + {widths[1], 1}.max
        Screen.column_for(text, right).should eq(3 + part.size)
        Screen.pointer_hit(text, right).character.should eq(3 + part.size)
      end
    end

    it "fits consecutive regional indicator pairs and an odd final indicator" do
      ["🇰🇷", "🇦🇿🇿🇦", "🇰🇷🇧🇷🇺🇸", "🇰🇷🇧🇷🇺", "🇿"].each do |flags|
        text = "가" + flags + "A"
        Screen.display_width(text).should eq(3 + flags.size)
        Screen.draw_width(text).should eq(3 + flags.size)
        Screen.draw_width_upto(text, 3).should eq(flags.size == 1 ? 3 : 4)
      end
    end

    it "rechecks flag boundaries before selectors, marks and incomplete sequences" do
      ["\ufe0e", "\ufe0f", "\u034f", "\u0301", "\u200d", "\xf0\x9f\x87", "\xf0\x9f\x87\xc0"].each do |tail|
        text = "A🇦🇿🇰🇷" + tail
        widths = [] of Int32
        Screen.each_measured_grapheme(text) { |_, w| widths << w }
        Screen.display_width(text).should eq(widths.sum)
        Screen.draw_width(text).should eq(widths.sum { |w| {w, 1}.max })
      end
    end

    it "stops at the first non-printable byte in each word of a long title" do
      (0..65).each do |offset|
        n = 32 + offset
        text = "x" * n + "봄" + "y" * 40
        Screen.draw_width_upto(text, n + 1).should eq(n + 2)
        Screen.draw_width_upto(text, Int32::MAX).should eq(n + 42)
        Screen.draw_width_upto("a" * n, n + 1).should eq(n)
      end
    end

    it "keeps the pointed cell and caret separate across an ASCII block boundary" do
      [7, 8, 15, 30, 31, 32, 33, 63, 64, 65, 1023].each do |n|
        line = "x" * n + "e\u0301봄Y"
        Screen.column_for(line, n + 1).should eq(n + 2)
        Screen.column_for(line, n + 2).should eq(n + 2)
        hit = Screen.pointer_hit(line, n + 2)
        hit.caret.should eq(n + 3)
        hit.character.should eq(n + 2)
        Screen.pointer_hit(line, n + 2, width: n + 3).character.should be_nil
        Screen.pointer_hit(line, n + 2, width: n + 3, painted: (n + 2)..(n + 2)).character.should eq(n + 2)
      end
    end

    it "counts complete modern Hangul syllables in decomposed titles" do
      line = "봄가난A힣"
      Screen.display_width(line).should eq(9)
      Screen.draw_width(line).should eq(9)
      [0, 2, 2, 4, 4, 6, 6, 7, 9, 9, 9].each_with_index do |expected, limit|
        Screen.draw_width_upto(line, limit).should eq(expected)
      end
    end

    it "allows additional jamo and selectors to extend a decomposed syllable" do
      ["각ᆨ", "가ᅡ", "가\u0301", "간\ufe0e", "가\u034f", "간\xe1\x85"].each do |cluster|
        line = "A" + cluster + "B"
        widths = [] of Int32
        Screen.each_measured_grapheme(line) { |_, width| widths << width }
        Screen.display_width(line).should eq(widths.sum)
        Screen.draw_width(line).should eq(widths.sum { |w| {w, 1}.max })
        Screen.draw_width_upto(line, 2).should eq(1 + {widths[1], 1}.max)
      end
    end

    it "checks the complete glyph bytes when similar emoji recur in one row" do
      sequences = ["👨‍🎤", "👩‍🎤", "👨‍💻", "👩‍💻", "☀️", "⭐️", "🇦🇷", "🇧🇷", "🇬🇧"] * 4
      glyphs = [] of String
      Screen.each_measured_grapheme(sequences.join) { |glyph| glyphs << glyph.to_s }
      glyphs.should eq(sequences)
    end

    it "places clicks on the empty cells after a mixed title at the end" do
      ["봄 음악회  #2026   Moonlight  Part 4", "一二" + "Live    " * 32, "봄밤e\u0301", "かなカナ🎷", ""].each do |title|
        [title.bytesize, title.bytesize + 1, Int32::MAX].each do |target|
          Screen.column_for(title, target).should eq(title.size)
          hit = Screen.pointer_hit(title, target, width: 38)
          hit.caret.should eq(title.size)
          hit.character.should be_nil
        end
      end
    end

    it "measures ordinary CJK and kana next to the edges of each wide letter range" do
      [0x3041, 0x3096, 0x30a1, 0x30fa, 0x4e00, 0x9fff, 0xac00, 0xd7a3].each do |cp|
        text = "a" + cp.chr.to_s * 3 + "Z"
        Screen.draw_width(text).should eq(8)
        Screen.display_width(text).should eq(8)
        [0, 1, 1, 2, 2, 3, 3, 4, 5].each_with_index do |index, col|
          Screen.column_for(text, col).should eq(index)
        end
      end
    end

    it "leaves partial or invalid three-byte letters to the usual UTF-8 reader" do
      ["\xe3", "\xea\xb0", "\xed\xa0\x80", "\xed\xbf\xbf", "\xeaA\x81", "\xe4\xb8Z"].each do |bytes|
        line = "봄" + bytes + "A"
        singles = line.each_char.map(&.to_s).to_a
        expected = singles.sum { |s| Screen.grapheme_cols(s) }
        Screen.draw_width(line).should eq(expected)
        Screen.column_for(line, Int32::MAX).should eq(line.size)
        Screen.pointer_hit(line, Int32::MAX).caret.should eq(line.size)
      end
    end

    it "keeps the original prefix bytes and the exact character count with an ellipsis" do
      {2, 3, 7, 8, 9, 16, 31, 32, 129}.each do |limit|
        clipped = Screen.fit("A" * (limit + 1), limit)
        clipped.size.should eq(limit)
        clipped.should eq("A" * (limit - 1) + "…")
      end
      [["한글ABC", "한글…"], ["Ae\u0301봄夏봄", "Ae\u0301봄…"], ["a\xff한글abc", "a\xff한…"]].each do |pair|
        clipped = Screen.fit(pair[0], 5)
        clipped.to_slice.should eq(pair[1].to_slice)
        clipped.size.should eq(pair[1].size)
      end
    end

    it "stops at the requested width after an ASCII run next to a mark or keycap" do
      [0, 1, 7, 8, 15, 31, 64, 255].each do |prefix|
        ["e\u0301", "1️⃣", "な\u3099", "한\u11a8", "👩‍🎤"].each do |suffix|
          line = "A" * prefix + suffix + "봄밤"
          expected = line.graphemes.map { |g| Screen.grapheme_cols(g.to_s) }
          [prefix, prefix + 1, prefix + 2, Int32::MAX].each do |limit|
            width = 0
            expected.each do |w|
              break if width >= limit
              width += w
            end
            Screen.draw_width_upto(line, limit).should eq(width)
          end
        end
      end
    end

    it "keeps the pointed letter separate from the rounded caret and visible area" do
      {"봄밤", "春夏", "かな", "カナ"}.each do |word|
        [0, 1, 1, 2, 2].each_with_index do |caret, col|
          hit = Screen.pointer_hit(word, col, left: 0, width: 4)
          hit.caret.should eq(caret)
          hit.character.should eq(col < 4 ? col // 2 : nil)
          Screen.column_for(word, col).should eq(col // 2)
        end
        Screen.pointer_hit(word, 1, left: 1, width: 3).character.should be_nil
        Screen.pointer_hit(word, 1, width: 2).character.should be_nil
        Screen.pointer_hit(word, 1, width: 2, painted: 0..0).character.should eq(0)
        Screen.pointer_hit(word, 3, left: 2, width: 2).character.should eq(1)
        Screen.pointer_hit(word, Int32::MAX).caret.should eq(2)
      end
      Screen.pointer_hit("A김", 2).caret.should eq(2)
      Screen.pointer_hit("A김", 2).character.should eq(1)
    end

    it "stops bounded width at whole letters even when a mark follows the last cell" do
      ["한A가\u11a8한", "한글가\u0301A", "魚A花\u3099花", "가을A歌", "春夏日\ufe0e", "가A나e\u0301"].each do |line|
        widths = line.graphemes.map { |g| Screen.grapheme_cols(g.to_s) }
        (0..(widths.sum + 2)).each do |limit|
          expected = 0
          widths.each do |width|
            break if expected >= limit
            expected += width
          end
          Screen.draw_width_upto(line, limit).should eq(expected)
        end
      end
    end

    it "follows the standard grapheme boundaries around emoji ranges and their gaps" do
      {0x1f324, 0x1f393, 0x1f39e, 0x1f3f0, 0x1f400, 0x1f4fd,
       0x1f5fa, 0x1f64f, 0x1f680, 0x1f6c5, 0x1f947, 0x1f9ff}.each do |edge|
        (edge - 1..edge + 1).each do |cp|
          str = "🍀\u200d#{cp.chr}\u200d🎤"
          actual = [] of String
          Screen.each_measured_grapheme(str) { |glyph| actual << glyph.to_s }
          actual.should eq(str.graphemes.map(&.to_s))
        end
      end
    end

    it "hands the final base back to the grapheme reader with original source offsets" do
      ["A歌가\u11a8", "A한カ\u3099", "가B한\u0301", "봄春3️⃣", "가冬👩🏿‍🎤", "A한e\u0301끝", "한\u200d春", "A한\r\nB"].each do |s|
        actual = [] of {String, Int32, Int32}
        Screen.each_measured_grapheme(s) { |g, _, stop, n| actual << {g.to_s, stop, n} }
        offset = 0
        expected = s.graphemes.map do |g|
          text = g.to_s
          offset += text.bytesize
          {text, offset, text.size}
        end
        actual.should eq(expected)
      end
    end

    it "checks only the printable prefix and one byte beyond the last requested cell" do
      [0, 1, 2, 7, 8, 9, 15, 16, 31, 32, 63, 64, 79, 127, 128].each do |n|
        {"", "a", "가", "\t", "\u0301", "\x7f", "\x80", "\0"}.each do |suffix|
          line = "x" * n + suffix
          [0, {n - 1, 0}.max, n, n + 1, Int32::MAX].each do |limit|
            stop = limit < line.bytesize ? limit + 1 : line.bytesize
            expected = line.to_slice[0, stop].all? { |byte| 0x20 <= byte <= 0x7e }
            Screen.printable_prefix?(line, limit).should eq(expected)
          end
        end
      end
    end

    it "measures newly constructed ASCII and stops at every nonprintable byte" do
      [0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 72, 127, 256].each do |n|
        text = String.new(Bytes.new(n) { |i| (32 + (i % 95)).to_u8 })
        Screen.draw_width(text).should eq(n)
        Screen.display_width(text).should eq(n)
        Screen.printable_ascii?(text).should be_true
        ["\0", "\t", "\x7f", "\x80", "春", "\u0301"].each do |suffix|
          line = text + suffix + "more"
          Screen.printable_ascii?(line).should be_false
          Screen.printable_prefix?(line, n).should be_false
          Screen.printable_prefix?(line, n - 1).should be_true if n > 0
          columns = 0
          Screen.each_measured_grapheme(line) { |_, w| columns += {w, 1}.max }
          Screen.draw_width(line).should eq(columns)
        end
      end
    end

    it "reserves space for an ellipsis without splitting a wide or extended letter" do
      ["한A글B", "봄날e\u0301끝", "歌声日\ufe0e", "글자각X", "月火水\u034f", "가Aカ\u3099り", "ABC봄\xff가"].each do |line|
        (1..(Screen.draw_width(line) + 2)).each do |limit|
          expected = line
          left = limit
          start = 0
          Screen.each_measured_grapheme(line) do |_, measured, stop|
            w = {measured, 1}.max
            if w > left || (limit > 1 && w == left && stop < line.bytesize)
              expected = line.byte_slice(0, start) + "…"
              break
            end
            if limit == 1
              expected = line.byte_slice(0, stop)
              break
            end
            left -= w
            start = stop
          end
          Screen.fit(line, limit).should eq(expected)
        end
      end
    end

    it "counts characters separately from columns when rounding and clipping a wide cell" do
      line = "A春歌B한글"
      [0, 1, 1, 2, 2, 3, 4, 4, 5, 5, 6].each_with_index do |index, col|
        Screen.column_for(line, col).should eq(index)
      end
      [0, 1, 2, 2, 3, 3, 4, 5, 5, 6, 6].each_with_index do |index, col|
        Screen.column_for_click(line, col).should eq(index)
      end
      Screen.pointer_hit(line, 4, left: 0, width: 5).character.should be_nil
      Screen.pointer_hit(line, 4, left: 0, width: 5, painted: 2..3).character.should eq(2)
      Screen.pointer_hit(line, 8, left: 9, width: 3).character.should be_nil
      Screen.pointer_hit(line, 10).character.should be_nil
    end

    it "agrees on all cursor boundaries after runs of ordinary and compound letters" do
      ["한글B가\u11a8春", "一二三e\u0301🎷", "가나다\u034f日", "A日本語🇺🇸x", "あAいBう\u3099", "한글\xffZ"].each do |line|
        col = idx = 0
        Screen.each_measured_grapheme(line) do |_, measured, _, chars|
          count = {measured, 1}.max
          count.times do |delta|
            Screen.column_for(line, col + delta).should eq(idx)
            hit = Screen.pointer_hit(line, col + delta)
            hit.character.should eq(idx)
            hit.caret.should eq(delta * 2 < count ? idx : idx + chars)
          end
          idx += chars
          col += count
        end
        Screen.column_for(line, Int32::MAX).should eq(idx)
        Screen.pointer_hit(line, Int32::MAX).caret.should eq(idx)
      end
    end

    it "keeps every compound glyph and byte boundary when similar sequences repeat" do
      glyphs = ["👩‍🎤", "👨‍🎤", "🇦🇦", "🇶🇦", "A\u0301", "Q\u0301", "☀️", "☀︎", "9️⃣", "1️⃣"]
      line = glyphs.join * 4
      seen = [] of String
      offset = 0
      Screen.each_measured_grapheme(line) do |glyph, width, stop, chars|
        text = glyph.to_s
        offset += text.bytesize
        stop.should eq(offset)
        chars.should eq(text.size)
        width.should eq(Termisu::UnicodeWidth.grapheme_width(text))
        seen << text
      end
      seen.should eq(glyphs * 4)
    end

    it "keeps malformed and labelled clusters separate from matching visible text" do
      line = ("가\u11a8 가\u11a8\u034f \xff\u0301 �\u0301 e\u0301 e\u034f " * 3)
      bytes = 0
      Screen.each_measured_grapheme(line) do |glyph, width, stop, chars|
        source = line.byte_slice(bytes, stop - bytes)
        expected = source.scrub
        glyph.to_s.should eq(expected)
        chars.should eq(source.size)
        shown = UnicodeReveal.visible(expected) || expected
        width.should eq(shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i })
        bytes = stop
      end
      bytes.should eq(line.bytesize)
    end

    it "preserves two-column decomposed Hangul and the label limit" do
      ["가", "삼", "각\u11a8", "가\u1160", "\u11a8\u11ff", "\u1100" * 64].each do |syllable|
        Screen.display_width(syllable).should eq(2)
        Screen.draw_width(syllable).should eq(2)
        Screen.column_for(syllable, 1).should eq(0)
        Screen.column_for(syllable, 2).should eq(syllable.size)
      end
      ["\u1100" * 65, "가\u034f", "가\u11a8\ufe0e", "\u0600가"].each do |syllable|
        shown = UnicodeReveal.visible(syllable) || syllable
        Screen.display_width(syllable).should eq(shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i })
      end
    end

    it "preserves Hangul and emoji boundaries for the caret and pointer" do
      ["\u10ff\u1100\u115f\u1160\u11a7\u11a8\u11ff\u1200", "🇰🇷🇰🇷🇯🇵🇫👩🏽‍💻⚡️",
       "안녕A가\u11a8\u11ab한", "1️⃣か\u3099か\u309ae\u0301👨‍👩‍👧‍👦"].each do |line|
        i = col = 0
        line.each_grapheme do |glyph|
          str = glyph.to_s
          shown = UnicodeReveal.visible(str) || str
          width = shown.each_grapheme.sum { |g| Termisu::UnicodeWidth.grapheme_width(g.to_s).to_i }
          Screen.column_for(line, col).should eq(i)
          Screen.column_for_click(line, col).should eq(i)
          (1...str.size).each do |j|
            Screen.cluster_start(line, i + j).should eq(i)
            Screen.cluster_end(line, i + j).should eq(i + str.size)
          end
          col += {width, 1}.max
          i += str.size
        end
        Screen.draw_width(line).should eq(col)
      end
    end

    it "counts only one attached mark before deferring to full cluster measurement" do
      ["가\u11a8", "가\u11a8\u11ff", "가\u11a8\ufe0e", "가\u11a8\u034f", "か\u3099", "カ\u309a", "한\u0301", "é\u033f",
       "A\u11a8", "漢\u11a8", "漢\u0301\u034f", "\u0301", "\u3099", "®\u0308\u200d🎤"].each do |fragment|
        ["", "A", "春 a "].each do |start|
          line = start + fragment + "가"
          display = cursor = 0
          Screen.each_measured_grapheme(line) do |_, width|
            display += width
            cursor += {width, 1}.max
          end
          Screen.display_width(line).should eq(display)
          Screen.draw_width(line).should eq(cursor)
        end
      end
    end

    it "stops at the first complete cluster meeting the viewport width" do
      ["A가\ufe0eB", "한글 가\u11a8x", "🇯🇵👍🏼", "文字\u034f🌙", "かな\u3099", "élève\u0301", "é\u200b", "가\u11a8", "\u3099", "x\xe1\x80"].each do |line|
        widths = [] of Int32
        Screen.each_measured_grapheme(line) { |_, width| widths << {width, 1}.max }
        (0..(widths.sum + 1)).each do |limit|
          expected = 0
          widths.each do |width|
            break if expected >= limit
            expected += width
          end
          Screen.draw_width_upto(line, limit).should eq(expected)
        end
      end
    end

    it "leaves partial, overlong and surrogate sequences to the grapheme reader" do
      ["\xc1\xaf", "\xc2", "\xcc\xe0", "\xe3\x82", "\xed\xa0\x80", "\xe0\x80\x80",
       "\xec\x9a\x20", "\xe1\x20\xa8", "\xeb\x81\xff", "\xf0\x9f\x8e"].each do |fragment|
        ["", "한", "가\u11a8", "A\u0301", "ø"].each do |prefix|
          line = prefix + fragment + "B"
          visible = cursor = 0
          Screen.each_measured_grapheme(line) do |_, width|
            visible += width
            cursor += {width, 1}.max
          end
          Screen.display_width(line).should eq(visible)
          Screen.draw_width(line).should eq(cursor)
          Screen.draw_width_upto(line, cursor + 1).should eq(cursor)
        end
      end
    end

    it "retains the final wide letter when a mark interrupts a run" do
      marks = ["\u0301", "\u3099", "\ufe0e", "\u11a8", "\u11a8\u034f", "\u200d", "\u034f", "\xe3\x81", "\xff"]
      ["一例", "봄봄봄", "かたかな", "音楽 한글", "   피아노 하늘", "A한B가C나"].each do |letters|
        marks.each do |mark|
          ["", "春", "abc"].each do |suffix|
            line = letters + mark + suffix
            display = cursor = 0
            Screen.each_measured_grapheme(line) do |_, width|
              display += width
              cursor += {width, 1}.max
            end
            Screen.display_width(line).should eq(display)
            Screen.draw_width(line).should eq(cursor)
          end
        end
      end
    end

    it "measures mixed ordinary letters in display and caret columns" do
      ["한A글", "春秋", "ひら", "カナ", "ab한", "힣\u3041", "봄1 "].each do |line|
        expected = line.each_char.sum { |ch| ch.ascii? ? 1 : 2 }
        Screen.display_width(line).should eq(expected)
        Screen.draw_width(line).should eq(expected)
      end
    end

    it "keeps the last letter available for a trailing jamo, keycap or accent" do
      ["가\u11a8", "한\u11a8", "1️⃣", "e\u0301", "か\u3099", "字\ufe0f", "a\u034f", "한\u202e", "한"].each do |tail|
        line = "한글 AB" + tail
        Screen.display_width(line).should eq(7 + Screen.display_width(tail))
        Screen.draw_width(line).should eq(7 + Screen.draw_width(tail))
      end
    end

    it "preserves the display and caret widths around truncated UTF-8" do
      [Bytes[0xe3], Bytes[0xed, 0x95], Bytes[0xea, 0xb0, 0x20], Bytes[0xed, 0xa0, 0x80]].each do |bytes|
        tail = String.new(bytes)
        line = "글 A" + tail
        Screen.display_width(line).should eq(4 + Screen.display_width(tail))
        Screen.draw_width(line).should eq(4 + Screen.draw_width(tail))
      end
    end

    it "keeps extensions on accented letters and pictographs in mixed lines" do
      ["e\u0301\u0308", "A\u033f\u034f", "®️", "®‍🎤", "a\u0301\u200d", "é\u0301", "œ\u034f", "1\u0301\u20e3"].each do |tail|
        line = "요약 é  " + tail
        visible = cursor = 0
        Screen.each_measured_grapheme(line) do |_, width|
          visible += width
          cursor += {width, 1}.max
        end
        Screen.display_width(line).should eq(visible)
        Screen.draw_width(line).should eq(cursor)
      end
    end

    it "keeps the combining accent range separate from named and unattached marks" do
      (32..126).each do |base|
        (0x0300..0x033f).each do |cp|
          glyph = base.chr.to_s + cp.chr
          Screen.grapheme_cols(glyph).should eq(1)
          Screen.display_width(glyph).should eq(1)
        end
      end
      Screen.display_width("a\u034f").should be > 1
      Screen.display_width("\u0301").should be > 1
    end

    it "agrees with Termisu on plain kana without separating voiced marks" do
      [0x3041..0x3096, 0x30a1..0x30fa].each do |range|
        range.each do |cp|
          ch = cp.chr
          Screen.grapheme_cols(ch).should eq(Termisu::UnicodeWidth.codepoint_width(cp))
          String::Grapheme::Property.from(ch).should eq(String::Grapheme::Property::Any)
          UnicodeReveal.label(cp).should be_nil
        end
      end
      Screen.fit("か\u3099ア", 3).should eq("か\u3099…")
    end

    it "checks spacing letters against the standard width and label tables" do
      (0x00ae...0x0300).each do |cp|
        ch = cp.chr
        UnicodeReveal.label_and_width(ch).should eq({nil, 1})
        Screen.grapheme_cols(ch).should eq(1)
      end
      Screen.grapheme_cols('\u00ad').should be > 1
      Screen.grapheme_cols('\u0300').should be > 1
    end
  end
end
