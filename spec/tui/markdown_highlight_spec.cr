require "../support/settings"
require "../../src/gori/tui/wrap"
require "../../src/gori/tui/highlight"

include Gori::Tui

private def styled(lines : Array(String)) : Array(Highlight::Line)
  window = Highlight.markdown_windowed(lines)
  Array.new(window.total) { |i| window.line_at(i) }
end

private def md(s : String) : Array(Highlight::Line)
  styled(s.split('\n'))
end

private def joined(line : Highlight::Line) : String
  line.map(&.text).join
end

describe "Highlight.markdown_windowed" do
  it "is strictly 1:1 — line count + each line's exact text preserved (editable/cursor-safe)" do
    src = [
      "# Title", "",
      "- item **bold** and `code`",
      "> a quote",
      "```", "**not parsed** in here", "```",
      "see [link](http://x) end",
      "snake_case_var stays plain",
      "1. ordered ~~strike~~",
    ]
    res = styled(src)
    res.size.should eq(src.size)
    src.each_with_index { |line, i| joined(res[i]).should eq(line) }
  end

  it "styles headings, bold, code, links — markers stay visible" do
    md("# H")[0].any?(&.attr.bold?).should be_true
    md("a **b** c")[0].any? { |sp| sp.text == "**b**" && sp.attr.bold? }.should be_true
    md("a `x` b")[0].any? { |sp| sp.text == "`x`" }.should be_true
    md("[t](u)")[0].any? { |sp| sp.text == "[t](u)" }.should be_true
  end

  it "keeps fenced code blocks as a single unparsed span across lines" do
    res = md("```\n**not bold**\n```")
    joined(res[1]).should eq("**not bold**")
    res[1].size.should eq(1) # not split into bold spans inside the fence
  end

  # A visible line is styled alone, so what it takes from the lines above is only their fences.
  it "colours any one line as a walk from the top would" do
    pieces = ["```", "~~~http", "  ```", "\u00a0~~~", "\t```x", "", " ", "``", "# h", "a **b**", "-", "~", "`x`", "한글 ```", "　```"]
    random = Random.new(7)
    40.times do
      lines = Array.new(random.rand(1..30)) { pieces.sample(random) }
      window = Highlight.markdown_windowed(lines)
      inside = false
      lines.each_with_index do |raw, i|
        fence = raw.lstrip.starts_with?("```") || raw.lstrip.starts_with?("~~~")
        line = window.line_at(i)
        joined(line).should eq(raw)
        if (fence || inside) && !raw.empty?
          line.map(&.fg).should eq([fence ? Theme.syn_number : Theme.syn_string])
        elsif !raw.empty?
          line.should eq(md(raw)[0])
        end
        inside = !inside if fence
      end
    end
  end

  it "does NOT treat snake_case underscores as emphasis" do
    md("foo_bar_baz here")[0].size.should eq(1)
  end

  it "keeps a line of wide characters 1:1 around its markers" do
    line = "12. 한글 **굵게** é [링크](http://x) `코드` ~~취소~~ 끝"
    spans = md(line)[0]
    joined(spans).should eq(line)
    spans.map(&.text).should contain("**굵게**")
    spans.map(&.text).should contain("[링크](http://x)")
    spans.first.text.should eq("12. ")
  end

  it "draws a line past the highlight limit plain, fences and neighbours as ever" do
    long = "**a** " * (Highlight::MAX_HL_LINE // 6 + 1)
    spans = md("a **b**\n#{long}\n```\n#{long}\n```")
    spans[0].size.should eq(2)
    spans[1].should eq([Highlight::Span.new(long, Theme.text)])
    spans[3].should eq([Highlight::Span.new(long, Theme.syn_string)])
  end

  # A note is one agent call, or one paste of a minified body, and it is styled on the UI fiber.
  it "styles a very long line in one pass" do
    n = 60_000 # under `MAX_HL_LINE`
    ["한" + "a" * n, "**a" * (n // 3), "한" + "[" * n + "]", "[](" * (n // 3), "한" + "*x " * (n // 3), "1" * n + "한"].each do |line|
      Time.measure { md(line) }.should be < 1.second
    end
  end
end

describe "Notes paragraph styling" do
  it "finds every marker after long prose and distinguishes thematic breaks from lists" do
    text = ("한글 words " * 100) + "**bold** \u0060x\u0060 ~~gone~~ [t](u) *em*"
    line = md(text).first
    joined(line).should eq(text)
    line.map(&.text).should contain("**bold**")
    line.map(&.text).should contain("[t](u)")
    line.map(&.text).should contain("*em*")
    md("  * * *  ").first.first.fg.should eq(Theme.muted)
    md("  - words").first.first.fg.should eq(Theme.accent)
  end
end
