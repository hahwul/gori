require "../spec_helper"

# src/gori/import/budget.cr: what one request, and one whole import, may expand to.

private alias Budget = Gori::Import::Budget

describe Budget do
  it "skips the entry that copies too much, and lets the next one start afresh" do
    budget = Budget.new(0)
    budget.charge(Budget::MAX_ENTRY)
    expect_raises(Gori::Error, /the request would expand past/) { budget.charge(1) }
    budget.start_entry
    budget.charge(Budget::MAX_ENTRY)
  end

  it "takes what a copy replaces off the entry, but not off the file" do
    budget = Budget.new(0, 100)
    budget.charge(60, 60)
    expect_raises(Budget::Exceeded) { budget.charge(60, 60) }
  end

  it "allows a file its own size on top of the growth" do
    budget = Budget.new(1_000, 100)
    budget.spend(1_100)
    expect_raises(Budget::Exceeded, /would expand to over/) { budget.spend(1) }
  end

  it "stops writing JSON at the ceiling, and writes what fits unchanged" do
    value = JSON.parse(%({"a":["é",1.5,null],"b":{"c":"\\n"}}))
    Budget.new(0).json(value).should eq(value.to_json)
    shared = JSON::Any.new("A" * 1_000_000)
    expect_raises(Gori::Error, /expand past/) { Budget.new(0).json(JSON::Any.new(Array.new(1_000, shared))) }
  end
end
