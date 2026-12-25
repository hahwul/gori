require "./support/unit"
require "../src/gori/error"
require "../src/gori/spelling"
require "../src/gori/store/safe_regexp"

private def body?(needle : String, text : String, *, form = false) : Bool
  Regex.new(Gori::Spelling.body(needle, form: form)).matches?(text)
end

private def percent?(needle : String, text : String) : Bool
  Regex.new(Gori::Spelling.percent(needle).not_nil!).matches?(text)
end

describe Gori::Spelling do
  it "matches a needle however a body spells it" do
    {"user@example.com" => ["user@example.com", "USER%40example.com", "user\\u0040example.com", "user&#64;example.com", "user&#x40;example.com"],
     "<img src"         => ["<IMG src", "&lt;img src", "\\u003cimg src", "%3Cimg%20src", "\\\\u003Cimg src"],
     "a=1&b=2"          => ["a=1&b=2", "a=1&amp;b=2", "a%3D1%26b%3D2", "a=1\\u0026b=2"],
     "say \"hi\""       => ["say \"hi\"", "say \\\"hi\\\"", "say \\\\\\\"hi\\\\\\\"", "say &quot;hi&quot;", "say%20%22hi%22"],
     "Tom's"            => ["Tom's", "Tom\\'s", "Tom&#39;s", "Tom&#039;s", "Tom&apos;s", "Tom%27s"],
     "https://a.test/x" => ["https://a.test/x", "https:\\/\\/a.test\\/x", "https%3A%2F%2Fa.test%2fx"],
     "C:\\tmp"          => ["C:\\tmp", "C:\\\\tmp", "C%3A%5Ctmp"],
     "검색"               => ["검색", "\\uac80\\uc0c9", "%EA%B2%80%EC%83%89", "검%EC%83%89", "&#44160;&#xc0c9;"],
     "é"                => ["É", "%C3%89", "%c3%a9", "\\u00C9"],
     "😀"                => ["😀", "\\ud83d\\ude00", "%F0%9F%98%80", "&#x1f600;"]}.each do |needle, texts|
      texts.each { |text| body?(needle, text).should be_true, "#{needle} in #{text}" }
    end
  end

  it "leaves a letter's evasive spellings to a regex" do
    body?("admin", "%61dmin").should be_false
    body?("admin", "\\u0061dmin").should be_false
    Gori::Spelling.percent("admin-panel_v1.2").should be_nil
  end

  it "takes + for a space in a form and a URL, and nowhere else" do
    body?("hello there", "hello+there").should be_false
    body?("hello there", "hello+there", form: true).should be_true
    percent?("hello there", "/s?q=hello+there").should be_true
    percent?("hello there", "/s?q=hello%20there").should be_true
    percent?("<b>", "/s?q=%3cb%3E").should be_true
    percent?("<b>", "/s?q=&lt;b&gt;").should be_false
  end

  it "reads a long run of backslashes in one pass" do
    pattern = Gori::Spelling.body("\"nowhere\"")
    text = ("\\" * 1_000_000).to_slice
    Gori::SafeRegexp.hit?(Gori::SafeRegexp.slot(pattern.to_unsafe, pattern.bytesize), text).should be_false
  end
end
