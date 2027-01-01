# End-to-end History frames. Run inside a disposable terminal that answers
# cursor position reports, e.g. a 162x50 tmux pane. Leave stdout on the tty.
# crystal build --release -Dwithout_http3 bench/history_terminal_bench.cr -o bin/history-terminal
# bin/history-terminal 2>history-results.txt
# bin/history-terminal --detail 2>detail-results.txt
require "../src/gori"

include Gori::Tui

# Count actual SQLite reads, including queries from optional columns.
class SQLite3::Statement
  class_property reads = 0_i64

  protected def perform_query(args : Enumerable) : DB::ResultSet
    SQLite3::Statement.reads += 1
    previous_def
  end
end

private def seed(path)
  DB.open("sqlite3:#{path}") do |db|
    Gori::Store::Schema.migrate!(db)
    db.exec <<-SQL
      WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x < 2000)
      INSERT INTO flows(id, created_at, scheme, host, port, method, target, http_version,
        request_head, response_head, response_body, status, content_type, request_size,
        response_size, state, source, duration_us, ttfb_us)
      SELECT x, 1700000000000000 + x * 250000, 'https', 'site' || (x % 17) || '.test', 443,
        'GET', '/items/' || x || '/한글/' || (x * 37), 'HTTP/1.1',
        CAST('GET /items/' || x || ' HTTP/1.1' || char(13,10,13,10) AS BLOB),
        CAST('HTTP/1.1 200 OK' || char(13,10) || 'X-Cache: HIT' || char(13,10)
          || 'X-Row: item-' || x || char(13,10,13,10) AS BLOB),
        CAST('Item ' || x || char(10) || hex(zeroblob(512)) AS BLOB),
        200, 'text/plain', 40, 1100, 1, 'proxy', 1000 * (1 + x % 100), 1000 * (1 + x % 20)
      FROM n
      SQL
  end
end

# A completed write alone says nothing about a terminal's input queue.
# Wait until it consumes everything up to a cursor position request.
private def acknowledge(term)
  STDOUT << "\e[6n"
  STDOUT.flush
  32.times do
    break unless term.wait_for_input(1000)
    return if term.read_byte == 'R'.ord
  end
  raise "Terminal did not answer the cursor position request"
end

private def written_bytes
  return 0_i64 unless File.file?("/proc/self/io")
  File.read("/proc/self/io")[/^wchar: (\d+)/m, 1].to_i64
end

private def sample(label, frames, &)
  3.times { yield }
  GC.collect
  bytes = written_bytes
  allocated = GC.stats.total_bytes
  queries = SQLite3::Statement.reads
  start = Time.instant
  frames.times { yield }
  elapsed = (Time.instant - start).total_microseconds
  queries = SQLite3::Statement.reads - queries
  allocated = GC.stats.total_bytes - allocated
  written = written_bytes - bytes
  STDERR.printf "%-20s %9.2f us %9.1f allocated B %6.2f reads %9.1f written B\n",
    label, elapsed / frames, allocated / frames, queries / frames, written / frames
end

private def measure(store, term)
  backend = TermisuBackend.new(term)
  screen = Screen.new(backend)
  rect = Rect.new(0, 0, screen.width, screen.height)
  STDERR.puts "#{screen.width}x#{screen.height}, written bytes include the report request (Linux only)"
  draw = ->(view : HistoryView) {
    screen.fill(rect, Theme.bg)
    BodyChrome.framed(screen, rect, true) { |inner| view.render_list(screen, inner) }
    backend.flush
    acknowledge(term)
  }
  view = HistoryView.new
  view.set_column_store(store)
  view.reload(store)
  rows = view.rows
  raise "Expected a full page" unless rows.size == HistoryView::PAGE
  sample("reload", 32) do
    view.reload(store)
    view.move_list(1)
    draw.call(view)
  end
  view.set_query("status:599")
  sample("empty result", 512) do
    view.reload(store)
    draw.call(view)
  end

  # Reuse the initial search result to isolate the cost of opening
  # a viewport with uncached columns. The cells come from the database.
  result = HistoryView::SearchResult.new(rows, nil, false, nil)
  columns = [Gori::Store::DisplayColumn.new(1_i64, 0, "ROW", Gori::MessageSide::Response,
    Gori::ExtractKind::Header, "x-row", 0, 0, 12)]
  {"ttfb", "cache", "headers", "combined"}.each do |label|
    index = 0
    sample(label, 80) do
      page = HistoryView.new
      page.set_column_store(store)
      page.toggle_ttfb_column if label.in?("ttfb", "combined")
      page.set_query("cache:hit") if label.in?("cache", "combined")
      page.set_columns(columns) if label.in?("headers", "combined")
      page.apply_search(result)
      page.select_row(index % 20)
      index += 1
      draw.call(page)
    end
  end

  {false, true}.each do |preview|
    Gori::Settings.history_preview = preview
    view = HistoryView.new
    view.set_column_store(store)
    view.toggle_ttfb_column
    view.set_columns(columns)
    view.reload(store)
    {1, -1}.each do |delta|
      view.select_row(delta > 0 ? 100 : 850)
      sample("#{preview ? "preview" : "scroll"} #{delta}", 160) do
        view.move_list(delta)
        view.refresh_preview(store) if preview
        draw.call(view)
      end
    end
  end
end

# A long document with sparse search hits and a single heavily wrapped line.
private def seed_details(path)
  text = String.build do |io|
    12_000.times do |i|
      io << "Row " << i << "  " << (i * 317) << "  " << ("abcde " * 8)
      io << "Needle" if i % 200 == 0
      io << "\r\n"
    end
  end
  json = "[" + (1..2000).join(',') { |i| %({"row":#{i},"name":"item"}) } + "]"
  DB.open("sqlite3:#{path}") do |db|
    {text, json}.each_with_index do |body, i|
      type = i == 0 ? "text/plain" : "application/json"
      head = "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n"
      db.exec "UPDATE flows SET response_head=?, response_body=?, response_size=?, content_type=? WHERE id=?",
        head.to_slice, body.to_slice, body.bytesize, type, 2000 - i
    end
  end
end

private def measure_details(store, term)
  Gori::Settings.history_split_detail = false
  Gori::Settings.default_detail_pane = "response"
  Gori::Settings.wrap_lines = false
  backend = TermisuBackend.new(term)
  screen = Screen.new(backend)
  rect = Rect.new(0, 0, screen.width, screen.height)
  STDERR.puts "#{screen.width}x#{screen.height}, detail frames include the terminal reply"
  view = HistoryView.new
  view.pretty = false
  view.reload(store)
  draw = -> {
    screen.fill(rect, Theme.bg)
    BodyChrome.framed(screen, rect, true) { |inner| view.render_drill(screen, inner, true, false) }
    backend.flush
    acknowledge(term)
  }
  id = 1800_i64
  sample("open detail", 80) do
    id += 1
    raise "missing detail" unless view.open_detail_id(id, store)
    draw.call
  end
  raise "missing document" unless view.open_detail_id(2000_i64, store)
  draw.call
  sample("find occurrences", 20) do
    hits = view.detail_search_hits("needle")
    raise "unexpected hits" unless hits.size == 60
    view.goto_detail_line(hits.last[0] + 1, hits.last[1])
    draw.call
  end
  sample("matching lines", 12) do
    raise "unexpected lines" unless view.detail_search_lines("abc").size == 12_000
    draw.call
  end
  sample("copy text", 20) do
    raise "empty text" if view.detail_copy_all.empty?
    draw.call
  end
  view.goto_detail_line(100)
  sample("stationary", 120) { draw.call }
  {1, -1}.each do |delta|
    view.goto_detail_line(1000)
    sample("text #{delta}", 120) do
      view.detail_scroll_view(delta)
      draw.call
    end
  end
  view.search_hl = "Row"
  sample("find overlay", 120) { draw.call }
  view.search_hl = ""
  view.reveal = true
  sample("reveal scroll", 100) do
    view.detail_scroll_view(1)
    draw.call
  end
  view.reveal = false
  view.toggle_detail_hex
  sample("hex scroll", 100) do
    view.scroll_detail(1)
    draw.call
  end
  Gori::Settings.wrap_lines = true
  raise "missing JSON" unless view.open_detail_id(1999_i64, store)
  draw.call
  sample("wrapped JSON", 80) do
    view.detail_scroll_view(1)
    draw.call
  end
end

abort "Run in a terminal" unless STDOUT.tty?
Gori::Settings.history_list_order = "newest"
Gori::Settings.history_time_format = "absolute"
Gori::Settings.history_preview = false
path = File.tempname("history-terminal", ".db")
begin
  seed(path)
  details = ARGV.includes?("--detail")
  seed_details(path) if details
  store = Gori::Store.open(path, retention_flows: 0, background_index: false)
  term = Termisu.new
  term.with_raw_input { details ? measure_details(store, term) : measure(store, term) }
ensure
  term.try(&.close)
  store.try(&.close)
  File.delete?(path)
  File.delete?("#{path}-wal")
  File.delete?("#{path}-shm")
end
