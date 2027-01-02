# Terminal rendering without a TTY or project. Run the same file on each
# revision with crystal run --release -Dwithout_http3 bench/tui_render_bench.cr
require "../src/gori"

include Gori::Tui

# Exercise the production front/back grids, excluding terminal I/O.
private class Sink
  getter calls = 0

  def size : {Int32, Int32}
    {160, 48}
  end

  def set_cell(x, y, glyph, *, fg, bg, attr) : Bool
    @calls += 1
    true
  end

  def render : Nil
  end

  def sync : Nil
  end
end

private def measure(label, n = 150, &)
  GC.collect
  5.times { yield }
  times = [] of Float64
  bytes = [] of Float64
  5.times do
    allocated = GC.stats.total_bytes
    t = Time.instant
    n.times { yield }
    times << (Time.instant - t).total_microseconds / n
    bytes << (GC.stats.total_bytes - allocated) / n
  end
  puts "#{label.ljust(20)} #{times.sort[2].round(3)} us/op  #{bytes.sort[2].round} B/op"
end

term = Sink.new
backend = TermisuBackend.new(term)
screen = Screen.new(backend)
row = Rect.new(0, 0, 120, 1)
card = Rect.new(2, 2, 148, 40)
crumb = Frame::Crumb.new("Notes", "한글 notes " * 80, "1/5")
choices = ["Light", "Dark", "System"]
long = ["Default", "여러 가지 선택 " * 1000]
widths = Array.new(2000, 14)
labels = Array.new(300) { |i| "#{i + 1}:Project planning notes number #{i} #todo" }
hidden = (0...275).to_set
hints = HintRow.new
8.times { |i| hints.add("Ctrl+#{i}", "Action #{i}", compact: "^#{i}", compact_action: "Go") }
segments = Ansi.parse("CPU \e[32m20%\e[m " * 50)
ascii = "sample row " * 12
backend.flush
measure("idle flush", 1000) { backend.flush }
tick = false
measure("clock cell", 1000) do
  tick = !tick
  screen.cell(140, 0, tick ? '0' : '1', Theme.text)
  backend.flush
end
measure("ASCII grid") do
  40.times { |y| screen.text(0, y, ascii, Theme.text) }
  backend.flush
end
measure("card + dividers") do
  Frame.card(screen, card, "Project")
  5.times { |i| Frame.tee_divider(screen, card, 5 + i * 4) }
  backend.flush
end
measure("breadcrumb", 500) { Frame.crumb(screen, card, crumb) }
measure("options", 20_000) { Frame.option_cycle(screen, 0, 0, 60, Theme.bg, "Theme", choices, 1, true) }
measure("narrow options", 20) { Frame.option_cycle(screen, 0, 0, 20, Theme.bg, "Theme", long, 0, false) }
measure("top bar", 5_000) do
  Chrome.render_top_bar(screen, row, project: "Project", listen: "local", scope: "scope:off", unread: 3, session: "notes", agents: "team")
end
measure("numbered menu", 10_000) { Chrome.render_menu(screen, row, active_tab: :notes, focused: true, numbered: true) }
measure("scroll 2000", 30) { Chrome.scroll_start(widths, 1999, 120) }
measure("300 tabs", 30) { Chrome.render_tab_strip(screen, row, labels, 299, true) }
measure("filtered tabs", 30) { Chrome.render_tab_strip(screen, row, labels, 290, false, hidden: hidden) }
measure("fit hints", 50_000) { hints.fit(56) }
measure("footer", 10_000) { Chrome.render_status(screen, row, focus: "BODY", hints: hints, time: "12:00", resource: "CPU 1%") }
measure("status line", 5_000) { Chrome.render_statusline(screen, row, segments) }
puts "terminal writes: #{term.calls}"

# Exercise the same viewport on repeated paints and one-row scrolls.
{"short" => "Saved project settings", "long" => "Updated  settings\n프로젝트 " * 120}.each do |label, message|
  activity = ActivityView.new
  1000.times do |i|
    id = (1000 - i).to_i64
    activity.activity_rows << Gori::Store::EventRow.new(id, 1_700_000_000_000_000_i64 + id * 1_000_000,
      "config", "edit", "info", "#{id} #{message}", actor: "tui")
  end
  measure("activity #{label}") { activity.render(screen, card, focused: true) }
  measure("scroll #{label}") do
    activity.activity_select(1)
    activity.render(screen, card, focused: true)
  end
end
