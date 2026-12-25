require "./support/unit"
require "json"
require "../src/gori/error"
require "../src/gori/spelling"
require "../src/gori/store/safe_regexp"

private def body?(needle : String, text : String, *, form = false) : Bool
  Regex.new(Gori::Spelling.body(needle, form: form) || Gori::Spelling.literal(needle)).matches?(text)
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
     "C:\\tmp"          => ["C:\\tmp", "C:\\\\tmp", "C%3A%5Ctmp", "C:&#92;tmp", "C:\\\\\\\\tmp", "C:\\u005ctmp"],
     "a\\<b"            => ["a\\<b", "a\\\\<b", "a\\u005c\\u003cb", "a\\\\\\u003cb", "a%5C%3Cb", "a&#92;&lt;b"],
     "\\" * 15 + "\"id" => ["\\" * 15 + "\"id", "\\" * 31 + "\"id", "%5C" * 15 + "%22id", "\\u005c" * 15 + "\\u0022id"],
     "\\\\srv"          => ["\\\\srv", "\\\\\\\\srv", "%5C%5Csrv", "%5c&#92;srv"],
     "\\\"id\\\""       => ["\\\"id\\\"", "\\\\\\\"id\\\\\\\"", "\\\\\\u0022id\\\\\\u0022", "%5C%22id%5C%22"],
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

  # PCRE2 refuses a pattern that compiles to more than 64 KiB, and a hold gate must not raise.
  it "always compiles, and gives up on a value too long to" do
    slashes = ->(n : Int32) { "\\" * n }
    units = ["\"", "<", "'", "/", " ", "&", "%", "검", "é", "Ж", "ß", "ǆ", "😀", "a\"b", "a\\", "\u{1E9E}", "{\"k\": 1, ",
             "sk" * 50 + "=", "검색 ", "#{slashes.call(2)}a", "#{slashes.call(3)}\"", "#{slashes.call(7)}\"id", "#{slashes.call(8)}a",
             "#{slashes.call(31)}\"", "\\é", "C:#{slashes.call(4)}Users"]
    units.each do |unit|
      {40, 300, 500, 700, 1000, 1400, 2000, 3000, 6000}.each do |size|
        value = unit * (size // unit.size + 1)
        patterns = {Gori::Spelling.body(value), Gori::Spelling.body(value, form: true), Gori::Spelling.percent(value)}
        patterns.each { |pattern| Gori::SafeRegexp.budgeted(pattern) if pattern }
        patterns.should_not contain(nil), "#{size} of #{unit}" if size <= 300
      end
      Gori::Spelling.body(unit * 60_000).should be_nil
    end
  end

  # One pattern in a match budget: a body made of what the escapes are made of must not spend it,
  # or the text after it is a silent "no match".
  it "finds what follows a long run of backslashes" do
    {"\"foo", "\\foo", "\\\\foo", "\\\\\\\"foo", "\\" * 9 + "foo", "éfoo", "/\\/foo", "&foo", "%foo", "' \"foo"}.each do |needle|
      pattern = Gori::Spelling.body(needle).not_nil!
      slot = Gori::SafeRegexp.slot(pattern.to_unsafe, pattern.bytesize)
      escaped = {needle, needle.to_json.strip('"')}
      {"\\", "\\ ", "%5C", "&#", "\\u"}.each do |unit|
        noise = unit * (400_000 // unit.size) + "." # not backslashes of the needle's own
        Gori::SafeRegexp.hit?(slot, noise.to_slice).should be_false
        escaped.each { |text| Gori::SafeRegexp.hit?(slot, "#{noise}#{text}".to_slice).should be_true, "#{text} after #{unit}" }
      end
    end
  end
end
