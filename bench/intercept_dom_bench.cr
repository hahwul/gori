# What the Intercept and DOM tabs cost per key, per frame and per write: milliseconds and
# kilobytes allocated. Both tabs show bytes a peer chose the size of (a held body, a page's
# reports), so every row here is one that must not grow with that size.
#
# Build: crystal build bench/intercept_dom_bench.cr -o bin/intercept_dom_bench --release
# Run:   bin/intercept_dom_bench
require "../src/gori"
require "../spec/support/memory_backend"

include Gori::Tui

W = 160
H =  45

def measure(name : String, n : Int32, & : Int32 ->) : Nil
  yield -1 # warm
  bytes = GC.stats.total_bytes
  t = Time.instant
  n.times { |i| yield i }
  ms = (Time.instant - t).total_milliseconds / n
  kb = (GC.stats.total_bytes - bytes) / 1024.0 / n
  puts "#{name.ljust(58)} #{ms.round(3).to_s.rjust(10)} ms #{kb.round(1).to_s.rjust(12)} KB"
end

def with_bench_store(& : Gori::Store ->) : Nil
  path = File.tempname("gori-bench", ".db")
  store = Gori::Store.open(path)
  begin
    yield store
  ensure
    store.close
    {"", "-wal", "-shm"}.each { |s| File.delete?("#{path}#{s}") }
  end
end

def held(store : Gori::Store) : Gori::Interceptor
  Gori::Interceptor.new(Gori::Scope.load(store)).tap(&.toggle)
end

def request(body_kb : Int32, sep : String = "\n") : Bytes
  line = %({"id":1,"tok":"abcdefghijklmnop"}#{sep})
  body = line * {body_kb * 1024 // line.bytesize, 1}.max
  "POST /api/v1/submit HTTP/1.1\r\nHost: api.example.com\r\nContent-Type: application/json\r\n" \
  "Content-Length: #{body.bytesize}\r\n\r\n#{body}".to_slice
end

def hold(ic : Gori::Interceptor, raw : Bytes) : Nil
  ic.enqueue_request(raw, method: "POST", target: "/api/v1/submit", host: "api.example.com", port: 443, scheme: "https")
end

BACKEND = MemoryBackend.new(W, H)

def frame(view : InterceptView) : Nil
  view.render(Screen.new(BACKEND), Rect.new(0, 0, W, H))
end

with_bench_store do |store|
  {64, 1024, 4096}.each do |kb|
    ic = held(store)
    hold(ic, request(kb))
    view = InterceptView.new
    view.reload(ic)
    view.toggle_edit
    view.edit_insert('x')
    measure("intercept: key in the head, #{kb} KB body", 10) { view.edit_insert('x'); frame(view) }
    20.times { view.edit_move(1, 0) }
    measure("intercept: key in the body, #{kb} KB body", 10) { view.edit_insert('x'); frame(view) }
    measure("intercept: frame, #{kb} KB edited body", 10) { frame(view) }
  end

  ic = held(store)
  2.times { hold(ic, request(4096)) }
  view = InterceptView.new
  view.reload(ic)
  measure("intercept: step to another 4 MB hold", 10) { |i| view.move(i.even? ? 1 : -1); frame(view) }

  ic = held(store)
  payload = (%({"op":"tick","n":1234567890}\n) * 9000).to_slice
  40.times do
    ic.enqueue_ws(payload, to_server: true, method: "GET", target: "/ws", host: "echo.test", port: 80, scheme: "http",
      flow_id: 5_i64, binary: false)
  end
  view = InterceptView.new
  view.reload(ic)
  measure("intercept: frame, 40 WebSocket holds of 256 KB", 10) { frame(view) }

  {% for shape in [{40, 256}, {1000, 1}] %}
    raw = request({{ shape[1] }})
    rows = Array.new({{ shape[0] }}) do |i|
      Gori::Store::HeldRow.new("tok", i.to_i64 + 1, "request", "POST", "a.test", 443, "https", "/x", raw, 0_i64)
    end
    measure("intercept: publish #{rows.size} holds of {{ shape[1] }} KB again", 10) { store.publish_intercept_held("tok", rows) }
  {% end %}
end

def entry(i : Int32, value_size : Int32 = 4096) : Gori::Dom::Entry
  page = "https://app.test/page/#{i % 40}"
  stack = Array.new(8) { |f| "render#{f}\thttps://app.test/static/js/app.#{i % 7}.js:#{f + 1}:#{i + 1}" }.join('\n')
  Gori::Dom::Entry.new(Gori::Dom::Kind::Sink, page, "#{page}?q=#{i}#name=x", "innerHTML", "query:q",
    "https://app.test/static/js/app.#{i % 7}.js:1:#{i + 1}", "<div class=row>#{"payload " * (value_size // 8)}</div>",
    value_size.to_i64, stack, "", "", 1_i64)
end

with_bench_store do |store|
  5000.times.each_slice(200) { |s| store.record_dom_events("app.test", s.map { |i| entry(i) }) }
  store.flush
  measure("dom: store one report of 1 write, table at its cap", 30) { |i| store.record_dom_events("app.test", [entry(i + 10)]) }
  measure("dom: store one report of 200 new writes, at the cap", 5) do |i|
    store.record_dom_events("app.test", (0...200).map { |n| entry(10_000 + (i + 1) * 200 + n) })
  end

  view = DomView.new(Gori::Dom::Kind::Sink)
  view.reload(store)
  rect = Rect.new(0, 0, W, H)
  measure("dom: reload the list", 20) { view.reload(store) }
  measure("dom: a commit that was not the table's", 50) { view.refresh(store) }
  measure("dom: move the cursor and draw", 50) do |i|
    view.move(i.even? ? 1 : -1)
    view.sync_detail(store)
    view.render(Screen.new(BACKEND), rect, true, true, true)
  end
  measure("dom: frame", 50) { view.render(Screen.new(BACKEND), rect, true, true, true) }
  view.filter.start
  measure("dom: type a filter character", 10) do |i|
    key = i.even? ? Termisu::Input::Key.from_char('d') : Termisu::Input::Key::Backspace
    view.filter.handle_key(Termisu::Event::Key.new(key, Termisu::Input::Modifier::None, i.even? ? 'd' : nil))
    view.refilter
  end
  view.filter.handle_key(Termisu::Event::Key.new(Termisu::Input::Key.from_char('d'), Termisu::Input::Modifier::None, 'd'))
  view.refilter
  measure("dom: filter cursor movement, unchanged query", 50) { view.refilter }
end

# What the connection that carries a page's report waits for. Over HTTP/2 that is the one fiber
# reading every stream of the connection.
with_bench_store do |store|
  scope = Gori::Scope.load(store)
  scope.add("include", "host", "app.test")
  hooks = Gori::Dom::Hooks.new(scope, store)
  hooks.enable
  take = ->(body : Bytes) { hooks.report(hooks.script.path, "https", "app.test", 443, body) }
  item = ->(value : String) { {k: "innerHTML", f: "query:q", v: value, s: "render (https://app.test/a.js:1:2)", u: "https://app.test/p", n: 1} }
  usual = {t: "", e: Array.new(5) { |i| item.call("<b>#{i}</b>" * 200) }, l: [] of String}.to_json.to_slice
  full = {t: "", e: Array.new(60) { |i| item.call("<b>#{i}</b>" * 500) }, l: [] of String}.to_json.to_slice
  handler = %q(function(e){ if (e.origin.indexOf("a") > -1) { /* c */ go("x\n", 'y', /z/g) } }) * 50
  listeners = {t: "", e: [] of String, l: Array.new(55) { {s: "", h: handler, n: 1, o: "", m: "", u: ""} }}.to_json.to_slice
  escapes = %({"t":"\\ud83d#{"\\n" * 127_000}"}).to_slice
  capture = Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "app.test", port: 443, method: "POST",
    target: "/x", http_version: "HTTP/1.1", head: "POST /x HTTP/1.1\r\n\r\n".to_slice, body: Bytes.new(256 * 1024, 0x61_u8),
    source: Gori::FlowSource::Kind::Proxy)

  # The time in `report` alone, with the reports before it stored.
  time = ->(name : String, n : Int32, body : Bytes, queued : Int32) do
    ms = 0.0
    n.times do
      queued.times { store.insert_flow_deferred(capture) }
      t = Time.instant
      take.call(body)
      ms += (Time.instant - t).total_milliseconds
      while hooks.@storing
        sleep 1.millisecond
      end
      store.await_writes
    end
    puts "#{name.ljust(58)} #{(ms / n).round(3).to_s.rjust(10)} ms"
  end
  time.call("dom: take a page's usual report (5 writes)", 50, usual, 0)
  time.call("dom: take one of #{full.size // 1024} KB (60 writes)", 10, full, 0)
  time.call("dom: take one of #{listeners.size // 1024} KB (55 listeners)", 10, listeners, 0)
  time.call("dom: take one of #{escapes.size // 1024} KB of escapes", 10, escapes, 0)
  time.call("dom: take the usual one behind 50 queued captures", 10, usual, 50)
  measure("dom: read #{escapes.size // 1024} KB of escapes", 10) { Gori::Dom::Report.parse(escapes, "https://app.test") }
end
