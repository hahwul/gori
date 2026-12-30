require "./support/unit"
require "../src/gori/unicode_reveal"

describe Gori::UnicodeReveal do
  it "keeps complete labels when a two-character cluster expands beyond a short buffer" do
    ["a\u034f", "字\u034f", "曲\u{e01ef}", "\u2005\u034f", "\u2006\u{e01ef}", "\u0308\ufe00"].each do |text|
      text.each_grapheme.count { true }.should eq(1)
      visible, width = Gori::UnicodeReveal.measure_glyph(text, 2)
      visible.should eq(Gori::UnicodeReveal.visible(text))
      width.should eq(Termisu::UnicodeWidth.grapheme_width(text))
    end
    Gori::UnicodeReveal.measure_glyph("\u2005\u034f", 2).first.should eq("⟨FOUR-PER-EM SPACE⟩⟨CGJ⟩")
  end

  it "preserves source widths for a single selector after an emoji base" do
    ["©", "☀", "⛅", "✈", "🌙", "🇳"].each do |base|
      ["\ufe0e", "\ufe0f"].each do |selector|
        text = base + selector
        visible, width = Gori::UnicodeReveal.measure_glyph(text, text.size)
        visible.should eq(Gori::UnicodeReveal.visible(text))
        width.should eq(Termisu::UnicodeWidth.grapheme_width(text))
      end
    end
  end

  it "keeps labels on isolated and repeated selectors and respects keycaps" do
    ["\ufe0f", "A\ufe0e", "#\ufe0f", "1\ufe0f\u20e3", "☀\ufe0e\ufe0f", "⭐\u0300\ufe0e", "☁\ufe0d"].each do |text|
      visible, width = Gori::UnicodeReveal.measure_glyph(text, text.size)
      visible.should eq(Gori::UnicodeReveal.visible(text))
      width.should eq(Termisu::UnicodeWidth.grapheme_width(text))
    end
  end

  it "keeps printable cells unlabelled between the C0 and DEL controls" do
    (0x20...0x7f).each { |cp| Gori::UnicodeReveal.label(cp).should be_nil }
    Gori::UnicodeReveal.label(0x1f).should eq("US")
    Gori::UnicodeReveal.label(0x7f).should eq("DEL")
    Gori::UnicodeReveal.label('한'.ord).should be_nil
    Gori::UnicodeReveal.label(0x0301).should eq("U+0301")
  end

  it "names zero-width, bidi, tags, spaces, and terminal controls" do
    Gori::UnicodeReveal.label(0x200b).should eq("ZWSP")
    Gori::UnicodeReveal.label(0x202e).should eq("RLO")
    Gori::UnicodeReveal.label(0xe0041).should eq("TAG A")
    Gori::UnicodeReveal.label(0x00a0).should eq("NBSP")
    Gori::UnicodeReveal.label(0x1b).should eq("ESC")
  end

  it "replaces invisible codepoints while preserving their neighboring text" do
    Gori::UnicodeReveal.visible("a\u{200b}b").should eq("a⟨ZWSP⟩b")
    Gori::UnicodeReveal.visible("a\u{e0041}\u{e007f}b").should eq("a⟨TAG A⟩⟨CANCEL TAG⟩b")
    Gori::UnicodeReveal.visible("a\u{202e}b").should eq("a⟨RLO⟩b")
    Gori::UnicodeReveal.visible("a\u{034f}b").should eq("a⟨CGJ⟩b")
  end

  it "preserves visible grapheme shaping for emoji and combining marks" do
    family = "👨‍👩‍👧‍👦"
    Gori::UnicodeReveal.visible(family).should be_nil
    Gori::UnicodeReveal.visible("e\u{301}").should be_nil
    Gori::UnicodeReveal.visible("plain ASCII and 中文").should be_nil
  end

  it "keeps one VS16 after any emoji base, text-default ones included" do
    ["▶\u{fe0f} Play", "ℹ\u{fe0f}", "⬆\u{fe0f}", "⭐\u{fe0f}", "©\u{fe0f}", "™\u{fe0f}", "↔\u{fe0f}",
     "〰\u{fe0f}", "❤\u{fe0f}", "1\u{fe0f}\u{20e3}", "❤\u{fe0f}\u{200d}🔥", "👁\u{fe0f}\u{200d}🗨\u{fe0f}"].each do |s|
      Gori::UnicodeReveal.visible(s).should be_nil
    end
  end

  # A run of selectors after an emoji draws nothing, which is how "emoji smuggling" hides bytes.
  it "names selectors that do not choose a presentation, even after an emoji" do
    Gori::UnicodeReveal.visible("😀\u{e0100}\u{e0101}").should eq("😀⟨VS17⟩⟨VS18⟩")
    Gori::UnicodeReveal.visible("😀\u{fe01}").should eq("😀⟨VS2⟩")
    Gori::UnicodeReveal.visible("❤\u{fe0f}\u{fe0f}").should eq("❤\u{fe0f}⟨VS16⟩")
    Gori::UnicodeReveal.visible("a\u{fe0f}").should eq("a⟨VS16⟩")
    Gori::UnicodeReveal.visible("葛\u{e0100}").should eq("葛⟨VS17⟩")
    # A geometric shape beside the emoji ones is not an emoji base.
    Gori::UnicodeReveal.visible("▲\u{fe0f}").should eq("▲⟨VS16⟩")
  end

  # Pinned verdicts on clusters whose controls depend on the whole grapheme: a doubled or stray
  # ZWJ, a keycap with its parts out of order, a SpacingMark between a base and its VS16, a tag
  # run, and selectors past the one that chooses presentation.
  it "classifies tricky clusters exactly as before" do
    {
      "a\u{200d}\u{200d}b"                        => "a⟨ZWJ⟩⟨ZWJ⟩b",
      "\u{fe0f}\u{20e3}1"                         => "⟨VS16⟩⟨U+20E3⟩1",
      "#\u{20e3}\u{fe0f}"                         => "#\u{20e3}⟨VS16⟩",
      "\u{0915}\u{0903}\u{fe0f}\u{0903}\u{fe0f}"  => "\u{0915}\u{0903}⟨VS16⟩\u{0903}⟨VS16⟩",
      "\u{1f600}\u{fe0f}\u{fe0e}\u{e0100}"        => "\u{1f600}\u{fe0f}⟨VS15⟩⟨VS17⟩",
      "x\u{301}\u{034f}\u{200b}\u{202e}y"         => "x\u{301}⟨CGJ⟩⟨ZWSP⟩⟨RLO⟩y",
      "\u{1f3f4}\u{e0067}\u{e0062}\u{e007f}"      => "\u{1f3f4}⟨TAG g⟩⟨TAG b⟩⟨CANCEL TAG⟩",
      "*\u{fe0f}\u{20e3}\u{200d}\u{1f468}"        => "*\u{fe0f}\u{20e3}⟨ZWJ⟩\u{1f468}",
      "\u{25b6}\u{fe0f}\u{fe0f}\r\n\t\u{1b}[0m"   => "\u{25b6}\u{fe0f}⟨VS16⟩⟨CR⟩⟨LF⟩⟨TAB⟩⟨ESC⟩[0m",
      "1\u{fe0f}\u{20e3}"                         => nil,
      "\u{2764}\u{fe0f}\u{200d}\u{1f525}\u{fe0f}" => nil,
    }.each do |input, shown|
      Gori::UnicodeReveal.visible(input).should eq(shown)
    end
  end

  it "draws 64 marks of one glyph and says there are more, still naming what hides behind them" do
    max = Gori::UnicodeReveal::GLYPH_MAX
    Gori::UnicodeReveal.visible("a" + "\u{0301}" * (max - 1)).should be_nil
    shown = "a" + "\u{0301}" * (max - 1) + "⟨…⟩"
    Gori::UnicodeReveal.visible("a" + "\u{0301}" * 5000).should eq(shown)
    Gori::UnicodeReveal.visible("a" + "\u{0301}" * 5000 + "\u{200d}\u{0301}b").should eq("#{shown}⟨ZWJ⟩\u{0301}b")
  end

  # UAX #29 lets one grapheme grow without bound (GB9 `× ZWJ`, GB9 `× Extend`, GB9a
  # `× SpacingMark`, GB11), and each shape below is a single cluster a target can put in one
  # body line. Classifying one used to rescan the whole cluster per ZWJ or VS16 (~78 s for the
  # emoji chain at this length). The bound is loose on purpose; it only catches the quadratic.
  {
    "an emoji ZWJ chain"      => {"\u{1f468}\u{200d}" * 20_000, "\u{1f468}\u{200d}" * 32 + "⟨…⟩"},
    "a run of ZWJ after text" => {"a" + "\u{200d}" * 20_000, "a" + "⟨ZWJ⟩" * 20_000},
    "SpacingMark+VS16 pairs"  => {"\u{0915}" + "\u{0903}\u{fe0f}" * 20_000, "\u{0915}" + "\u{0903}⟨VS16⟩" * 20_000},
  }.each do |shape, (input, shown)|
    it "classifies #{shape} in one cluster in linear time, revealing every invisible in it" do
      started = Time.instant
      Gori::UnicodeReveal.visible(input).should eq(shown)
      (Time.instant - started).total_seconds.should be < 2.0
    end
  end
end

describe Gori::UnicodeReveal do
  it "uses the same label for every ASCII control embedded in a run and on its own" do
    (0..127).each do |n|
      label = Gori::UnicodeReveal.label(n)
      text = "before#{n.chr}after"
      Gori::UnicodeReveal.visible(text).should eq(label ? "before⟨#{label}⟩after" : nil)
    end
    Gori::UnicodeReveal.visible("x\r\ny").should eq("x⟨CR⟩⟨LF⟩y")
  end

  it "measures a character with the same fallback as a standalone label" do
    ['A', '한', '👩', '\u0301', '\u200b', '\u034f', '\u007f', '\u0085', '\u3000', '\u{e0061}'].each do |ch|
      name, width = Gori::UnicodeReveal.label_and_width(ch)
      name.should eq(Gori::UnicodeReveal.label(ch.ord))
      width.should eq(Termisu::UnicodeWidth.codepoint_width(ch.ord))
    end
  end

  it "distinguishes attached marks from named formatters and standalone marks" do
    Gori::UnicodeReveal.visible("o\u0308").should be_nil
    Gori::UnicodeReveal.visible("\u0308").should eq("⟨U+0308⟩")
    Gori::UnicodeReveal.visible("o\u0308\u034f").should eq("o\u0308⟨CGJ⟩")
    Gori::UnicodeReveal.visible("o\u0308\ufe0f").should eq("o\u0308⟨VS16⟩")
    Gori::UnicodeReveal.visible("👩🏽‍💻").should be_nil
  end

  it "returns the source width separately from any replacement for a segmented glyph" do
    ["e\u0301", "🇰🇷", "👩‍💻", "1️⃣", "o\u034f", "e" + "\u0301" * 64, "\r\n"].each do |g|
      visible, width = Gori::UnicodeReveal.measure_glyph(g, g.size)
      visible.should eq(Gori::UnicodeReveal.visible(g))
      width.should eq(Termisu::UnicodeWidth.grapheme_width(g))
    end
  end

  it "names each variation selector consistently across both Unicode ranges" do
    256.times do |i|
      cp = i < 16 ? 0xfe00 + i : 0xe0100 + i - 16
      Gori::UnicodeReveal.label(cp).should eq("VS#{i + 1}")
      Gori::UnicodeReveal.visible(cp.chr.to_s).should eq("⟨VS#{i + 1}⟩")
    end
  end

  it "keeps a selector on an emoji but not after its modifier or another selector" do
    Gori::UnicodeReveal.visible("☀️☕︎❤️🇰🇷").should be_nil
    Gori::UnicodeReveal.visible("👍🏽\ufe0f").should eq("👍🏽⟨VS16⟩")
    Gori::UnicodeReveal.visible("❤\ufe0e\ufe0f").should eq("❤\ufe0e⟨VS16⟩")
  end

  it "requires the entire keycap and both emoji bases for contextual controls" do
    Gori::UnicodeReveal.visible("1️⃣*️⃣#️⃣").should be_nil
    Gori::UnicodeReveal.visible("1\ufe0f").should eq("1⟨VS16⟩")
    Gori::UnicodeReveal.visible("a\u200d").should eq("a⟨ZWJ⟩")
    Gori::UnicodeReveal.visible("👩‍🎓").should be_nil
  end

  it "keeps standalone supplementary zero-width marks distinct from attached marks" do
    Gori::UnicodeReveal.visible("🏽").should eq("⟨U+1F3FD⟩")
    Gori::UnicodeReveal.visible("👍🏽").should be_nil
    Gori::UnicodeReveal.visible("a\u{e0062}").should eq("a⟨TAG b⟩")
    Gori::UnicodeReveal.visible("한\u{e0100}").should eq("한⟨VS17⟩")
  end

  it "agrees on widths and labels when marks cross the display limit" do
    [62, 63, 64, 96, 4096].each do |count|
      glyph = "a" + "\u0301" * count + "\u034f"
      text, width = Gori::UnicodeReveal.measure_glyph(glyph, glyph.size)
      text.should eq("a" + "\u0301" * {count, 63}.min + (count > 63 ? "⟨…⟩" : "") + "⟨CGJ⟩")
      width.should eq(Termisu::UnicodeWidth.grapheme_width(glyph))
      text.should eq(Gori::UnicodeReveal.visible(glyph))
    end
  end

  it "leaves long multilingual captions unchanged when all characters are visible" do
    title = "오늘의 음악  東京の春  Cafe\u0301  🇰🇷  ☀️  👨‍🎓  " * 64
    Gori::UnicodeReveal.visible(title).should be_nil
  end

  it "writes single labels beside ordinary letters without merging adjacent marks" do
    input = "\u200b봄 café A\u0301\u034f\t北\u3000"
    Gori::UnicodeReveal.visible(input).should eq("⟨ZWSP⟩봄 café A\u0301⟨CGJ⟩⟨TAB⟩北⟨IDEOGRAPHIC SPACE⟩")
  end

  it "copies the entire caption up to a late badge and classifies the suffix" do
    prefix = "🌈  봄  東京  café  🇰🇷  " * 90
    text = prefix + "\u200b" + "♫\r\n👩‍🎓"
    Gori::UnicodeReveal.visible(text).should eq(prefix + "⟨ZWSP⟩♫⟨CR⟩⟨LF⟩👩‍🎓")
  end

  it "rebuilds malformed prefixes and suffixes with the original grapheme decoder" do
    ["\xff한\u200b", "e\x80\u200f", "\u0600\xff\u200b", "\u200b\xf0音", "👩\x80\u200b\xff"].each do |text|
      expected = String.build do |io|
        text.each_grapheme { |glyph| Gori::UnicodeReveal.append_glyph(io, glyph.to_s) }
      end
      Gori::UnicodeReveal.visible(text).should eq(expected)
    end
  end
end
