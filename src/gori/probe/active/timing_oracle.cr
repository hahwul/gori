require "./types"
require "./evidence"

module Gori
  module Probe
    module Active
      # The latency confirmation the time-based rules share (`sqli_time_based`,
      # `cmd_injection_time_based`). One home for the delays and the thresholds, so a second
      # timing rule cannot drift from the first.
      #
      # A rule sends TWO baselines (no delay) and, per candidate, a LONG then a SHORT delay leg.
      # "One probe was slow" is not a finding: a slow endpoint would false-fire on it. The latency
      # has to SCALE with the requested delay. A uniformly slow endpoint answers all legs in about
      # the same time, so its long-minus-short increment is about zero and nothing fires.
      #
      # A candidate is asked again: a page whose slowness comes and goes, or a slow origin behind a
      # cache that answered both baselines, scales by chance once and rarely twice.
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
        MIN_INCREMENT_US   = (DELAY_LONG - DELAY_SHORT) * MICROS_PER_SEC // 2

        # And never shorter than the delay itself, less a clock's slack: the server slept through it.
        MIN_SHORT_US = DELAY_SHORT * MICROS_PER_SEC * 95 // 100
        MIN_LONG_US  = DELAY_LONG * MICROS_PER_SEC * 95 // 100

        # The followups after the first baseline: the second one, a (long, short) pair per case, then
        # every pair again, which `stop_after?` keeps back without a candidate.
        # `again` holds the repeated pairs, spelled so that no cache answers them (`digits`).
        def self.followups(baseline : Bytes, pairs : Array(Bytes), again : Array(Bytes)) : Array(Bytes)
          [baseline] + pairs + again
        end

        # A delay as its payload spells it. The repeat of `4` is `04`: the same delay to every shell
        # and database, under a URL no cache has seen. An added cache-buster parameter would do that
        # too, but a server that refuses an unknown parameter then never runs the payload.
        def self.digits(seconds : Int32, repeat : Bool) : String
          repeat ? "0#{seconds}" : seconds.to_s
        end

        # At two baselines that disagree, after the first pairs when none scaled, and between two
        # repeated ones once no candidate is left to confirm.
        def self.stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          return false if results.size < 2
          t0 = stable_baseline(results) || return true
          cases = cases(plan)
          sent = results.size - 2
          return false if sent < 2 * cases || sent.odd?
          (sent // 2 - cases...cases).none? { |i| confirms?(t0, results[2 + 2 * i]?, results[3 + 2 * i]?) }
        end

        # The short leg of a pair whose long one was cut off or came back too soon, and the repeat of a
        # pair that did not scale: neither can confirm any more. Most parameters reach no interpreter,
        # and an origin that hangs on one payload would hang on the next.
        def self.needless?(plan : Plan, results : Array(Repeater::Result)) : Bool
          pair, leg = (results.size - 2).divmod(2)
          return false if pair < 0
          if leg == 1
            long = results.last
            return !Evidence.complete?(long) || long.duration_us < MIN_LONG_US
          end
          first = pair - cases(plan)
          return false if first < 0
          t0 = stable_baseline(results) || return true
          !confirms?(t0, results[2 + 2 * first]?, results[3 + 2 * first]?)
        end

        # The cases whose pair scaled both times. Case `i`'s long leg sits at `2 + 2 * i`.
        def self.confirmed(plan : Plan, results : Array(Repeater::Result)) : Array(Int32)
          t0 = stable_baseline(results) || return [] of Int32
          cases = cases(plan)
          (0...cases).select do |i|
            {i, cases + i}.all? { |k| confirms?(t0, results[2 + 2 * k]?, results[3 + 2 * k]?) }
          end
        end

        private def self.cases(plan : Plan) : Int32
          (plan.followups.size - 1) // 4
        end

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

        # The floors over raw durations (µs). The increment is what a merely slow endpoint fails,
        # because its legs do not pull apart as the delay grows. How far the long leg stands over the
        # baseline is the sum of the last two, so it needs no check of its own.
        def self.scales?(t0 : Int64, short : Int64, long : Int64) : Bool
          short >= MIN_SHORT_US && long >= MIN_LONG_US &&
            short - t0 >= MIN_SHORT_DELTA_US && long - short >= MIN_INCREMENT_US
        end
      end
    end
  end
end
