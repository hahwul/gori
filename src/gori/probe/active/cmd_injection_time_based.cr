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
      # The payload runs `sleep` ONCE in each sh context, because the legs measure a sum and three
      # sleeps would push the long leg past ACTIVE_TIMEOUT (a command that has the value three times
      # is a miss):
      #
      #   `$(sleep n)`     unquoted or double-quoted argument: command substitution in place
      #   `';sleep n;#'`   single-quoted: closes the quote, sleeps, comments out what follows
      #
      # In an unquoted argument the second line is one quoted string, and in a double-quoted one the
      # `'` is literal, so the substitution is the only sleep. The rest of the command is still read
      # there, so that the `)` of an `$(app <v>)` closes it. A newline to end a comment instead would
      # run what follows the value as a command: ` > report.txt` alone empties the file.
      #
      # Not reached: cmd.exe and PowerShell. `ping -n` is the usual Windows delay, but in sh it is
      # Linux ping's numeric flag, and an `&` there would leave a ping running in the background on
      # the target, so no Windows form is sent. Nor a context that strips `$`, `(` or `'`, a job
      # in the background whose output nobody waits for (`app <v> >/dev/null 2>&1 &`), and an argv
      # call with no shell (not injectable).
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

        # 2 baselines + a long leg per parameter, the short one where that was slow, and both again to
        # confirm a candidate.
        # AGGRESSIVE raises the parameter cap, but the sub-tab annotation reports the default
        # posture like the sibling rules.
        def requests_per_flow : Range(Int32, Int32)
          3..(2 + 4 * MAX_PROBE_PARAMS)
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
          # LONG first: a throttle that slows every later request then makes the short leg the
          # slower one, which fails the increment instead of passing it.
          first, again = {false, true}.map do |repeat|
            slots.flat_map do |slot|
              [TimingOracle::DELAY_LONG, TimingOracle::DELAY_SHORT].map do |seconds|
                InsertionPoints.build(detail, [{slot, InsertionPoints::Change.new(suffix: suffix(seconds, repeat))}])
              end
            end
          end
          followups = TimingOracle.followups(InsertionPoints.build(detail, InsertionPoints::NO_CHANGES), first, again)
          params = slots.map { |slot| Param.new(slot.loc.label, slot.name, slot.raw_value) }
          Plan.new(baseline, params, InsertionPoints.dedup_key(info.id, detail, s.method, s.path, slots), followups,
            timed: true)
        end

        def stop_after?(plan : Plan, results : Array(Repeater::Result)) : Bool
          TimingOracle.stop_after?(plan, results)
        end

        def needless?(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Bool
          TimingOracle.needless?(plan, results)
        end

        def detections_all(plan : Plan, results : Array(Repeater::Result), detail : Store::FlowDetail) : Array(Detection)
          hits = TimingOracle.confirmed(plan, results)
          return [] of Detection if hits.empty?
          names = hits.map { |i| "param `#{plan.params[i].name}`" }
          [Detection.new("cmd_injection_time_based", Category::ACTIVE, detail.row.host, detail.row.url,
            "Time-based blind OS command injection (response delay scales with injected sleep)",
            Store::Severity::Critical, names.join(", ")[0, 120], detail.row.id, leg: 2 + 2 * hits.first)]
        rescue
          [] of Detection
        end

        def detections(plan : Plan, result : Repeater::Result, detail : Store::FlowDetail) : Array(Detection)
          detections_all(plan, [result], detail)
        end

        def self.payload(seconds : Int32 | String) : String
          "$(sleep #{seconds})';sleep #{seconds};#'"
        end

        private def suffix(seconds : Int32, repeat : Bool) : String
          URI.encode_www_form(CmdInjectionTimeBased.payload(TimingOracle.digits(seconds, repeat)), space_to_plus: false)
        end
      end
    end
  end
end
