require "./support/unit"
require "../src/gori/markdown"

describe Gori::Markdown do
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
