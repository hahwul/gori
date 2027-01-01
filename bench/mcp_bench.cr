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
  rpc("string ping", 3000) { |i| request("ping", "req-#{i}") }
  rpc("modern ping", 3000) { |i| request("ping", "req-#{i}", true) }
  rpc("unknown method", 3000) { |i| request("absent", "req-#{i}") }
  rpc("notifications", 5000, frames: 0) { %({"jsonrpc":"2.0","method":"notifications/other"}) }
  rpc("first initialize", 1) { |i| request("initialize", i) }
  rpc("first tools/list", 1) { |i| request("tools/list", i) }
  rpc("initialize", 300) { |i| request("initialize", i) }
  rpc("discover", 300) { |i| request("server/discover", i, true) }
  rpc("tools/list", 200) { |i| request("tools/list", i) }
  rpc("modern tools/list", 200) { |i| request("tools/list", i, true) }
  rpc("prompts/list", 500) { |i| request("prompts/list", i) }
  rpc("batch 2 pings", 1500) do |i|
    "[" + request("ping", i) + "," + request("ping", "id-#{i}") + "]"
  end
  rpc("batch 8 pings", 600) { |i| "[" + Array.new(8) { |k| request("ping", i * 8 + k) }.join(",") + "]" }
  rpc("batch 32 pings", 200) { |i| "[" + Array.new(32) { |k| request("ping", i * 32 + k) }.join(",") + "]" }
  rpc("batch notifications", 200, frames: 0) do
    "[" + Array.new(32, %({"jsonrpc":"2.0","method":"notifications/other"})).join(",") + "]"
  end
  rpc("first mixed batch", 1) do
    items = Array.new(32) { |k| request("ping", k) }
    items.insert(1, request("tools/list", 32))
    "[" + items.join(",") + "]"
  end
  rpc("batch mixed", 75) do |i|
    items = Array.new(32) { |k| request("ping", i * 33 + k) }
    items.insert(1, request("tools/list", i * 33 + 32))
    "[" + items.join(",") + "]"
  end
  rpc("batch 4 listings", 50) { |i| "[" + Array.new(4) { |k| request("tools/list", i * 4 + k) }.join(",") + "]" }
end

private def report(path, label, line, count = 8000)
  File.write(path, (line + "\n") * count)
  sample(label, count) do
    result = Usage::Summary.read(path)
    raise "lost events" unless result.sessions == 1 && result.calls + result.catalogue_bytes.size == count
  end
end

private def varied_usage(path)
  count = 8000
  File.open(path, "w") do |io|
    count.times do |i|
      sid = (i // 16).to_s(16).rjust(8, '0')
      tool = i.even? ? "list_notes" : "list_projects"
      args = i % 3 == 0 ? ["limit", "fields"] : ["limit"]
      io.puts({t: "c", at: i, sid: sid, tool: tool, args: args, result: "ok", bytes: i * 123, ms: i % 17}.to_json)
    end
  end
  sample("usage varied", count) do
    result = Usage::Summary.read(path)
    raise "lost calls" unless result.calls == count && result.sessions == count // 16
  end
  sample("usage recent", count) do
    result = Usage::Summary.read(path, Time.unix(count - 100))
    raise "bad cutoff" unless result.calls == 100
  end
  short = Array.new(count) { |i| i % 197 == 3 ? 4096_i64 : i.to_i64 % 17 }
  expected_short = short.sort[count // 2]
  sample("median outliers", count) { raise "bad median" unless Usage::Summary.median(short) == expected_short }
  narrow = Array.new(count) { |i| (i.to_i64 * 193) % 32768 }
  expected_narrow = narrow.sort[count // 2]
  sample("median narrow", count) { raise "bad median" unless Usage::Summary.median(narrow) == expected_narrow }
  sizes = Array.new(count) { |i| (i.to_i64 * 99991) % 500_000 }
  expected = sizes.sort[count // 2]
  sample("median wide", count) do
    raise "bad median" unless Usage::Summary.median(sizes) == expected
  end
end

private def refusals(path)
  count = 4000
  prefix = %({"t":"c","at":1234567890,"sid":"1234abcd",)
  pair = prefix + %("tool":"list_notes","result":"NOT_SERVED"}\n) +
         prefix + %("unknown":"no_such_tool","result":"UNKNOWN_TOOL"}\n)
  File.write(path, pair * count)
  sample("usage refusals", count * 2) do
    result = Usage::Summary.read(path)
    raise "lost refusals" unless result.not_served["list_notes"] == count && result.unknown["no_such_tool"] == count
  end
end

private def usage(path)
  prefix = %({"t":"c","at":1234567890,"sid":"1234abcd","tool":"list_notes","args":["limit","fields"],)
  report(path, "usage calls", prefix + %("result":"ok","bytes":120,"ms":1}))
  report(path, "usage extras", prefix + %("extra":2,"result":"ok","bytes":120,"ms":1,"undelivered":true}))
  report(path, "usage errors", prefix + %("result":"INVALID_ARGUMENT","field":"limit","bytes":120,"ms":1}))
  listings = 8000
  report(path, "usage listings", %({"t":"l","at":1234567890,"sid":"1234abcd","bytes":102400,"tools":100}), listings)
  sample("usage old listings", listings) do
    result = Usage::Summary.read(path, Time.unix(1234567891))
    raise "bad listing cutoff" unless result.empty?
  end
  varied_usage(path)
  refusals(path)
  log = Usage.new(path, "1234abcd")
  log.session(Usage::Session.new("local", nil, nil, 100, true))
  sample("append event", 500) { 500.times { log.list(102400, 100) } }
  args = %w[limit fields]
  sample("append call", 500) { 500.times { log.call("list_notes", args, 0, "ok", nil, 120, 1_i64, true) } }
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
