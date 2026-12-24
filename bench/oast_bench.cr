# What the OAST tab costs the UI fiber the proxy shares (P6): opening a project that already
# holds callbacks, coming back to the tab, a burst landing, a frame, a filter key, and one poll
# of a busy listener. A NETWORK PEER decides how many callbacks there are and how large each one
# is, so every row here is one that must not grow with either.
#
# Build: crystal build bench/oast_bench.cr -o bin/oast_bench --release
# Run:   [BENCH_ONLY=label] bin/oast_bench
require "../src/gori"
require "../spec/support/memory_backend"
require "../spec/support/fake_host"
require "file_utils"

include Gori::Tui

lib LibCrypto
  fun evp_pkey_encrypt_init = EVP_PKEY_encrypt_init(ctx : EVP_PKEY_CTX) : Int
  fun evp_pkey_encrypt = EVP_PKEY_encrypt(ctx : EVP_PKEY_CTX, outbuf : UInt8*, outlen : SizeT*,
                                          inbuf : UInt8*, inlen : SizeT) : Int
end

FILTER = ENV["BENCH_ONLY"]?.presence

private def want?(label : String) : Bool
  (only = FILTER) ? label.includes?(only) : true
end

private def measure(label : String, n = 1, rounds = 5, &)
  return unless want?(label)
  times = [] of Float64
  bytes = [] of Float64
  rounds.times do
    GC.collect
    before = GC.stats.total_bytes
    start = Time.instant
    n.times { yield }
    times << (Time.instant - start).total_milliseconds / n
    bytes << (GC.stats.total_bytes - before) / n
  end
  report(label, times.sort[rounds // 2], bytes.sort[rounds // 2])
end

private def report(label : String, ms : Float64, bytes : Float64) : Nil
  puts "#{label.ljust(52)} #{ms.round(3).to_s.rjust(10)} ms  #{(bytes / 1024).round(1).to_s.rjust(12)} KB"
end

private def live_mb : Float64
  3.times { GC.collect }
  s = GC.stats
  (s.heap_size - s.free_bytes) / 1048576.0
end

ROOT = File.tempname("gori-oast-bench")
at_exit { FileUtils.rm_rf(ROOT) }

private def with_project(rows : Int32, raw : Int32, sessions : Int32 = 1, &)
  FileUtils.rm_rf(ROOT)
  Dir.mkdir_p(ROOT)
  project = Gori::ProjectRegistry.new(ROOT).temp("oastbench")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(File.join(ROOT, "ca")), Gori::Verbs.registry, project)
  begin
    sid = 0_i64
    sessions.times do |i|
      sid = session.store.insert_oast_session(nil, "interactsh", "https://oast#{i}.test", "c0rr3lat10n", "s3cret", nil, nil)
    end
    seed(session.store, sid, rows, raw)
    yield session, sid
  ensure
    session.close
  end
end

# Straight into the table in one transaction: the per-callback write is a row of its own below.
private def seed(store : Gori::Store, sid : Int64, rows : Int32, raw : Int32) : Nil
  return if rows == 0
  body = Bytes.new(raw) { |i| i % 80 == 79 ? 0x0a_u8 : 0x61_u8 }
  store.@db.transaction do |tx|
    rows.times do |n|
      tx.connection.exec("INSERT INTO oast_callbacks (session_id, created_at, provider_uid, protocol, method, source_ip, " \
                         "full_id, raw_request, raw_response) VALUES (?,?,?,?,?,?,?,?,?)",
        sid, 1_700_000_000_000_000_i64 + n, "seed-#{n}", "http", "GET", "203.0.113.#{n % 256}", "#{n}.oast.test", body, body)
    end
  end
end

private def interaction(n : Int32, raw : String) : Gori::Oast::Interaction
  Gori::Oast::Interaction.new(unique_id: "live-#{n}", protocol: "http", method: "GET", source_ip: "203.0.113.#{n % 256}",
    full_id: "#{n}.oast.test", raw_request: raw, raw_response: nil, at: Time.unix(1_700_000_000_i64 + n))
end

SCREEN = Screen.new(MemoryBackend.new(160, 48))
RECT   = Rect.new(0, 0, 160, 48)

private def key(k : Termisu::Input::Key, c : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: c)
end

{ {200, 1024}, {2000, 4096}, {20_000, 4096} }.each do |rows, raw|
  label = "#{rows} callbacks x #{raw // 1024} KB x 2"
  next unless want?("open: #{label}") || want?("held: #{label}")
  with_project(rows, raw) do |session, _|
    base = live_mb
    measure("open: #{label}", rounds: 3) { OastController.new(FakeHost.new(session, :oast)) }
    c = OastController.new(FakeHost.new(session, :oast))
    puts "#{"held: #{label}".ljust(52)} #{(live_mb - base).round(1).to_s.rjust(10)} MB"
    measure("re-enter: #{label}", rounds: 3) { c.on_enter }
    c.render_body(SCREEN, RECT, :body)
    measure("poll after a commit: #{label}", n: 20) { c.reconcile }
  end
end

if want?("poll after a commit: 100 sessions")
  with_project(200, 1024, sessions: 100) do |session, _|
    c = OastController.new(FakeHost.new(session, :oast))
    measure("poll after a commit: 100 sessions", n: 20) { c.reconcile }
  end
end

{1, 64, 256}.each do |burst|
  next unless want?("burst: #{burst}")
  with_project(0, 0) do |session, sid|
    c = OastController.new(FakeHost.new(session, :oast))
    raw = "GET / HTTP/1.1\r\nHost: x\r\n\r\n" + "a" * 1024
    n = 0
    measure("burst: #{burst} callbacks landing in one tick") do
      burst.times do
        n += 1
        c.@oast_events.send(Gori::Oast::CallbackEvent.new(sid, interaction(n, raw)))
      end
      c.drain_events
    end
  end
end

if want?("frame: list")
  with_project(2000, 256) do |session, _|
    c = OastController.new(FakeHost.new(session, :oast))
    measure("frame: list of 2000", n: 50) { c.render_body(SCREEN, RECT, :body) }
    c.start_cb_filter
    measure("filter key + frame over 2000", n: 20) do
      c.handle_cb_filter_key(key(Termisu::Input::Key::LowerA, '9'))
      c.render_body(SCREEN, RECT, :body)
      c.handle_cb_filter_key(key(Termisu::Input::Key::Backspace))
      c.render_body(SCREEN, RECT, :body)
    end
  end
end

{16 * 1024, 1024 * 1024, 8 * 1024 * 1024}.each do |raw|
  next unless want?("detail: #{raw // 1024} KB")
  with_project(1, raw) do |session, _|
    c = OastController.new(FakeHost.new(session, :oast))
    measure("detail open + first frame: #{raw // 1024} KB x 2") do
      c.handle_body_key(key(Termisu::Input::Key::Enter))
      c.render_body(SCREEN, RECT, :body)
      c.handle_body_key(key(Termisu::Input::Key::Escape))
    end
    c.handle_body_key(key(Termisu::Input::Key::Enter))
    measure("detail frame: #{raw // 1024} KB x 2", n: 5) { c.render_body(SCREEN, RECT, :body) }
    measure("detail caret step + frame: #{raw // 1024} KB x 2", n: 5) do
      c.handle_body_key(key(Termisu::Input::Key::Down))
      c.render_body(SCREEN, RECT, :body)
    end
  end
end

# The longest any OTHER fiber waits while `blk` runs on its own: what a proxied request or a key
# press feels, which a total does not say.
private def stall(label : String, &blk : -> Nil) : Nil
  return unless want?(label)
  worst = [] of Float64
  total = [] of Float64
  5.times do
    done = false
    start = Time.instant
    spawn { blk.call; done = true }
    last = Time.instant
    gap = Time::Span.zero
    until done
      Fiber.yield
      now = Time.instant
      gap = {gap, now - last}.max
      last = now
    end
    worst << gap.total_milliseconds
    total << (Time.instant - start).total_milliseconds
  end
  puts "#{label.ljust(52)} #{worst.sort[2].round(1).to_s.rjust(10)} ms longest stall (#{total.sort[2].round(1)} ms in all)"
end

private class CannedHttp < Gori::Oast::Http
  def initialize(@body : String)
  end

  def request(method : String, url : String, headers : Hash(String, String) = {} of String => String,
              body : String? = nil) : Gori::Oast::Http::Response
    Response.new(200, @body)
  end
end

private def oaep_encrypt(rsa : Gori::Oast::RsaKeyPair, data : Bytes) : Bytes
  ctx = LibCrypto.evp_pkey_ctx_new(rsa.handle, Pointer(Void).null)
  LibCrypto.evp_pkey_encrypt_init(ctx)
  md = LibCrypto.evp_sha256.as(Void*)
  { {0x1001, 4, Pointer(Void).null}, {0x1009, 0, md}, {0x1005, 0, md} }.each do |cmd, p1, p2|
    LibCrypto.evp_pkey_ctx_ctrl(ctx, 6, -1, cmd, p1, p2)
  end
  len = LibC::SizeT.new(256)
  buf = Bytes.new(256)
  LibCrypto.evp_pkey_encrypt(ctx, buf.to_unsafe, pointerof(len), data.to_unsafe, LibC::SizeT.new(data.size))
  buf[0, len.to_i]
ensure
  LibCrypto.evp_pkey_ctx_free(ctx) if ctx
end

stall("register: RSA-2048 keygen") { Gori::Oast::RsaKeyPair.generate_2048; nil }

if want?("poll: interactsh")
  rsa = Gori::Oast::RsaKeyPair.generate_2048
  aes = Bytes.new(32, &.to_u8)
  items = (0...2000).map do |n|
    json = {"protocol" => "http", "unique-id" => "x", "full-id" => "#{n}.oast.test", "remote-address" => "203.0.113.9",
            "raw-request" => "GET /#{n} HTTP/1.1\r\n\r\n#{"a" * 1024}", "raw-response" => "HTTP/1.1 200 OK\r\n\r\n",
            "timestamp" => "2026-12-24T00:00:00.000000#{n}Z"}.to_json
    cipher = OpenSSL::Cipher.new("aes-256-cfb")
    cipher.encrypt
    cipher.key = aes
    iv = Bytes.new(16, 7_u8)
    cipher.iv = iv
    io = IO::Memory.new
    io.write(iv)
    io.write(cipher.update(json))
    io.write(cipher.final)
    Base64.strict_encode(io.to_slice)
  end
  http = CannedHttp.new({"data" => items, "aes_key" => Base64.strict_encode(oaep_encrypt(rsa, aes))}.to_json)
  session = Gori::Oast::Session.new(1_i64, Gori::Oast::ProviderKind::Interactsh, "https://oast.test", "c", "s", rsa: rsa)
  prov = Gori::Oast::Interactsh.new("oast.test")
  raise "the canned poll does not decrypt" unless prov.poll(http, session).size == items.size
  stall("poll: interactsh, 2000 callbacks") { prov.poll(http, session); nil }
end

# The active scanner's look for the callbacks its planted payloads drew: the first one after a
# project opens faces every callback on file.
if want?("sweep")
  with_project(20_000, 4096) do |project, _sid|
    store = project.store
    measure("sweep: 20000 callbacks, no probe waiting") { Gori::Probe::OutOfBand.sweep(store, 0_i64) }
    store.insert_probe_oast_probe("neverseen0000001", "p", 1_i64, "ssrf_oast", "ssrf_oast", Gori::Probe::Category::ACTIVE,
      "Blind SSRF", Gori::Store::Severity::High, "acme.test", "https://acme.test/", nil, nil)
    measure("sweep: 20000 callbacks, one probe waiting") { Gori::Probe::OutOfBand.sweep(store, 0_i64) }
    stall("sweep: 20000 callbacks, one probe waiting") { Gori::Probe::OutOfBand.sweep(store, 0_i64); nil }
  end
end

# A custom endpoint that logs everything and answers with the whole log, every poll.
if want?("replay")
  with_project(0, 0) do |project, sid|
    {1500, 3000}.each do |n|
      c = OastController.new(FakeHost.new(project, :oast))
      body = (0...n).map { |i| {"id" => "r#{n}-#{i}", "body" => "GET / HTTP/1.1 #{"a" * 256}", "ip" => "203.0.113.1", "timestamp" => 1_700_000_000 + i} }.to_json
      prov = Gori::Oast::CustomHttp.new("https://log.test")
      sess = Gori::Oast::Session.new(sid, Gori::Oast::ProviderKind::CustomHttp, "https://log.test", "c", "")
      poller = Gori::Oast::Poller.new(prov, sess, CannedHttp.new(body), 1.hour, c.@oast_events)
      # Two identical polls by hand: the first is news, the second is the same log again.
      cycle = -> {
        done = false
        spawn { poller.poll_once_for_bench; done = true }
        loop do
          drained = c.drain_events # before `done` is asked: the fan-out waits on a full channel
          break if done && !drained
          Fiber.yield
        end
        nil
      }
      first = Time.measure { cycle.call }.total_milliseconds
      before = c.host_notes
      again = Time.measure { cycle.call }.total_milliseconds
      puts "#{"replay: #{n} callbacks, first poll".ljust(52)} #{first.round(1).to_s.rjust(10)} ms"
      puts "#{"replay: #{n} callbacks, same log again".ljust(52)} #{again.round(1).to_s.rjust(10)} ms  #{c.host_notes - before} announced again"
    end
  end
end

class Gori::Oast::Poller
  def poll_once_for_bench : Nil
    poll_once
  end
end

class Gori::Tui::OastController
  def host_notes : Int32
    @host.notifications.latest_id
  end
end
