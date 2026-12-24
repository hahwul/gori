# What an Authorize run costs: time, connections and memory for a selection replayed under three
# identities, through the real `Authorize::Plan`.
#
#   crystal build bench/authorize_bench.cr -o bin/authorize_bench --release
#   [FLOWS=60] [RTT_MS=20] bin/authorize_bench
#
# The origin is on the loopback, so it adds the round trips a remote one has: RTT_MS per request,
# and CONNECT_RTTS more for the first one on a connection (TCP and TLS 1.3 take two).
require "../src/gori"
require "file_utils"

FLOWS        = (ENV["FLOWS"]? || "60").to_i
RTT_MS       = (ENV["RTT_MS"]? || "20").to_i
CONNECT_RTTS = 2
IDENTITIES   = [{name: "user", set: [{name: "Cookie", value: "s=B"}]}, {name: "anonymous", remove: ["Cookie"]}].to_json

class Origin
  getter port : Int32
  getter connections = 0
  getter requests = 0

  def initialize(@body : Bytes)
    server = TCPServer.new("127.0.0.1", 0)
    @port = server.local_address.port
    spawn do
      while conn = server.accept?
        @connections += 1
        spawn_serve(conn)
      end
    end
  end

  private def spawn_serve(conn : TCPSocket) : Nil
    spawn do
      sleep (RTT_MS * CONNECT_RTTS).milliseconds
      while Gori::Proxy::Codec::Http1.read_head(conn)
        @requests += 1
        sleep RTT_MS.milliseconds
        conn << "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{@body.size}\r\n\r\n"
        conn.write(@body)
        conn.flush
      end
    rescue IO::Error
    ensure
      conn.close
    end
  end
end

def measure(label : String, body : Bytes) : Nil
  dir = File.join(Dir.tempdir, "gori-authorize-bench-#{Random::Secure.hex(4)}")
  Dir.mkdir_p(dir)
  origin = Origin.new(body)
  store = Gori::Store.open(File.join(dir, "bench.db"))
  ids = (1..FLOWS).map do |i|
    head = "GET /page/#{i} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\nCookie: s=A\r\n\r\n"
    id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: i.to_i64, scheme: "http",
      host: "127.0.0.1", port: origin.port, method: "GET", target: "/page/#{i}",
      http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
    store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, body: body, duration_us: 1_i64))
    id
  end
  store.flush
  GC.collect
  before = GC.stats.heap_size - GC.stats.free_bytes
  options = Gori::Authorize::PlanOptions.new(store, flow_ids: ids, identities_json: IDENTITIES)
  plan = Gori::Authorize::Plan.build(options, Gori::Outbound.cli(nil, true))
  kept = [] of Gori::Authorize::Target
  cpu = Process.times
  took = Time.measure { plan.run { |_, target| kept << target } }
  used = Process.times
  GC.collect
  held = GC.stats.heap_size - GC.stats.free_bytes - before
  puts "%-10s %3d flows  %6.2f s  cpu %5.2f s  %4d requests  %4d connections  holds %6.1f MiB" % {
    label, kept.size, took.total_seconds, (used.utime + used.stime) - (cpu.utime + cpu.stime),
    origin.requests, origin.connections, held / 1048576.0,
  }
ensure
  store.try(&.close)
  FileUtils.rm_rf(dir) if dir
end

row = "<li>order 1041 shipped to the warehouse in the harbour, signed by a clerk</li>\n"
measure("4 KB", (row * 52).to_slice)
measure("1 MB", (row * 13_500).to_slice)
