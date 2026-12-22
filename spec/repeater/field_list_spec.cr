require "../spec_helper"

private alias FL = Gori::Repeater::FieldList

private HOSTILE = [
  {":method", "GET"}, {":method", "POST"},
  {":path", "/ HTTP/1.1\r\nHost: x\r\n\r\nGET /admin"},
  {"foo", "bar\r\nTransfer-Encoding: chunked"},
  {"x\r\ntransfer-encoding", "chunked"},
  {"X-Upper ", "  lead\u0000 \"q\" \\ \u{2028} 한"},
  {"", ""}, {":scheme", "ftp"},
]

describe Gori::Repeater::FieldList do
  it "writes a document that reads back to the same fields and body, in order" do
    [nil, "a\r\nb\"\\".to_slice, Bytes[0x00, 0xff, 0x80, 0x0a]].each do |body|
      back = FL.parse(FL.new(HOSTILE, body).to_document)
      back.fields.should eq(HOSTILE)
      back.body.should eq(body)
    end
  end

  it "writes one field per line, with every control octet as an escape" do
    doc = FL.new(HOSTILE).to_document
    doc.lines.count(&.starts_with?("    [")).should eq(HOSTILE.size)
    doc.should_not contain('\r')
    doc.should_not contain('\u0000')
  end

  it "refuses to write a field no JSON string can hold, instead of scrubbing it" do
    bad = String.new(Bytes[0x61, 0xff])
    expect_raises(FL::Error, "not UTF-8") { FL.new([{"x", bad}]).to_document }
    expect_raises(FL::Error, "not UTF-8") { FL.new([{bad, "x"}]).to_document }
  end

  # Each of these would otherwise be a DIFFERENT request sent with no notice.
  it "refuses a document that does not say which request it is" do
    {
      %([[":method","GET"],)                                    => "not valid JSON",
      %("GET / HTTP/1.1")                                       => "expected a [[name,value]",
      %({"body":"x"})                                           => "expected a [[name,value]",
      %([])                                                     => "the field list is empty",
      %([["a","b"],["c"]])                                      => "field 2 must be a [name, value] pair",
      %([["content-length",5]])                                 => "field 1: the name and the value must both be strings",
      %({"fields":[["a","b"]],"bdy":"x"})                       => "unknown key \"bdy\"",
      %({"fields":[["a","b"]],"body":"x","body":"y"})           => "\"body\" appears twice",
      %({"fields":[["a","b"]],"fields":[["c","d"]]})            => "\"fields\" appears twice",
      %({"fields":[["a","b"]],"body":5})                        => "\"body\" must be a string",
      %({"fields":[["a","b"]],"body_base64":5})                 => "\"body_base64\" must be a string",
      %({"fields":[["a","b"]],"body_base64":"*"})               => "not valid base64",
      %({"fields":[["a","b"]],"body":"x","body_base64":"eA=="}) => "not both",
    }.each do |text, why|
      ex = expect_raises(FL::Error) { FL.parse(text) }
      ex.message.not_nil!.should contain(why), text
    end
  end

  it "reads a null body as no body, in either key" do
    FL.parse(%({"fields":[["a","b"]],"body":null})).body.should be_nil
    FL.parse(%({"fields":[["a","b"]],"body":"x","body_base64":null})).body.should eq("x".to_slice)
  end

  it "names the first method and path" do
    list = FL.new(HOSTILE)
    list.method.should eq("GET")
    list.path.should eq("/ HTTP/1.1\r\nHost: x\r\n\r\nGET /admin")
    FL.new([{"a", "b"}]).method.should be_nil
  end
end
