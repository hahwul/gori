# Plain text editing, independent of a terminal or project.
# Compare the same harness on both revisions with crystal run --release bench/editor_bench.cr
require "../src/gori"
require "../spec/support/memory_backend"

include Gori::Tui

private def measure(label : String, n = 40, &)
  3.times { yield }
  times = [] of Float64
  bytes = [] of Float64
  check = 0_i64
  5.times do
    before = GC.stats.total_bytes
    start = Time.instant
    n.times { check += yield }
    times << (Time.instant - start).total_microseconds / n
    bytes << (GC.stats.total_bytes - before) / n
  end
  puts "#{label.ljust(22)} #{times.sort[2].round(2)} us/op  #{bytes.sort[2].round} B/op  check=#{check}"
end

long = "abcd " * 20_000
mid = long.size // 2
doc = "a short note\r\n" * 8000
mixed = "오늘의 notes e\u0301 " * 400
area = TextArea.new(long)
area.place_cursor(0, mid)
measure("type + undo") { area.insert('x'); area.undo; area.cx }
measure("paste + undo") { area.insert_text("foo"); area.undo; area.cx }
measure("backspace + undo") { area.backspace; area.undo; area.cx }
measure("cut + undo") { area.select_span(0, mid, 0, mid + 1); area.delete_selection; area.undo; area.cx }
measure("normalize") { TextArea.normalize_lf(doc).bytesize }
measure("load") { area.set_text(doc); area.line_count }
measure("snapshot") { area.lines_snapshot.size }
measure("replace + undo") do
  area.select_span(0, 0, area.line_count - 1, 0)
  area.insert('x')
  area.undo
  area.last_replaced
end
measure("short word wrap", 5000) { Wrap.layout("a short note", 80, words: true).rows }
measure("long word wrap") { Wrap.layout(long, 80, words: true).rows }
measure("mixed wrap") { Wrap.layout(mixed, 80, words: true).rows }
field = TextField.new(" " + long)
measure("blank field") { field.blank? ? 1 : 0 }
field.set(mixed, caret: mixed.size // 2)
measure("word motion") { field.word_right; field.word_left; field.caret }

screen = Screen.new(MemoryBackend.new(80, 24))
rect = Rect.new(0, 0, 80, 24)
area.wrap = true
area.word_wrap = true
area.set_text(("한글 notes " * 7 + "\n") * 50)
measure("edit + frame") do
  area.insert('x')
  area.render(screen, rect, true)
  area.backspace
  area.render(screen, rect, true)
  area.cx
end
area.set_text(mixed)
area.set_preedit("가")
measure("IME frame", 10) { area.render(screen, rect, true); area.last_rows.size }

# The same visual row deep in one wrapped line, with a warm layout.
deep = "한글 e\u0301👩‍💻 " * 8192
area.set_preedit("")
area.word_wrap = false
area.set_text(deep)
{"middle" => deep.size // 2, "tail" => deep.size - 90}.each do |name, start|
  measure("#{name} pointer", 10) { Wrap.row_pointer(deep, nil, start, start + 72, 54).caret }
  measure("#{name} column", 100) { Wrap.row_col(deep, nil, start, start + 54) }
  area.place_cursor(0, start + 54)
  measure("#{name} frame", 10) do
    area.render(screen, rect, true)
    area.last_rows.last.b
  end
end
