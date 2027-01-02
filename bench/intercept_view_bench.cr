# Isolate unchanged Intercept preview frames from storage and terminal I/O.
# crystal run --release bench/intercept_view_bench.cr
require "../src/gori"
require "../spec/support/memory_backend"

include Gori::Tui

path = File.tempname("gori-intercept-bench", ".db")
store = Gori::Store.open(path)
begin
  puts "shape,body_bytes,us_per_frame,allocated_bytes_per_frame"
  { {"short lines", "hello world\n" * 5000}, {"long line", "x" * 65536}, {"wide glyphs", "한글" * 10000} }.each do |shape, body|
    ic = Gori::Interceptor.new(Gori::Scope.load(store))
    ic.toggle
    raw = "POST /upload HTTP/1.1\r\nHost: a.test\r\n\r\n#{body}".to_slice
    ic.enqueue_request(raw, method: "POST", target: "/upload", host: "a.test", port: 80, scheme: "http")
    view = InterceptView.new
    view.reload(ic)
    screen = Screen.new(MemoryBackend.new(160, 45))
    rect = Rect.new(0, 0, 160, 45)
    3.times { view.render(screen, rect) }
    times = [] of Float64
    bytes = [] of UInt64
    5.times do
      GC.collect
      before = GC.stats.total_bytes
      elapsed = Time.measure { 30.times { view.render(screen, rect) } }
      times << elapsed.total_microseconds / 30
      bytes << (GC.stats.total_bytes - before) // 30
    end
    puts "#{shape},#{body.bytesize},#{times.sort[2].round(1)},#{bytes.sort[2]}"
  end
ensure
  store.close
  {"", "-wal", "-shm"}.each { |suffix| File.delete?("#{path}#{suffix}") }
end
