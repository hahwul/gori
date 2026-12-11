# Where does a Discover run's wall clock go, and how many requests does it spend?
#
# A run is network-bound until something starves the worker pool, so the number that ranks an
# optimization is UTILIZATION: average in-flight = Σ(send durations) / wall, against a
# fixed-delay origin. ≈ `--conc` means saturated, and only fewer requests or a shorter RTT
# help. Far below means per-response CPU or a calibration window is holding the pool. The
# in-flight timeline shows where.
#
# The origin is a SEPARATE PROCESS (this binary re-run as `origin`), on 127.0.0.1 and
# `--port` (default: an ephemeral one). An in-process server would share the single-threaded
# scheduler and distort exactly the number this measures. It serves one deterministic site:
#   /                    links /d0../dN-1/index.html, every --link, and --users /users/<n>/profile
#   /dN/index.html       200 page, so /dN/ is swept
#   --hits words         200 at / and under each /dN/ (default login,config.php,.env)
#   anything else        404 of --miss-bytes
#
# The origin's `sleep` wakes ~25 ms into a 20 ms delay when its process is idle and on time
# when it is busy (macOS timer slack), so a client change that leaves the origin idler can
# read as SLOWER on a 20 ms origin. Compare spans, not just wall, when that happens.
#
# Build: crystal build bench/discover_conc_diag.cr -o bin/discover_conc_diag --release
# Run:   bin/discover_conc_diag --conc 80 --delay-ms 1 --miss-bytes 65536
#        bin/discover_conc_diag --no-spider --exts php,bak,json
#        bin/discover_conc_diag --identity            (send `Accept-Encoding: identity`)
#        bin/discover_conc_diag --dirs 0 --hits "" --link /app/users/5/profile
#        bin/discover_conc_diag --fake --delay-ms 0   (in-process backend: the CPU ceiling)
require "http/server"
require "compress/gzip"
require "option_parser"
require "digest/sha1"

module Gori
  class Error < Exception; end
end

require "../src/gori/discover/engine"
require "../src/gori/discover/wordlist"
# `Env.expand_bindings` calls `Bindings.boundary_forging?`, and env.cr cannot require
# bindings.cr back without a cycle, so a partial build that stops at the engine needs this.
require "../src/gori/bindings"

alias D = Gori::Discover
alias R = Gori::Repeater::Result

class Site
  SALAD = %w[alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike
    november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu]

  property dirs = 5
  property miss_bytes = 1024
  property hits = %w[login config.php .env]
  property links = [] of String
  property users = 0
  @filler = Hash({Int32, Int32}, String).new

  def respond(path : String) : {Int32, String, String}
    if path == "/"
      hrefs = (0...@dirs).map { |i| "/d#{i}/index.html" } + @links + (1..@users).map { |i| "/users/#{i}/profile" }
      return {200, "text/html", page(hrefs.map { |h| %(<a href="#{h}">x</a>) }.join("\n"), 2000, 1)}
    end
    if path.matches?(/\A\/d\d+\/index\.html\z/) || @links.includes?(path) || path.matches?(/\A\/users\/\d+\/profile\z/)
      return {200, "text/html", page("<h1>#{path}</h1>", 1500, path.bytesize)}
    end
    if (m = path.match(/\A(\/(?:d\d+\/)?)([^\/]+)\z/)) && @hits.includes?(m[2])
      return {200, m[2].starts_with?('.') ? "text/plain" : "text/html", "#{m[2]} at #{m[1]} :: #{filler(800, m[2].bytesize * 13)}"}
    end
    {404, "text/html", page("<h1>Not Found</h1>", @miss_bytes, 42)}
  end

  private def page(head : String, bytes : Int32, seed : Int32) : String
    "<html><body>#{head}<p>#{filler(bytes, seed)}</p></body></html>"
  end

  private def filler(bytes : Int32, seed : Int32) : String
    @filler[{bytes, seed}] ||= String.build do |io|
      i = seed
      while io.bytesize < bytes
        io << SALAD[i % SALAD.size] << ' '
        i = i &* 7 &+ 3
        io << '\n' if i % 11 == 0
      end
    end
  end
end

# The origin. gzip bodies are compressed once per distinct body, so the origin's own deflate
# never becomes the bottleneck being measured.
def serve(site : Site, delay : Time::Span, port : Int32, ready : IO) : Nil
  gz = Hash(String, Bytes).new
  server = HTTP::Server.new do |ctx|
    sleep delay if delay > Time::Span.zero
    status, ct, body = site.respond(ctx.request.path)
    ctx.response.status_code = status
    ctx.response.content_type = ct
    if ctx.request.headers["Accept-Encoding"]?.try(&.includes?("gzip"))
      ctx.response.headers["Content-Encoding"] = "gzip"
      packed = gz[body] ||= begin
        io = IO::Memory.new
        Compress::Gzip::Writer.open(io, &.print(body))
        io.to_slice
      end
      ctx.response.write(packed)
    else
      ctx.response.print body
    end
  end
  addr = server.bind_tcp("127.0.0.1", port)
  ready.puts addr.port
  ready.flush
  server.listen
end

class FakeSite < D::Backend
  def initialize(@site : Site, @delay : Time::Span)
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    sleep @delay if @delay > Time::Span.zero
    status, ct, body = @site.respond(target.partition('?')[0])
    head = "HTTP/1.1 #{status} X\r\nContent-Type: #{ct}\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    R.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

# Timestamps every send, as microsecond offsets from the run's start.
class Recorder < D::Backend
  getter spans = [] of {Int64, Int64, String}
  getter body_bytes = 0_i64

  def initialize(@inner : D::Backend)
    @t0 = Time.instant
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : R
    a = (Time.instant - @t0).total_microseconds.to_i64
    r = @inner.fetch(scheme, host, port, target)
    @body_bytes += r.body.try(&.size) || 0
    @spans << {a, (Time.instant - @t0).total_microseconds.to_i64, target}
    r
  end

  delegate request_head, sni, http2?, close, to: @inner

  def resend_gate=(gate : Proc(String?)) : Nil
    @inner.resend_gate = gate
  end
end

site = Site.new
conc = 20
delay = 20.milliseconds
exts = [] of String
spider = true
fake = false
identity = false
buckets = 10
list = false
port = 0
origin_mode = ARGV.first? == "origin"
ARGV.shift if origin_mode

OptionParser.parse do |p|
  p.on("--conc N", "worker concurrency (20)") { |v| conc = v.to_i }
  p.on("--delay-ms N", "origin delay per request (20)") { |v| delay = v.to_i.milliseconds }
  p.on("--miss-bytes N", "404 body size (1024)") { |v| site.miss_bytes = v.to_i }
  p.on("--dirs N", "linked /dN/ directories (5)") { |v| site.dirs = v.to_i }
  p.on("--hits LIST", "wordlist entries that answer 200") { |v| site.hits = v.split(',').reject(&.empty?) }
  p.on("--link PATH", "an extra 200 page linked from / (repeatable)") { |v| site.links << v }
  p.on("--users N", "link /users/1..N/profile from /") { |v| site.users = v.to_i }
  p.on("--exts LIST", "--extensions") { |v| exts = v.split(',').reject(&.empty?) }
  p.on("--no-spider", "brute-force only") { spider = false }
  p.on("--identity", "send Accept-Encoding: identity") { identity = true }
  p.on("--fake", "in-process backend, no origin") { fake = true }
  p.on("--list", "print every finding's URL") { list = true }
  p.on("--buckets N", "timeline buckets (10)") { |v| buckets = v.to_i }
  p.on("--port N", "origin port on 127.0.0.1 (0 = ephemeral)") { |v| port = v.to_i }
end

if origin_mode
  serve(site, delay, port, STDOUT)
  exit
end

child = nil.as(Process?)
if fake
  inner = FakeSite.new(site, delay).as(D::Backend)
else
  args = ["origin", "--port", port.to_s, "--delay-ms", delay.total_milliseconds.to_i.to_s, "--miss-bytes", site.miss_bytes.to_s,
          "--dirs", site.dirs.to_s, "--hits", site.hits.join(','), "--users", site.users.to_s]
  site.links.each { |l| args << "--link" << l }
  proc = Process.new(Process.executable_path || abort("no executable path"), args, output: :pipe, error: :inherit)
  child = proc
  port = (proc.output.gets || abort("origin did not start")).to_i
  headers = identity ? [{"Accept-Encoding", "identity"}] : [] of {String, String}
  inner = D::Sender.new(verify: false, keep_alive: true, idle_conns: conc,
    headers: headers).as(D::Backend)
end

cfg = D::Config.new(concurrency: conc, extensions: exts, spider: spider,
  containment: D::Containment::SameOrigin)
rec = Recorder.new(inner)
engine = D::Engine.new("http://127.0.0.1:#{port}/", D::Wordlist.builtin, rec, cfg)
found = [] of String
errors = 0_i64
stats = nil.as(D::RunStats?)
t0 = Time.instant
engine.run do |ev|
  case ev
  when D::FindingEvent then found << ev.finding.url
  when D::DoneEvent    then errors = ev.progress.errors; stats = ev.stats
  when D::ErrorEvent   then STDERR.puts "error: #{ev.message}"
  end
end
wall = (Time.instant - t0).total_microseconds.to_i64
child.try(&.terminate)

spans = rec.spans
busy = spans.sum(0_i64) { |a, b, _| b - a }
util = busy / wall.to_f
puts "conc=#{conc} delay=#{delay.total_milliseconds.to_i}ms miss=#{site.miss_bytes}B exts=#{exts.join(',')} " \
     "spider=#{spider} #{fake ? "fake" : identity ? "identity" : "gzip"}"
puts "wall=#{(wall / 1000.0).round(1)}ms sent=#{spans.size} found=#{found.size} errors=#{errors} " \
     "avg_inflight=#{util.round(2)} (#{(100 * util / conc).round(1)}% of conc) " \
     "mean_span=#{(busy / {spans.size, 1}.max / 1000.0).round(2)}ms body_bytes=#{rec.body_bytes}"
if (snd = inner.as?(D::Sender)) && (ps = snd.pool_stats)
  puts "pool: dialed=#{ps.dialed} reused=#{ps.reused} stale=#{ps.stale_retries}"
end
# The found SET, not its size: an optimization must leave this line unchanged. Paths only, so
# runs on different ports compare.
paths = found.map(&.sub(/\Ahttps?:\/\/[^\/]+/, "")).sort!
puts "found set: #{Digest::SHA1.hexdigest(paths.join('\n'))[0, 12]}"
found.each { |u| puts "  found #{u}" } if list
if s = stats
  puts "stats: calibrated_out=#{s.calibrated_out} template_dirs_skipped=#{s.template_dirs_skipped}"
end
dups = spans.map(&.[2]).tally.count { |_, v| v > 1 }
puts "duplicate targets: #{dups}"

bw = {wall // buckets, 1_i64}.max
line = (0...buckets).map do |i|
  lo = i * bw
  hi = lo + bw
  (spans.sum(0_i64) { |a, b, _| ({b, hi}.min - {a, lo}.max).clamp(0_i64, Int64::MAX).to_i64 } / bw.to_f).round(1)
end
puts "inflight per #{(bw / 1000.0).round(1)}ms: #{line.join(' ')}"

# A calibration probe is `<dir><16 hex>[.ext]` (`Engine#bogus_name`).
cal = Hash(String, {Int64, Int64}).new
spans.each do |a, b, t|
  next unless m = t.match(/\A(.*\/)[0-9a-f]{16}(\.[^\/]*)?\z/)
  lo, hi = cal[m[1]]? || {Int64::MAX, 0_i64}
  cal[m[1]] = { {lo, a}.min, {hi, b}.max }
end
windows = cal.values.map { |lo, hi| hi - lo }
puts "calibrated dirs=#{cal.size} window mean=#{(windows.sum(0_i64) / {windows.size, 1}.max / 1000.0).round(1)}ms: #{cal.keys.sort!.join(' ')}"
