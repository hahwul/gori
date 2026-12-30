require "./support/unit"
require "../src/gori/fuzzy"

describe Gori::Fuzzy do
  it "preserves the first folded letter position across a multilingual boundary" do
    ["X한글", "abcX한글", "한글x", "İX", "KK", "Iİ", "한İa", "\xffX", "X\xff", "한İİZKk", "İKİI", "X\0İ", "K\x80K"].each do |name|
      ["i", "k", "a", "x", "z"].each do |key|
        Gori::Fuzzy.score_folded(key, name).should eq(Gori::Fuzzy.score(key, name.downcase))
      end
    end
  end

  it "covers every non-ASCII source of an ASCII lowercase letter" do
    (128..0x10ffff).each do |scalar|
      next if 0xd800 <= scalar <= 0xdfff
      width = 0
      scalar.chr.downcase do |char|
        width += 1
        next unless 'a' <= char <= 'z'
        Gori::AsciiBytes.unicode_lowercase_source(char.ord.to_u8).should eq(scalar.chr.to_s)
      end
      scalar.chr.should eq('İ') if width != 1
    end
  end

  it "counts Unicode expansions in the folded name without changing the query position" do
    ["İstanbul", "Kelvin", "한글İ", "Σς", "X\xffZ", "\x90", "A\0B", "İ" * 40].each do |name|
      ["i", "\u0307", "i\u0307s", "k", "한i", "σς", "�", "�z", "\0b", "z"].each do |query|
        Gori::Fuzzy.score_folded(query, name).should eq(Gori::Fuzzy.score(query, name.downcase))
      end
    end
    Gori::Fuzzy.score_folded("i\u0307" * 20_000, "İ" * 20_000).should eq(Int32::MAX)
  end

  it "scores folded names like a full downcase across byte boundaries and Unicode expansions" do
    names = ["", "Aa-a", "bBaAa", "1234567Aa", "12345678Aa", "----ABc-D", "한글Z", "İpek", "A\0B", "x\xffZ"]
    ["", "a", "b", "aa", "abc", "z", "i\u0307p", "한z", "\0b", "�z", "a" * 16].each do |query|
      names.each do |name|
        Gori::Fuzzy.score_folded(query, name).should eq(Gori::Fuzzy.score(query, name.downcase))
      end
    end
    Gori::Fuzzy.score_folded("a" * 40_000, "A" * 40_000).should eq(Int32::MAX)
  end

  it "scores an empty query as a neutral match" do
    Gori::Fuzzy.score("", "anything").should eq(0)
  end

  it "matches an in-order subsequence and rejects a non-subsequence" do
    Gori::Fuzzy.score("abc", "a_b_c").should_not be_nil
    Gori::Fuzzy.score("abc", "acb").should be_nil # 'b' before 'c' breaks the order
    Gori::Fuzzy.score("xyz", "abc").should be_nil
  end

  it "ranks a contiguous match above a scattered one" do
    contiguous = Gori::Fuzzy.score("abc", "abc").not_nil!
    scattered = Gori::Fuzzy.score("abc", "a.b.c").not_nil!
    contiguous.should be > scattered
  end

  it "scores characters rather than byte offsets in multilingual text" do
    Gori::Fuzzy.score("한글", "x한글").should eq(30)
    Gori::Fuzzy.score("한글", "x한x글").should eq(24)
    Gori::Fuzzy.score("한글", "글한").should be_nil
  end

  it "finds a match after a long multibyte prefix" do
    text = "한" * 4096 + "글"
    Gori::Fuzzy.score("글", text).should eq(15 - 4097)
    Gori::Fuzzy.score("z", text).should be_nil
  end

  it "distinguishes an embedded NUL from the end of the query" do
    Gori::Fuzzy.score("a\0", "a").should be_nil
    Gori::Fuzzy.score("a\0", "a\0").should eq(32)
    Gori::Fuzzy.score("\0b", "a\0b").should eq(30)
  end

  it "scores malformed input as replacement characters without losing the suffix" do
    Gori::Fuzzy.score("\xff글", "x�글").should eq(30)
    Gori::Fuzzy.score("�글", "x\xff글").should eq(30)
    Gori::Fuzzy.score("\xff글", "x�").should be_nil
  end

  it "does not overflow Int32 on a very long contiguous match (regression)" do
    # ~70k contiguous matches: the per-char `run * 5` bonus summed over the run
    # length exceeds Int32::MAX, which used to raise OverflowError mid-scan.
    s = "a" * 70_000
    score = Gori::Fuzzy.score(s, s)
    score.should_not be_nil
    score.not_nil!.should eq(Int32::MAX) # clamped, not crashed
  end
end

describe Gori::Fuzzy do
  it "keeps character-based scores after Unicode prefixes and malformed filenames" do
    Gori::Fuzzy.score("x", "xyz").should eq(14)
    Gori::Fuzzy.score("xy", "한🙂xy").should eq(28)
    Gori::Fuzzy.score("y", "\xff한y").should eq(12)
    Gori::Fuzzy.score("\0z", "한\0z").should eq(30)
    Gori::Fuzzy.score("\0", "글\0").should eq(13)
    Gori::Fuzzy.score("x", "한🙂").should be_nil
  end
end

describe "Folded project suffixes" do
  it "keeps suffix scores for Unicode sources, mixed case and malformed names" do
    ["AK", "한글 Aİ", "aBcD", "x\xffZ", "漢字\0K", "a\u0307", "AB 끝", "Z"].each do |value|
      ["ak", "ai", "ai\u0307", "az", "xz", "ac", "ab", "a끝", "漢k", "zQ"].each do |q|
        Gori::Fuzzy.score_folded(q, value).should eq(Gori::Fuzzy.score(q, value.downcase))
      end
    end
  end
end
