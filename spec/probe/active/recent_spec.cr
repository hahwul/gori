require "../../support/unit"
require "../../../src/gori/probe/active/recent"

describe Gori::Probe::Active::Recent do
  it "computes a value once while its key stays among the last few used" do
    made = [] of String
    recent = Gori::Probe::Active::Recent(String, Int32).new(2)
    size = ->(key : String) { recent.fetch(key) { made << key; key.size } }
    size.call("a").should eq(1)
    size.call("bb").should eq(2)
    size.call("a").should eq(1) # used again, so "bb" is the one to go
    size.call("ccc").should eq(3)
    size.call("a").should eq(1)
    size.call("bb").should eq(2)
    made.should eq(["a", "bb", "ccc", "bb"])
  end

  it "keeps nil, and nothing of a block that raised" do
    calls = 0
    recent = Gori::Probe::Active::Recent(Int32, String?).new(4)
    2.times { recent.fetch(1) { calls += 1; nil }.should be_nil }
    calls.should eq(1)
    expect_raises(ArgumentError) { recent.fetch(2) { raise ArgumentError.new } }
    recent.fetch(2) { "b" }.should eq("b")
  end
end
