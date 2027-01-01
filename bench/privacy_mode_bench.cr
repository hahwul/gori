# In-memory frames including the terminal diff. No project, I/O or database.
# crystal run --no-debug bench/privacy_mode_bench.cr
require "../src/gori"

include Gori::Tui

private class PrivacyTerminal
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

private def rows(count : Int32)
  view = HistoryView.new
  count.times do |i|
    view.rows << Gori::Store::FlowRow.new(i.to_i64, 1_i64, "https", "GET",
      "host-#{i}.test", 443, "/private/#{i}?key=hidden", 200, 2048_i64,
      Gori::Store::FlowState::Complete, 1536_i64, 12500_i64, "application/json")
  end
  view
end

private def sample(label : String, count = 500, &)
  10.times { yield }
  GC.collect
  times = Array(Float64).new(count)
  before = GC.stats.total_bytes
  count.times do
    start = Time.instant
    yield
    times << (Time.instant - start).total_microseconds
  end
  allocated = (GC.stats.total_bytes - before) / count
  times.sort!
  puts "#{label.ljust(24)} median #{times[count // 2].round(2)} µs  p95 #{times[count * 95 // 100].round(2)} µs  #{allocated.round} B/frame"
end

backend = TermisuBackend.new(PrivacyTerminal.new)
screen = Screen.new(backend)
registry = Gori::Verb::Registry.new
Gori::Verbs.register_core(registry)

{100, HistoryView::MAX_ROWS}.each do |count|
  history = rows(count)
  privacy = PrivacyMode.new(registry, true)
  privacy.toggle
  sample("stationary #{count}") do
    privacy.render(screen, history, "private", 10, nil)
    backend.flush
  end
  sample("scroll #{count}") do
    history.select_row((history.selected + 1) % count)
    privacy.render(screen, history, "private", 10, nil)
    backend.flush
  end
  sample("page jumps #{count}") do
    history.select_row((history.selected + 45) % count)
    privacy.render(screen, history, "private", 10, nil)
    backend.flush
  end
end
