# crystal run --release bench/decoder_output_bench.cr
# Only the OUTPUT pane's line source, excluding conversion and terminal I/O.
require "../src/gori/tui/decoder_output"

include Gori::Tui

private def measure(label : String, n : Int32, &)
  times = [] of Float64
  bytes = [] of Float64
  5.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { n.times { yield } }
    bytes << (GC.stats.total_bytes - before) / n
    times << elapsed.total_microseconds / n
  end
  printf "%-28s %10.1f µs %12.0f B\n", label, times.sort[2], bytes.sort[2]
end

plain = "a" * 1_048_576
tabs = "columns\t" * 131_072
empty = "\n" * 1_048_576
rows = ("a" * 79 + "\n") * 8192
measure("1 MiB plain line", 25) { DecoderOutput.new(plain).line(0) }
measure("1 MiB tabbed line", 5) { DecoderOutput.new(tabs).line(0) }
measure("1 MiB empty lines", 5) { DecoderOutput.new(empty) }
measure("scan 8192 rows", 30) do
  output = DecoderOutput.new(rows)
  output.size.times { |i| output.line(i) }
end
measure("scroll 1024 frames", 10) do
  output = DecoderOutput.new(rows)
  1024.times do |top|
    40.times { |offset| output.line(top + offset) }
  end
end
