require "./support/unit"
require "../src/gori/multipart"

private def parts(body : String | Bytes, boundary = "B") : {Array({Array(String), String}), Bool}
  out = [] of {Array(String), String}
  Gori::Multipart.each_part(body.to_slice, boundary) do |headers, content|
    out << {headers.map { |k, v| "#{k}=#{v.join('|')}" }, String.new(content)}
  end
  {out, true}
rescue MIME::Multipart::Error
  {out || [] of {Array(String), String}, false}
end

describe Gori::Multipart do
  it "yields each part's headers and its content, byte for byte" do
    body = "preamble\r\n--B \t\r\nA: 1\r\nA: 2\r\nC: x\r\n\r\none\r\n\r\ntwo\r\n--B\r\n\r\n\r\n--B\r\nD: only a head\r\n--B--\r\nepilogue"
    parts(body).should eq({[{["A=1|2", "C=x"], "one\r\n\r\ntwo"}, {[] of String, ""}, {["D=only a head"], ""}], true})
  end

  it "yields what came before the body stops being multipart, the cut part included" do
    parts("--B\r\n\r\none\r\n--B\r\nA: 1\r\n\r\ntw").should eq({[{[] of String, "one"}, {["A=1"], "tw"}], false})
    parts("--B\r\n\r\none\r\n--B text\r\n\r\ntwo\r\n--B--").should eq({[{[] of String, "one"}], false})
    parts("--B--").should eq({[] of {Array(String), String}, false})
    parts("no boundary").should eq({[] of {Array(String), String}, false})
  end

  it "refuses a head or a boundary no client writes" do
    parts("--B\r\nA: #{"x" * Gori::Multipart::MAX_HEAD}\r\n\r\none\r\n--B--").should eq({[] of {Array(String), String}, false})
    long = "-" * (Gori::Multipart::MAX_BOUNDARY + 1)
    parts("--#{long}\r\n\r\none\r\n--#{long}--", long)[1].should be_false
  end
end
