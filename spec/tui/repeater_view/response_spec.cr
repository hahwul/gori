require "../../spec_helper"
require "../../support/memory_backend"
require "../../support/demo_descriptor"
require "base64"
require "file_utils"

include Gori::Tui

private PANE = Rect.new(0, 0, 120, 30)

private def drawn(view : RepeaterView) : MemoryBackend
  b = MemoryBackend.new(120, 30)
  view.render(Screen.new(b), PANE, focused: true)
  b
end

private def answered(body : String) : RepeaterView
  view = RepeaterView.new
  view.restore("https://h.test", "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
  view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, body.to_slice, nil, 1_i64))
  view.focus_pane(:response)
  view
end

describe "RepeaterView#request_scroll_view_at" do
  # The form stands where the head editor was, so the wheel over it moves the form.
  it "moves the gRPC FIELDS selection, and not the head behind the form" do
    dir = File.tempname("gori-protos-wheel")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "demo.desc"), Base64.decode(DEMO_DESC_B64))
    Gori::Protobuf::Schemas.apply(dir)
    head = "POST /demo.Users/GetUser HTTP/2\r\nHost: h.test\r\ncontent-type: application/grpc\r\nx-a: 1\r\nx-b: 2\r\n\r\n"
    row = Gori::Store::FlowRow.new(id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
      port: 443, target: "/demo.Users/GetUser", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
    names = "\n\u0002hi" * 6
    view = RepeaterView.new
    view.load_grpc(Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, Gori::Proxy::H2::Grpc.frame(false, names.to_slice), nil, nil))
    view.focus_pane(:request)
    view.toggle_grpc_fields.should be_true
    view.grpc_field_rows.size.should be > 3
    drawn(view)
    view.request_scroll_view_at(3, PANE, 20, 10)
    view.@grpc_field_sel.should eq(3)
    view.@editor.cy.should eq(0)
  ensure
    Gori::Protobuf::Schemas.clear
    FileUtils.rm_rf(dir) if dir
  end
end

# The hex dump and the whitespace view each hold a copy of the whole response.
describe "RepeaterView response byte copies" do
  it "holds the whitespace view's lines only while it is on and that response is shown" do
    view = answered("one\ttwo")
    view.reveal = true
    drawn(view).contains?("one→two").should be_true
    view.@reveal_lines.should_not be_nil
    view.@resp_hex_bytes.should be_nil # the lines are the copy it reads

    view.apply(Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, "a\tb".to_slice, nil, 1_i64))
    view.@reveal_lines.should be_nil
    drawn(view).contains?("a→b").should be_true
    view.reveal = false
    view.@reveal_lines.should be_nil
    drawn(view).contains?("a→b").should be_false
  end

  it "holds the hex dump's bytes only while the dump is on, whichever view was on beside it" do
    view = answered("one\ttwo")
    view.reveal = true
    drawn(view)
    view.toggle_resp_hex
    drawn(view).contains?("6f 6e 65 09").should be_true
    view.reveal = false # the dump still draws from its bytes
    view.@resp_hex_bytes.should_not be_nil
    drawn(view).contains?("6f 6e 65 09").should be_true
    view.reveal = true
    view.toggle_resp_hex
    view.@resp_hex_bytes.should be_nil
    drawn(view).contains?("one→two").should be_true
  end

  it "follows a stream that grows under the whitespace view" do
    view = answered("before")
    view.reveal = true
    drawn(view)
    live = Gori::Repeater::LiveBody.new
    view.live_begin(live)
    live.open("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice)
    live.append("data: a\tb\n\n".to_slice)
    view.live_tick.should be_true
    drawn(view).contains?("a→b").should be_true
  end
end
