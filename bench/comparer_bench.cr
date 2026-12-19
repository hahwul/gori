# crystal run --release bench/comparer_bench.cr
# Compare medians on the same machine. Bytes are GC allocations per call,
# including the result, excluding construction of the inputs.
require "../src/gori/repeater/side_by_side"
require "../src/gori/repeater/word_diff"

include Gori::Repeater

private def measure(label : String, n : Int32, &)
  yield
  times = [] of Float64
  bytes = [] of Float64
  5.times do
    GC.collect
    before = GC.stats.total_bytes
    elapsed = Time.measure { n.times { yield } }
    bytes << (GC.stats.total_bytes - before) / n
    times << elapsed.total_microseconds / n
  end
  printf "%-23s %10.2f µs %10.0f B\n", label, times.sort[2], bytes.sort[2]
end

a = Array.new(Diff::MAX_LINES) { |i| "line #{i}" }
# String#dup returns self. Use distinct allocations for equal text.
b = a.map { |line| String.new(line.to_slice) }
measure("equal", 500) { Diff.lines(a, b) }
b[a.size // 2] = "edited"
measure("single edit", 500) { Diff.lines(a, b) }
other = Array.new(a.size) { |i| "other #{i}" }
measure("disjoint", 12) { Diff.lines(a, other) }
mixed = a.map_with_index { |line, i| i.odd? ? String.new(line.to_slice) : other[i] }
mixed[-1] = other.last
measure("interleaved", 12) { Diff.lines(a, mixed) }
diff = Diff.lines(a, mixed)
measure("align", 300) { SideBySide.rows(diff) }
measure("wide context", 30) { Diff.fold(diff, diff.size) }
words = "hello, world! " * 100
edited = words.sub("world", "there")
measure("400 tokens", 500) { WordDiff.pieces(words, edited) }
long = "a" * 1_000_000
replacement = "b" * long.bytesize
measure("two long tokens", 5) { WordDiff.pieces(long, replacement) }
