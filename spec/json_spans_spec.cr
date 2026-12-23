require "./support/unit"
require "../src/gori/json_spans"

private alias J = Gori::JsonSpans

private def append(json : String, fragment = %("p":"v"), cap = 32) : String
  bytes = json.to_slice
  nodes = J.objects(bytes, cap).not_nil!
  String.new(J.append_members(bytes, nodes, fragment))
end

describe Gori::JsonSpans do
  it "keeps a duplicated member, in order, when appending (#1183)" do
    append(%({"dup":"first","dup":"second"})).should eq(%({"dup":"first","dup":"second","p":"v"}))
  end

  it "keeps number spellings, escapes and whitespace byte-exact" do
    src = %({ "n" : 1.0e2, "big": 18446744073709551615, "s": "\\u00e9\\/" \n})
    append(src).should eq(%({ "n" : 1.0e2, "big": 18446744073709551615, "s": "\\u00e9\\/","p":"v" \n}))
  end

  it "appends bare into an empty object and after the last member otherwise" do
    append(%({})).should eq(%({"p":"v"}))
    append(%({ \n })).should eq(%({"p":"v" \n }))
    append(%({"a":[1,{"b":{}}]})).should eq(%({"a":[1,{"b":{"p":"v"},"p":"v"}],"p":"v"}))
  end

  it "walks object nodes breadth-first in document order, capped" do
    nodes = J.objects(%([{"a":{"x":1}},{"b":2}]).to_slice, 32).not_nil!
    nodes.map(&.members.map(&.key)).should eq([["a"], ["b"], ["x"]])
    J.objects(%([{"a":{"x":1}},{"b":2}]).to_slice, 2).not_nil!.size.should eq(2)
  end

  it "lists scalars level by level with their address, the first element standing for an array" do
    src = %({"o":{"k":"v","e":{}},"n":1,"l":[[],2],"m":[[5,6],7],"":{"x~/":null}})
    leaves = J.leaves(src.to_slice, 10).not_nil!
    leaves.map { |l| {l.pointer, l.label, l.key, l.depth} }.should eq([
      {"/n", "n", "n", 1}, {"/o/k", "o.k", "k", 2}, {"//x~0~1", "x~/", "x~/", 2}, {"/m/0/0", "m[0][0]", "m", 3},
    ])
    leaves.map { |l| src.byte_slice(l.value_start, l.value_end - l.value_start) }.should eq(["1", %("v"), "null", "5"])
    J.leaves(src.to_slice, 2).not_nil!.size.should eq(2)
    J.leaves("[]".to_slice, 5).not_nil!.should be_empty
    J.leaves("3".to_slice, 5).should be_nil
    J.leaves("{".to_slice, 5).should be_nil
  end

  it "reports member keys decoded and value spans exact" do
    src = %({"k\\u0031":"v","n":-2,"o":{"z":null}})
    root = J.root_object(src.to_slice).not_nil!
    root.members.map(&.key).should eq(["k1", "n", "o"])
    root.members.map { |m| src.byte_slice(m.value_start, m.value_end - m.value_start) }
      .should eq([%("v"), "-2", %({"z":null})])
    root.members.map(&.key_start).should eq([1, 15, 22]) # each key's opening quote
    root.members[0].string?(src.to_slice).should be_true
    root.members[1].string?(src.to_slice).should be_false
  end

  it "does not read a quote or brace inside a string as structure" do
    append(%({"a":"}\\"{","b":"]"})).should eq(%({"a":"}\\"{","b":"]","p":"v"}))
  end

  it "answers nil for anything that is not exactly one JSON value" do
    J.objects(%({"a":1).to_slice, 32).should be_nil
    J.objects(%({"a":1} x).to_slice, 32).should be_nil
    J.objects(Bytes.empty, 32).should be_nil
    J.root_object(%([1]).to_slice).should be_nil
    J.objects(%([1,2]).to_slice, 32).should eq([] of J::Container)
  end

  # `valid?` accepts an unpaired surrogate escape, which `String.from_json` raises on; a key
  # spelled that way comes back as its source text, and the walk does not raise.
  it "walks a body carrying an unpaired surrogate escape in a key and a value" do
    src = %({"\\ud83d":"x","v":"cut \\ud83d"})
    J.root_object(src.to_slice).not_nil!.members.map(&.key).should eq(["\\ud83d", "v"])
    append(src).should eq(%({"\\ud83d":"x","v":"cut \\ud83d","p":"v"}))
    J.decode_string(%("cut \\ud83d")).should eq("cut \\ud83d")
  end

  it "keeps bytes that are not valid UTF-8 inside a string" do
    b = IO::Memory.new
    b << %({"bin":")
    b.write(Bytes[0xff, 0xfe])
    b << %("})
    bytes = b.to_slice
    res = J.append_members(bytes, J.objects(bytes, 32).not_nil!, %("p":"v"))
    res[0, bytes.size - 1].should eq(bytes[0, bytes.size - 1])
    String.new(res[bytes.size - 1..]).should eq(%(,"p":"v"}))
  end
end

# The pull parser reports EOF after a root scalar whatever follows it, and after a root
# container followed by `,` and a scalar, so these passed `valid?` and the walk then popped
# an empty stack (an IndexError out of `gori run mine`).
describe "Gori::JsonSpans on a root scalar with trailing data" do
  it "is not one JSON value and yields no spans" do
    Gori::JsonSpans.objects(%({"a":1},2 {"b":1}}).to_slice, 8).should be_nil
    ["1[,]", "true[]", %(0["a",{}]), "1 2", %("a" "b"), "1],[2", "[1],2", "[1],2 3]",
     %({"a":1},2 {"b":1}})].each do |body|
      bytes = body.to_slice
      Gori::JsonSpans.valid?(bytes).should be_false
      Gori::RawJson.valid?(body).should be_false
      expect_raises(JSON::ParseException) { Gori::RawJson.parse(body) }
    end
    [" 1 ", %("s"), "null", "[1]", %({"a":1})].each do |body|
      Gori::JsonSpans.valid?(body.to_slice).should be_true
      Gori::RawJson.valid?(body).should be_true
    end
  end

  describe ".edit (#1599)" do
    edit = ->(json : String, path : String, value : String?) do
      steps = Gori::JsonPath.parse(path).as(Array(Gori::JsonPath::Step))
      J.edit(json.to_slice, steps, value).try { |b| String.new(b) }
    end

    it "replaces only the named value's bytes" do
      edit.call(%({"user":{"role":"user","id":1}}), "$.user.role", %("admin"))
        .should eq(%({"user":{"role":"admin","id":1}}))
      edit.call(%({ "a" : [1, {"b": 2}] }), "$.a[1].b", "true").should eq(%({ "a" : [1, {"b": true}] }))
      edit.call(%({"a":[1,2,3]}), "$.a[-1]", "9").should eq(%({"a":[1,2,9]}))
    end

    it "keeps every other byte: duplicates, number spellings, escapes, whitespace" do
      src = %({"dup":1, "n": 1.0e2,\n "s":"\\u00e9", "é": "x", "dup":2 })
      edit.call(src, "$.s", %("y")).should eq(%({"dup":1, "n": 1.0e2,\n "s":"y", "é": "x", "dup":2 }))
      # a duplicated key resolves last-wins, as `JsonPath.resolve` reads it
      edit.call(src, "$.dup", "3").should eq(%({"dup":1, "n": 1.0e2,\n "s":"\\u00e9", "é": "x", "dup":3 }))
    end

    it "appends a missing last key, and leaves a missing intermediate alone" do
      edit.call(%({"user":{"id":1}}), "$.user.role", %("admin")).should eq(%({"user":{"id":1,"role":"admin"}}))
      edit.call(%({}), "$.k", "1").should eq(%({"k":1}))
      edit.call(%({"user":{"id":1}}), "$.org.role", "1").should be_nil
      edit.call(%({"a":[1]}), "$.a[5]", "1").should be_nil # no append into an array
      edit.call(%({"a":[1]}), "$.a.b", "1").should be_nil  # type mismatch
      edit.call(%({"a":1}), "$.a.b", "1").should be_nil
    end

    it "removes a member or element with exactly one adjoining comma" do
      edit.call(%({"a":1, "b":2, "c":3}), "$.a", nil).should eq(%({"b":2, "c":3}))
      edit.call(%({"a":1, "b":2, "c":3}), "$.b", nil).should eq(%({"a":1, "c":3}))
      edit.call(%({"a":1, "b":2, "c":3}), "$.c", nil).should eq(%({"a":1, "b":2}))
      edit.call(%({ "a" : 1 }), "$.a", nil).should eq(%({  }))
      edit.call(%({"items":[{"x":1},{"y":2},3]}), "$.items[1]", nil).should eq(%({"items":[{"x":1},3]}))
      edit.call(%({"items":[1,2,3]}), "$.items[-1]", nil).should eq(%({"items":[1,2]}))
      edit.call(%({"a":1}), "$.b", nil).should be_nil
      edit.call(%({"x":{"a":1, "b":0, "a":2}}), "$.x.a", nil).should eq(%({"x":{"b":0}})) # every copy
      edit.call(%({"a":1,"b":0,"a":2,"a":3,"c":4,"a":5}), "$.a", nil).should eq(%({"b":0,"c":4}))
      edit.call(%({"b":0,"a":1,"a":2}), "$.a", nil).should eq(%({"b":0}))
      edit.call(%({"a":1,"a":2}), "$.a", nil).should eq(%({}))
    end

    it "removes thousands of copies of one key in one pass, not one walk each" do
      src = "{" + Array.new(20_000, %("a":1)).join(',') + %(,"b":2})
      edit.call(src, "$.a", nil).should eq(%({"b":2}))
    end

    it "is nil on a body that is not one JSON value" do
      edit.call("not json", "$.a", "1").should be_nil
      edit.call(%({"a":1} trailing), "$.a", "2").should be_nil
      edit.call(%([1,2]), "$[0]", "5").should eq(%([5,2]))
      edit.call("42", "$.a", "1").should be_nil
    end

    it "every edit leaves one valid JSON value" do
      src = %({"a":[1,{"b":[2,3]},4],"c":{"d":null}})
      ["$.a[0]", "$.a[1].b[0]", "$.a[1].b[-1]", "$.a[-1]", "$.c.d", "$.c", "$.a"].each do |path|
        got = edit.call(src, path, nil).not_nil!
        J.valid?(got.to_slice).should be_true
        got = edit.call(src, path, %({"z":[]})).not_nil!
        J.valid?(got.to_slice).should be_true
      end
    end

    it "steps over sibling subtrees whose strings carry brackets and quotes" do
      src = %({"s":[{"x":"]}\\"["}],"a":{"t":"}","b":[0,{"c":1}]},"z":[[]]})
      edit.call(src, "$.a.b[1].c", "2").should eq(src.sub(%("c":1), %("c":2)))
      edit.call(src, "$.z[0]", nil).should eq(src.sub(%("z":[[]]), %("z":[])))
      J.root_object(src.to_slice).not_nil!.members.map(&.key).should eq(%w[s a z])
    end

    it "edits a wide body without materialising the siblings it skips" do
      body = %({"role":"u","x":[#{(["{}"] * 200_000).join(',')}]}).to_slice
      steps = Gori::JsonPath.parse("role").as(Array(Gori::JsonPath::Step))
      GC.collect
      before = GC.stats.total_bytes
      J.edit(body, steps, %("admin")).not_nil!.size.should eq(body.size + 4)
      # The body copy for `valid?` plus the output: a walk of every `{}` was ~40x the body.
      (GC.stats.total_bytes - before).should be < body.size * 6
    end
  end
end
