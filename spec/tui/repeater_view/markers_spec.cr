require "../../spec_helper"
require "../../support/memory_backend"
require "../../support/demo_descriptor"
require "base64"
require "file_utils"

include Gori::Tui

private URL = "http://x.oast.test"

private def tab(text : String, **opts) : RepeaterView
  view = RepeaterView.new
  view.restore("https://h.test", text, false, true, **opts)
  view.focus_pane(:request)
  view
end

describe "RepeaterView#insert_oast_payload" do
  it "lands at the caret of a plain request, lengths kept, one ^Z away" do
    view = tab("POST / HTTP/1.1\r\nHost: h.test\r\nContent-Length: 4\r\n\r\nu=1&")
    view.goto_request_line(5)
    view.edit_end
    view.insert_oast_payload(URL).should be_true
    view.request_text.should end_with("Content-Length: #{4 + URL.size}\r\n\r\nu=1&#{URL}")
    view.edit_undo
    view.request_text.should end_with("Content-Length: 4\r\n\r\nu=1&")
  end

  it "lands in MESSAGES, not in the handshake, while MESSAGES has the caret" do
    handshake = "GET /ws HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    view = tab(handshake, ws_messages: [Gori::Store::WsOutMessage.text("hi")])
    view.req_pane.should eq(:decoded)
    view.insert_oast_payload(URL).should be_true
    view.request_text.should eq(handshake)
    view.ws_out_messages.map { |m| String.new(m.payload) }.should eq(["#{URL}hi"])
    view.edit_undo
    view.ws_out_messages.map { |m| String.new(m.payload) }.should eq(["hi"])
  end

  it "lands in the DECODED payload, and so in the body that is sent" do
    body = %({"query":"query Q { a }"})
    head = "POST /graphql HTTP/1.1\r\nHost: h.test\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n"
    row = Gori::Store::FlowRow.new(id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
      port: 443, target: "/graphql", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    view = RepeaterView.new
    view.load_graphql(Gori::Store::FlowDetail.new(row, "HTTP/1.1", head.to_slice, body.to_slice, nil, nil),
      Gori::Graphql.from_flow("/graphql", head.to_slice, body.to_slice).not_nil!)
    view.toggle_req_pane
    view.insert_oast_payload(URL).should be_true
    sent = String.new(view.request_bytes)
    sent.should start_with("POST /graphql HTTP/1.1\r\n")
    JSON.parse(sent.split("\r\n\r\n", 2)[1])["query"].as_s.should start_with(URL)
  end

  it "inserts nothing where the request pane has no text caret" do
    plain = tab("GET / HTTP/1.1\r\nHost: h.test\r\n\r\n")
    plain.toggle_request_hex
    plain.insert_oast_payload(URL).should be_false

    dir = File.tempname("gori-protos-oast")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "demo.desc"), Base64.decode(DEMO_DESC_B64))
    Gori::Protobuf::Schemas.apply(dir)
    head = "POST /demo.Users/GetUser HTTP/2\r\nHost: h.test\r\ncontent-type: application/grpc\r\n\r\n"
    row = Gori::Store::FlowRow.new(id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
      port: 443, target: "/demo.Users/GetUser", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    message = Gori::Proxy::H2::Grpc.frame(false, Bytes[0x0A, 0x02, 0x68, 0x69])
    view = RepeaterView.new
    view.load_grpc(Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, message, nil, nil))
    view.focus_pane(:request)
    view.toggle_grpc_fields.should be_true
    before = view.request_bytes
    view.insert_oast_payload(URL).should be_false
    view.request_bytes.should eq(before)
    view.toggle_grpc_fields
    view.insert_oast_payload(URL).should be_true # the head editor is on screen again
  ensure
    Gori::Protobuf::Schemas.clear
    FileUtils.rm_rf(dir) if dir
  end
end
