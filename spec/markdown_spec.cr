require "./support/unit"
require "../src/gori/markdown"

describe Gori::Markdown do
  it "folds C0, DEL and C1 runs while preserving printable and format characters" do
    ["\0\ta\r\n\u0080b\u009f\u007f", " café\u00a0한글\u200d\ue000😀 ", "x\t \tz",
     "a\u00bf\u0085\u009f\tb", String.new(Bytes[0xc2, 0, 0xc2, 0x80, 0xc2])].each do |text|
      expected = text.scrub.gsub(/[[:cntrl:]]+/, " ").strip
      Gori::Markdown.one_line(text).should eq(expected)
    end
    Gori::Markdown.one_line("a\u0080\u009f\nb").should eq("a b")
  end

  it "leaves an ordinary title or URL as captured" do
    ["Reflected XSS in q (POST /api/v1/users)", "IDOR in `id` of /users/{id}", "`<script>` reflected in q",
     "[IDOR] snake_case_name & 5 < 6", "C:\\dir\\x", "Access-Control-Allow-Origin: *", "~/x, a ~ b", "*.a.test, *.b.test",
     "https://h.test/_next/static/a_b-c.js?ids[]=1&copy=2&q=%3Cb%3E#top", "GET http://[::1]:8443/a"].each do |s|
      Gori::Markdown.escape(s).should eq(s)
    end
    url = "https://h.test/_next/static/a_b-c.js?ids[0][]=1&copy=2"
    Gori::Markdown.exact(url).should eq(url)
    Gori::Markdown.exact("h.test:8443").should eq("h.test:8443")
  end

  it "escapes prose a renderer would read as markup" do
    {
      "PHP/5 [click](javascript:alert(1)) ![x](http://e.test/i.png)" => "PHP/5 \\[click\\](javascript:alert(1)) !\\[x\\](http://e.test/i.png)",
      "Server: <img src=http://e.test/i>"                            => "Server: \\<img src=http://e.test/i>",
      "<http://e.test>"                                              => "\\<http://e.test>",
      "</h2><!-- x"                                                  => "\\</h2>\\<!-- x",
      "&lt;b&gt; &#60;"                                              => "\\&lt;b\\&gt; \\&#60;",
      "\\[a](b)"                                                     => "\\\\\\[a\\](b)",
      "__proto__ and */*"                                            => "\\_\\_proto\\_\\_ and \\*/\\*",
      "~~gone~~"                                                     => "\\~\\~gone\\~\\~",
      "a ` b"                                                        => "a \\` b",
    }.each { |raw, escaped| Gori::Markdown.escape(raw).should eq(escaped) }
  end

  # `` \` `` opens nothing and ``` `` ``` closes only on another pair, so what looks like a span
  # there may not be one.
  it "does not take markup for a code span's content when it is outside one" do
    Gori::Markdown.escape("\\`<img src=x>\\`").should eq("\\\\\\`\\<img src=x>\\\\\\`")
    Gori::Markdown.escape("``<img src=x>`").should eq("\\`\\`\\<img src=x>\\`")
    Gori::Markdown.escape("<a href=\"`\">`<img src=x>").should_not contain("\"><img")
  end

  it "puts a value to copy in a code span its backticks cannot close" do
    Gori::Markdown.exact("http://h/?q=<b>[a](b)").should eq("`http://h/?q=<b>[a](b)`")
    Gori::Markdown.exact("http://h/`a``b").should eq("```http://h/`a``b```")
    Gori::Markdown.exact("`a").should eq("`` `a ``")
    Gori::Markdown.exact("http://h/*/a").should eq("`http://h/*/a`")
  end

  it "keeps a value with line breaks, controls or invalid UTF-8 on one line" do
    Gori::Markdown.escape("a\r\n## b\e").should eq("a ## b")
    Gori::Markdown.exact("a\n![x](y)").should eq("`a ![x](y)`")
    Gori::Markdown.escape(String.new(Bytes[0x61, 0xff])).valid_encoding?.should be_true
  end

  it "picks a fence longer than any run inside" do
    Gori::Markdown.fence("no ticks").should eq("```")
    Gori::Markdown.fence("a\n```\nb ```` c").should eq("`````")
  end

  it "fences a block so nothing in it closes the fence" do
    Gori::Markdown.block("a").should eq("```\na\n```\n")
    Gori::Markdown.block("x\n```\n![i](http://evil.test/i.png)\n").should eq("````\nx\n```\n![i](http://evil.test/i.png)\n````\n")
    # A report drops control characters from notes, which would join these three.
    Gori::Markdown.block("``\u0001`\r\n\t![i](x)").should eq("````\n```\n\t![i](x)\n````\n")
  end
end

describe Gori::Markdown do
  it "keeps control folding and code blocks equivalent for invalid bytes, NUL and C1" do
    ["", "𐀀", " a  b ", "abc\x00\t\r\n\xffz", "字\u009b\u202e", "a" * 1024 + "`"].each do |raw|
      Gori::Markdown.one_line(raw).should eq(raw.scrub.gsub(/[[:cntrl:]]+/, " ").strip)
      Gori::Markdown.scrub_controls(raw).should eq(raw.scrub.delete { |c| c.control? && c != '\n' && c != '\t' })
    end
  end
end

describe Gori::Markdown do
  it "sizes a fence for the longest run including one at the end of malformed input" do
    tick = "\x60"
    text = tick * 2 + "한글\xff" + "body " * 10_000 + tick * 5
    Gori::Markdown.fence(text, 1).should eq(tick * 6)
    Gori::Markdown.fence(text, 9).should eq(tick * 9)
    Gori::Markdown.fence("", 0).should eq(tick)
    Gori::Markdown.fence("p" + tick * 270 + "x" + tick * 240).should eq(tick * 271)
  end
end

describe "Markdown control scanning" do
  it "keeps tabs and LF and repairs an invalid byte after a long ASCII prefix" do
    prefix = "abc\t\n" * 300
    Gori::Markdown.scrub_controls(prefix).same?(prefix).should be_true
    (0..255).each do |byte|
      input = prefix + String.new(Bytes[byte.to_u8]) + "A한\r\n\u0085\eB"
      expected = input.scrub.each_char.reject { |c| c.control? && c != '\n' && c != '\t' }.join
      Gori::Markdown.scrub_controls(input).should eq(expected)
    end
  end
end

describe Gori::Markdown do
  it "resumes printable spans after Hangul, controls and malformed bytes" do
    span = "a" * 8192
    broken = String.new(Bytes[0xff, 0x80])
    text = "\0\r한" + span + "\u200e\uE000\e字" + broken + "\r\n\t" + span + "\0"
    Gori::Markdown.scrub_controls(text).should eq("한" + span + "字��\n\t" + span)
    Gori::Markdown.scrub_controls("\r\0\e" * 4096).should eq("")
    Gori::Markdown.scrub_controls("\0\r\ehello").should eq("hello")
  end

  it "keeps assigned syllables and ideographs up to both block edges" do
    text = String.build do |io|
      (0x4dff..0x9fa6).each { |cp| io << cp.chr }
      (0xabff..0xd7a4).each { |cp| io << cp.chr }
    end
    expected = String.build { |io| text.each_char { |c| io << c unless c.control? } }
    Gori::Markdown.scrub_controls(text).should eq(expected)
  end
end
