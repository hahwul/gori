require "../../spec_helper"
require "json"

# `gori run show --headers-only` / `--max-body` (#1119). The compact view is the heads and the
# capped bodies; everything DERIVED from a body is left out, and a transcript's count stays so
# its absence never reads as "there was none".
module Gori::CLI::Run
  def self.show_cap_json_for_spec(detail : Store::FlowDetail, cap : BodyCap,
                                  ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage) : JSON::Any
    JSON.parse(show_json(detail, true, true, ws_msgs, cap))
  end

  def self.read_show_ws_for_spec(store, detail, cap, match = nil, redacting = false)
    frames, count = read_show_ws(store, detail, match, cap, redacting: redacting)
    doc = JSON.parse(show_json(detail, true, true, frames, cap, ws_count: count))
    {frames, doc["ws_messages"]?}
  end
end

private def cap_detail(request_head : String, response_head : String, response_body : String) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    id: 9_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "x.test", port: 443,
    target: "/", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", request_head.to_slice, nil,
    response_head.to_slice, response_body.to_slice)
end

# A JWT in the request, so the full view has a decoded section to leave out.
private JWT_REQ = "GET / HTTP/1.1\r\nHost: x.test\r\nAuthorization: Bearer " \
                  "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJl\r\n\r\n"

describe "gori run show — --headers-only / --max-body (#1119)" do
  it "counts selected messages without loading the transcript unless redaction needs it" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "https", host: "ws.test", port: 443, method: "GET",
        target: "/", http_version: "HTTP/1.1", head: "GET / HTTP/1.1\r\nHost: ws.test\r\n\r\n".to_slice,
        body: nil, source: Gori::FlowSource::Kind::Proxy))
      detail = store.get_flow(id).not_nil!
      omit = Gori::CLI::Run::BodyCap.new(omit: true)
      Gori::CLI::Run.read_show_ws_for_spec(store, detail, omit)[1].should be_nil
      store.insert_ws_message(id, "in", 1, "first".to_slice)
      store.insert_ws_message(id, "out", 1, "second".to_slice)
      match = Gori::QL.ws_match("ws:second").not_nil!
      {omit, Gori::CLI::Run::BodyCap.new(max: 8)}.each do |cap|
        frames, summary = Gori::CLI::Run.read_show_ws_for_spec(store, detail, cap)
        frames.should be_empty
        summary.not_nil!["count"].as_i.should eq(2)
        frames, summary = Gori::CLI::Run.read_show_ws_for_spec(store, detail, cap, match)
        frames.should be_empty
        summary.not_nil!["count"].as_i.should eq(1)
        summary.not_nil!["omitted"].as_bool.should be_true
        frames, _ = Gori::CLI::Run.read_show_ws_for_spec(store, detail, cap, match, redacting: true)
        frames.map(&.payload).should eq(["second".to_slice])
      end
    end
  end

  it "reports the full SSE count even above the parser limit in count-only mode" do
    count = Gori::Sse::MAX_EVENTS + 1
    detail = cap_detail("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n",
      "data\n\n" * count)
    sse = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new(omit: true))["sse_events"]
    sse["count"].as_i.should eq(count)
    sse["omitted"].as_bool.should be_true
    sse["events"]?.should be_nil
  end

  it "applies only to the text and json views" do
    omit = Gori::CLI::Run::BodyCap.new(omit: true)
    Gori::CLI::Run.show_cap_error(:text, omit).should be_nil
    Gori::CLI::Run.show_cap_error(:json, omit).should be_nil
    Gori::CLI::Run.show_cap_error(:raw, omit).not_nil!.should contain("--format raw")
    Gori::CLI::Run.show_cap_error(:har, Gori::CLI::Run::BodyCap.new(max: 1)).not_nil!.should contain("--max-body")
    Gori::CLI::Run.show_cap_error(:curl, Gori::CLI::Run::BodyCap.new).should be_nil
  end

  it "omits the bodies and the decoded views, and keeps the heads" do
    detail = cap_detail(JWT_REQ, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", "hello world")
    full = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new)
    full["jwt"]?.should_not be_nil

    j = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new(omit: true))
    j["jwt"]?.should be_nil
    j["request"]["head"].as_s.should contain("Authorization: Bearer")
    body = j["response"]["body"]
    {body["omitted"].as_bool, body["size"].as_i}.should eq({true, 11})
    body["text"]?.should be_nil
  end

  it "cuts each body under --max-body" do
    detail = cap_detail(JWT_REQ, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n", "hello world")
    body = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new(max: 5))["response"]["body"]
    {body["text"].as_s, body["size"].as_i, body["shown_size"].as_i}.should eq({"hello", 11, 5})
  end

  it "preserves escaped text, binary bodies and lossy frame bytes in JSON" do
    payload = "한글 🎵 \"quoted\"\\\n\0"
    bad = (payload + "\xff").to_slice
    detail = cap_detail("GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n", String.new(bad))
    cap = Gori::CLI::Run::BodyCap.new(max: payload.bytesize)
    body = Gori::CLI::Run.show_cap_json_for_spec(detail, cap)["response"]["body"]
    body["text"].as_s.should eq(payload)
    body["encoding"].as_s.should eq("text")
    body["truncated"].as_bool.should be_true

    msgs = [
      Gori::Store::WsMessage.new(1_i64, 9_i64, nil, 0_i64, "out", 1, payload.to_slice),
      Gori::Store::WsMessage.new(2_i64, 9_i64, nil, 0_i64, "in", 1, bad),
    ]
    full = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new, msgs)
    Base64.decode(full["response"]["body"]["base64"].as_s).should eq(bad)
    frames = full["ws_messages"]["messages"].as_a
    frames[0]["text"].as_s.should eq(payload)
    frames[0]["base64"]?.should be_nil
    frames[1]["text"].as_s.should eq(payload + "�")
    Base64.decode(frames[1]["base64"].as_s).should eq(bad)
  end

  it "names a transcript's count instead of printing it" do
    detail = cap_detail("GET /ws HTTP/1.1\r\nHost: x.test\r\n\r\n", "HTTP/1.1 101 Switching Protocols\r\n\r\n", "")
    msgs = [Gori::Store::WsMessage.new(1_i64, 9_i64, nil, 0_i64, "out", 1, "hi".to_slice)]
    ws = Gori::CLI::Run.show_cap_json_for_spec(detail, Gori::CLI::Run::BodyCap.new(omit: true), msgs)["ws_messages"]
    {ws["count"].as_i, ws["omitted"].as_bool}.should eq({1, true})
    ws["messages"]?.should be_nil

    sse_body = String.build { |io| 3.times { |i| io << "data: e#{i}\n\n" } }
    sse_detail = cap_detail("GET / HTTP/1.1\r\nHost: x.test\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n", sse_body)
    sse = Gori::CLI::Run.show_cap_json_for_spec(sse_detail, Gori::CLI::Run::BodyCap.new(max: 4))["sse_events"]
    {sse["count"].as_i, sse["omitted"].as_bool}.should eq({3, true})
  end
end
