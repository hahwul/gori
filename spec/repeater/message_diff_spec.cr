require "../spec_helper"

private alias MD = Gori::Repeater::MessageDiff

private HEAD = "HTTP/1.1 200 OK\r\n\r\n".to_slice

private def side(body : (String | Bytes)?) : MD::Side
  MD::Side.new(HEAD, body.is_a?(String) ? body.to_slice : body)
end

private def compare(a : (String | Bytes)?, b : (String | Bytes)?, *, raw = false, expand = false) : MD::Comparison
  MD.compare(side(a), side(b), raw: raw, expand: expand)
end

private def changes(cmp : MD::Comparison) : Array({Symbol, String})
  cmp.rows.reject(&.kind.same?).map { |r| {r.kind.add? ? :add : :del, r.text} }
end

describe Gori::Repeater::MessageDiff do
  it "decodes a kept baseline when a diff first asks, once" do
    gzip = IO::Memory.new
    Compress::Gzip::Writer.open(gzip, &.print("hello"))
    head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n".to_slice
    kept = MD::Baseline.new(head, gzip.to_slice)
    kept.side.body.should eq("hello".to_slice)
    kept.side.body.should eq("hello".to_slice) # the raw body is gone by now
    MD::Baseline.new(nil, nil).side.body.should be_nil
  end

  it "gives a small diff for one changed field in a one-line object" do
    cmp = compare(%({"id":7,"user":{"name":"a","role":"user"},"ok":true}),
      %({"id":7,"user":{"name":"a","role":"admin"},"ok":true}))
    changes(cmp).should eq([{:del, %(    "role": "user")}, {:add, %(    "role": "admin")}])
    cmp.layout.reindented?.should be_true
    cmp.truncated?.should be_false
    cmp.note("--raw-lines").not_nil!.should contain("; --raw-lines ")
  end

  # The differences a parse + pretty-print would erase.
  [
    {"a duplicate key", %({"role":"user","id":1}), %({"role":"user","role":"admin","id":1}),
     [{:add, %(  "role": "admin",)}]},
    {"the key order", %({"a":1,"b":2,"c":3}), %({"b":2,"a":1,"c":3}),
     [{:del, %(  "a": 1,)}, {:add, %(  "a": 1,)}]},
    {"1 and 1.0", %({"n":1}), %({"n":1.0}), [{:del, %(  "n": 1)}, {:add, %(  "n": 1.0)}]},
    {"1000 and 1e3", "[1000]", "[1e3]", [{:del, "  1000"}, {:add, "  1e3"}]},
    {"integers past Int64", "[18446744073709551615]", "[18446744073709551616]",
     [{:del, "  18446744073709551615"}, {:add, "  18446744073709551616"}]},
    {"the spelling of an escape", %({"n":"A"}), %({"n":"\\u0041"}),
     [{:del, %(  "n": "A")}, {:add, %(  "n": "\\u0041")}]},
  ].each do |(what, a, b, expected)|
    it "still shows #{what}" do
      cmp = compare(a, b)
      cmp.layout.reindented?.should be_true
      changes(cmp).should eq(expected)
    end
  end

  it "compares a minified body with a laid-out one" do
    cmp = compare(%({"a":1,"b":[1,2]}), %({\n    "a": 1,\n    "b": [1, 3]\n}))
    changes(cmp).should eq([{:del, "    2"}, {:add, "    3"}])
  end

  it "ignores a final newline when asking whether a body is on one line" do
    changes(compare(%({"a":1,"b":2}\n), %({"a":1,"b":3}\n))).should eq([{:del, %(  "b": 2)}, {:add, %(  "b": 3)}])
  end

  it "keeps the lines two laid-out bodies came with" do
    cmp = compare(%({\n "a": [1, 2]\n}), %({\n "a": [1, 3]\n}))
    cmp.layout.raw?.should be_true
    changes(cmp).should eq([{:del, %( "a": [1, 2])}, {:add, %( "a": [1, 3])}])
  end

  it "falls back to the raw lines when only whitespace differs, and says so" do
    cmp = compare(%({"a":1}), %({"a": 1}))
    cmp.layout.whitespace_only?.should be_true
    changes(cmp).should eq([{:del, %({"a":1})}, {:add, %({"a": 1})}])
    cmp.note("x").not_nil!.should contain("only in whitespace")
    # Whitespace around the document counts too: it must not read as a re-indented difference.
    compare(%({"a":1}\n), %({"a": 1})).layout.whitespace_only?.should be_true
  end

  it "leaves equal bodies alone, unless asked to expand them" do
    cmp = compare(%({"a":1}), %({"a":1}))
    cmp.layout.raw?.should be_true
    cmp.note("x").should be_nil
    cmp.change_count.should eq(0)
    compare(%({"a":1}), %({"a":1}), expand: true).layout.reindented?.should be_true
  end

  [
    {"one side is not JSON", %({"a":1}), "<html>"},
    {"one side has no body", %({"a":1}), nil},
    {"a body is cut", %({"a":1}), %({"a":1,"b)},
    {"both are bare scalars", %("a"), %("b")},
    {"both are NDJSON", %({"a":1}\n{"a":2}), %({"a":1}\n{"a":3})},
    {"both have a prefix", ")]}',\n{\"a\":1}", ")]}',\n{\"a\":2}"},
  ].each do |(what, a, b)|
    it "changes nothing when #{what}" do
      cmp = compare(a, b)
      cmp.layout.raw?.should be_true
      lines = {a, b}.map { |body| Gori::Repeater::MessageLines.of(HEAD, body.try(&.to_slice), decode: false) }
      cmp.rows.should eq(Gori::Repeater::Diff.lines(lines[0], lines[1]))
    end
  end

  # The de-chunked body leaves them out, so two probes that differ only in the smuggled request
  # read as identical.
  it "never calls two bodies that differ only after their last chunk the same" do
    head = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".to_slice
    side = ->(rest : String) { Gori::Repeater::MessageDiff::Side.decoded(head, "2\r\nhi\r\n0\r\n\r\n#{rest}".to_slice) }
    plain, get, put = side.call(""), side.call("GET /a"), side.call("PUT /a")
    plain.lines.none?(&.includes?("last chunk")).should be_true
    get.lines.last.should start_with("— 6 bytes after the last chunk (not shown), sha256 ")
    get.lines.should_not eq(put.lines)
    get.lines.should_not eq(plain.lines)
    get.lines.should eq(side.call("GET /a").lines)
  end

  it "keeps the raw lines when asked" do
    cmp = compare(%({"a":1}), %({"a":2}), raw: true)
    changes(cmp).should eq([{:del, %({"a":1})}, {:add, %({"a":2})}])
    cmp.note("x").should be_nil
  end

  it "tells two invalid UTF-8 strings apart by the body's own digest" do
    a = Bytes[0x5b, 0x22, 0xe9, 0x22, 0x5d]
    b = Bytes[0x5b, 0x22, 0xe8, 0x22, 0x5d]
    cmp = compare(a, b)
    cmp.layout.reindented?.should be_true
    changes(cmp).size.should eq(2)
    changes(cmp).each(&.[1].should(contain("not valid UTF-8")))
  end

  it "neither recurses nor expands without bound on deep nesting" do
    # Past RawJson's depth: left as it is.
    deep = ->(leaf : String) { "[" * 100_000 + leaf + "]" * 100_000 }
    compare(deep.call("1"), deep.call("2")).layout.raw?.should be_true
    # Within it, 200 levels of indent over many short values: stopped by the output limit.
    wide = ->(leaf : String) { "[" * 200 + ("1," * 200_000) + leaf + "]" * 200 }
    compare(wide.call("1"), wide.call("2")).layout.raw?.should be_true
  end

  describe "past the line cap" do
    cap = Gori::Repeater::Diff::MAX_LINES
    list = ->(n : Int32, at : Int32, value : String) { "[#{(1..n).map { |i| i == at ? value : i.to_s }.join(',')}]" }

    it "keeps one change however far down it is" do
      n = cap * 4
      [1, cap + 10, n].each do |at|
        cmp = compare(list.call(n, at, "0"), list.call(n, at, "-1"))
        cmp.layout.reindented?.should be_true
        cmp.truncated?.should be_false
        comma = at == n ? "" : ","
        changes(cmp).should eq([{:del, "  0#{comma}"}, {:add, "  -1#{comma}"}])
        cmp.rows.count { |r| !r.kind.add? }.should eq(cmp.a.size)
        cmp.rows.count { |r| !r.kind.del? }.should eq(cmp.b.size)
      end
    end

    it "goes back to the raw lines, whole, when the changed part itself is too long" do
      a = "[#{(1..cap * 2).join(',')}]"
      b = "[#{(1..cap * 2).map { |i| i + 1_000_000 }.join(',')}]"
      cmp = compare(a, b)
      cmp.layout.too_long?.should be_true
      cmp.truncated?.should be_false
      changes(cmp).should eq([{:del, a}, {:add, b}])
      cmp.note("x").not_nil!.should contain("#{cap} lines/side")
    end

    # The raw lines are cut as well here, so they are no way out.
    it "cuts the re-indented lines, and says so, when the raw ones are cut too" do
      a = "[#{(1..cap * 2).join(',')}]"
      b = "[\n#{(1..cap * 2).map { |i| i == 5 ? "0" : (i + (i > cap ? 1_000_000 : 0)).to_s }.join(",\n")}\n]"
      cmp = compare(a, b)
      cmp.layout.reindented?.should be_true
      cmp.truncated?.should be_true
      changes(cmp).first(2).should eq([{:del, "  5,"}, {:add, "  0,"}])
    end
  end
end

describe "Gori::Repeater::Diff.lines_past_cap" do
  it "is `lines` for two sides within the cap" do
    a = %w(a b c d)
    b = %w(a x c d e)
    Gori::Repeater::Diff.lines_past_cap(a, b).should eq({Gori::Repeater::Diff.lines(a, b), false})
  end
end

describe "expanded comparison fallback" do
  it "keeps equal JSON content raw while comparing different headings" do
    body = %({"title":"봄","title":1.0}).to_slice
    a = MD::Side.new("first".to_slice, body)
    b = MD::Side.new("second".to_slice, body.dup)
    cmp = MD.compare(a, b)
    cmp.layout.raw?.should be_true
    changes(cmp).should eq([{:del, "first"}, {:add, "second"}])
    MD.compare(a, b, expand: true).layout.reindented?.should be_true
  end

  it "only offers the raw fallback for an oversized changed middle" do
    common = Array.new(2200, "page")
    used = 0
    Gori::Repeater::Diff.lines_past_cap(common, common + ["end"]) { used += 1 }
    used.should eq(0)
    _, cut = Gori::Repeater::Diff.lines_past_cap(common, Array.new(2200, "other")) { used += 1 }
    cut.should be_true
    used.should eq(1)
  end
end

describe "Message comparison inputs" do
  it "keeps separate raw line arrays for equal byte copies" do
    original = "한\n둘\n세".to_slice
    cmp = compare(original, original.dup, raw: true)
    cmp.a.should eq(cmp.b)
    cmp.a.pop
    cmp.b.last.should eq("세")
    cmp.change_count.should eq(0)
  end

  it "preserves distinct side notes even when the bodies match" do
    a = MD::Side.new(HEAD, "same".to_slice, tail_note: "left")
    b = MD::Side.new(HEAD, "same".to_slice, tail_note: "right")
    changes(MD.compare(a, b)).should eq([{:del, "left"}, {:add, "right"}])
    changes(MD.compare(a, a.copy_with(error: "elsewhere"))).should eq([{:add, "error: elsewhere"}])
  end

  it "shares equal expanded lines only at matching byte positions" do
    a = %({"one":"한글","two":1,"three":3})
    b = %({"one":"한글","two":2,"three":3})
    cmp = compare(a, b)
    cmp.layout.reindented?.should be_true
    changes(cmp).should eq([{:del, %(  "two": 1,)}, {:add, %(  "two": 2,)}])
    index = cmp.a.index!(%(  "one": "한글",))
    cmp.a[index].same?(cmp.b[index]).should be_true
    cmp.b[index].size.should eq(%(  "one": "한글",).size)
  end
end
