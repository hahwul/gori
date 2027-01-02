# crystal build bench/mcp_catalogue_bench.cr -O2 --no-debug -o bin/mcp_catalogue_bench
# Fresh catalogues per iteration. No transport, tool execution or project I/O.
require "../src/gori"
require "../src/gori/linux_link"

private def sample(label : String, filter : Gori::MCP::ToolFilter?, actions : Bool)
  count = 100
  Gori::MCP::Tools.catalogue_json(filter, actions)
  GC.collect
  times = [] of Float64
  sizes = [] of Float64
  cpu_times = [] of Float64
  7.times do
    before = GC.stats.total_bytes
    start_cpu = Process.times
    start = Time.instant
    count.times { Gori::MCP::Tools.catalogue_json(filter, actions) }
    times << (Time.instant - start).total_microseconds / count
    sizes << (GC.stats.total_bytes - before) / count
    finish_cpu = Process.times
    cpu_times << (finish_cpu.utime + finish_cpu.stime - start_cpu.utime - start_cpu.stime) * 1e6 / count
  end
  puts "#{label.ljust(20)} #{times.sort[3].round(3)} us/op  #{cpu_times.sort[3].round(3)} CPU us/op  #{sizes.sort[3].round} B/op"
end

sample("full catalogue", nil, true)
sample("read-only catalogue", nil, false)
Gori::MCP::ToolFilter::PROFILES.each do |profile|
  filter = Gori::MCP::ToolFilter.parse("@#{profile.name}", Gori::MCP::Tools::TOOL_NAMES,
    Gori::MCP::Tools::TOOL_DEPENDENCIES)
  raise filter if filter.is_a?(String)
  sample("@#{profile.name}", filter, true)
end
