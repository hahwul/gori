require "../support/unit"
require "../../src/gori/export/escape"

# `Gori::Export::Escape` — the one byte→literal escaper the code serializers share, plus the
# URL rule every one of them now runs a captured URL through.

describe Gori::Export::Escape do
  describe ".percent_encode_non_ascii" do
    it "returns an all-ASCII URL unchanged" do
      url = "https://h.test/a/b?q=1&r=%20#frag"
      Gori::Export::Escape.percent_encode_non_ascii(url).should be(url)
    end

    it "percent-encodes non-ASCII bytes in the path, the query and the fragment" do
      Gori::Export::Escape.percent_encode_non_ascii("https://h.test/안?q=안#안")
        .should eq("https://h.test/%EC%95%88?q=%EC%95%88#%EC%95%88")
    end

    # A host is not text a client re-encodes, it is IDNA-encoded — and the parsers that get a raw
    # one right refuse the encoded form. Measured on the demo project's `https://쇼핑몰.한국/…`:
    # `urllib3.util.parse_url` answers `xn--352bl7khqr.xn--3e0b707e` for the raw URL and the
    # literal `%ec%87%bc…` for the encoded one, which is a name no resolver answers.
    it "leaves a non-ASCII authority alone and starts at the path" do
      Gori::Export::Escape.percent_encode_non_ascii("https://쇼핑몰.한국/api/주문/9")
        .should eq("https://쇼핑몰.한국/api/%EC%A3%BC%EB%AC%B8/9")
    end

    it "leaves an authority-only URL alone, with or without a port" do
      Gori::Export::Escape.percent_encode_non_ascii("https://쇼핑몰.한국")
        .should eq("https://쇼핑몰.한국")
      Gori::Export::Escape.percent_encode_non_ascii("https://쇼핑몰.한국:8443")
        .should eq("https://쇼핑몰.한국:8443")
    end

    it "starts at a query or fragment that follows the authority with no path" do
      Gori::Export::Escape.percent_encode_non_ascii("https://쇼핑몰.한국?q=안")
        .should eq("https://쇼핑몰.한국?q=%EC%95%88")
    end

    # Byte-wise: a captured URL that is not valid UTF-8 says exactly which bytes to request
    # rather than being scrubbed into U+FFFD (P7).
    it "encodes a byte sequence that is not valid UTF-8" do
      io = IO::Memory.new
      io << "https://h.test/"
      io.write(Bytes[0x80_u8, 0xff_u8])
      Gori::Export::Escape.percent_encode_non_ascii(String.new(io.to_slice))
        .should eq("https://h.test/%80%FF")
    end

    it "encodes from byte 0 when there is no scheme://authority to skip" do
      Gori::Export::Escape.percent_encode_non_ascii("/안").should eq("/%EC%95%88")
    end

    # A raw C0 control or DEL in the target is a byte no client carries literally: curl rejects
    # the URL (`(3) URL rejected`, exit 3, nothing sent) and Go's net/url panics. The
    # Repeater/Fuzzer store exactly such bytes with auto-encode off, so the export has to spell
    # them or the "runnable" script does not run.
    it "percent-encodes C0 control bytes and DEL in the target, two hex digits each" do
      io = IO::Memory.new
      io << "https://h.test/a"
      io.write_byte(0x7f_u8) # DEL
      io << "b"
      io.write_byte(0x01_u8) # SOH — one hex digit, must pad to %01, not %1
      io << "?q="
      io.write_byte(0x09_u8) # TAB
      Gori::Export::Escape.percent_encode_non_ascii(String.new(io.to_slice))
        .should eq("https://h.test/a%7Fb%01?q=%09")
    end

    # The authority is the part left raw (a client IDNA-encodes it), so a control byte there is
    # NOT touched here — the neighbouring serializers refuse the whole command instead.
    it "leaves a control byte in the authority raw for the caller to refuse" do
      io = IO::Memory.new
      io << "https://h"
      io.write_byte(0x01_u8)
      io << ".test/p"
      url = String.new(io.to_slice)
      Gori::Export::Escape.percent_encode_non_ascii(url).should be(url)
    end
  end

  # A `fetch` body keeps its text readable, except the characters that act on whatever shows it.
  describe ".double_quoted_char" do
    it "writes text verbatim and C1, bidi and line-separator characters as \\u escapes" do
      out = String.build { |io| "é안\u009b\u0085\u202e\u2066\u2028\n".each_char { |c| Gori::Export::Escape.double_quoted_char(io, c) } }
      out.should eq("é안\\u009b\\u0085\\u202e\\u2066\\u2028\\n")
    end
  end

  # A comment is not a literal: nothing unescapes it, so it only has to be unable to END. A
  # bare CR ended Python's `# note:` line and the rest of a captured header name ran as code.
  describe ".comment" do
    it "returns printable ASCII unchanged" do
      s = "X-Dup"
      Gori::Export::Escape.comment(s).should be(s)
    end

    it "escapes every control byte and non-ASCII byte so no line terminator survives" do
      Gori::Export::Escape.comment("X\r__import__('os')#\n\e]0;p\a\u2028\xff")
        .should eq("X\\r__import__('os')#\\n\\x1b]0;p\\x07\\xe2\\x80\\xa8\\xff")
    end
  end
end
