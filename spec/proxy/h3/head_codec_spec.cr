require "../../spec_helper"

describe Gori::Proxy::H3::HeadCodec do
  it "projects HTTP/3 request pseudo-headers and preserves regular fields" do
    fields = [{":method", "GET"}, {":scheme", "https"}, {":authority", "example.test"},
              {":path", "/items"}, {"x-test", "one"}, {"x-test", "two"}]
    head = Gori::Proxy::H3::HeadCodec.synth_request(fields, "example.test")
    String.new(head).should eq("GET /items HTTP/3\r\nHost: example.test\r\nx-test: one\r\nx-test: two\r\n\r\n")
  end

  it "shows response trailers without turning a CRLF value into a new field" do
    fields = [{":status", "200"}, {"x-origin", "a\r\nset-cookie: injected=1"}]
    head = Gori::Proxy::H3::HeadCodec.synth_response(fields, ["grpc-status"])
    String.new(head).should eq("HTTP/3 200\r\nx-origin: a\\r\\nset-cookie: injected=1\r\nX-Gori-Trailers: grpc-status\r\n\r\n")
  end

  it "keeps a non-ASCII path while changing only the version" do
    fields = [{":method", "GET"}, {":path", "/안녕"}]
    head = Gori::Proxy::H3::HeadCodec.synth_request(fields, "example.test")
    String.new(head).starts_with?("GET /안녕 HTTP/3\r\n").should be_true
  end
end
