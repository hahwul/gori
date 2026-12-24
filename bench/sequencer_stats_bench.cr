# Sequencer::Stats.analyze — the full randomness report over a captured token sample.
#
# Worth isolating because analyze is not a one-shot: the TUI re-runs it on a throttle while a
# live capture streams tokens in, and every MCP `sequence_results` poll recomputes it. The
# sample can reach Config::GOAL_CEILING = 50,000 tokens, so several passes over it — and any
# unpresized array sized to total_bytes — are paid repeatedly.
#
# What the timings found, and what the current shape answers:
#
#   1. The bit tests each walked a bitstream of one array element per bit. `Stats.scan_bits` is
#      that walk, once and without the array: a table holds what each SYMBOL's bits do to every
#      figure, so it costs one step per token byte (50k x32 hex: 68 ms a report to 18 ms).
#   2. The per-symbol-bit bias scan asked `min_len × bps` questions per token where only the
#      SYMBOL in each column matters; a `min_len × (charset + 1)` tally answers all of them
#      with one increment per column per token. Bounded on both sides — see `symbol_bit_ones` —
#      so a corpus of few but very long tokens, where the table would be the report's largest
#      allocation, keeps the direct walk.
#   3. The per-position tally of long tokens was one 256-counter row per column, megabytes
#      written in a stride no cache holds. `POSITION_BLOCK` columns a pass keep it in 64 KB.
#   4. The hex branch of `detect_sequential` called `t.chars` (and then sliced it) per token
#      to read 16 bytes, and both of its shape guards built a char iterator per token.
#
# Build: crystal build bench/sequencer_stats_bench.cr -o bin/sequencer_stats_bench --release
# Run:   bin/sequencer_stats_bench
require "benchmark"

module Gori
  class Error < Exception; end
end

require "../src/gori/sequencer/stats"

include Gori::Sequencer

# Deterministic, dependency-free PRNG so runs are comparable (Date/Random are fine here, but a
# fixed stream keeps before/after numbers exactly aligned).
class Lcg
  def initialize(@s : UInt64 = 0x2545F4914F6CDD1D_u64)
  end

  def next_byte : UInt8
    @s = @s &* 6364136223846793005_u64 &+ 1442695040888963407_u64
    ((@s >> 33) & 0xff).to_u8
  end
end

HEX = "0123456789abcdef".bytes
B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".bytes

def sample(count : Int32, len : Int32, alphabet : Array(UInt8)) : Array(String)
  rng = Lcg.new
  Array(String).new(count) do
    String.build(len) { |io| len.times { io << alphabet[rng.next_byte % alphabet.size].chr } }
  end
end

# A realistic worst case: a full 50k-token sample of 32-char hex session ids (bps = 4), and a
# 20k sample of 43-char base64 tokens (bps = 6, the wider symbol alphabet).
HEX_50K = sample(50_000, 32, HEX)
B64_20K = sample(20_000, 43, B64)
HEX_5K  = sample(5_000, 32, HEX)
# Tokens as long as a page: a session blob, or a location that takes in too much.
LONG_2K = sample(2_000, 4096, HEX)

[{"hex 50k x32", HEX_50K}, {"b64 20k x43", B64_20K}, {"hex 5k x32", HEX_5K}, {"hex 2k x4096", LONG_2K}].each do |(label, s)|
  bytes = s.sum(&.bytesize)
  puts "#{label}: #{s.size} tokens, #{bytes} bytes"
end
puts

Benchmark.ips do |x|
  x.report("analyze hex 50k x32") { Stats.analyze(HEX_50K) }
  x.report("analyze b64 20k x43") { Stats.analyze(B64_20K) }
  x.report("analyze hex 5k x32 ") { Stats.analyze(HEX_5K) }
  x.report("analyze hex 2k x4096") { Stats.analyze(LONG_2K) }
end
