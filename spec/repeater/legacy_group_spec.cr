require "../support/unit"
require "../../src/gori/repeater/legacy_group"

private alias LegacyGroup = Gori::Repeater::LegacyGroup

# A session saved with the Repeater's old `%%%` syntax: what is recognized as one, and the
# requests `^R` offers to open in sub-tabs of their own.
describe Gori::Repeater::LegacyGroup do
  it "splits on a lone %%% line, LF or CRLF, blanks around it allowed" do
    LegacyGroup.split("GET /a HTTP/1.1\nHost: h\n\n%%%\nGET /b HTTP/1.1\nHost: h\n\n")
      .should eq(["GET /a HTTP/1.1\nHost: h\n\n", "GET /b HTTP/1.1\nHost: h\n\n"])
    LegacyGroup.split("GET /a HTTP/1.1\r\nHost: h\r\n\r\n%%%\r\nGET /b HTTP/1.1\r\nHost: h\r\n\r\n")
      .should eq(["GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "GET /b HTTP/1.1\r\nHost: h\r\n\r\n"])
    LegacyGroup.group?("GET /a HTTP/1.1\n\n  %%%\t\nGET /b HTTP/1.1\n\n").should be_true
  end

  it "keeps each body's own line endings and drops the newline that belongs to the separator" do
    text = "POST /a HTTP/1.1\r\nContent-Length: 6\r\n\r\nb1\r\nb2\r\n%%%\r\nPOST /b HTTP/1.1\nContent-Length: 5\n\nc1\nc2"
    LegacyGroup.split(text).should eq([
      "POST /a HTTP/1.1\r\nContent-Length: 6\r\n\r\nb1\r\nb2",
      "POST /b HTTP/1.1\nContent-Length: 5\n\nc1\nc2",
    ])
  end

  it "ends the head of a request that had no blank line of its own" do
    LegacyGroup.split("GET /a HTTP/1.1\r\nHost: h\r\n%%%\r\nGET /b HTTP/1.1\r\nHost: h")
      .should eq(["GET /a HTTP/1.1\r\nHost: h\r\n\r\n", "GET /b HTTP/1.1\r\nHost: h\r\n\r\n"])
  end

  it "skips an empty part, so a trailing separator is one request" do
    LegacyGroup.split("GET /a HTTP/1.1\n\n%%%\n\n%%%\nGET /b HTTP/1.1\n\n").not_nil!.size.should eq(2)
    LegacyGroup.split("GET /a HTTP/1.1\n\n%%%\n").should be_nil
  end

  it "reads %%% as a body's own text unless a request line follows it" do
    LegacyGroup.split("POST /a HTTP/1.1\r\n\r\nline1\r\n%%%\r\nline2").should be_nil
    LegacyGroup.split("POST /a HTTP/1.1\r\n\r\nab%%%cd\r\n").should be_nil
    LegacyGroup.split("POST /a HTTP/1.1\r\nX-Pct: %%% here\r\n\r\n").should be_nil
    LegacyGroup.split("GET /a HTTP/1.1\r\nHost: h\r\n\r\n").should be_nil
  end

  it "takes bytes that are not UTF-8" do
    text = String.new("POST /a HTTP/1.1\n\n\xff\n%%%\nPOST /\xfe HTTP/1.1\n\nx".to_slice)
    LegacyGroup.split(text).not_nil!.map(&.to_slice).should eq(
      ["POST /a HTTP/1.1\n\n\xff".to_slice, "POST /\xfe HTTP/1.1\n\nx".to_slice])
  end
end
