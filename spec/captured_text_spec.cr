require "./support/unit"
require "../src/gori/captured_text"

describe Gori::CapturedText do
  it "counts a character behind a percent, JSON or XML escape, and not a raw one" do
    count = ->(s : String) { Gori::CapturedText.escapes(s, '§') }
    count.call("%C2%A7 %c2%a7 \\u00a7 \\u00A7 &#167; &#0167; &#xa7; &#x00A7;").should eq(8)
    count.call(String.new(Bytes[0xc2, '%'.ord, 'A'.ord, '7'.ord])).should eq(1)
    count.call(String.new(Bytes['%'.ord, 'C'.ord, '2'.ord, 0xa7])).should eq(1)
    count.call("§ %C2%A6 %A7 \\u00a6 &#1670; &#xa70; &# %C2 \\u00").should eq(0)
    Gori::CapturedText.escapes("%24A \\u0024 &#36; &#x24; $", '$').should eq(4)
  end

  it "tells a decoded character from one the operator typed" do
    Gori::CapturedText.decoded?("{\"a\":\"§\"}", "a=%C2%A7", '§').should be_true
    Gori::CapturedText.decoded?("a=%C2%A7&b=§1§", "a=%C2%A7&b=1", '§').should be_false
    Gori::CapturedText.decoded?("b=§1§", "b=1", '§').should be_false
  end

  it "reads a hostile megabyte of escapes in one pass" do
    text = "&#0" * 200_000 + "%C2" * 200_000 + "\\u00" * 200_000
    took = Time.measure { Gori::CapturedText.escapes(text, '§').should eq(0) }
    took.should be < 2.seconds
  end
end
