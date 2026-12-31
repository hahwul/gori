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

backend = MemoryBackend.new(100, 1)
screen = Screen.new(backend)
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
badges = "a\t한\u{200b}b\u{a0}" * 30
measure("draw badges") { screen.text(0, 0, badges, Theme.text) }
measure("width badges") { Screen.draw_width(badges) }
measure("draw mixed") { screen.text(0, 0, mixed, Theme.text) }
measure("fit mixed") { Screen.fit(mixed, 100).bytesize }
measure("fit mixed short") { Screen.fit("한글 example 👨‍👩‍👦", 100).bytesize }
measure("mixed width") { Screen.draw_width(mixed) }
measure("mixed pointer") { Screen.pointer_hit(mixed, 98, width: 100).caret }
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

# Single-line fields. Keep the caret in the middle to expose copies of the
# off-screen suffix. Include both full words and short words on mixed lines.
mid = long.size // 2
colors = Array.new(100, Theme.accent)
word = "가나다라" * 256
field = TextField.new
measure("input middle", 50) { screen.input_line(0, 0, long, mid, "", Theme.text) }
measure("click scrolled", 50) { Screen.input_click(long, mid, 43) }
measure("pointer scrolled", 50) { Screen.input_pointer(long, mid, 43, 100).caret }
measure("selection visible", 50) do
  screen.char_span_bg(0, 0, long, 0, mid, Theme.accent)
  backend.grid[0].last.ord
end
measure("selection offscreen", 50) do
  screen.char_span_bg(0, 0, long, mid, mid + 30, Theme.accent)
  backend.grid[0].last.ord
end
measure("styled mixed") { screen.styled_text(0, 0, mixed, colors, Theme.text) }
measure("styled text", 1000) { screen.styled_text(0, 0, long, colors, Theme.text) }
measure("short mixed window", 500) { Screen.input_start("한글 example", 10, "", 100) }
measure("mixed window", 25) { Screen.input_start(mixed, mixed.size, "", 100) }
measure("word left", 15) { LineEdit.word_left(word, word.size) }
measure("word right", 15) { LineEdit.word_right(word, 0) }
measure("word span", 15) { LineEdit.word_span(word, 512).try(&.[1]) || 0 }
measure("short word", 1500) { LineEdit.word_left("one two three", 13) }
measure("insert middle", 30) do
  field.set(long, caret: mid)
  field.insert('x')
  field.value.bytesize
end
measure("erase middle", 30) { LineEdit.apply(:delete, long, mid)[0].bytesize }
measure("replace selection", 30) do
  field.set(long, caret: mid)
  field.move(4, selecting: true)
  field.insert('x')
  field.value.bytesize
end

# A non-ASCII prefix takes the field and selection off the byte-per-cell
# path. The viewport stays near the beginning of a long, already sized line.
wide = "한글 e\u{301}👩‍💻 " * 32768
ending = wide.size - 1
measure("mixed selection", 15) do
  screen.char_span_bg(0, 0, wide, 1, ending, Theme.accent)
  backend.grid[0][2].ord
end
measure("mixed offscreen", 15) do
  screen.char_span_bg(0, 0, wide, ending - 20, ending, Theme.accent)
  backend.grid[0][2].ord
end
measure("mixed input", 30) { screen.input_line(0, 0, wide, 135, "", Theme.text) }
measure("mixed scrolled hit", 30) { Screen.input_pointer(wide, 45, 43, 100).caret }
measure("mixed drag window", 15) { Screen.input_window(wide, 54, "", 100, 45) }

# The previous cases start near the left edge. Also exercise the cost of
# finding cluster boundaries and filling a window deep into the same value.
middle = wide.size // 2
measure("snap mixed middle", 5) { Screen.cluster_start(wide, middle + 7) }
measure("mixed middle field", 5) { screen.input_line(0, 0, wide, middle + 7, "", Theme.text) }
measure("mixed end window", 5) { Screen.input_start(wide, wide.size, "", 100) }
measure("mixed end field", 5) { screen.input_line(0, 0, wide, wide.size - 2, "", Theme.text) }

# Statusline segments, caret lookups and the on-screen prefix of a long
# message. Keep input construction and drawing setup out of the samples.
sgr = "\e[1;31mHello\e[0m world!"
rgb = "\e[38;2;44;123;241m色\e[0m" * 20
measure("statusline colours", 2000) { Ansi.parse(sgr).size }
measure("statusline RGB", 2000) { Ansi.parse(rgb).size }
measure("new text field", 2000) { TextField.new("abc").caret }
ascii_word = "alphabetical-" * 8192
measure("ASCII selection", 80) { LineEdit.word_span(ascii_word, 10).try(&.[1]) || 0 }
korean = "한글" * 8192
measure("repeated caret", 100) do
  field.set(korean, caret: 12000)
  20.times { field.caret }
  field.caret
end
message = "Hello 안녕 👋 " * 4096
measure("long bubble", 10) { Companion.bubble_lines(message, 38, 3).last.bytesize }

# Include the first resample when switching backgrounds in the picker.
canvas = MemoryBackend.new(79, 22)
preview = Screen.new(canvas)
area = Rect.new(0, 0, 79, 22)
measure("wallpaper thumbnail", 40) do
  PickerWallpaper.new(name: "aurora").draw(preview, 8, preview: area)
  canvas.grid[2][1].ord
end

# Keep document construction out of selection and layout samples.
paragraph = "first paragraph here " * 768
document = Array.new(5_000) { |i| "row #{i} in the collection" }
reader = ReadCursor.new
reader.select_range(1, 3, 4_998, 9)
measure("multiline copy", 40) { reader.selection_text(document).try(&.bytesize) || 0 }
measure("highlight spans", 90) { reader.highlight_spans(document).size }
measure("wrap prose") { Wrap.layout(paragraph, 80, words: true).rows }
measure("lowercase search") { Wrap::SearchLine.new(paragraph).includes?("word") ? 1 : 2 }
measure("gutter numbers") do
  20.times { |i| Gutter.draw(preview, 0, i, i, Gutter.width(document.size)) }
  canvas.grid[2][3].ord
end
measure("empty artwork") do
  EmptyArt.draw(preview, EmptyArt::NOTES, 1, 2)
  canvas.grid[2][1].ord
end
fields = Array.new(220) do |i|
  PreferencesSearch::Hit.new(i // 15, i, "Preview item #{i}", "General › Display", "display item #{i}",
    description: "Appearance and colour options for the editor")
end
prefs = PreferencesSearch.new(fields)
"display 1".each_char do |ch|
  prefs.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(ch), char: ch))
end
measure("settings redraw", 100) do
  prefs.render(preview, area, false)
  canvas.grid[4][5].ord
end
