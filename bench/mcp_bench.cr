# Build the same harness on each revision:
# crystal build bench/mcp_bench.cr -O2 --no-debug -o bin/mcp_bench
# In-memory stdio, no tool calls or project. Includes parsing and dispatch.
# Usage fixtures are local JSON lines. B/op is GC allocation, not peak RSS.
require "file_utils"
require "../src/gori"
require "../src/gori/linux_link"

private alias Usage = Gori::MCP::UsageLog

private class Sink < IO
  getter frames = 0
  getter bytes = 0_i64

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @bytes += slice.size
  end

  def flush : Nil
    @frames += 1
  end
end

private def sample(label, count, &)
  yield
  GC.collect
  times = [] of Float64
  sizes = [] of Float64
  7.times do
    before = GC.stats.total_bytes
    start = Time.instant
    yield
    times << (Time.instant - start).total_microseconds / count
    sizes << (GC.stats.total_bytes - before) / count
  end
  puts "#{label.ljust(25)} #{times.sort[3].round(3)} us/op  #{sizes.sort[3].round} B/op"
end

private def rpc(label, count, *, frames = count, &)
  lines = String.build do |io|
    count.times { |i| io << (yield i) << '\n' }
  end
  sample(label, count) do
    sink = Sink.new
    Gori::MCP::Server.new(nil, allow_actions: false, verify_upstream: true,
      input: IO::Memory.new(lines), output: sink).run
    raise "lost frames" unless sink.frames == frames
    raise "empty reply" if frames > 0 && sink.bytes.zero?
  end
end

private def request(method, id, modern = false)
  meta = modern ? %(,"params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}) : ""
  %({"jsonrpc":"2.0","id":#{id.to_json},"method":"#{method}"#{meta}})
end

private def transport
  rpc("ping", 5000) { |i| request("ping", i) }
  rpc("modern ping", 3000) { |i| request("ping", "req-#{i}", true) }
  rpc("unknown method", 3000) { |i| request("absent", "req-#{i}") }
  rpc("notifications", 5000, frames: 0) { %({"jsonrpc":"2.0","method":"notifications/other"}) }
  rpc("initialize", 300) { |i| request("initialize", i) }
  rpc("discover", 300) { |i| request("server/discover", i, true) }
  rpc("tools/list", 200) { |i| request("tools/list", i) }
  rpc("modern tools/list", 200) { |i| request("tools/list", i, true) }
  rpc("prompts/list", 500) { |i| request("prompts/list", i) }
  rpc("batch 32 pings", 200) { |i| "[" + Array.new(32) { |k| request("ping", i * 32 + k) }.join(",") + "]" }
  rpc("batch 4 listings", 50) { |i| "[" + Array.new(4) { |k| request("tools/list", i * 4 + k) }.join(",") + "]" }
end

private def report(path, label, line, count = 8000)
  File.write(path, (line + "\n") * count)
  sample(label, count) do
    result = Usage::Summary.read(path)
    raise "lost events" unless result.sessions == 1 && result.calls + result.catalogue_bytes.size == count
  end
end

private def usage(path)
  prefix = %({"t":"c","at":1234567890,"sid":"1234abcd","tool":"list_notes","args":["limit","fields"],)
  report(path, "usage calls", prefix + %("result":"ok","bytes":120,"ms":1}))
  report(path, "usage extras", prefix + %("extra":2,"result":"ok","bytes":120,"ms":1,"undelivered":true}))
  report(path, "usage errors", prefix + %("result":"INVALID_ARGUMENT","field":"limit","bytes":120,"ms":1}))
  report(path, "usage listings", %({"t":"l","at":1234567890,"sid":"1234abcd","bytes":102400,"tools":100}))
  log = Usage.new(path, "1234abcd")
  log.session(Usage::Session.new("local", nil, nil, 100, true))
  sample("append event", 500) { 500.times { log.list(102400, 100) } }
  large = {error_code: "INVALID_ARGUMENT", details: Array.new(1000, "sample")}.to_json
  no_code = {details: Array.new(1000, "sample")}.to_json
  sample("no error code", 100) do
    100.times { raise "unexpected code" unless Usage.outcome(true, nil, no_code) == "error" }
  end
  sample("error envelope", 100) do
    100.times { raise "lost code" unless Usage.outcome(true, nil, large) == "INVALID_ARGUMENT" }
  end
end

dir = File.tempname("gori-mcp-bench")
Dir.mkdir(dir)
ENV["GORI_HOME"] = dir
begin
  transport
  usage(File.join(dir, "usage.jsonl"))
ensure
  FileUtils.rm_rf(dir)
end
