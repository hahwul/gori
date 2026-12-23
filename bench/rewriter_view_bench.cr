# Isolate list painting from sample processing, storage and terminal I/O.
# Compare identical builds on the same host with this file on both revisions.
# crystal run --no-debug bench/rewriter_view_bench.cr
require "../src/gori"
require "../spec/support/memory_backend"

include Gori::Tui

view = RewriterView.new
editor = TextArea.new("")
pane = ReadPane.new(wrap: true)
large = "label" * 20_000
puts "columns,field_bytes,us_per_frame,allocated_bytes_per_frame"
# At 18 columns the badges fill the available space. At 80 the
# description is visible. The short case controls for fixed draw costs.
{ {18, large}, {80, large}, {80, "short"} }.each do |width, field|
  rect = Rect.new(2, 0, width, 9)
  screen = Screen.new(MemoryBackend.new(100, 9))
  rules = Array.new(6) do |i|
    Gori::Store::MatchRule.new(i.to_i64, true, Gori::Store::RuleTarget::Request,
      Gori::Store::RulePart::Head, "a", field, name: "테스트")
  end
  draw = -> { view.render(screen, rect, rules, 0, 0, rules.size, :list, true, editor, pane) }
  3.times { draw.call }
  times = [] of Float64
  bytes = [] of UInt64
  5.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { 100.times { draw.call } }
    times << elapsed.total_microseconds / 100
    bytes << (GC.stats.total_bytes - before) // 100
  end
  puts "#{width},#{field.bytesize},#{times.sort[2].round(1)},#{bytes.sort[2]}"
end
