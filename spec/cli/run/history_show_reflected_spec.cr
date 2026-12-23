require "../../spec_helper"
require "json"

# `gori run show --reflected`: the engine behind the TUI's Reflected values view, as a section.
module Gori::CLI::Run
  def self.show_reflected_for_spec(d : Store::FlowDetail) : {String, JSON::Any}
    report = show_reflections(d, true).not_nil!
    {reflected_text(report), JSON.parse(show_json(d, true, true, [] of Store::WsMessage, reflected: report))}
  end
end

private def detail(request : String, body : String) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    id: 9_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "x.test", port: 443,
    target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", request.to_slice, nil,
    "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, body.to_slice)
end

describe "gori run show --reflected" do
  it "lists each place a value came back, and never the value" do
    text, json = Gori::CLI::Run.show_reflected_for_spec(
      detail("GET /?q=shoe%22%3Ex&sort=price HTTP/1.1\r\nHost: x.test\r\n\r\n", %(<p title="shoe&quot;&gt;x">shoe">x</p>)))
    text.should eq(<<-TEXT)
      === REFLECTED (q 2 · sort 0) ===
      body@10  q · attribute · HTML-encoded
      body@27  q · text · raw " >
      TEXT
    hits = json["reflected"]["hits"].as_a
    hits.map { |h| {h["part"], h["offset"], h["context"], h["state"], h["kept"]?.to_json} }
      .should eq([{"body", 10, "attribute", "encoded", "null"}, {"body", 27, "text", "raw", %(["\\"",">"])}])
    json["reflected"].to_json.should_not contain("shoe")
  end

  it "says when there was nothing to look for" do
    text, _ = Gori::CLI::Run.show_reflected_for_spec(detail("GET / HTTP/1.1\r\n\r\n", "x"))
    text.should eq("=== REFLECTED (nothing sent to look for) ===")
  end

  it "belongs to the reading views, and to the response" do
    Gori::CLI::Run.show_reflected_error(:text, false).should be_nil
    Gori::CLI::Run.show_reflected_error(:json, false).should be_nil
    Gori::CLI::Run.show_reflected_error(:har, false).not_nil!.should contain("--format har")
    Gori::CLI::Run.show_reflected_error(:text, true).not_nil!.should contain("--request-only")
  end
end
