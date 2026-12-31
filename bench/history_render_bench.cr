# Local History rendering only. No project, database or terminal I/O.
# Run the same harness on each revision with
# crystal run --release -Dwithout_http3 bench/history_render_bench.cr
require "../src/gori"

include Gori::Tui

private class HistoryTerminal
  def size : {Int32, Int32}
    {162, 50}
  end

  def set_cell(x, y, glyph, *, fg, bg, attr) : Bool
    true
  end

  def render : Nil
  end

  def sync : Nil
  end
end

private def sample(label, n = 150, &)
  5.times { yield }
  GC.collect
  times = [] of Float64
  bytes = [] of Float64
  5.times do
    allocated = GC.stats.total_bytes
    t = Time.instant
    n.times { yield }
    times << (Time.instant - t).total_microseconds / n
    bytes << (GC.stats.total_bytes - allocated) / n
  end
  puts "#{label.ljust(20)} #{times.sort[2].round(2)} us/op  #{bytes.sort[2].round} B/op"
end

private def history_rows(n, host = "example.test", port = 443)
  Array.new(n) do |i|
    id = (n - i).to_i64
    Gori::Store::FlowRow.new(id, 1_700_000_000_000_000_i64 + id * 1000, "https", "GET", host, port,
      "/items/#{id}/details", 200, 2048_i64 + id, Gori::Store::FlowState::Complete,
      duration_us: 10_000_i64 + id, content_type: "application/json; charset=utf-8")
  end
end

private def history(rows)
  view = HistoryView.new
  view.apply_search(HistoryView::SearchResult.new(rows, nil, false, nil))
  view
end

Gori::Settings.history_preview = false
Gori::Settings.history_time_format = "absolute"
backend = TermisuBackend.new(HistoryTerminal.new)
screen = Screen.new(backend)
wide = Rect.new(1, 1, 160, 48)
narrow = Rect.new(1, 1, 80, 24)
rows = history_rows(1000)
view = history(rows)
sample("wide") { view.render_list(screen, wide) }
sample("compact") { view.render_list(screen, narrow) }
sample("new view", 60) { history(rows).render_list(screen, wide) }
sample("scroll") do
  view.move_list(view.selected_index >= 999 ? -999 : 1)
  view.render_list(screen, wide)
end
view.set_view(Gori::SavedViews::View.new("1", "Recent", "method:GET or method:POST", "project"))
sample("saved view") { view.render_list(screen, wide) }
view.set_query("host:example.test (status:200 or status:204) path:items " * 8)
sample("long filter") { view.render_list(screen, wide) }
sample("filter + flush") do
  screen.fill(wide, Theme.bg)
  view.render_list(screen, wide)
  backend.flush
end
view = history(history_rows(1000, "long.subdomain.한글.example.test", 8443))
sample("fitted host") { view.render_list(screen, narrow) }
Gori::Settings.history_time_format = "relative"
sample("relative time") { view.render_list(screen, wide) }
Gori::Settings.history_time_format = "absolute"
view = history(history_rows(5000))
view.toggle_mark
sample("one mark") { view.render_list(screen, wide) }
view.mark_all
sample("all marked") { view.render_list(screen, wide) }
sample("mark count") { view.marked_hidden_count }

# Only supply the records a detail would display, leaving storage outside the measurement.
class Gori::Tui::HistoryView
  def bench_detail(detail : Gori::Store::FlowDetail)
    @detail = detail
  end
end

row = Gori::Store::FlowRow.new(500_i64, 1_700_000_000_000_000_i64, "https", "GET", "example.test", 443,
  "/items", 200, 4096_i64, Gori::Store::FlowState::Complete, response_size: 4000_i64,
  duration_us: 30_000_i64, content_type: "text/plain; charset=utf-8", advisory: ("A long display note 한글 " * 20).strip)
detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /items HTTP/1.1\r\nHost: example.test\r\n\r\n".to_slice, nil,
  "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n".to_slice, "sample text".to_slice)
view = history(rows)
view.bench_detail(detail)
Gori::Settings.history_split_detail = true
sample("detail rail", 1500) { view.rail_rows }
sample("detail narrow") { view.render_detail(screen, narrow) }
sample("detail split") { view.render_detail(screen, wide) }
sample("detail hit-test") { view.detail_pane_at(wide, 4, 1) }
