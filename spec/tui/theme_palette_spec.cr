require "../support/unit"
require "../../src/gori/error"
require "../../src/gori/tui/theme"

include Gori::Tui

describe Theme do
  it "chooses the same contrast inks on either side of the threshold" do
    Theme.ink_on(Color.rgb(154, 154, 154)).should eq(Color.from_hex("#111111"))
    Theme.ink_on(Color.rgb(152, 152, 152)).should eq(Color.from_hex("#fafafa"))
  end
end
