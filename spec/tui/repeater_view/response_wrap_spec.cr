require "../../spec_helper"
require "../../support/memory_backend"

include Gori::Tui

private PANE = Rect.new(0, 0, 120, 30)
private LEFT = 60 # the first column of the RESPONSE half

private def drawn(view : RepeaterView) : MemoryBackend
  b = MemoryBackend.new(120, 30)
  view.render(Screen.new(b), PANE, focused: true)
  b
end

private def result(body : String) : Gori::Repeater::Result
  head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice
  Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1200_i64)
end

private def plain(*bodies : String) : RepeaterView
  view = RepeaterView.new
  view.restore("https://h.test", "GET / HTTP/1.1\r\nHost: h.test\r\n\r\n", false, true)
  bodies.each { |body| view.apply(result(body)) }
  view.focus_pane(:response)
  view
end

# Tabs are where the two measures part: one column drawn raw, one marker revealed, but a control
# character, a CR and a wide cluster each have their own rule too.
private TABBED = (1..40).map { |i| "k#{i}:\t\t#{i},\u{1}" }.join + "한글"

private def websocket(pane : Symbol) : RepeaterView
  handshake = "GET /ws HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
              "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
  view = RepeaterView.new
  view.restore("wss://h.test", handshake, false, true, ws_messages: [Gori::Store::WsOutMessage.text("hi")])
  view.apply_ws(Gori::Repeater::WsEngine::Result.new("HTTP/1.1 101 Switching Protocols\r\nX-Long: #{TABBED}\r\n\r\n".to_slice,
    Array.new(4) { Gori::Repeater::WsEngine::Message.new("in", 1, TABBED.to_slice) }, 1000_i64, upgraded: true))
  view.focus_pane(:response)
  view.toggle_resp_pane unless view.resp_pane == pane
  view
end

private def grpc : RepeaterView
  head = "POST /a.B/C HTTP/2\r\nHost: h.test\r\ncontent-type: application/grpc\r\n\r\n"
  row = Gori::Store::FlowRow.new(id: 1_i64, created_at: 0_i64, scheme: "https", method: "POST", host: "h.test",
    port: 443, target: "/a.B/C", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  view = RepeaterView.new
  view.load_grpc(Gori::Store::FlowDetail.new(row, "HTTP/2", head.to_slice, Gori::Proxy::H2::Grpc.frame(false, Bytes[8, 1]), nil, nil))
  answer = "HTTP/2 200\r\ncontent-type: application/grpc\r\nx-long: #{TABBED}\r\n\r\n".to_slice
  body = Gori::Proxy::H2::Grpc.frame(false, Bytes[0x0A, TABBED.bytesize.to_u8! & 0x7f | 0x80, (TABBED.bytesize >> 7).to_u8] + TABBED.to_slice)
  view.apply(Gori::Repeater::Result.new(answer, body, Gori::Proxy::Codec::Http1.parse_response_head(answer), 1_i64))
  view.focus_pane(:response)
  view
end

private def diff : RepeaterView
  view = plain("same\n#{TABBED}\nend", "same\n#{TABBED.sub("k9", "K9")}\nend")
  view.toggle_resp_mode
  view
end

# What the RESPONSE half shows, where its caret is, and what a copy takes, after each gesture.
private def walk(view : RepeaterView, reveal : Bool) : Array({Array(Array(String)), Array(Array(Color)), String})
  drawn(view)
  view.reveal = reveal
  frames = [] of {Array(Array(String)), Array(Array(Color)), String}
  shoot = -> do
    b = drawn(view)
    frames << {b.cluster_grid.map(&.[LEFT..]), b.bg_grid.map(&.[LEFT..]), view.pane_copy_text}
  end
  shoot.call
  (0...30).each do |y|
    text = drawn(view).row(y)[LEFT..]
    next if text.includes?('─') || !text.matches?(/[a-z]/)
    [LEFT + 9, LEFT + 31].each do |x|
      view.resp_click_to_cursor(PANE, x, y)
      shoot.call
    end
    view.resp_drag_to_cursor(PANE, LEFT + 17, y + 1)
    shoot.call
  end
  3.times { view.resp_move(1, 0); shoot.call }
  view.resp_line_edge(1)
  shoot.call
  view.resp_scroll_view(2)
  shoot.call
  frames
end

describe "RepeaterView response rows under the whitespace view" do
  before_each { Gori::Settings.pretty_bodies_default = false }

  {
    "a diff"                 => -> { diff },
    "a WebSocket transcript" => -> { websocket(:transcript) },
    "a WebSocket handshake"  => -> { websocket(:handshake) },
    "a gRPC transcript"      => -> { grpc },
  }.each do |name, make|
    [true, false].each do |wrap|
      it "is not what #{name} draws, measures or copies (wrap #{wrap ? "on" : "off"})" do
        previous = Gori::Settings.wrap_lines?
        Gori::Settings.wrap_lines = wrap
        off = walk(make.call, false)
        on = walk(make.call, true)
        on.size.should eq(off.size)
        off.size.should be > 6 # some row was there to click
        on.zip(off).each { |a, b| a.should eq(b) }
      ensure
        Gori::Settings.wrap_lines = previous if !previous.nil?
      end
    end
  end

  it "keeps the scroll of a pane it does not draw, and starts a response at its top" do
    view = websocket(:transcript)
    drawn(view)
    view.resp_scroll_view(5)
    at = {view.@scroll, view.@scroll_sub}
    at.should_not eq({0, 0})
    view.reveal = true
    {view.@scroll, view.@scroll_sub}.should eq(at)

    view = plain((1..80).join('\n'))
    drawn(view)
    view.resp_scroll_view(20)
    view.reveal = true
    view.@scroll.should eq(0)
  end

  it "puts the caret under the pointer on a diff row and on a plain response" do
    [false, true].each do |reveal|
      [diff, plain(TABBED)].each do |view|
        view.reveal = reveal
        y = (0...30).find! { |row| drawn(view).row(row)[LEFT..].includes?("k2:") }
        x = drawn(view).row(y).index("k2:", LEFT).not_nil!
        view.resp_click_to_cursor(PANE, x, y)
        b = drawn(view)
        (LEFT...119).select { |col| b.bg_at(col, y) == Theme.accent_bg }.should eq([x])
        b.grid[y][x].should eq('k')
      end
    end
  end
end

describe "RepeaterView response caret after another answer" do
  before_each { Gori::Settings.pretty_bodies_default = false }
  long = (1..50).map { |i| "line #{i}" }.join('\n')
  carets = ->(view : RepeaterView) do
    b = drawn(view)
    (0...30).sum { |y| b.row(y)[LEFT..].includes?('─') ? 0 : (LEFT...120).count { |x| b.bg_at(x, y) == Theme.accent_bg } }
  end

  [true, false].each do |wrap|
    it "comes back inside a shorter one (wrap #{wrap ? "on" : "off"})" do
      previous = Gori::Settings.wrap_lines?
      Gori::Settings.wrap_lines = wrap
      view = plain(long)
      drawn(view)
      view.resp_buffer_edge(1)
      carets.call(view).should eq(1)
      view.apply(result("short"))
      carets.call(view).should eq(1)
      view.pane_copy_text.should eq("short")
      view.resp_cursor.cx.should eq(5)
    ensure
      Gori::Settings.wrap_lines = previous if !previous.nil?
    end
  end

  it "stays where it was while the new answer still has that place, selection and all" do
    view = plain(long)
    drawn(view)
    view.resp_move(6, 0)
    view.resp_move(1, 3, selecting: true)
    at = {view.resp_cursor.cy, view.resp_cursor.cx}
    copied = view.pane_copy_text
    view.apply(result("#{long}\nmore"))
    drawn(view)
    {view.resp_cursor.cy, view.resp_cursor.cx}.should eq(at)
    view.pane_copy_text.should eq(copied)
  end

  it "comes back inside a shorter transcript, past send and diff" do
    view = plain(long, "tiny")
    view.resp_buffer_edge(1)
    view.toggle_resp_mode
    drawn(view)
    view.resp_buffer_edge(1) # the diff has the long answer's lines too
    view.toggle_resp_mode
    carets.call(view).should eq(1)
    view.pane_copy_text.should eq("tiny")

    ws = websocket(:transcript)
    drawn(ws)
    ws.resp_buffer_edge(1)
    ws.apply_ws(Gori::Repeater::WsEngine::Result.new("HTTP/1.1 101 S\r\n\r\n".to_slice,
      [] of Gori::Repeater::WsEngine::Message, 1_i64, upgraded: true))
    carets.call(ws).should eq(1)
    ws.pane_copy_text.should_not be_empty
  end
end
