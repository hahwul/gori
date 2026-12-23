require "./support/unit"
require "../src/gori/captured_text"

private def spells?(text : String | Bytes, char : Char = '¦') : Bool
  Gori::CapturedText.spells?(text.to_slice, char)
end

describe Gori::CapturedText do
  it "finds a character as itself or behind a percent, JSON or XML escape" do
    ["a¦b", "%C2%A6", "%c2%a6", "\\u00a6", "\\u00A6", "&#166;", "&#0166;", "&#xa6;", "&#x00A6;"].each { |s| spells?(s).should be_true }
    spells?(Bytes[0xc2, '%'.ord, 'A'.ord, '6'.ord]).should be_true
    spells?(Bytes['%'.ord, 'C'.ord, '2'.ord, 0xa6]).should be_true
    ["", "§ %C2%A7 %A6 \\u00a7 &#1660; &#xa60; &# %C2 \\u00 %"].each { |s| spells?(s).should be_false }
    spells?("%24", '$').should be_true
  end

  it "reads a hostile megabyte of escapes in one pass" do
    text = "&#0" * 200_000 + "%C2" * 200_000 + "\\u00" * 200_000
    took = Time.measure { spells?(text).should be_false }
    took.should be < 2.seconds
  end
end
