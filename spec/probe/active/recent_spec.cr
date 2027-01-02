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

  it "finds a result by what it is, the latest one first" do
    recent = Gori::Probe::Active::Recent(Int32, String).new(4)
    {1 => "lamp", 2 => "desk", 3 => "lamps"}.each { |key, value| recent.fetch(key) { value } }
    recent.find(&.starts_with?("lamp")).should eq("lamps")
    recent.find(&.empty?).should be_nil
  end
end

describe Gori::Probe::Active::Remembered do
  it "knows what it was told, up to a bound, the oldest one first to go" do
    said = Gori::Probe::Active::Remembered(Int32).new
    said.includes?(1).should be_false
    said << 1 << 2
    said.includes?(1).should be_true
    said << 1 # again, so 2 is the oldest
    (3..Gori::Probe::Active::Remembered::KEEP + 1).each { |i| said << i }
    said.includes?(2).should be_false
    said.includes?(1).should be_true
    said.clear
    said.includes?(1).should be_false
  end
end
