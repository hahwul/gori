# The Issues and Notes tabs' own costs on the UI fiber the proxy shares (P6): the poll that
# follows every commit, a frame, a keystroke, a filter edit and a save.
#
# `text_area_keystroke_bench.cr` measures the editor alone. What these two tabs add on top is
# the stored set behind it: every issue with its notes, and one JSON row holding every note.
#
# Build: crystal build bench/issues_notes_bench.cr -o bin/issues_notes_bench --release
# Run:   [BENCH_ONLY=label] bin/issues_notes_bench
require "../src/gori"
require "../spec/support/memory_backend"
require "../spec/support/fake_host"

include Gori::Tui

FILTER = ENV["BENCH_ONLY"]?.presence

private def measure(label : String, n = 20, &)
  return if FILTER.try { |f| !label.includes?(f) }
  2.times { yield }
  times = [] of Float64
  bytes = [] of Float64
  (ENV["BENCH_ROUNDS"]?.try(&.to_i) || 5).times do
    before = GC.stats.total_bytes
    start = Time.instant
    n.times { yield }
    times << (Time.instant - start).total_microseconds / n
    bytes << (GC.stats.total_bytes - before) / n
  end
  puts "#{label.ljust(52)} #{times.sort[2].round(1).to_s.rjust(10)} us  #{(bytes.sort[2] / 1024).round(1).to_s.rjust(10)} KB"
end

# Views parked here stay reachable, so the collector cannot free what is being weighed.
KEPT = [] of IssuesView | NotesView

private def live_bytes : Int64
  4.times { GC.collect }
  GC.prof_stats.heap_size.to_i64 - GC.prof_stats.free_bytes.to_i64
end

# Several copies, because one view of a small project is lost in the heap's own noise.
private def retained(label : String, copies = 4, & : -> IssuesView | NotesView)
  return if FILTER.try { |f| !label.includes?(f) }
  before = live_bytes
  copies.times { KEPT << yield }
  held = (live_bytes - before) / copies
  KEPT.clear
  puts "#{label.ljust(52)} #{(held / 1024).round(0).to_s.rjust(10)} KB retained"
end

# Prose with the shapes a writeup really holds: headings, fenced payloads and Korean.
private def prose(size : Int32, seed : Int32 = 0) : String
  String.build do |io|
    io << "# Finding " << seed << "\n\n"
    i = 0
    while io.bytesize < size
      case i % 6
      when 0 then io << "The endpoint reflects `q` without encoding, so a crafted link runs script in the victim's session.\n"
      when 1 then io << "재현 절차: 로그인한 뒤 아래 요청을 그대로 보내면 다른 사용자의 주문이 보인다.\n"
      when 2 then io << "```http\nGET /orders/" << i << " HTTP/1.1\nHost: api.example.com\n```\n"
      when 3 then io << "- step " << i << ": change the **id** and send it again\n"
      when 4 then io << "\n"
      else        io << "## Impact " << i << "\n"
      end
      i += 1
    end
  end
end

private def with_session(&)
  dir = File.tempname("gori-bench-session")
  Dir.mkdir_p(dir)
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(dir, "ca")), Gori::Verbs.registry,
    Gori::ProjectRegistry.new(dir).temp("bench"))
  yield session
ensure
  session.try(&.close)
  FileUtils.rm_rf(dir) if dir
end

private def scratch(&)
  path = File.tempname("gori-bench", ".db")
  store = Gori::Store.open(path)
  yield store
ensure
  store.try(&.close)
  {"", "-wal", "-shm"}.each { |ext| File.delete?("#{path}#{ext}") }
end

SCREEN = Screen.new(MemoryBackend.new(160, 48))
RECT   = Rect.new(0, 1, 160, 46)

private def fill_issues(store, count : Int32, notes : Int32) : Nil
  body = prose(notes)
  count.times do |i|
    store.insert_issue("Stored XSS in the comment form #{i}", Gori::Store::Severity.new(i % 5),
      "app#{i % 40}.example.com", nil, i % 3 == 0 ? "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H" : nil, notes: body)
  end
end

private def type(view : IssuesView, text : String) : Nil
  text.each_char { |c| view.query_insert(c) }
end

{ {"200x2KB", 200, 2048}, {"2000x2KB", 2000, 2048}, {"200x100KB", 200, 100 * 1024} }.each do |name, count, notes|
  next if FILTER.try { |f| !f.includes?("issues") }
  scratch do |store|
    fill_issues(store, count, notes)
    view = IssuesView.new
    measure("issues poll, list: #{name}", 5) { view.refresh_detail(store) }
    frame = -> { view.refresh_preview(store); view.render(SCREEN, RECT) }
    frame.call
    measure("issues frame, list: #{name}") { frame.call }
    measure("issues move + frame: #{name}") { view.move(1); frame.call; view.move(-1); frame.call }
    view.start_query
    type(view, "comment")
    measure("issues filter key: #{name}") { view.query_insert('x'); view.query_backspace }
    view.cancel_query
    view.mark_all
    measure("issues frame, all marked: #{name}") { view.render(SCREEN, RECT) }
    view.clear_marks
    id = view.selected_id || raise "no issue selected"
    10.times { |i| store.add_link(Gori::Store::LinkOwnerKind::Issue, id, Gori::Store::LinkRefKind::Flow, 1000_i64 + i) }
    view.open_detail(store)
    view.render(SCREEN, RECT)
    measure("issues poll, detail: #{name}", 5) { view.refresh_detail(store) }
    measure("issues frame, detail: #{name}") { view.render(SCREEN, RECT) }
    big = store.insert_repeater("https://api.example.com", ("GET /a HTTP/1.1\r\nHost: a\r\n\r\n" + "b" * 2_000_000).to_slice, false, true, nil, 0)
    store.add_link(Gori::Store::LinkOwnerKind::Issue, id, Gori::Store::LinkRefKind::Repeater, big)
    measure("issues poll, detail + 2 MB repeater: #{name}", 5) { view.refresh_detail(store) }
    view.enter_notes_insert!
    measure("issues notes key: #{name}") { view.notes_insert('x'); view.render(SCREEN, RECT); view.notes_backspace; view.render(SCREEN, RECT) }
    view.cancel_notes_edit
    view.close_detail
    measure("issues export markdown: #{name}", 1) { Gori::Issues::Export.markdown(store.issues, store, "bench") }
    measure("issues link picker rows: #{name}", 2) { store.issue_rows.map { |f| "##{f.id} #{f.title}" } }
  end
  scratch do |store|
    fill_issues(store, count, notes)
    retained("issues held: #{name}") { IssuesView.new.tap(&.reload(store)) }
  end
end

private def fill_notes(store, count : Int32, size : Int32) : Nil
  entries = Array.new(count) { |i| Gori::Notes::NoteEntry.new((i + 1).to_i64, prose(size, i)) }
  store.set_setting(Gori::Notes::DOCS_KEY, Gori::Notes.serialize(0, entries, count.to_i64 + 1))
end

{ {"10x4KB", 10, 4096}, {"40x64KB", 40, 64 * 1024}, {"4x1MB", 4, 1024 * 1024} }.each do |name, count, size|
  next if FILTER.try { |f| !f.includes?("notes") || f.includes?("issues") }
  scratch do |store|
    fill_notes(store, count, size)
    measure("notes open: #{name}", 2) { NotesView.new.reload(store) }
    view = NotesView.new
    view.reload(store)
    view.render(SCREEN, RECT)
    measure("notes poll, unchanged: #{name}", 5) { view.reload(store) }
    measure("notes frame: #{name}") { view.render(SCREEN, RECT); view.subtab_labels }
    measure("notes scroll + frame: #{name}") { view.scroll_view(3); view.render(SCREEN, RECT); view.scroll_view(-3); view.render(SCREEN, RECT) }
    view.enter_insert!
    measure("notes key: #{name}") { view.insert('x'); view.render(SCREEN, RECT); view.backspace; view.render(SCREEN, RECT) }
    measure("notes save one edit: #{name}", 2) { view.insert('x'); view.save(store) }
    measure("notes save + next poll: #{name}", 2) { view.insert('x'); view.save(store); view.reload(store) }
    measure("notes switch, no edit: #{name}", 2) { view.switch_note(1); view.save(store); view.switch_note(0); view.save(store) }
    measure("notes strip filter rows: #{name}", 2) do
      f = Gori::Repeater::SubtabFilter.parse("orders")
      view.filter_rows.each { |(t, b)| f.matches?(Gori::Repeater::SubtabFilter::Subject.new(t, b, "", "", [] of String)) }
    end
  end
  scratch do |store|
    fill_notes(store, count, size)
    raw = store.setting(Gori::Notes::DOCS_KEY) || raise "no notes stored"
    doc = Gori::Notes.parse(raw) || raise "notes do not parse"
    measure("notes part, parse: #{name}", 2) { Gori::Notes.parse(raw) }
    measure("notes part, serialize: #{name}", 2) { Gori::Notes.serialize(doc.cur, doc.notes, doc.next_id) }
    measure("notes part, store write: #{name}", 2) { store.set_setting("bench.copy", raw) }
    with_session do |session|
      fill_notes(session.store, count, size)
      host = FakeHost.new(session, :notes)
      tab = NotesController.new(host)
      tab.on_enter
      measure("notes tab frame: #{name}") { tab.render_body(SCREEN, RECT, :subtabs) }
      tab.start_subtab_filter
      "orders".each_char { |c| tab.handle_subtab_filter_key(Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), Termisu::Input::Modifier::None, c)) }
      measure("notes tab frame, strip filter on: #{name}", 5) { tab.render_body(SCREEN, RECT, :subtabs) }
    end
  end
  scratch do |store|
    fill_notes(store, count, size)
    retained("notes held: #{name}") { NotesView.new.tap(&.reload(store)) }
  end
end
