require "./spec_helper"

describe Gori::RawJson do
  describe ".reformat" do
    it "keeps a number past Int64/Float64 as the digits it arrived as (#1169)" do
      json = %({"sub":"admin","uid":18446744073709551615,"f":1.5e400})
      Gori::RawJson.reformat(json).should eq(json)
      Gori::RawJson.reformat(json, "  ").should contain(%("uid": 18446744073709551615))
    end

    it "keeps a duplicated key instead of folding it away" do
      Gori::RawJson.reformat(%({"sub":"a", "sub":"admin"})).should eq(%({"sub":"a","sub":"admin"}))
    end

    it "raises on bad syntax, trailing data, and empty input" do
      expect_raises(JSON::ParseException) { Gori::RawJson.reformat(%({"a":)) }
      expect_raises(JSON::ParseException) { Gori::RawJson.reformat(%({"a":1} x)) }
      expect_raises(JSON::ParseException) { Gori::RawJson.reformat("") }
    end
  end

  describe ".display" do
    it "is the pretty form, and the compact one once nesting would swamp it" do
      small = %({"a":[1,18446744073709551615],"a":2})
      Gori::RawJson.display(small).should eq(Gori::RawJson.reformat(small, "  "))
      # 100 KB of source, 100 MB of indentation.
      deep = "#{"[" * 500}#{"0," * 50_000}0#{"]" * 500}"
      Gori::RawJson.display(deep).should eq(deep)
    end

    it "raises on what is not one JSON value, as reformat does" do
      ["", "{", "{} {}"].each do |bad|
        expect_raises(JSON::ParseException) { Gori::RawJson.display(bad) }
      end
    end
  end

  describe ".reindent" do
    it "changes JSON whitespace while preserving token spellings, duplicate keys, and outer whitespace" do
      source = " \t{ \"a\" : \"\\u003c\\/x\", \"a\" : 1E+05, \"s\" : \"\\ud800\" } \n"
      expected = " \t{\n  \"a\": \"\\u003c\\/x\",\n  \"a\": 1E+05,\n  \"s\": \"\\ud800\"\n} \n"
      Gori::RawJson.reindent(source).should eq(expected)
    end

    it "keeps invalid UTF-8 bytes inside strings verbatim" do
      source = String.new(Bytes[0x7b, 0x22, 0x78, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d])
      formatted = Gori::RawJson.reindent(source).not_nil!
      formatted.to_slice.should eq(Bytes[0x7b, 0x0a, 0x20, 0x20, 0x22, 0x78, 0x22, 0x3a, 0x20, 0x22, 0xff, 0x22, 0x0a, 0x7d])
    end

    it "returns nil for malformed JSON or output over the requested cap" do
      ["", "{\"a\":}", "[1,]", "01", "{} trailing"].each do |source|
        Gori::RawJson.reindent(source).should be_nil
      end
      Gori::RawJson.reindent("{\"a\":1}", "  ", 3).should be_nil
    end
  end

  # RFC 8259's grammar allows an unpaired surrogate escape, and `JSON.stringify` emits one
  # for an emoji cut mid-pair. The stdlib lexer raised on it, so every tool gated on `valid?`
  # (Miner JSON injection, probe insertion points, minimize, Pretty) treated the body as not JSON.
  describe ".valid?" do
    it "accepts an unpaired surrogate escape" do
      Gori::RawJson.valid?(%({"s":"\\ud83d","t":"\\udc00x"})).should be_true
      Gori::RawJson.valid?(%("\\ud83d\\u0041")).should be_true
    end

    it "still refuses anything that is not exactly one JSON value" do
      ["", %({"a":}), "[1,]", "01", "{} trailing", "1 2", %("\\uABCG"), %("\\x"), "[" * 600 + "]" * 600].each do |source|
        Gori::RawJson.valid?(source).should be_false
      end
      Gori::RawJson.valid?("[" * 300 + "]" * 300).should be_true # the pull parser's nesting cap, kept
    end
  end

  # `valid?` accepts that body, so the readers behind it must too, or it reads as JSON and then
  # yields nothing: an extract rule, `list_params`, retest assertions and JWT claims all missed.
  describe ".tolerant" do
    it "lets every reader through an unpaired surrogate, and keeps the rest of the body" do
      body = %({"token":"abc123","bio":"cut \\ud83d","pair":"\\ud83d\\ude00","lit":"\\\\ud83d"})
      Gori::RawJson.member(body, "token").try(&.as_s).should eq("abc123")
      Gori::RawJson.claims(body).not_nil!["bio"].as_s.should eq("cut \uFFFD")
      Gori::RawJson.claims(body).not_nil!["pair"].as_s.should eq("\u{1F600}")
      Gori::RawJson.claims(body).not_nil!["lit"].as_s.should eq("\\ud83d")
      Gori::RawJson.member(body, "lit").try(&.as_s).should eq("\\ud83d")
      # `members` re-emits values, so it still refuses rather than respell the escape.
      expect_raises(JSON::ParseException) { Gori::RawJson.members(body) }
      leaves = [] of String
      Gori::Params.each_json_leaf(body.to_slice) { |path, value, _| leaves << "#{path}=#{value}" }
      leaves.should contain("token=abc123")
      plain = %({"a":1})
      Gori::RawJson.tolerant(plain).should be(plain)
    end
  end

  describe ".members" do
    it "lists an object's members in order with raw values, duplicates kept" do
      Gori::RawJson.members(%({"a":1,"b":{"c":[99999999999999999999]},"a":2})).should eq(
        [{"a", "1"}, {"b", %({"c":[99999999999999999999]})}, {"a", "2"}])
    end

    it "is nil for valid JSON that is not an object" do
      Gori::RawJson.members(%(["a"])).should be_nil
    end
  end

  describe ".object_members" do
    it "reads a root object, or each object of a root array, in one pass" do
      read = ->(json : String) { Gori::RawJson.object_members(json) { |_, pull| pull.read_raw } }
      read.call(%({"a":18446744073709551615,"a":2})).should eq([[{"a", "18446744073709551615"}, {"a", "2"}]])
      read.call(%([{"a":1}, 5, {"b":[1.0e2]}])).should eq([[{"a", "1"}], nil, [{"b", "[1.0e2]"}]])
      read.call("42").should eq([nil])
      expect_raises(JSON::ParseException) { read.call(%([{"a":1}],2)) }
    end
  end

  describe ".string?" do
    it "decodes a raw string value and is nil for anything else" do
      Gori::RawJson.string?(%("a\\u00e9")).should eq("aé")
      Gori::RawJson.string?("18446744073709551615").should be_nil
      Gori::RawJson.string?(nil).should be_nil
    end
  end

  describe ".parse_typed" do
    it "reads a number past Int64/Float64 as a number, so no String node is one" do
      doc = Gori::RawJson.parse_typed(%({"id":18446744073709551615,"f":1.5e400,"n":-1e400,"s":"18446744073709551615","i":7}))
      doc["id"].as_s?.should be_nil
      doc["id"].as_f.should eq(18446744073709551615.0)
      doc["f"].as_f.should eq(Float64::INFINITY)
      doc["n"].as_f.should eq(-Float64::INFINITY)
      doc["s"].as_s.should eq("18446744073709551615")
      doc["i"].as_i64.should eq(7_i64)
    end
  end

  describe ".elements" do
    it "lists an array's elements as raw text, numbers verbatim and duplicates kept" do
      Gori::RawJson.elements(%([1, 18446744073709551615, {"a":1,"a":2}, 1.0e2])).should eq(
        ["1", "18446744073709551615", %({"a":1,"a":2}), "1.0e2"])
    end

    it "is nil for valid JSON that is not an array, and raises on anything else" do
      Gori::RawJson.elements(%({})).should be_nil
      expect_raises(JSON::ParseException) { Gori::RawJson.elements(%([1],2)) }
      expect_raises(JSON::ParseException) { Gori::RawJson.elements(%([1)) }
    end
  end

  describe ".parse" do
    it "reads every other value when one number anywhere is past Int64/Float64 (#1200)" do
      doc = Gori::RawJson.parse(%({"id":18446744073709551615,"a":{"n":[1.5e400,2,-3.5]},"token":"t","ok":true,"z":null}))
      doc["id"].as_s.should eq("18446744073709551615")
      doc["a"]["n"][0].as_s.should eq("1.5e400")
      doc["a"]["n"][1].as_i64.should eq(2_i64)
      doc["a"]["n"][2].as_f.should eq(-3.5)
      doc["token"].as_s.should eq("t")
      doc["ok"].as_bool.should be_true
      doc["z"].raw.should be_nil
    end

    it "matches JSON.parse on a representable document, duplicate keys last-wins" do
      json = %({"a":[1,2.0,"x",{"b":false}],"a":{"c":-9223372036854775808}})
      Gori::RawJson.parse(json).should eq(JSON.parse(json))
    end

    it "raises on bad syntax and trailing data" do
      expect_raises(JSON::ParseException) { Gori::RawJson.parse(%({"a":)) }
      expect_raises(JSON::ParseException) { Gori::RawJson.parse(%({"a":1} x)) }
      expect_raises(JSON::ParseException) { Gori::RawJson.parse("") }
    end

    # The root's end is found by a byte scan, not a second lex: a bracket or quote inside a
    # string is text, an escaped quote does not close it, and only JSON whitespace may follow.
    it "accepts one root value with only whitespace after it, whatever its strings hold" do
      [%({"a":"]}\\"x"} \n), %(["[",{"}":"\\\\"}]\t\r), %("a\\"b" ), %({}), %(  [] )].each do |source|
        Gori::RawJson.parse(source).should eq(JSON.parse(source))
      end
    end

    it "refuses anything after a root container or string" do
      [%([1],2), %({"a":"]"} x), %("s" 1), %("s""t"), %([1]]), %({}{}), "[1]\u0000", "[1] \f"].each do |source|
        expect_raises(JSON::ParseException) { Gori::RawJson.parse(source) }
      end
    end
  end

  describe ".claims" do
    it "keeps every key readable, carrying an unrepresentable number as its text" do
      h = Gori::RawJson.claims(%({"alg":"none","n":18446744073709551615,"alg":"HS256"})).not_nil!
      h["alg"].as_s.should eq("HS256") # last occurrence wins, as with JSON.parse
      h["n"].as_s.should eq("18446744073709551615")
    end

    it "is nil for a non-object or bad JSON" do
      Gori::RawJson.claims("[1]").should be_nil
      Gori::RawJson.claims("{").should be_nil
    end
  end

  describe ".member" do
    it "reads one claim when ANOTHER claim is unrepresentable" do
      Gori::RawJson.member(%({"uid":18446744073709551615,"exp":1700000000}), "exp")
        .try(&.as_i64?).should eq(1700000000_i64)
    end

    it "takes the last occurrence of a duplicated key, as JSON.parse does" do
      Gori::RawJson.member(%({"alg":"none","alg":"HS256"}), "alg").try(&.as_s?).should eq("HS256")
    end

    it "is nil when the claim itself is unrepresentable" do
      Gori::RawJson.member(%({"exp":18446744073709551615}), "exp").should be_nil
    end
  end
end

describe Gori::RawJson do
  it "charges indentation at the maximum depth down to the last byte" do
    doc = "[" * 256 + "0" + "]" * 256
    ["  ", "\t", "", "☆"].each do |unit|
      expected = String.build do |io|
        256.times { |i| io << "[\n" << unit * (i + 1) }
        io << '0'
        255.downto(0) { |i| io << '\n' << unit * i << ']' }
      end
      Gori::RawJson.reindent(doc, unit, expected.bytesize).should eq(expected)
      Gori::RawJson.reindent(doc, unit, expected.bytesize - 1).should be_nil
    end
  end
end

describe "JSON display input slices" do
  it "reads an offset byte slice without modifying its storage" do
    doc = %({"v":[1,1.0,18446744073709551616],"v":"한글"})
    bytes = ("prefix" + doc + "suffix").to_slice.dup
    input = bytes[6, doc.bytesize]
    expected = Gori::RawJson.reindent(doc).should_not be_nil
    Gori::RawJson.reindent(input, "  ", expected.bytesize).should eq(expected)
    Gori::RawJson.reindent(input, "  ", expected.bytesize - 1).should be_nil
    input.should eq(doc.to_slice)
    input.fill(0_u8)
    expected.should contain("한글")
    Gori::RawJson.reindent(doc.to_slice).should eq(expected)
  end

  it "resumes the correct state after alternating nested objects and arrays" do
    json = %({"a":[{"b":[{},[],true]},false,{"c":1}],"d":[]})
    Gori::RawJson.valid?(json).should be_true
    Gori::RawJson.reindent(json.to_slice).should eq(JSON.parse(json).to_pretty_json)
    [%({"a":[{}:0]}), %([{"x":1},]), %({"x":[],"y":[0}]), %({"k":{} "x":1})].each do |broken|
      Gori::RawJson.valid?(broken).should be_false
      Gori::RawJson.reindent(broken.to_slice).should be_nil
    end
  end

  it "retains both nesting limits with a single stack" do
    json = ->(n : Int32) { %({"k":[) * n + "1" + "]}" * n }
    Gori::RawJson.reindent(json.call(128).to_slice).should_not be_nil
    Gori::RawJson.reindent(json.call(129).to_slice).should be_nil
    Gori::RawJson.valid?(json.call(256)).should be_true
    Gori::RawJson.valid?(json.call(257)).should be_false
  end
end
