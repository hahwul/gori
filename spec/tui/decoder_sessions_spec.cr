require "../support/unit"
require "../../src/gori/tui/decoder_sessions"

include Gori::Tui

# The per-project wire form of the Decoder tab's open sub-tabs. The value is a row in the
# project db, so the parser has to survive whatever ends up in that column — a corrupt row
# may cost the restored sub-tabs, never the tab itself.
describe Gori::Tui::DecoderSessions do
  it "round-trips sessions, omitting an unset name" do
    sessions = [{"in1", "base64", "first"}, {"in2", "hex > upper", ""}]
    raw = DecoderSessions.to_json(sessions)
    raw.includes?(%("name":"first")).should be_true
    raw.scan(%("name")).size.should eq(1) # the unnamed session writes no name field
    DecoderSessions.parse(raw).should eq(sessions)
  end

  describe ".merge" do
    a, b, c = {"a", "", ""}, {"b", "", ""}, {"c", "", ""}
    blank = {"", "", ""}

    it "writes this window's list, order included, when no other window wrote" do
      DecoderSessions.merge([a, b], [b, a, blank], [a, b]).should eq([b, a, blank])
    end

    it "keeps what another window added, edited or closed" do
      DecoderSessions.merge([] of DecoderSessions::Tuple3, [a, blank], [b]).should eq([b, a])
      DecoderSessions.merge([a, b], [a, b, c], [a]).should eq([a, c])
      DecoderSessions.merge([a], [b], [c]).should eq([c, b])
    end

    it "closes one of two equal sub-tabs, not both" do
      DecoderSessions.merge([a, a], [a], [a, a, b]).should eq([a, b])
    end
  end

  it "keeps a blank session (an empty sub-tab is a real sub-tab)" do
    DecoderSessions.parse(DecoderSessions.to_json([{"", "", ""}])).should eq([{"", "", ""}])
  end

  it "yields nothing for malformed JSON, a non-array, or non-object entries" do
    DecoderSessions.parse("{{not json").should be_empty
    DecoderSessions.parse(%({"input":"x"})).should be_empty
    DecoderSessions.parse("[1,\"two\",null]").should be_empty
    DecoderSessions.parse("").should be_empty
  end

  it "defaults missing fields to empty rather than dropping the session" do
    DecoderSessions.parse(%([{"chain":"md5"},{"input":"x"},{}]))
      .should eq([{"", "md5", ""}, {"x", "", ""}, {"", "", ""}])
  end

  it "reads the legacy settings.json object shape unchanged (the migration is a copy)" do
    legacy = %([{"input":"tok","chain":"base64-decode > json","name":"jwt"}])
    DecoderSessions.parse(legacy).should eq([{"tok", "base64-decode > json", "jwt"}])
  end

  it "skips unknown nested values and preserves last-key and non-string defaults" do
    raw = %([null,["skip"],{"input":"x","input":1,"other":[{"name":"bad"}],"chain":{},"name":"한글"},{}])
    DecoderSessions.parse(raw).should eq([{"", "", "한글"}, {"", "", ""}])
  end

  it "rejects an incomplete session list as a unit and rejects trailing data" do
    [%([{"input":"first"},), %([{"input":"first"}]{}), %([{"name":[,]}]), %([{},]), %([{}})].each do |raw|
      DecoderSessions.parse(raw).should be_empty
    end
  end

  it "keeps the first field of a valid tab following a non-object" do
    raw = %([null,{"input":"a"},[{"ignored":1}],{"name":"b"},false,{"chain":"upper"}])
    DecoderSessions.parse(raw).should eq([{"a", "", ""}, {"", "", "b"}, {"", "upper", ""}])
  end
end
