# The Repeater tab's own costs, on the UI fiber the proxy shares (P6): a keystroke in the
# request, a caret step, an idle frame, a send's assembly, an answer landing, and — over a whole
# project of tabs — the open and the poll that follows every commit. The same for a WebSocket
# tab, whose lists grow with the session.
#
# `text_area_keystroke_bench.cr` measures the editor alone. What the Repeater adds on top of it
# (Content-Length reflection, `§…§` regions, the chain tooltip) is measured here.
#
# Build: crystal build bench/repeater_bench.cr -o bin/repeater_bench --release
# Run:   [BENCH_ONLY=label] bin/repeater_bench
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
  puts "#{label.ljust(44)} #{times.sort[2].round(1).to_s.rjust(10)} us  #{(bytes.sort[2] / 1024).round(1).to_s.rjust(10)} KB"
end

private def json_body(size : Int32, pretty : Bool) : String
  String.build do |io|
    io << "{\"items\":["
    i = 0
    while io.bytesize < size
      io << ',' if i > 0
      io << '\n' if pretty
      io << %({"id":) << i << %(,"name":"item ) << i << %(","note":"a short note about it"})
      i += 1
    end
    io << '\n' if pretty
    io << "]}"
  end
end

private def request(size : Int32, pretty : Bool = true, extra : String = "") : String
  body = json_body(size, pretty)
  "POST /api/items?q=probe HTTP/1.1\r\nHost: api.example.com\r\nContent-Type: application/json\r\n" \
  "Cookie: session=abcdef0123456789\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n#{body}"
end

private def response(size : Int32, pretty : Bool = false) : Gori::Repeater::Result
  body = json_body(size, pretty).to_slice
  head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.size}\r\n\r\n".to_slice
  Gori::Repeater::Result.new(head, body, Gori::Proxy::Codec::Http1.parse_response_head(head), 1200_i64)
end

private def view(text : String, evidence : Bool = false) : RepeaterView
  v = RepeaterView.new
  v.restore("https://api.example.com", text, false, true, evidence: evidence)
  v.focus_pane(:request)
  v
end

SCREEN = Screen.new(MemoryBackend.new(160, 48))
RECT   = Rect.new(0, 0, 160, 48)

SIZES = {"2 KB" => 2048, "64 KB" => 64 * 1024, "1 MB" => 1024 * 1024}

SIZES.each do |name, size|
  text = request(size)
  v = view(text)
  v.enter_request_insert!
  v.render(SCREEN, RECT)
  measure("key: #{name}") { v.edit_insert('x'); v.render(SCREEN, RECT); v.edit_backspace; v.render(SCREEN, RECT) }
  one = view(request(size, pretty: false))
  one.enter_request_insert!
  measure("key: #{name}, one line") { one.edit_insert('x'); one.render(SCREEN, RECT); one.edit_backspace; one.render(SCREEN, RECT) }
  measure("caret: #{name}") { v.edit_move(1, 0); v.render(SCREEN, RECT); v.edit_move(-1, 0); v.render(SCREEN, RECT) }
  measure("idle frame: #{name}") { v.render(SCREEN, RECT) }
  marked = view(text.sub("probe", "§probe¦base64-encode§"))
  marked.enter_request_insert!
  measure("key: #{name}, marker") { marked.edit_insert('x'); marked.render(SCREEN, RECT); marked.edit_backspace; marked.render(SCREEN, RECT) }
  captured = view(text, evidence: true)
  measure("idle frame: #{name}, captured") { captured.render(SCREEN, RECT) }
  measure("send bytes: #{name}") { v.request_bytes }
  priced = view(text.gsub("a short note", "costs $5 now"))
  measure("send bytes: #{name}, $ in the body") { priced.request_bytes }
  measure("restore: #{name}") { view(text) }
end

SIZES.each do |name, size|
  v = view(request(256))
  res = response(size)
  measure("answer: #{name}") { v.apply(res, remember: false); v.render(SCREEN, RECT) }
  v.focus_pane(:response)
  measure("response step: #{name}") { v.resp_move(1, 0); v.render(SCREEN, RECT); v.resp_move(-1, 0); v.render(SCREEN, RECT) }
end

# --- a WebSocket tab: its MESSAGES list, and the transcript a send brings back ---

WS_UPGRADE = "GET /chat HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

{100, 5000}.each do |count|
  v = RepeaterView.new
  v.restore("wss://api.example.com", WS_UPGRADE, false, true,
    ws_messages: Array.new(count) { |i| Gori::Store::WsOutMessage.text(%({"id":#{i},"op":"subscribe","room":"general-#{i}"})) })
  v.focus_pane(:request)
  v.render(SCREEN, RECT)
  measure("ws idle frame: #{count} messages") { v.render(SCREEN, RECT) }
  v.enter_request_insert!
  measure("ws key: #{count} messages", 10) { v.edit_insert('x'); v.render(SCREEN, RECT); v.edit_backspace; v.render(SCREEN, RECT) }
  frames = Array.new(count) do |i|
    Gori::Repeater::WsEngine::Message.new(i.even? ? "out" : "in", 1, %({"id":#{i},"event":"message","text":"hello there #{i}"}).to_slice)
  end
  answer = Gori::Repeater::WsEngine::Result.new("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".to_slice,
    frames, 1000_i64, upgraded: true)
  measure("ws answer: #{count} frames", 4) { v.apply_ws(answer); v.render(SCREEN, RECT) }
  measure("ws idle frame: #{count} frames shown") { v.render(SCREEN, RECT) }
end

# --- a project of tabs ---

private def with_project(tabs : Int32, req_size : Int32, resp_size : Int32, & : FakeHost ->)
  root = File.tempname("gori-repeater-bench")
  Dir.mkdir_p(root)
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(root, "ca")), Gori::Verbs.registry,
    Gori::ProjectRegistry.new(root).temp("bench"))
  text = request(req_size)
  head, body = text.split("\r\n\r\n", 2)
  res = response(resp_size)
  tabs.times do |i|
    flow = session.store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: i.to_i64 + 1, scheme: "https", host: "api.example.com", port: 443, method: "POST",
      target: "/api/items?q=probe", http_version: "HTTP/1.1", head: "#{head}\r\n\r\n".to_slice, body: body.to_slice,
      source: Gori::FlowSource::Kind::Proxy))
    session.store.update_response(Gori::Store::CapturedResponse.new(flow_id: flow, status: 200, head: res.head, body: res.body, ttfb_us: 10_i64, duration_us: 1200_i64))
    id = session.store.insert_repeater("https://api.example.com", text.to_slice, false, true, flow, i)
    session.store.update_repeater_response(id, res.head, res.body, nil, 1200_i64,
      request_sha256: Gori::Evidence.request_digest(text.to_slice))
  end
  yield FakeHost.new(session, :repeater)
ensure
  session.try(&.close)
  FileUtils.rm_rf(root) if root
end

[{100, 2048, 64 * 1024}, {100, 64 * 1024, 1024 * 1024}].each do |tabs, req, resp|
  label = "#{tabs} tabs, #{req // 1024} KB / #{resp // 1024} KB"
  next if FILTER.try { |f| {"open: ", "poll: ", "strip: ", "held: "}.none? { |l| "#{l}#{label}".includes?(f) } }
  with_project(tabs, req, resp) do |host|
    measure("open: #{label}", 1) { RepeaterController.new(host) }
    GC.collect
    before = GC.stats
    kept = RepeaterController.new(host)
    GC.collect
    after = GC.stats
    held = (after.heap_size - after.free_bytes).to_i64 - (before.heap_size - before.free_bytes).to_i64
    puts "#{"held: #{label}".ljust(44)} #{(held / 1048576).round(1).to_s.rjust(10)} MB"
    kept.reconcile
    measure("poll: #{label}", 5) { kept.reconcile }
    measure("strip: #{label}") { kept.render_body(SCREEN, RECT, :body) }
  end
end
