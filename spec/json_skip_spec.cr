require "./support/unit"
require "../src/gori/json_skip"

# Reads a document, stepping over every value whose bit is set in `mask` (values numbered as they
# are met, those inside a skipped one not at all), and notes every key and scalar it reads.
private class Reader
  getter seen = [] of String
  getter values = 0

  def initialize(@mask : Int32)
  end

  def parser(pull : JSON::PullParser, path : String = "") : self
    if skip?
      pull.skip
      return self
    end
    case pull.kind
    when .begin_object?
      pull.read_object { |key| note("#{path}.#{key}"); parser(pull, "#{path}.#{key}") }
    when .begin_array?
      at = 0
      pull.read_array do
        parser(pull, "#{path}[#{at}]")
        at += 1
      end
    when .string?
      note("#{path}=#{pull.read_string}")
    when .int?, .float?
      note("#{path}=#{pull.raw_value}")
      pull.read_next
    when .bool?
      note("#{path}=#{pull.read_bool}")
    else
      pull.read_null # raises on anything else, such as the end of a broken document
      note("#{path}=")
    end
    self
  end

  # The same off a tree, which has no parser to confuse.
  def tree(node : JSON::Any, path : String = "") : self
    return self if skip?
    case raw = node.raw
    when Hash  then raw.each { |key, value| note("#{path}.#{key}"); tree(value, "#{path}.#{key}") }
    when Array then raw.each_with_index { |value, at| tree(value, "#{path}[#{at}]") }
    else            note("#{path}=#{raw}")
    end
    self
  end

  private def note(text : String) : Nil
    @seen << text
  end

  private def skip? : Bool
    @values += 1
    @mask.bit(@values - 1) == 1
  end
end

describe "JSON::PullParser#skip" do
  it "leaves the rest of the document readable, whichever values are skipped" do
    values = [%(1), %(-1.5), %(true), %(null), %("s"), %({}), %([]), %({"a":"b"}), %(["c","d"]),
              %([{"q":"r"}]), %([["t"]]), %({"a":{"z":"y"},"b":["w"]})]
    values.each do |first|
      values.each do |second|
        ["[#{first},#{second}]", "[ #{first} ,\n #{second} , #{second} ]", "[[#{first}],#{second}]",
         %({"k":#{first},"l":#{second}}), %([{"k":#{first}},#{second}]), %({"o":["p",#{first},#{second}],"m":"n"}),
        ].each do |doc|
          tree = JSON.parse(doc)
          all = Reader.new(0).tree(tree).values
          # Any one value, and any two: what a skip spoils is the value right after it.
          masks = (0...all).flat_map { |i| (i...all).map { |j| 1 << i | 1 << j } }
          masks.each do |mask|
            want = Reader.new(mask).tree(tree).seen
            pull = JSON::PullParser.new(doc)
            got = Reader.new(mask).parser(pull).seen
            got.should eq(want), "#{doc} mask #{mask.to_s(2)}: #{got}"
            pull.kind.eof?.should be_true, doc
          end
        end
      end
    end
  end

  it "still refuses bad syntax in and after what it skips" do
    [%([1,{id:1}]), %([1,{"id" 1}]), %([1,{"id":1]), %([{"a":},1]), %([1,{,}]), %([1,{"id"]), %([1,["a),
     %([1,[,"a"]]), %([1,["a"}])].each do |doc|
      expect_raises(JSON::ParseException) { Reader.new(2).parser(JSON::PullParser.new(doc)) }
      expect_raises(JSON::ParseException) { Reader.new(6).parser(JSON::PullParser.new(doc)) }
    end
  end
end
