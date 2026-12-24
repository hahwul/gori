# Every Decoder converter over one input, then the chain executor itself.
#
# The Decoder tab re-runs the whole chain on each keystroke, on the fiber the proxy shares, and
# the Fuzzer runs one per payload. The first table finds a converter that is slow or allocates
# per byte; the second is the fixed cost of a chain over a payload-sized value.
#
# Build: crystal build bench/decoder_bench.cr -o bin/decoder_bench --release
# Run:   bin/decoder_bench [KIB]     (default 1024)
require "../src/gori"

include Gori

KIB  = (ARGV[0]? || "1024").to_i
SIZE = KIB * 1024

private def measure(n : Int32 = 1, rounds : Int32 = 3, &) : {Float64, Float64}
  times = [] of Float64
  bytes = [] of Float64
  rounds.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { n.times { yield } }
    bytes << (GC.stats.total_bytes - before) / n
    times << elapsed.total_microseconds / n
  end
  {times.sort[rounds // 2], bytes.sort[rounds // 2]}
end

REG = Decoder.shared_registry
RNG = Random.new(7)

TEXT = String.build(SIZE) do |io|
  while io.bytesize < SIZE
    io << %({"user":"admin","id":#{RNG.rand(1_000_000)},"q":"a b&c=<d>'e'","note":"caf\u00e9 \u2014 ok"},\n)
  end
end.byte_slice(0, SIZE).scrub
BIN = RNG.random_bytes(SIZE)

# What each decoder reads: its encoder's output over the same input.
private def encoded(chain : String, input : Bytes) : Bytes
  Decoder.run(REG, input, chain).output || raise "bench setup: #{chain} failed"
end

private def input_for(c : Decoder::Converter) : Bytes
  name = c.name
  pair = name.sub("-decode", "-encode").sub("-decompress", "-compress").sub("-unescape", "-escape")
  if pair != name && REG[pair]?
    begin
      return encoded(pair, TEXT.to_slice)
    rescue
    end
  end
  TEXT.to_slice
end

puts "converters over #{KIB} KiB of text"
rows = REG.compact_map do |c|
  input = input_for(c)
  ok = begin
    c.apply(input)
    true
  rescue # a decoder that refuses this input has nothing to time
    false
  end
  next unless ok
  t, b = measure { c.apply(input) }
  {c.name, input.size, t, b}
end
rows.sort_by! { |r| -r[2] }
rows.each do |(name, size, t, b)|
  printf "  %-28s in %8d B  %10.2f ms  %10.2f MB\n", name, size, t / 1000, b / 1_048_576
end

puts "\nchain executor"
{
  "1 step, 16 B"  => {"url-encode", "admin' OR 1=1 --"},
  "3 steps, 16 B" => {"url-encode > base64-encode > hex-encode", "admin' OR 1=1 --"},
}.each do |label, (chain, value)|
  t, b = measure(20_000) { Decoder.run(REG, value.to_slice, chain) }
  printf "  %-28s %8.2f µs %8.0f B\n", label, t, b
end
binary = encoded("gzip-compress > base64-encode", BIN)
t, b = measure { Decoder.run(REG, binary, "base64-decode > gzip-decompress > sha256") }
printf "  %-28s %8.2f ms %8.2f MB\n", "base64 > gunzip > sha256", t / 1000, b / 1_048_576
