require "../../support/unit"
require "../../../src/gori/probe/active/echoes"

private alias Echoes = Gori::Probe::Active::Echoes

describe Echoes do
  it "finds a value in every spelling a page prints it in" do
    {"a <b>red desk</b>"                  => "red desk",
     "Fish &amp; Chips"                   => "Fish & Chips",
     %({"u":"https:\\/\\/acme.test\\/a"}) => "https://acme.test/a",
     "https:&#x2F;&#x2F;acme.test"        => "https://acme.test",
     "https:\\u002F\\u002Facme.test"      => "https://acme.test",
    }.each { |page, value| Echoes.of(page, value, 4).size.should eq(1), page }
  end

  it "takes no part of a word, and no value that stands in any page" do
    Echoes.of("lamps, clamp, lamp_post and a lamp.", "lamp", 9).should eq([30])
    Echoes.of("a to b", "to", 9).should be_empty
    Echoes.of("lamp \xFF", "lamp\xFF", 9).should be_empty
  end

  it "stops at the first few" do
    Echoes.of("lamp " * 9, "lamp", 3).should eq([0, 5, 10])
  end
end
