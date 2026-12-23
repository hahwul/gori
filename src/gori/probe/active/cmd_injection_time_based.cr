require "uri"
require "./types"
require "./insertion_points"
require "./timing_oracle"

module Gori
  module Probe
    module Active
      # Blind OS command injection with no OAST listener: a `sleep` appended to each parameter,
      # confirmed by `TimingOracle` exactly as `sqli_time_based` confirms its delay. Two baselines,
      # then per parameter a LONG and a SHORT leg whose latency must scale with the requested
      # delay; a flow whose baselines disagree declines.
      #
      # The payload runs `sleep` ONCE in each sh context, because the legs measure a sum and two
      # sleeps would push the long leg past ACTIVE_TIMEOUT:
      #
      #   `$(sleep n)`     unquoted or double-quoted argument: command substitution in place
      #   ` #`             unquoted: the rest of the line is a comment
      #   `';sleep n;#`    single-quoted: closes the quote, sleeps, comments out the trailing `'`
      #
      # In a double-quoted argument the `'` is literal, so the substitution is the only sleep.
      #
      # Not reached: cmd.exe and PowerShell. `ping -n` is the usual Windows delay, but in sh it is
      # Linux ping's numeric flag, and an `&` there would leave a ping running in the background on
      # the target, so no Windows form is sent. Nor a context that strips `$`, `(` or `'`, and an
      # argv call with no shell (not injectable).
      #
      # Parameters: every slot, capped like `sqli_time_based` (2, or 5 under AGGRESSIVE), not the
      # `cmd_injection_oast` name gate. A name gate would usually test one parameter and send 4
      # requests, and miss any parameter not named like a command; the cap tests two for 6, the
      # same order as `sqli_time_based`'s 6 to 10.
      #
      # Ships DEFAULT-OFF (`Probe::DEFAULT_DISABLED_RULES`), like `sqli_time_based`: each leg
      # deliberately waits seconds.
      class CmdInjectionTimeBased < Rule
        MAX_PROBE_PARAMS            = 2
        MAX_PROBE_PARAMS_AGGRESSIVE = 5

        def info : RuleInfo
          RuleInfo.new("cmd_injection_time_based", "Time-based blind OS command injection",
            "Appends a shell sleep (unquoted, double- and single-quoted contexts) to each parameter " \
            "and confirms it in the response latency across a baseline and two increasing delays. " \
            "Ships off by default because it deliberately waits.",
            Category::ACTIVE)
        end

        # 2 baselines + a (long, short) pair per parameter. AGGRESSIVE raises the parameter cap and
        # so sends up to 12, but the sub-tab annotation reports the default posture like the
        # sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          4..(2 + 2 * MAX_PROBE_PARAMS)
        end

        def dedup_key(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : String?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots)
        end

        def limits(detail : Store::FlowDetail, opts : Options) : String?
          param_cap_limit(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE)
        end

        def plan(detail : Store::FlowDetail, opts : Options = Options::DEFAULT) : Plan?
          s, slots = injectables(detail, opts, MAX_PROBE_PARAMS, MAX_PROBE_PARAMS_AGGRESSIVE) || return nil
          baseline = InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)
          followups = [InsertionPoints.build(detail, InsertionPoints::NO_CHANGES)]
          params = [] of Param
          slots.each do |slot|
            # LONG first: a throttle that slows every later request then makes the short leg the
            # slower one, which fails the increment instead of passing it.
            {TimingOracle::DELAY_LONG, TimingOracle::DELAY_SHORT}.each do |seconds|
              followups << InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix(seconds))}])
            end
            params << Param.new(slot.loc.label, slot.name, slot.raw_value)
          end
          Plan.new(baseline, params, InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots), followups)
        end

        # Two baselines whose latency disagrees decline the flow, so no delay is injected.
        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          results.size == 2 && TimingOracle.stable_baseline(results).nil?
        end

        # results[0..1] are the baselines; parameter i's (long, short) pair follows at 2 + 2i.
        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          t0 = TimingOracle.stable_baseline(results) || return [] of Detection
          hits = [] of String
          leg = nil.as(Int32?)
          plan.params.each_with_index do |param, i|
            next unless TimingOracle.confirms?(t0, results[2 + i * 2]?, results[3 + i * 2]?)
            hits << "param `#{param.name}`"
            leg ||= 2 + i * 2
          end
          return [] of Detection if hits.empty?
          [Detection.new("cmd_injection_time_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Time-based blind OS command injection (response delay scales with injected sleep)",
            Store::Severity::Critical, hits.join(", ")[0, 120], detail.row.id, leg: leg || 0)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        def self.payload(seconds : Int32) : String
          "$(sleep #{seconds}) #';sleep #{seconds};#"
        end

        private def suffix(seconds : Int32) : String
          URI.encode_www_form(CmdInjectionTimeBased.payload(seconds), space_to_plus: false)
        end
      end
    end
  end
end
