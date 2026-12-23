require "./types"
require "./insertion_points"
require "./timing_oracle"

module Gori
  module Probe
    module Active
      # Time-based blind SQL injection. The last blind case `error_based_sqli` (error echo) and
      # `boolean_sqli` (a body differential) cannot reach: an injection that leaks NOTHING into the
      # response — no error, no reflection, no content change — and shows up ONLY in how long the
      # response takes. The rule injects a server-side delay (`SLEEP(n)`, `pg_sleep(n)`,
      # `WAITFOR DELAY`) and confirms it in the measured latency.
      #
      # Confirmation is `TimingOracle`'s: two baselines, then per param and family a long and a
      # short delay leg whose latency must SCALE with the requested delay, declining a flow whose
      # two baselines disagree. Its comment carries the delays, the thresholds and why.
      #
      # P6: this rule DELIBERATELY waits. It never runs on the proxy data path — it rides the active
      # probe worker like every other active rule — but because each confirming leg costs real
      # wall-clock seconds, it ships DEFAULT-OFF (see `Probe::DEFAULT_DISABLED_RULES`), opt-in from
      # the Rules sub-tab (a manual per-flow scan honours the same switch), the same posture as
      # `request_smuggling`. The delays are kept well under the analyzer's per-probe socket
      # timeout (ACTIVE_TIMEOUT, 10 s) so a real sleep returns rather than erroring; a leg that
      # DID error or time out is skipped, not read as a signal.
      #
      # A `SLEEP` inside a WHERE runs once per row it is evaluated on, so k rows delay each leg by
      # k × its delay. Both legs share k and every threshold is a floor, so this scales the signal
      # rather than skewing it. Two known misses follow from it: with no row reached the delay
      # never runs, and from three rows on (fewer on a slow origin) the long leg outlasts
      # ACTIVE_TIMEOUT and its family is skipped. `OR SLEEP` would reach a row every time, but it
      # delays once per row of the whole table, which turns a probe into a denial of service.
      #
      # A confirmed injection reports Critical, outranking `error_based_sqli`'s High. The differential
      # reads only LATENCY, but a delay landing requires a body-bearing request, so — like the sibling
      # rules — HEAD is out and by default GET only (widened under `allow_unsafe`). Insertion points
      # come from the shared `InsertionPoints` model.
      class TimeBlindSqli < Rule
        # Probe at most this many params per flow. Kept LOWER than the sibling rules' cap because
        # every delay leg waits: at the default two families that is 2 baselines + 2 params × 2
        # families × 2 delays = 10 requests, several of them multi-second. AGGRESSIVE raises the cap
        # AND the family set (below), which the operator pays for in wall-clock knowingly.
        MAX_PROBE_PARAMS            = 2
        MAX_PROBE_PARAMS_AGGRESSIVE = 5

        DELAY_SHORT = TimingOracle::DELAY_SHORT
        DELAY_LONG  = TimingOracle::DELAY_LONG

        # A delay family, its `template` an URL-encoded (wire-ready) suffix with a `{d}` placeholder
        # for the delay in seconds. `InsertionPoints::Change#suffix` splices it onto the param's raw
        # value with no re-encode. Each ends in `-- -` to comment out any trailing quote the app
        # appends, so the injected clause terminates the statement cleanly. Numeric- and string-
        # context variants are separate families because the leading `'` that a string context needs
        # breaks a numeric one (and vice versa); a family that lands in the wrong context simply does
        # not delay and is skipped.
        record Family, label : String, template : String

        # The full ordered family set. The default posture uses the first `DEFAULT_FAMILIES` (MySQL /
        # MariaDB `SLEEP`, the most common backend); AGGRESSIVE appends PostgreSQL `pg_sleep` and
        # MS SQL Server `WAITFOR DELAY`. Ordered so the default set is a PREFIX of the full one, which
        # lets `detections_all` recover a confirming leg's family label by index without re-reading
        # the scan options.
        FAMILIES = [
          Family.new("mysql-numeric", "%20AND%20SLEEP%28{d}%29--%20-"),                                 #  AND SLEEP(d)-- -
          Family.new("mysql-string", "%27%20AND%20SLEEP%28{d}%29--%20-"),                               # ' AND SLEEP(d)-- -
          Family.new("pg-numeric", "%20AND%205%3D%28SELECT%205%20FROM%20PG_SLEEP%28{d}%29%29--%20-"),   #  AND 5=(SELECT 5 FROM PG_SLEEP(d))-- -
          Family.new("pg-string", "%27%20AND%205%3D%28SELECT%205%20FROM%20PG_SLEEP%28{d}%29%29--%20-"), # ' AND 5=(SELECT 5 FROM PG_SLEEP(d))-- -
          Family.new("mssql-numeric", "%3B%20WAITFOR%20DELAY%20%270%3A0%3A{d}%27--%20-"),               # ; WAITFOR DELAY '0:0:d'-- -
          Family.new("mssql-string", "%27%3B%20WAITFOR%20DELAY%20%270%3A0%3A{d}%27--%20-"),             # '; WAITFOR DELAY '0:0:d'-- -
        ]
        DEFAULT_FAMILIES = 2

        def info : RuleInfo
          RuleInfo.new("sqli_time_based", "Time-based blind SQL injection",
            "Injects a server-side delay (SLEEP/pg_sleep/WAITFOR) into each parameter and confirms " \
            "it in the response latency across a baseline and two increasing delays. Ships off by " \
            "default because it deliberately waits.",
            Category::ACTIVE)
        end

        # 2 baselines + 2 delay legs per param per family. Default (two families, ≤2 params) → 6..10;
        # AGGRESSIVE sends more, but the sub-tab annotation reports the default posture like the
        # sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          2 + 2 * DEFAULT_FAMILIES..(2 + 2 * DEFAULT_FAMILIES * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          key_string(detail, s.method, s.path, slots, opts)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          backends = opts.aggressive ? nil : "only #{FAMILIES.first(DEFAULT_FAMILIES).map(&.label).join(", ")} payloads were sent; aggressive adds the other databases"
          [param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE), backends].compact.join("; ").presence
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          families = families(opts)
          # results[0] and results[1] are two identical baselines (no delay) — the stability guard.
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          params = [] of Param
          slots.each do |slot|
            # Per param, a (long, short) pair per family, laid out CONTIGUOUSLY (family order = the
            # FAMILIES prefix), so detections_all reads a param's legs as a run and recovers each
            # family's label by index. LONG goes first: a throttle that slows every later request
            # then makes the short leg the slower one, which fails the increment check instead of
            # passing for a delay that scaled with the payload.
            families.each do |f|
              followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix(f, DELAY_LONG))}])
              followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix(f, DELAY_SHORT))}])
            end
            params << Param.new(slot.loc.label, slot.name, slot.raw_value)
          end
          key = key_string(detail, s.method, s.path, slots, opts)
          Plan.new(baseline, params, key, followups)
        end

        # Two baselines whose latency disagrees decline the flow, so no delay is injected.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 2 && TimingOracle.stable_baseline(results).nil?
        end

        # results[0], results[1] are the two baselines; a param's legs follow contiguously as
        # (long, short) pairs, one pair per family. Fire a param when ANY family's two delays scale
        # with the injection. One grouped Critical Detection per host, naming the confirming DB family.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          t0 = TimingOracle.stable_baseline(results) || return [] of Detection
          per = legs_per_param(plan) || return [] of Detection
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each_with_index do |param, i|
            at, label = confirming_family(results, 2 + i * per, per, t0) || next
            hits << "param `#{param.name}` (#{label})"
            leg ||= at
          end
          return [] of Detection if hits.empty?
          [Detection.new("sqli_time_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Time-based blind SQL injection (response delay scales with injected SLEEP)",
            Store::Severity::Critical, hits.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        # The long leg's index and the label of the first DB family whose (long, short) delay legs — occupying
        # `results[start, per]` as consecutive pairs — scale with the injection relative to the
        # baseline latency `t0`, or nil if none does. An errored/timed-out leg skips its family.
        private def confirming_family(results : Array(Repeater::Result), start : Int32, per : Int32,
                                      t0 : Int64) : {Int32, String}?
          fam = 0
          while fam * 2 < per
            j = fam
            fam += 1
            next unless TimingOracle.confirms?(t0, results[start + j * 2]?, results[start + j * 2 + 1]?)
            return {start + j * 2, FAMILIES[j]?.try(&.label) || "sqli"}
          end
          nil
        end

        # Single-response fallback (module facade / one-shot caller): the differential needs the
        # baseline + the delay legs, so one response alone declines. The analyzer always calls
        # detections_all with the full set.
        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        # The wire-ready suffix for one family at `seconds` delay.
        private def suffix(family : Family, seconds : Int32) : String
          family.template.gsub("{d}", seconds.to_s)
        end

        # The family set for this scan: MySQL by default, all backends under AGGRESSIVE. The default
        # set is FAMILIES' prefix so detections_all's index→label recovery holds for both.
        private def families(opts : Options) : Array(Family)
          opts.aggressive ? FAMILIES : FAMILIES.first(DEFAULT_FAMILIES)
        end

        # Suffix with |aggr under aggressive opts: aggressive introduces additional DB backend
        # families (PostgreSQL, MSSQL, Oracle, etc.), so the ACTIVE↔AGGRESSIVE backfill re-arm must
        # not suppress an already-seen surface before the wider delay families run.
        private def key_string(detail : Store::FlowDetail, method : String, path : String,
                               slots : Array(InsertionPoints::Slot), opts : Options) : String
          "#{InsertionPoints.dedup_key("sqli_time_based", detail, method, path, slots)}#{opts.aggressive ? "|aggr" : ""}"
        end
      end
    end
  end
end
