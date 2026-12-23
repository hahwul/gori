require "../../spec_helper"
require "../../support/memory_backend"

include Gori::Tui

private REQ  = "GET /?q=shoe%22%3Ex&sort=price HTTP/1.1\r\nHost: h.test\r\n\r\n"
private HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
private PAGE = %(<p>shoe&quot;&gt;x</p>\n<script>t = "shoe">x"</script>)

private def with_reflected(on : Bool = true, &)
  prev = Gori::Settings.show_reflected?
  Gori::Settings.show_reflected = on
  yield
ensure
  Gori::Settings.show_reflected = prev.not_nil!
end

private def answered(body : String = PAGE, wire : String? = nil) : RepeaterView
  view = RepeaterView.new
  view.restore("https://h.test", REQ, false, true)
  view.sent_request = {"https://h.test", REQ, false, true, nil, false}
  view.sent_wire = wire.try(&.to_slice)
  view.apply(Gori::Repeater::Result.new(HEAD.to_slice, body.to_slice, nil, 1000_i64))
  view.focus_pane(:response)
  view
end

private def drawn(view : RepeaterView) : MemoryBackend
  b = MemoryBackend.new(160, 20)
  view.render(Screen.new(b), Rect.new(0, 0, 160, 20))
  b
end

private def banded(b : MemoryBackend, color : Color) : Int32
  (0...20).sum { |y| (0...160).count { |x| b.bg_at(x, y) == color } }
end

describe "RepeaterView reflected values" do
  before_each { Gori::Settings.pretty_bodies_default = false }

  it "marks the response, names the view and counts each value" do
    with_reflected do
      b = drawn(answered)
      b.contains?("reflected").should be_true
      b.contains?("q 2 · sort 0").should be_true
      banded(b, ReflectMarks.raw_band).should eq("shoe\">x".size)
      banded(b, ReflectMarks.band).should eq("shoe&quot;&gt;x".size)
    end
  end

  it "draws nothing of it while off, or over a view of other lines" do
    with_reflected(false) do
      b = drawn(answered)
      b.contains?("reflected").should be_false
      banded(b, ReflectMarks.raw_band).should eq(0)
    end
    with_reflected do
      view = answered
      view.toggle_resp_hex
      b = drawn(view)
      b.contains?("reflected").should be_false
      b.contains?("q 2").should be_false
      view.response_search_hits("").should be_empty
    end
  end

  it "says what the mark under the caret is, and lists the marks for an empty find" do
    with_reflected do
      view = answered
      hits = view.response_search_hits("")
      hits.should eq([{3, 3}, {4, 13}])
      view.goto_response_line(hits[1][0] + 1, hits[1][1])
      drawn(view).contains?(%(2/2 q · script · raw " >)).should be_true
    end
  end

  # The editor holds the operator's next request by the time they look, and the wire is what
  # the server read.
  it "reads the request that was sent, not the one being typed" do
    with_reflected do
      view = answered("token-abc", wire: "GET /?q=token-abc HTTP/1.1\r\nHost: h.test\r\n\r\n")
      drawn(view).contains?("q 1").should be_true
      view.apply(Gori::Repeater::Result.new(HEAD.to_slice, PAGE.to_slice, nil, 1000_i64))
      drawn(view).contains?("q 2 · sort 0").should be_true # no wire of its own: the text it was sent from
    end
  end

  it "keeps each earlier send with the request it answered" do
    with_reflected do
      view = answered("token-abc", wire: "GET /?q=token-abc HTTP/1.1\r\nHost: h.test\r\n\r\n")
      view.sent_wire = REQ.to_slice
      view.apply(Gori::Repeater::Result.new(HEAD.to_slice, PAGE.to_slice, nil, 1000_i64))
      view.restore_send(view.send_history[0]).should be_nil
      drawn(view).contains?("q 1").should be_true
    end
  end
end
