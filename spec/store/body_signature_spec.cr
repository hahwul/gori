require "../support/unit"
require "compress/gzip"
require "digest/crc32"
require "../../src/gori/error"
require "../../src/gori/store/body_signature"
require "../../src/gori/ql"

private alias Signature = Gori::Store::BodySignature

private def signature(body : String | Bytes, head = "HTTP/1.1 200 OK\r\n\r\n", type : String? = "text/plain") : Bytes
  Signature.build([{head.to_slice, body.to_slice, type}] of Signature::Side)
end

private def finds?(body : String | Bytes, needle : String, *, binary = false) : Bool
  Signature.maybe?(signature(body), Signature.lookup([needle], binary).not_nil!)
end

describe Gori::Store::BodySignature do
  it "finds what a body holds, whatever its case, and rules out what it does not" do
    finds?("Hello, World", "o, w").should be_true
    finds?("Hello, World", "WORLD").should be_true
    finds?("Hello, World", "worlds").should be_false
    finds?("관리자 로그인", "로그인").should be_true
    finds?("관리자 로그인", "로그아웃").should be_false
  end

  it "has nothing to look up for a needle under three characters" do
    Signature.lookup(["ab"], false).should be_nil
    Signature.lookup([] of String, false).should be_nil
    Signature.lookup(["로그인"], false).should_not be_nil
  end

  it "finds the characters JSON and a form escape" do
    finds?(%q({"n":"\ub85c\uadf8\uc778"}), "로그인").should be_true
    finds?("n=%EB%A1%9C%EA%B7%B8%EC%9D%B8", "로그인").should be_true
    finds?(%q({"u":"https:\/\/a.test\/x"}), "a.test/x").should be_true
    finds?(%q({"n":"caf\u00c9 x"}), "café x").should be_true
    finds?(%q({"n":"\ud83d\ude00ok"}), "😀ok").should be_true
  end

  it "spells an empty answer as no bytes and an unknown one as always" do
    signature("").should eq(Bytes.empty)
    signature("ab").should eq(Bytes.empty)
    signature("x" * 10, "HTTP/1.1 200 OK\r\nContent-Encoding: compress\r\n\r\n").should eq(Bytes[Signature::ALWAYS])
    finds?("y" * (Signature::SCAN_MAX + 1), "absent").should be_true
  end

  # The inner stream is longer than SCAN_MAX and decodes to a line, so what a query reads whole, a
  # build that stops there sees the start of.
  it "never answers for a body whose decoding it cut short" do
    text = "x hiddenneedle y".to_slice
    inner = IO::Memory.new
    inner.write(Bytes[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff])
    (Signature::SCAN_MAX // 5 + 1).times { inner.write(Bytes[0, 0, 0, 0xff, 0xff]) } # empty stored blocks
    inner.write(Bytes[1, text.size, 0, 0xff - text.size, 0xff])
    inner.write(text)
    inner.write_bytes(Digest::CRC32.checksum(text), IO::ByteFormat::LittleEndian)
    inner.write_bytes(text.size, IO::ByteFormat::LittleEndian)
    outer = IO::Memory.new
    Compress::Gzip::Writer.open(outer, &.write(inner.to_slice))
    head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip, gzip\r\n\r\n"
    pattern = "hiddenneedle"
    Gori::Store::BodyMatchFn.match?(Gori::SafeRegexp.slot(pattern.to_unsafe, pattern.bytesize), head.to_slice,
      outer.to_slice, nil, 1_i64).should be_true
    signature(outer.to_slice, head).should eq(Bytes[Signature::ALWAYS])
  end

  it "answers yes for a signature larger than any it makes" do
    lookup = Signature.lookup(["needle"], false).not_nil!
    Signature.maybe?(Bytes.new(Signature::GRAMS_MAX + 2), lookup).should be_true
  end

  it "answers for a binary side only when the query reads binary bodies" do
    lookup = ->(binary : Bool) { Signature.lookup(["needle"], binary).not_nil! }
    sig = signature("\0\0\0needle", type: "image/png")
    Signature.maybe?(sig, lookup.call(false)).should be_false
    Signature.maybe?(sig, lookup.call(true)).should be_true
  end

  it "leaves the shared bitmap clean between two bodies" do
    signature("first body text")
    finds?("second", "first").should be_false
  end

  # The filter may never say no to a body the query would match, and the query matches with PCRE2.
  it "folds two characters alike whenever (?i) does" do
    cased = (0x80..0x1FFFF).compact_map do |ord|
      next if 0xD800 <= ord <= 0xDFFF
      char = ord.unsafe_chr
      char if char.downcase != char || char.upcase != char || ord.in?(0xDF, 0x1E9E, 0x3D1, 0x3F4, 0x390, 0x3B0) ||
              0x1F00 <= ord <= 0x1FFF || 0xFB00 <= ord <= 0xFB17
    end
    cased.size.should be > 2000
    fold = ->(char : Char) { Signature::Fold.char(char.ord.to_u32) }
    alphabet = ('a'..'z').to_a + cased
    text = alphabet.join
    alphabet.each do |char|
      mine = fold.call(char)
      text.scan(Regex.new("(?i)#{Regex.escape(char.to_s)}")) do |match|
        theirs = fold.call(match[0][0])
        next if mine.nil? || theirs.nil? || mine == theirs
        fail "#{char} (U+#{char.ord.to_s(16)}) and #{match[0]} (U+#{match[0][0].ord.to_s(16)}) match but fold apart"
      end
    end
  end

  it "never rules out a body the query matches" do
    rng = Random.new(20261225)
    pieces = ["a", "B", "secret", "/", "\\/", "\\u00e9", "É", "é", "%C3%A9", "로그인", "\\ub85c", "%EB%A1%9C", "ß", "ſ", "K",
              "\\U00C9", "%c3%a9", "a9", "c3", "É%", "//", "\\\\", "x", "g", "\\", "%", "\"", " ", "😀", "\\ud83d\\ude00", "\\ud83d", "\xEB\xA1", "\xFF", "1", "ΐ", "Σ", "ς", "%4"]
    heads = {"HTTP/1.1 200 OK\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
             "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n"}
    matched = 0
    8000.times do
      text = Array.new(rng.rand(1..14)) { pieces.sample(rng) }.join
      # A needle from the same alphabet, half the time cut out of the body itself.
      needle = Array.new(rng.rand(1..4)) { pieces.sample(rng) }.join.scrub
      if rng.next_bool
        chars = text.scrub.chars
        from = rng.rand(chars.size)
        needle = chars[from, rng.rand(1..8)].join
      end
      next if needle.empty? || needle.each_char.any?(&.control?)
      kind = rng.rand(3)
      body = case kind
             when 1
               cut = rng.rand(0..text.bytesize)
               a, b = text.to_slice[0, cut], text.to_slice[cut..]
               io = IO::Memory.new
               {a, b}.each { |part| (io << part.size.to_s(16) << "\r\n"; io.write(part); io << "\r\n") unless part.empty? }
               io << "0\r\n\r\n"
               io.to_slice
             when 2
               io = IO::Memory.new
               Compress::Gzip::Writer.open(io, &.write(text.to_slice))
               io.to_slice
             else text.to_slice
             end
      head = heads[kind].to_slice
      {true, false}.each do |text_only|
        pattern = text_only ? Gori::QL.body_pattern(needle) : Regex.escape(needle)
        runs = text_only ? [needle] : Gori::SafeRegexp.required(pattern)
        next unless Gori::Store::BodyMatchFn.match?(Gori::SafeRegexp.slot(pattern.to_unsafe, pattern.bytesize), head, body, nil, text_only ? 1_i64 : 0_i64)
        matched += 1
        next unless lookup = Signature.lookup(runs, binary: !text_only)
        next if Signature.maybe?(Signature.build([{head, body, nil}] of Signature::Side), lookup)
        fail "#{needle.inspect} (#{pattern}) matches #{text.inspect} (framing #{kind}) and its signature says no"
      end
    end
    matched.should be > 1000
  end
end
