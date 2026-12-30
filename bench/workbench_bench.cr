# Local rendering and read paths. No network or user project required.
# crystal build --release bench/workbench_bench.cr -o bin/workbench_bench
# bin/workbench_bench [name prefix]  (same binary options and fixtures on both revisions)
# TSV columns are the name, median µs/op, median GC bytes/op and a checksum.
require "../src/gori/linux_link"
require "../src/gori"
require "../src/gori/tui/link_picker"
require "../src/gori/tui/subtab_picker"
require "../spec/support/memory_backend"

include Gori::Tui

private def sample(name : String, n = 100, &)
  return unless name.starts_with?(ARGV.first? || "")
  3.times { yield }
  times = [] of Float64
  allocations = [] of Float64
  check = 0_i64
  7.times do
    bytes = GC.stats.total_bytes
    t = Time.instant
    n.times { check &+= yield }
    times << (Time.instant - t).total_microseconds / n
    allocations << (GC.stats.total_bytes - bytes) / n
  end
  puts [name, times.sort[3].round(4), allocations.sort[3].round(1), check].join('\t')
end

alias Output = Gori::CLI::Output
alias Serialize = Gori::MCP::Serialize
alias Markdown = Gori::Markdown
alias Store = Gori::Store

private def views
  status = "main · 작업 중 " * 12
  styled = "\e[32m#{status}\e[0m \e[1;34m12\e[0m"
  sample("status plain", 5000) { Ansi.parse(status).first.text.bytesize }
  sample("status styled", 3000) { Ansi.parse(styled).last.text.bytesize }

  lines = Highlight::BodyLines.from_bytes(("example: abcdefghijklmnopqrstuvwxyz\r\n" * 200).to_slice)
  sample("CRLF scroll", 300) { 200.times.sum { |i| lines[i].bytesize } }
  data = %({"id":42,"item":"한글","active":true},) * 160
  line = Highlight.body_styled(data, :json)
  sample("env spans", 25) { Highlight.with_env_tokens(line).size }
  sample("plain spans", 100) { Highlight.plain(line).bytesize }
  prose = "ordinary words without markup " * 400
  fences = [] of Int32
  sample("notes paragraph") { Highlight.markdown_styled(prose, fences, 0).size }
  list_item = "- **title** #{prose}"
  sample("notes list") { Highlight.markdown_styled(list_item, fences, 0).size }

  mixed = "한글👩‍💻" + "a" * 65536
  tail = "a" * 65536 + "e\u{301}"
  sample("left wide", 20) { Highlight.slice_left_text(mixed, 3).bytesize }
  sample("left ASCII", 20) { Highlight.slice_left_text(tail, 120).bytesize }
  span = [Highlight::Span.new(tail, Theme.text)]
  sample("left styled", 500) { Highlight.slice_left(span, 120).first.text.bytesize }
  screen = Screen.new(MemoryBackend.new(100, 1))
  sample("draw plain", 3000) { Highlight.draw(screen, 0, 0, span, width: 100) }
  sample("draw tokens", 3000) { Highlight.draw(screen, 0, 0, line, width: 100) }
end

private def wallpapers
  raw = (" " * 10 + "#" * 227 + " " * 16 + "\r\n") * 256
  sample("wallpaper parse", 50) { CustomWallpaper.parse(raw).as(CustomWallpaper).width }

  grid = MemoryBackend.new(120, 48)
  screen = Screen.new(grid)
  choices = %w[stars gold] + Array.new(80) { |i| "custom:picture-#{i}-" + "abc" * (i % 16) }
  browser = WallpaperBrowser.new(choices, "stars")
  box = Rect.new(0, 0, 120, 48)
  sample("wallpaper browser", 30) do
    browser.render(screen, box, false)
    grid.grid[2][4].ord
  end

  sparse = CustomWallpaper.parse(("x" + "              x" * 7 + "\n") * 30).as(CustomWallpaper)
  rect = Rect.new(0, 0, sparse.width, sparse.height)
  sample("wallpaper draw", 100) do
    sparse.draw(screen, rect, PickerWallpaper::FADE)
    grid.grid[0][0].ord
  end
end

private def project_lists
  entries = Array.new(512) do |i|
    project = Gori::Project.new("Team #{i % 331} · 한글", "/projects/#{i}/gori.db")
    tags = i % 3 == 0 ? ["Blue-Green", "서울"] : [] of String
    Gori::ProjectRegistry::Entry.new(project, i.to_s, "team-#{i}", "/src/work-#{i}", tags)
  end
  sample("projects missing suffix") { ProjectPicker.narrow(entries, "kq").size }
  sample("projects tag search") { ProjectPicker.narrow(entries, "#blue g").size }
  sample("projects workspace search") { ProjectPicker.narrow(entries, "work-15").size }
  sample("projects parents") { entries.sum(&.project.dir.bytesize) }
  sample("projects tag counts") { Gori::ProjectRegistry.tag_counts(entries).size }
  sample("projects roster") { ProjectPicker.roster(entries.map(&.project)).size }
  single = ["Work"]
  sample("projects one tag", 5000) { Gori::ProjectRegistry.normalize_tags(single).size }
  sample("projects tags") { ProjectPicker.tags_by_dir(entries).size }
  sample("projects labels") { ProjectPicker.row_discriminators(entries).size }
  tags = ["  #Web ", "red team", "web", "모바일", "", "##api"]
  sample("projects normalize", 500) { Gori::ProjectRegistry.normalize_tags(tags).size }
  sample("projects salvage", 500) { Gori::ProjectRegistry.salvage_tags(tags).size }
end

private def project_census
  path = File.tempname("gori-bench-census")
  begin
    DB.open(Store.sqlite_url(path, "busy_timeout=2000")) do |db|
      db.exec("CREATE TABLE flows(id INTEGER PRIMARY KEY)")
      db.exec("INSERT INTO flows VALUES (1)")
      db.exec("CREATE TABLE issues(id INTEGER PRIMARY KEY)")
    end
    sample("projects legacy census", 24) { Store.project_census(path).flows || -1_i64 }
  ensure
    File.delete?(path)
  end
end

private def saved_view_rows
  rows = Array.new(240) { |i| Gori::SavedViews::View.new(i.to_s, "View #{i} · 한글", "local note", "project") }
  sample("saved view rows", 30) do
    total = 0
    Gori::CLI::Run.each_view_row(rows, rows.last) { |row| total += row.bytesize }
    total
  end
  sample("saved view JSON", 30) do
    Gori::SavedViews.list_json(rows) do |j|
      j.array { rows.each { |v| Gori::CLI::Run.view_json(j, v, rows.last) } }
    end.bytesize
  end
end

private def shortcuts
  hints = HintRow.new(ascii: false, warning: "변경 내용을 저장할까요?")
  hints.add("Escape", "Cancel", :exit, compact: "Esc", click: :close)
  hints.add("Enter", "Confirm", :essential, compact: "↵", click: :confirm)
  sample("hints fit and click", 5000) do
    fitted = hints.fit(42)
    fitted.width + (hints.click_at(28, fitted) ? 1 : 0)
  end
  sample("hints navigation", 500) do
    nav = HintRow.new
    nav.add("Esc", "Back", :exit)
    7.times do
      nav.note("item", :secondary)
      nav.note("hint", :extra)
    end
    nav.navigation!.fit(32).width
  end
end

private def key_bindings
  registry = Gori::Verbs.registry
  sample("bindings open", 8) { HotkeysOverlay.new(registry).entry_count }
  editor = HotkeysOverlay.new(registry)
  editor.set_selected(editor.entry_count // 2)
  sample("bindings move", 150) do
    editor.move(1)
    editor.move(-1)
    editor.entry_count
  end

  start = Termisu::Event::Key.new(Termisu::Input::Key::Slash, char: '/')
  finish = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
  events = "global".chars.map { |ch| Termisu::Event::Key.new(Termisu::Input::Key.from_char(ch), char: ch) }
  sample("bindings first search", 8) do
    editor.reset
    editor.handle_key(start)
    editor.handle_key(events.first)
    editor.handle_key(finish)
    editor.entry_count
  end
  sample("bindings search", 8) do
    editor.handle_key(start)
    hits = events.sum do |event|
      editor.handle_key(event)
      editor.entry_count
    end
    editor.handle_key(finish)
    hits
  end

  terminal = WorkbenchTerminal.new
  backend = TermisuBackend.new(terminal)
  screen = Screen.new(backend)
  area = Rect.new(0, 0, *terminal.size)
  sample("bindings redraw", 30) do
    editor.render(screen, area)
    backend.flush
    editor.entry_count
  end
  sample("bindings scroll", 20) do
    prior = terminal.writes
    editor.move(1)
    editor.render(screen, area)
    backend.flush
    editor.move(-1)
    editor.render(screen, area)
    backend.flush
    terminal.writes - prior
  end
end

private def preference_fields
  view = PreferencesView.new
  view.open_default
  area = Rect.new(0, 0, 100, 38)
  sample("preferences layout", 200) { view.overlay_box(area).h }
  screen = Screen.new(MemoryBackend.new(area.w, area.h))
  sample("preferences redraw", 25) do
    view.render(screen, area)
    view.dirty? ? 1 : 0
  end
end

private def usage_reports
  samples = Array(Int64).new(4096) { |i| (i * 37 % 61).to_i64 }
  sample("usage median", 250) { Gori::MCP::UsageLog::Summary.median(samples) || 0_i64 }
  wide = Array(Int64).new(4096) { |i| (i * 7919 % 65536).to_i64 }
  sample("usage wide median", 100) { Gori::MCP::UsageLog::Summary.median(wide) || 0_i64 }
  file = File.tempfile("gori-usage")
  begin
    1024.times do |i|
      file.puts %({"t":"c","at":1,"sid":"a","tool":"local#{i % 16}","args":["name","title"],"ms":#{samples[i]}})
    end
    file.flush
    cutoff = Time.unix(2)
    sample("usage expired", 10) { Gori::MCP::UsageLog::Summary.read(file.path, cutoff).calls }
    sample("usage current", 4) { Gori::MCP::UsageLog::Summary.read(file.path).calls }
    summary = Gori::MCP::UsageLog::Summary.read(file.path)
    sample("usage table", 30) { Gori::CLI.mcp_usage_text(summary, "all", true).bytesize }
    sample("usage JSON", 30) { Gori::CLI.mcp_usage_json(summary, "all", true).bytesize }
  ensure
    file.close
    file.delete
  end
end

private def exports
  text = "abc 0123456789 " * 4096
  multi = "header: abcdefghijklmnopqrstuvwxyz\r\n" * 800
  mixed = "한글 e\u{301} 👩‍💻\t\r\n" * 300
  sample("term plain") { Output.term_safe(text).bytesize }
  hidden = text + "\t"
  sample("term hidden", 15) { Output.term_safe(hidden).bytesize }
  sample("show CRLF", 15) { Output.term_safe_multiline(multi).bytesize }
  sample("show unicode", 20) { Output.term_safe_multiline(mixed).bytesize }
  sample("show plain") { Output.term_safe_multiline(text).bytesize }
  sample("report line") { Markdown.one_line(text).bytesize }
  sample("report escape", 35) { Markdown.escape(text).bytesize }
  sample("report fence") { Markdown.fence(text).size }
  sample("report block") { Markdown.block(multi).bytesize }
  sample("report title", 4000) { Markdown.escape("A short title for a report").size }

  row = Store::FlowRow.new(42_i64, 1700000000000000_i64, "https", "GET", "example.test", 443,
    "/items?q=abc", 200, 426_i64, Store::FlowState::Complete, content_type: "text/plain")
  headers = ("GET / HTTP/1.1\r\nHost: example.test\r\n" +
             30.times.join { |i| "X-Item-#{i}: value\r\n" } + "Cookie: sid=x\r\n\r\n").to_slice
  timed = Store::FlowRow.new(43_i64, 1700000000000000_i64, "https", "GET", "example.test", 443,
    "/items", 200, 65_536_i64, Store::FlowState::Complete, duration_us: 1_450_000_i64)
  sample("history timed text", 4000) { Output.flow_row_text(timed).bytesize }
  sample("history text", 4000) { Output.flow_row_text(row).bytesize }
  sample("history json", 1800) { Output.flow_row_json(row).bytesize }
  sample("history headers", 300) { Output.flow_row_json(row, headers).bytesize }
  note = Gori::Notes::NoteEntry.new(1_i64, "# title\n" + text)
  sample("note json") { Output.note_object_json(0, note, true, true).bytesize }
end

private def picker_search
  tabs = Array.new(512) do |i|
    SubtabPicker::Row.new(i, "memo #{i + 1}", "meeting", i % 17 == 0 ? "리뷰 budget" : "agenda")
  end
  links = Array.new(1024) do |i|
    LinkPicker::Row.new(Store::LinkOwnerKind::Note, i + 1_i64, "#{i + 1}:일정", "일정", i % 17 == 0 ? "리뷰 budget" : "agenda")
  end
  sample("picker open tabs", 20) { SubtabPicker.new("Notes", tabs).entry_count }
  sample("picker open links", 20) { LinkPicker.new(links).entry_count }
  tab = SubtabPicker.new("Notes", tabs)
  link = LinkPicker.new(links)
  [{"picker tab number", tab, "21:"}, {"picker tab name", tab, "memo"}, {"picker link match", link, "리뷰 budget"}].each do |name, picker, query|
    sample(name, 8) do
      total = 0
      query.each_char do |c|
        picker.query_char(c)
        total += picker.entry_count
      end
      query.size.times { picker.backspace }
      total + picker.entry_count
    end
  end
end

private def note_listings
  view = NotesView.new
  entries = Array.new(256) do |i|
    text = i % 5 == 0 ? "" : "# 오늘의 메모 #{i}\nSummary\n"
    view.new_note unless i.zero?
    note = view.note_at(i) || raise "missing note #{i}"
    note.text = text
    Gori::Notes::NoteEntry.new(i + 1_i64, text)
  end
  doc = Gori::Notes::Doc.new(0, entries, 257_i64)
  project_id = "db:" + "a" * 64
  sample("note tab labels", 500) { view.subtab_labels.sum(&.bytesize) }
  sample("note titles") { entries.sum { |entry| Gori::Notes.title(entry.text).try(&.bytesize) || 0 } }
  sample("note text rows", 30) do
    bytes = 0
    entries.each_with_index { |entry, i| bytes += Output.note_row_text(i, entry.id, entry.text, i.zero?).bytesize }
    bytes
  end
  sample("note summaries", 20) { Output.notes_array_json(doc, false, project_id).bytesize }
  single = Gori::Notes::NoteEntry.new(1_i64, "가나다"*8192)
  dense = "a\n"*8192
  sample("note standalone JSON", 20) { Output.note_object_json(0, single, true, true, project_id).bytesize }
  sample("note dense lines", 100) { Gori::Notes.line_count(dense) }
  sample("note heading", 4000) { Gori::Notes.title("# 오늘의 메모 ## \t\nbody").try(&.bytesize) || 0 }
  mixed = ("연구 일정 and notes " + "z" * 52 + "\n") * 420
  sample("note clean spans", 25) { Markdown.scrub_controls(mixed).bytesize }
  sample("note long row", 10) { Output.note_row_text(0, single.id, single.text, false).bytesize }
  sample("note full display", 10) do
    label, body = Output.note_text_parts(0, single.text)
    label.bytesize + body.bytesize
  end
  sample("note controls", 4000) { Markdown.one_line("주간\t\r메모\u0085정리").bytesize }
  sample("note picker extras", 100) { view.map_texts { |text| text[0, 2048] }.sum(&.bytesize) }
end

# Exercise the reader connection both with and without a peer commit.
# The first note stays unchanged. Only the final editor needs new text.
private def note_refresh
  path = File.tempname("notes-refresh", ".db")
  writer = Store.open(path, background_index: false)
  begin
    reader = Store.open(path, read_only: true)
    begin
      text = "meeting notes and next steps\r\n" * 64
      entries = Array.new(64) { |i| Gori::Notes::NoteEntry.new(i + 1_i64, text + i.to_s) }
      rows = ["left", "right"].map do |suffix|
        entries[-1] = Gori::Notes::NoteEntry.new(64_i64, suffix)
        Gori::Notes.serialize(0, entries, 65_i64)
      end
      view = NotesView.new
      index = 0
      raise "seed" unless writer.set_setting(Gori::Notes::DOCS_KEY, rows[index])
      view.reload(reader)
      sample("note read-only poll", 40) do
        view.reload(reader)
        view.count
      end
      sample("note peer refresh", 2) do
        index = 1 - index
        raise "write" unless writer.set_setting(Gori::Notes::DOCS_KEY, rows[index])
        view.reload(reader)
        last = view.note_at(63) || raise "missing final note"
        last.text.bytesize
      end
    ensure
      reader.close
    end
  ensure
    writer.close
    File.delete?(path)
  end
end

private def protocol
  ascii = "a" * 65536
  broken = ascii + "\xff"
  head = ("HTTP/1.1 200 OK\r\nX-Long: #{ascii}\r\n\r\n").to_slice
  heads = ["Cookie: sid=x\r\n".to_slice, nil, head] of Bytes?
  sample("MCP text", 200) { Serialize.text(ascii).bytesize }
  sample("MCP malformed") { Serialize.text(broken).bytesize }
  sample("MCP head") { Serialize.head_text(head).try(&.bytesize) || 0 }
  sample("MCP exact") do
    JSON.build { |j| j.object { Serialize.emit_head_base64(j, "head", head, false) } }.bytesize
  end
  [{"MCP raw permission", true}, {"MCP masked", false}].each do |(name, enabled)|
    sample(name) { Serialize.header_bytes_redacted?(enabled, heads) ? 1 : 0 }
  end
  sample("MCP lossless") do
    JSON.build { |j| j.object { Serialize.emit_lossy_text(j, "value", ascii) } }.bytesize
  end
  error = Gori::MCP::Tools::Result.new("Invalid option. Choose an existing local project.", true)
  sample("MCP error", 4000) { Gori::MCP::Server.reply_text(error).bytesize }
end

private def history
  path = File.tempname("workbench", ".db")
  begin
    DB.open("sqlite3:#{path}") do |db|
      Store::Schema.migrate!(db)
      db.exec <<-SQL
        WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x < 2048)
        INSERT INTO flows(id, created_at, scheme, host, port, method, target, http_version,
          request_head, status, request_size, response_size, state, source)
        SELECT x, x, 'https', 'example.test', 443, 'GET', '/item/' || x, 'HTTP/1.1',
          CAST('GET / HTTP/1.1' AS BLOB), 200, 16, 200, 1, 'proxy' FROM n
        SQL
    end
    store = Store.open(path, retention_flows: 0)
    rows = store.recent_flows(1000)
    ids = rows.first(500).map(&.id)
    sample("store recent", 12) { store.recent_flows(1000).size }
    sample("store search", 12) { store.search(Gori::QL::EMPTY, 1000, raise_on_error: true).size }
    sample("store late", 25) { store.with_late_columns(rows).size }
    sample("store heads", 20) do
      count = 0
      store.each_history_row(rows) { |_, head, _| count += head.try(&.size) || 0 }
      count
    end
    sample("store states", 30) { store.flow_states(ids).size }
  ensure
    store.try(&.close)
    {"", "-wal", "-shm", ".open.lock"}.each { |ext| File.delete?("#{path}#{ext}") }
  end
end

# Keep a real termisu buffer so forwarding changed glyphs counts toward
# the frame cost. No terminal I/O or running application is required.
private class WorkbenchTerminal
  getter size = {132, 40}
  getter writes = 0
  @buffer = Termisu::Buffer.new(132, 40)

  def set_cell(x : Int32, y : Int32, text : Char | String, *, fg : Color, bg : Color, attr : Attribute)
    @writes &+= 1
    @buffer.set_cell(x, y, text, fg: fg, bg: bg, attr: attr)
  end

  def render; end

  def sync; end
end

private def grid
  term = WorkbenchTerminal.new
  sink = TermisuBackend.new(term)
  screen = Screen.new(sink)
  sink.flush
  w, h = term.size
  step = 0
  sample("grid sparse", 2000) do
    previous = term.writes
    step += 1
    screen.cell(7, 0, step.even? ? '1' : '2', Theme.text)
    screen.cell(w - 4, h - 1, step.even? ? 'a' : 'b', Theme.text)
    sink.flush
    term.writes - previous
  end
  first = "a" * (w - 2)
  other = "b" * (w - 2)
  sample("grid ascii", 25) do
    previous = term.writes
    step += 1
    h.times { |y| screen.text(1, y, step.even? ? first : other, Theme.text) }
    sink.flush
    term.writes - previous
  end
  sample("grid sync", 25) do
    previous = term.writes
    sink.flush(sync: true)
    term.writes - previous
  end
  sample("grid resize", 25) do
    sink.resize(w + 1, h)
    sink.resize(w, h)
    sink.size[0]
  end
end

views
grid
wallpapers
saved_view_rows
exports
protocol
filter = ARGV.first? || ""
key_bindings if "bindings".starts_with?(filter) || filter.starts_with?("bindings")
preference_fields if "preferences".starts_with?(filter) || filter.starts_with?("preferences")
shortcuts if "hints".starts_with?(filter) || filter.starts_with?("hints")
usage_reports if "usage".starts_with?(filter) || filter.starts_with?("usage")
picker_search if "picker".starts_with?(filter) || filter.starts_with?("picker")
note_listings if "note".starts_with?(filter) || filter.starts_with?("note")
note_refresh if "note read-only poll".starts_with?(filter) || "note peer refresh".starts_with?(filter)
project_lists if "projects".starts_with?(filter) || filter.starts_with?("projects")
project_census if "projects legacy census".starts_with?(filter)
history if "store".starts_with?(filter) || filter.starts_with?("store")
