# Terminal text primitives, without a live TTY. Compare the same harness and
# compiler on both revisions: crystal run --release bench/screen_text_bench.cr
require "../src/gori"
require "../spec/support/memory_backend"

include Gori::Tui

private def measure(name : String, n = 300, &)
  5.times { yield }
  times = [] of Float64
  bytes = [] of Float64
  checksum = 0_i64
  5.times do
    before = GC.stats.total_bytes
    start = Time.instant
    n.times { checksum += yield }
    times << (Time.instant - start).total_microseconds / n
    bytes << (GC.stats.total_bytes - before) / n
  end
  puts "#{name.ljust(24)} #{times.sort[2].round(3)} us/op  #{bytes.sort[2].round} B/op  check=#{checksum}"
end

screen = Screen.new(MemoryBackend.new(100, 1))
short = "Hello, world! " * 6
long = "x" * (1024 * 1024)
mixed = "한글 example 👨‍👩‍👦 " * 40

measure("draw short", 1500) { screen.text(0, 0, short, Theme.text) }
measure("draw clipped") { screen.text(0, 0, long, Theme.text) }
measure("fit short", 1500) { Screen.fit(short, 100).bytesize }
measure("width to 100") { Screen.draw_width_upto(long, 100) }
measure("column at 80") { Screen.column_for(long, 80) }
measure("pointer at 80") { Screen.pointer_hit(long, 80, width: 100).caret }
measure("field at end", 100) { Screen.input_window(long, long.size, "", 100, long.size - 99) }
measure("mixed width") { Screen.draw_width(mixed) }
measure("mixed row hit", 50) { Wrap.row_index(mixed, nil, 0, mixed.size, 380) }
measure("reveal spaces") { Reveal.styled(short, true, 100).size }
measure("reveal clipped") { Reveal.styled(long, false, 100).size }
measure("reveal width to 100") { Reveal.draw_width_upto(long, 100) }

# A short arithmetic jump can be folded by the optimizer. Count actual
# layout requests instead of reporting an unmeasurably short duration.
layout = Wrap.layout(long, 80)
calls = 0
lookup = ->(_i : Int32) { calls += 1; layout }
row = Wrap.step_forward(0, 0, 10000, 1, lookup)
puts "scroll 10000 rows        #{calls} layout lookups  check=#{row}"
