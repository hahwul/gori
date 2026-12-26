require "./support/unit"
require "../src/gori/json_path"

private alias JP = Gori::JsonPath

private def at(json : String, path : String) : JSON::Any?
  JP.resolve(JSON.parse(json), path)
end

describe Gori::JsonPath do
  doc = %({"data":{"token":"s3cr3t","items":[{"secret":"x"},{"secret":"y"}],"0":"zero-key"},"$oid":"o","a.b":1})

  it "reads the dotted and the bracketed spellings of one path identically (#1201)" do
    ["data.token", "$.data.token", "$['data']['token']", %($["data"].token), "data[token]", ".data.token"].each do |p|
      at(doc, p).try(&.as_s?).should eq("s3cr3t")
    end
    ["data.items.1.secret", "data.items[1].secret", "$.data.items[1]['secret']", "data.items[-1].secret", "data.items.-1.secret"].each do |p|
      at(doc, p).try(&.as_s?).should eq("y")
    end
  end

  it "reads a dotted digit step as a key on an object and an index on an array; `[n]` only indexes" do
    at(doc, "data.0").try(&.as_s?).should eq("zero-key")
    at(doc, "data[0]").should be_nil
    at(doc, %(data.items["0"])).should be_nil
  end

  # `raw_at` skips what a step does not name, and must still pick what `resolve` picks.
  it "copies out the same value the tree holds, wherever it sits" do
    json = %({"a":[{"id":1,"id":2},[],"x",null,[1,[2,3]]],"b":{"a":{"c":[true]}},"":{"":0},"a b":[9],) +
           %("r":[["alice",1],["bob",2],"x","y"],"i":[{"type":"text","id":1},{"id":2,"type":"image"},{"id":3}]})
    paths = ["[0]", "[-1]", "a", "a[0]", "a[0].id", "a[1]", "a[1][0]", "a[2]", "a[3]", "a[-1]", "a[4][1][0]",
             "a[-1][-1][-1]", "a[5]", "a[-6]", "b", "b.a", "b.a.c", "b.a.c[0]", "b.x", "b.a.c.d", "nope",
             "r[0]", "r[1]", "r[1][0]", "r[2]", "r[3]", "r[-3]", "i[0]", "i[1]", "i[1].type", "i[1].id", "i[2]", "i[-1].id",
             %([""][""]), %(["a b"][0])]
    paths.each do |path|
      steps = JP.parse(path).as(Array)
      tree = JP.resolve(JSON.parse(json), steps)
      raw = JP.raw_at(json, steps)
      raw.try { |text| JSON.parse(text) }.should eq(tree), path
    end
  end

  it "reads names a dotted step cannot spell through quotes, and a `$` that starts a name" do
    at(doc, %($["a.b"])).try(&.as_i).should eq(1)
    at(doc, "$oid").try(&.as_s?).should eq("o")
    at(doc, "$").should eq(JSON.parse(doc))
  end

  it "answers nil for a missing field and PRESENT for a null one" do
    at(doc, "data.nope").should be_nil
    at(doc, "data.items.5").should be_nil
    at(%({"error":null}), "error").not_nil!.raw.should be_nil
  end

  it "refuses what it cannot resolve instead of reading it as absent" do
    ["", "a..b", "$..token", "a.*", "a[*]", "a[?(@.x)]", "a[0:2]", "a[1,2]", "a[", "a]", ".", "$.", %(a[b"c]),
     %(a["x), %(a["x"), "a[]"].each do |p|
      JP.parse(p).should be_a(String)
      JP.valid?(p).should be_false
    end
    JP.parse("a..b").as(String).should contain("recursive descent")
    JP.parse("a[").as(String).should contain("unclosed")
  end

  it "tolerates a trailing dot and spaces around a quoted name" do
    at(doc, "data.token.").try(&.as_s?).should eq("s3cr3t")
    at(doc, %(data[ "token" ])).try(&.as_s?).should eq("s3cr3t")
  end

  it "returns a value's own text, oversized numbers and duplicate members intact" do
    json = %({"a":{"id":18446744073709551615,"f":1.50,"d":1,"d":2},"xs":[1,[2,99999999999999999999]]})
    JP.raw_at(json, JP.parse("a").as(Array)).should eq(%({"id":18446744073709551615,"f":1.50,"d":1,"d":2}))
    JP.raw_at(json, JP.parse("a.id").as(Array)).should eq("18446744073709551615")
    JP.raw_at(json, JP.parse("a.d").as(Array)).should eq("2") # last wins, as `resolve`
    JP.raw_at(json, JP.parse("xs[-1]").as(Array)).should eq("[2,99999999999999999999]")
    JP.raw_at(json, JP.parse("xs.5").as(Array)).should be_nil
    JP.raw_at(json, JP.parse("a.nope").as(Array)).should be_nil
  end

  it "reads a container holding an unpaired surrogate escape, as `RawJson.parse` does" do
    # `JSON.stringify` of a cut emoji. `RawJson.parse` accepts it, so `resolve` finds the value
    # and `raw_at` must not then raise on the same text.
    json = %({"user":{"name":"\\ud83d"},"n":1})
    JP.raw_at(json, JP.parse("user").as(Array)).should eq(%({"name":"\u{FFFD}"}))
    JP.raw_at(json, JP.parse("$").as(Array)).should eq(%({"user":{"name":"\u{FFFD}"},"n":1}))
  end

  it "keeps a quoted name's characters, JSONPath syntax included" do
    JP.parse(%(a["*[x]:y"])).should eq([JP::Step.new(key: "a", index: nil), JP::Step.new(key: "*[x]:y")])
  end
end
