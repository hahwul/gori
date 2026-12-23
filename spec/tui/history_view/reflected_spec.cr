require "../../spec_helper"
require "../../support/memory_backend"

include Gori::Tui

private PAGE = %(<p>shoe&quot;&gt;x</p>\n<script>t = "shoe">x"</script>)

private def reflect_flow(store) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
    method: "GET", target: "/?q=shoe%22%3Ex&sort=price", http_version: "HTTP/1.1",
    head: "GET /?q=shoe%22%3Ex&sort=price HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
    body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice,
    body: PAGE.to_slice, content_type: "text/html"))
  id
end

private def with_view(split : Bool, w : Int32, &)
  prev = {Gori::Settings.show_reflected?, Gori::Settings.history_split_detail?}
  Gori::Settings.show_reflected = true
  Gori::Settings.history_split_detail = split
  with_store do |store|
    reflect_flow(store)
    view = HistoryView.new
    view.reload(store)
    view.render_list(Screen.new(MemoryBackend.new(w, 30)), Rect.new(0, 0, w, 30))
    view.open_detail(store).should be_true
    yield view
  end
ensure
  prev.try { |p| Gori::Settings.show_reflected, Gori::Settings.history_split_detail = p }
end

private def drawn(view : HistoryView, w : Int32) : MemoryBackend
  b = MemoryBackend.new(w, 31)
  view.render_detail(Screen.new(b), Rect.new(0, 0, w, 30))
  b
end

private def banded(b : MemoryBackend, w : Int32, color : Color) : Int32
  (0...31).sum { |y| (0...w).count { |x| b.bg_at(x, y) == color } }
end

describe "HistoryView reflected values" do
  it "marks the response pane only, and names the view beside the mode" do
    with_view(split: false, w: 110) do |view|
      b = drawn(view, 110)
      b.contains?("REFLECTED").should be_false
      banded(b, 110, ReflectMarks.raw_band).should eq(0)

      view.detail_pane_advance(1).should be_true
      view.detail_pane.should eq(:response)
      b = drawn(view, 110)
      b.contains?("REFLECTED").should be_true
      b.contains?("q 2 · sort 0").should be_true
      banded(b, 110, ReflectMarks.raw_band).should eq("shoe\">x".size)
      view.detail_search_hits("").size.should eq(2)

      view.toggle_detail_hex
      b = drawn(view, 110)
      b.contains?("REFLECTED").should be_false
      view.detail_search_hits("").should be_empty
    end
  end

  # The border under an unsplit pane is full of the exchange's facts at 80 columns.
  it "names the mark under the caret over the facts on a narrow border" do
    with_view(split: false, w: 60) do |view|
      view.detail_pane_advance(1).should be_true
      drawn(view, 60).row(30).should_not contain("q 2")
      line, cx = view.detail_search_hits("")[1]
      view.goto_detail_line(line + 1, cx)
      row = drawn(view, 60).row(30)
      row.should contain(%(… 2/2 q · script · raw " >))
      row.should contain("200 · ")
    end
  end

  it "marks the response beside a focused request" do
    with_view(split: true, w: 150) do |view|
      view.detail_pane.should eq(:request)
      b = drawn(view, 150)
      banded(b, 150, ReflectMarks.raw_band).should eq("shoe\">x".size)
      b.contains?("q 2 · sort 0").should be_true
    end
  end
end
