require "./types"
require "./evidence"

module Gori
  module Probe
    module Active
      # The latency confirmation the time-based rules share (`sqli_time_based`,
      # `cmd_injection_time_based`). One home for the delays and the three thresholds, so a second
      # timing rule cannot drift from the first.
      #
      # A rule sends TWO baselines (no delay) and, per candidate, a LONG then a SHORT delay leg.
      # "One probe was slow" is not a finding: a slow endpoint would false-fire on it. The latency
      # has to SCALE with the requested delay. A uniformly slow endpoint answers all legs in about
      # the same time, so its long-minus-short increment is about zero and nothing fires.
      #
      # The second baseline is a stability guard: an endpoint whose own latency swings by as much
      # as the smallest delay (the two baselines disagree by MIN_SHORT_DELTA_US or more) cannot
      # support a timing oracle, so the flow DECLINES. The reference is the SLOWER baseline, so a
      # transiently fast sample cannot inflate the deltas.
      module TimingOracle
        # Increasing, with the 2 s gap between them the signal the scaling check measures. The long
        # leg lands near 4 s on a sub-second origin, well inside the analyzer's per-operation
        # socket timeout (ACTIVE_TIMEOUT, 10 s). On an origin slower than about 6 s the long leg
        # times out and is skipped: a real injection there is MISSED, not misreported.
        DELAY_SHORT = 2
        DELAY_LONG  = 4

        MICROS_PER_SEC = 1_000_000_i64

        # Each at half the requested delay: a real server sleep overshoots (network and parse add
        # to it, never subtract), so 50 % is a safe floor while still rejecting jitter.
        MIN_SHORT_DELTA_US = DELAY_SHORT * MICROS_PER_SEC // 2
        MIN_LONG_DELTA_US  = DELAY_LONG * MICROS_PER_SEC // 2
        MIN_INCREMENT_US   = (DELAY_LONG - DELAY_SHORT) * MICROS_PER_SEC // 2

        # The reference baseline latency (µs) from results[0] and results[1], or nil to DECLINE.
        def self.stable_baseline(results : Array(Repeater::Result)) : Int64?
          base1 = results[0]?
          base2 = results[1]?
          return nil unless base1 && base2 && Evidence.complete?(base1) && Evidence.complete?(base2)
          d1 = base1.duration_us
          d2 = base2.duration_us
          return nil if (d1 - d2).abs >= MIN_SHORT_DELTA_US
          {d1, d2}.max
        end

        # Whether a (long, short) delay pair scales with the injected delay over baseline `t0`. A leg
        # that errored or timed out is not a signal, so the pair does not confirm.
        def self.confirms?(t0 : Int64, long : Repeater::Result?, short : Repeater::Result?) : Bool
          return false unless long && short && Evidence.complete?(long) && Evidence.complete?(short)
          scales?(t0, short.duration_us, long.duration_us)
        end

        # The three floors over raw durations (µs). The increment is what a merely slow endpoint
        # fails, because its legs do not pull apart as the delay grows.
        def self.scales?(t0 : Int64, short : Int64, long : Int64) : Bool
          short - t0 >= MIN_SHORT_DELTA_US &&
            long - t0 >= MIN_LONG_DELTA_US &&
            long - short >= MIN_INCREMENT_US
        end
      end
    end
  end
end
