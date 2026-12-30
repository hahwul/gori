require "./spec_helper"

describe "Gori::Utf8.trim_incomplete_end" do
  it "trims only incomplete trailing codepoints" do
    ["é", "한", "🙂"].each do |character|
      complete = ("abc" + character).to_slice
      Gori::Utf8.trim_incomplete_end(complete).should eq(complete)
      (4...complete.size).each do |cut|
        Gori::Utf8.trim_incomplete_end(complete[0, cut]).should eq("abc".to_slice)
      end
    end
  end

  it "leaves malformed trailing bytes available for binary detection" do
    [Bytes[0x61, 0x80], Bytes[0x61, 0xFF], Bytes[0xE0, 0x80]].each do |bytes|
      Gori::Utf8.trim_incomplete_end(bytes).should eq(bytes)
    end
  end
end

# `Utf8.tolerant` recompiles a rule regex with PCRE2_MATCH_INVALID_UTF so a body-sized subject
# is not re-validated on every match. On valid UTF-8 it must match exactly like the literal it
# wraps; the rule tables that run over bodies must actually carry it, or the win silently goes.
private def tolerant_available? : Bool
  Gori::Utf8::TOLERANT_OPTION != Regex::CompileOptions::None
end

describe "Gori::Utf8.tolerant" do
  it "keeps the source and the literal's own options" do
    rx = Gori::Utf8.tolerant(/^at foo$/im)
    rx.source.should eq("^at foo$")
    rx.options.includes?(Regex::CompileOptions::IGNORE_CASE).should be_true
    rx.options.includes?(Regex::CompileOptions::MULTILINE).should be_true
    rx.options.includes?(Regex::CompileOptions::MATCH_INVALID_UTF).should eq(tolerant_available?)
  end

  it "matches valid UTF-8 exactly like the plain literal" do
    subject = "머리말 caf\u{00e9}\nError: x at Foo.bar(Foo.java:12)\n끝 AKIA0123456789ABCDEF 한"
    [/\bat [\w.$]+\([\w]+\.java:\d+\)/, /^Error:/m, /CAFÉ/i, /\bAKIA[0-9A-Z]{16}\b/, /[가-힣]+/, /(?<=\s)\S+$/].each do |plain|
      tolerant = Gori::Utf8.tolerant(plain)
      tolerant.matches?(subject).should eq(plain.matches?(subject))
      subject.scan(tolerant).map { |m| {m.byte_begin(0), m[0]} }.should eq(subject.scan(plain).map { |m| {m.byte_begin(0), m[0]} })
    end
  end

  it "does not raise on an invalid subject, where the plain literal does" do
    bad = String.new(Bytes[0x41, 0x4b, 0x49, 0x41, 0xff, 0x20] + "AKIA0123456789ABCDEF".to_slice)
    plain = /\bAKIA[0-9A-Z]{16}\b/
    expect_raises(ArgumentError) { plain.matches?(bad) }
    if tolerant_available?
      Gori::Utf8.tolerant(plain).match(bad).try(&.[0]).should eq("AKIA0123456789ABCDEF")
    end
  end

  it "passes nil through for an optional prefilter slot" do
    Gori::Utf8.tolerant(nil).should be_nil
  end

  it "is applied to the body-scanning rule tables" do
    next unless tolerant_available?
    flag = Regex::CompileOptions::MATCH_INVALID_UTF
    Gori::Probe::Passive::BodyLeaks.error_signatures.each { |(rx, _)| rx.options.includes?(flag).should be_true }
    Gori::Probe::Passive::Secrets.patterns.each { |(rx, _)| rx.options.includes?(flag).should be_true }
    Gori::Probe::Passive::Secrets.jwt[0].options.includes?(flag).should be_true
    Gori::Probe::Passive::JsScan.sinks.each { |(rx, _)| rx.options.includes?(flag).should be_true }
    Gori::Probe::Passive::Tech.framework_markers.each { |(markers, _, _, _)| markers.each(&.options.includes?(flag).should(be_true)) }
  end
end

# `Utf8.valid?` skips ASCII a block at a time and hands the rest to `Unicode.valid?` in pieces, so
# the piece boundaries are where it could disagree.
describe "Gori::Utf8.valid?" do
  it "answers as Unicode.valid? wherever a sequence falls against a block" do
    sequences = [Bytes[0xC3, 0xA9], Bytes[0xE2, 0x82, 0xAC], Bytes[0xF0, 0x9F, 0x98, 0x80],
                 Bytes[0xE2, 0x82], Bytes[0xF0, 0x9F, 0x98], Bytes[0xC3], Bytes[0x80], Bytes[0x80, 0x80, 0x80, 0x80],
                 Bytes[0xC0, 0x80], Bytes[0xED, 0xA0, 0x80], Bytes[0xF4, 0x90, 0x80, 0x80], Bytes[0xFF]]
    sequences.each do |seq|
      (0..70).each do |before|
        {0, 1, 63, 64, 65, 130}.each do |after|
          bytes = Bytes.new(before + seq.size + after, 0x61_u8)
          seq.copy_to(bytes[before, seq.size])
          Gori::Utf8.valid?(bytes).should eq(Unicode.valid?(bytes)), "#{seq.hexstring} after #{before}, before #{after}"
        end
      end
    end
    Gori::Utf8.valid?(Bytes.empty).should be_true
  end
end

# `Utf8.scrub` replaces `String#scrub` on every path that repairs a body before PCRE2 sees it,
# so it must produce the SAME bytes — a regex matches the repaired projection, and a different
# projection is a different answer. Checked against the stdlib on inputs built to hit every
# decode edge: truncated sequences at the end, overlongs, surrogates, > U+10FFFF, bare
# continuation bytes, NUL.
describe "Gori::Utf8.scrub" do
  edge = [0x41, 0x00, 0x7F, 0x80, 0xBF, 0xC0, 0xC1, 0xC2, 0xC3, 0xA9, 0xDF, 0xE0, 0xA0, 0x9F,
          0xE2, 0x82, 0xAC, 0xED, 0x9F, 0xEF, 0xF0, 0x90, 0x8F, 0x9F, 0x98, 0xF4, 0x8F, 0xF5, 0xFF].map(&.to_u8)

  it "is byte-identical to String#scrub on random input" do
    rng = Random.new(20260927)
    50_000.times do
      len = rng.rand(24)
      bytes = Bytes.new(len) { rng.rand(3) == 0 ? rng.rand(256).to_u8 : edge.sample(rng) }
      got = Gori::Utf8.scrub(bytes)
      want = String.new(bytes).scrub
      got.to_slice.should eq(want.to_slice), "#{bytes}"
      got.valid_encoding?.should be_true
      got.size.should eq(want.size)
    end
  end

  it "agrees on a large binary body and keeps valid text untouched" do
    big = Bytes.new(300_000) { |i| (i.to_i64 * 7919 % 251).to_u8 }
    Gori::Utf8.scrub(big).should eq(String.new(big).scrub)
    text = "caf\u{00e9} \u{1F600} 한글 plain".to_slice
    Gori::Utf8.scrub(text).to_slice.should eq(text)
    Gori::Utf8.text(text).to_slice.should eq(text)
    Gori::Utf8.text(Bytes.empty).should eq("")
  end

  it "gives text and subject the same repaired projection" do
    bytes = Bytes[0x61, 0xFF, 0xE2, 0x82, 0x62, 0xF0, 0x9F, 0x98]
    Gori::Utf8.text(bytes).should eq(String.new(bytes).scrub)
    Gori::Utf8.subject(String.new(bytes)).should eq(String.new(bytes).scrub)
  end
end

describe "Gori::Utf8.text" do
  it "caches the character count a fresh decode reports" do
    ["", "plain ascii", "café", "한국어 텍스트", "mixed 🙂 and é and 가"].each do |sample|
      text = Gori::Utf8.text(sample.to_slice)
      text.should eq(sample)
      text.size.should eq(String.new(sample.to_slice).size)
      text.index("é").should eq(sample.index("é"))
    end
  end
end

describe "Gori::Utf8.join" do
  # `String#+` caches the sum of the operands' sizes, which overcounts when a trailing lead
  # byte fuses with a leading continuation byte. `join` must report the size a fresh String
  # over the same bytes reports, and keep those bytes exactly.
  it "reports the true size across a fusing seam, byte for byte" do
    a = String.new("é\xC3".to_slice)
    b = String.new("\x82bc".to_slice)
    a.size.should eq(2)
    b.size.should eq(3)
    joined = Gori::Utf8.join(a, b)
    joined.to_slice.should eq(a.to_slice + b.to_slice)
    joined.size.should eq(String.new(joined.to_slice).size)
    joined[joined.size - 1].should eq('c')
  end

  it "agrees with a fresh decode on random byte runs" do
    r = Random.new(1897)
    alphabet = [0x61_u8, 0x80_u8, 0x82_u8, 0xA9_u8, 0xBF_u8, 0xC3_u8, 0xC2_u8, 0xE2_u8,
                0xE0_u8, 0xED_u8, 0xF0_u8, 0xF4_u8, 0xF5_u8, 0xC0_u8, 0x9F_u8]
    2000.times do
      a = String.new(Bytes.new(r.rand(0..5)) { alphabet.sample(r) })
      b = String.new(Bytes.new(r.rand(0..5)) { alphabet.sample(r) })
      a.size
      b.size # cache both counts, as an editor's lines have them
      joined = Gori::Utf8.join(a, b)
      fresh = String.new(a.to_slice + b.to_slice)
      joined.to_slice.should eq(fresh.to_slice)
      joined.size.should eq(fresh.size)
      Gori::Utf8.join(a, "", b).size.should eq(fresh.size)
    end
  end
end

describe "Gori::Utf8.char_index_after" do
  it "counts characters up to a boundary and rounds a straddled one up" do
    s = String.new("é\xC3\x82bc".to_slice) # é, Â, b, c
    Gori::Utf8.char_index_after(s, 0).should eq(0)
    Gori::Utf8.char_index_after(s, 2).should eq(1)
    Gori::Utf8.char_index_after(s, 3).should eq(2) # inside Â → after it
    Gori::Utf8.char_index_after(s, s.bytesize).should eq(4)
    Gori::Utf8.char_index_after("abc", 9).should eq(3)
  end
end

describe Gori::Utf8 do
  it "repairs malformed bytes beside complete and split ASCII blocks like String#scrub" do
    (0..130).each do |offset|
      ["\xff", "한", "\xe2\x82", "😀\x80", "\0"].each do |middle|
        text = "x" * offset + middle + "a" * 129 + "\xed\xa0\x80"
        Gori::Utf8.scrub(text.to_slice).should eq(text.scrub)
      end
    end
  end
end

describe Gori::Utf8 do
  it "repairs consecutive invalid bytes at the start, middle and end" do
    [1, 2, 63, 64, 65, 4096].each do |n|
      bad = "\xff\x80" * n
      text = bad + "한\0a" + bad + "😀" + bad
      Gori::Utf8.scrub(text.to_slice).should eq(text.scrub)
    end
  end
end

describe Gori::Utf8 do
  it "accepts a four-byte character across a block cut and rejects a fourth continuation" do
    (59..69).each do |i|
      prefix = "x" * i + "😀"
      ["", "\x80", "\x80" * 262144].each do |tail|
        text = prefix + tail
        Gori::Utf8.valid?(text.to_slice).should eq(text.valid_encoding?)
      end
    end
  end
end

describe Gori::Utf8 do
  it "finds high bits in every lane of an unaligned ASCII block" do
    (0...8).each do |shift|
      buf = Bytes.new(shift + 129, 0x41_u8)
      bytes = buf[shift..]
      Gori::Utf8.valid?(bytes).should be_true
      bytes.size.times do |i|
        bytes[i] = 0xff_u8
        Gori::Utf8.valid?(bytes).should be_false
        bytes[i] = 0x41_u8
      end
    end
  end
end
