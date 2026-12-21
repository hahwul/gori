require "../../cache_poisoning"
require "../../authorize/engine"
require "../../host_overrides"
require "../../plural"

# `gori run cache-poisoning`, the headless twin of MCP `cache_poisoning_check`.
module Gori
  module CLI
    module Run
      @[Subcommand("cache-poisoning", help: [
        {"cache-poisoning [<id>…]", "Check flows for web cache poisoning through named unkeyed inputs (--header, --param)"},
      ])]
      private def self.cmd_cache_poisoning(args : Array(String)) : Nil
        proj = ProjectFlags.new
        flow_ids = [] of Int64
        inputs = [] of CachePoisoning::Input
        unsafe_methods = false
        allow_unscoped = false
        insecure = false
        timeout = Authorize::ACTIVE_TIMEOUT
        format = :text
        prefix = "gori run cache-poisoning"

        positional = parse_args(args, prefix) do |p|
          p.banner = "Usage: gori run cache-poisoning [<flow-id>…] --header NAME[:VALUE] --param NAME[=VALUE] [options]\n\n" \
                     "For each selected flow and each named input, send the input with a unique\n" \
                     "canary under a fresh cache buster, then re-request the same buster WITHOUT\n" \
                     "the input. A canary served to the request that never sent it, and absent\n" \
                     "under a new buster, means the input is unkeyed and the cache stored the\n" \
                     "poisoned response (`poisoned`). VALUE must contain {canary}; it defaults to\n" \
                     "{canary}. Candidates usually come from `gori run mine`.\n\n" \
                     "Two preflights first request fresh busters with no input. If either one is\n" \
                     "a cache hit, the buster is not part of the cache key, and nothing is injected.\n\n" \
                     "Only safe methods (GET/HEAD/OPTIONS) are checked without --unsafe-methods."
          p.on("--header=SPEC", "Header to test, NAME or NAME:VALUE (repeatable)") { |v| inputs << cache_poisoning_input(CachePoisoning::Input.header(v), prefix) }
          p.on("--param=SPEC", "Query param to test, NAME or NAME=VALUE (repeatable)") { |v| inputs << cache_poisoning_input(CachePoisoning::Input.param(v), prefix) }
          p.on("--flow=ID", "Check this captured flow (repeatable; same as a positional id)") { |v| flow_ids << parse_flow_id(v, prefix) }
          project_options(p, proj, "read")
          p.on("--unsafe-methods", "Also check POST/PUT/PATCH/DELETE: side effects run twice, then up to four times per input") { unsafe_methods = true }
          p.on("--allow-unscoped", "Send even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--timeout=SEC", "Per-request connect + idle timeout (seconds)") { |v| timeout = parse_count(v, "--timeout").seconds }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | json (one array at the end) | jsonl (streamed)") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)
        positional.each { |s| flow_ids << parse_flow_id(s, prefix) }
        usage_abort("#{prefix}: name at least one flow id (or --flow ID)") if flow_ids.empty?
        usage_abort("#{prefix}: name at least one input (--header or --param)") if inputs.empty?

        project = resolve_read_project(proj.name, proj.db)
        store = open_store(project)
        if missing = cache_deception_missing_flow(store, flow_ids)
          not_found_abort(prefix, "no flow with id #{missing}", format, store)
        end
        outbound = project_outbound(project, allow_unscoped)
        engine = Authorize::Engine.live(outbound, !insecure, timeout, overrides: Gori::HostOverrides.load(store))
        stopping = false
        interrupted = Run.install_interrupt_trap("cache-poisoning-interrupt",
          "interrupted — stopping and reporting the flows already checked…") { stopping = true }

        reports, checked, sent, failed =
          begin
            check_cache_poisoning_flows(store, engine, outbound, flow_ids.uniq, inputs, unsafe_methods, format,
              -> { stopping })
          ensure
            store.close
            outbound.close
          end

        emit_cache_poisoning_json_array(reports) if format == :json
        poisoned = reports.sum { |r| r.results.count(&.verdict.poisoned?) }
        STDERR.puts "checked #{Gori.plural(checked, "flow")} — #{Gori.plural(poisoned, "poisoned input")}"
        Run.report_interrupted(checked, "flow", "checked") if interrupted.call
        exit_if_no_cache_deception_evidence(reports, sent, checked, failed, prefix)
      end

      private def self.cache_poisoning_input(parsed : CachePoisoning::Input | String,
                                             prefix : String) : CachePoisoning::Input
        parsed.is_a?(String) ? usage_abort("#{prefix}: #{parsed}") : parsed
      end

      # `check_cache_deception_flows`' loop: a flow that raises before any send is reported and
      # the run moves on.
      private def self.check_cache_poisoning_flows(store : Store, engine : Authorize::Engine,
                                                   outbound : Outbound, flow_ids : Array(Int64),
                                                   inputs : Array(CachePoisoning::Input),
                                                   unsafe_methods : Bool, format : Symbol,
                                                   stop : Proc(Bool)? = nil)
        reports = [] of CachePoisoning::Report
        checked = 0
        sent = 0
        failed = 0
        flow_ids.each do |id|
          break if stop.try(&.call)
          detail = store.get_flow(id)
          next unless detail
          if reason = CachePoisoning.skip_reason(detail, unsafe_methods)
            STDERR.puts "  skip flow #{id}: #{Authorize::Passive.reason_label(reason)}" \
                        "#{reason == :unsafe_method ? " (pass --unsafe-methods to check it anyway)" : ""}"
            next
          end
          next if report_outbound_skip?(id, detail.row, outbound)
          report = begin
            CachePoisoning.check(engine, detail, inputs, stop: stop)
          rescue ex
            failed += 1
            STDERR.puts "  #{authorize_failure_text(detail, ex)}"
            next
          end
          next unless report
          CachePoisoning.record_planted(store, report, detail.row.host)
          reports << report
          sent += report.sent_count
          # A flow where no input was sent (the preflight refused it) was not checked.
          checked += 1 unless report.results.all? { |r| r.verdict.blocked? || r.verdict.errored? || r.canary.nil? }
          emit_cache_poisoning(report, format) if format != :json
        end
        {reports, checked, sent, failed}
      end

      private def self.emit_cache_poisoning(report : CachePoisoning::Report, format : Symbol) : Nil
        case format
        when :jsonl then puts(JSON.build { |j| cache_poisoning_report_fields(j, report) })
        else             puts cache_poisoning_report_text(report)
        end
      end

      private def self.cache_poisoning_report_text(report : CachePoisoning::Report) : String
        lines = ["#{report.method} #{report.url}"]
        pre = report.preflight
        lines << "  preflight: #{pre ? cache_poisoning_trial_text(pre) : "—"}"
        case report.buster_keyed
        when false
          lines << "  buster not keyed: a fresh cache buster drew a cache hit, so no input was sent after it"
        when nil
          if pre && pre.summary.error.nil? && report.blocked_reason.nil?
            lines << "  buster keying unknown: no cache signal in the responses, so an ignored buster cannot be ruled out"
          end
        end
        lines << "  stopped: the remaining inputs were not checked" if report.partial?
        report.results.each do |r|
          line = String.build do |io|
            io << "  [" << r.verdict.label << "] " << r.input.label
            {"poison" => r.poison, "probe" => r.probe, "control" => r.control, "anonymous" => r.anonymous}.each do |name, trial|
              io << "  ·  " << name << ": " << cache_poisoning_trial_text(trial) if trial
            end
          end
          lines << line
        end
        # Method, URL and trial errors are captured or origin bytes.
        lines.map { |l| CLI::Output.term_safe(l) }.join('\n')
      end

      private def self.cache_poisoning_trial_text(trial : Authorize::Trial) : String
        cache = CacheStatus.classify(trial.response_head).token
        if e = trial.summary.error
          "error (#{e}), cache: #{cache}"
        else
          "#{trial.summary.status || "—"} #{trial.summary.size || 0}b, cache: #{cache}"
        end
      end

      private def self.emit_cache_poisoning_json_array(reports : Array(CachePoisoning::Report)) : Nil
        puts(JSON.build do |j|
          j.array { reports.each { |r| cache_poisoning_report_fields(j, r) } }
        end)
      end

      private def self.cache_poisoning_report_fields(j : JSON::Builder, report : CachePoisoning::Report) : Nil
        j.object do
          j.field "flow_id", report.flow_id
          CLI::Output.json_captured(j, "method", report.method)
          CLI::Output.json_captured(j, "url", report.url)
          j.field "poisoned", report.poisoned?
          j.field "buster_keyed", report.buster_keyed
          j.field "partial", true if report.partial?
          cache_poisoning_trial_fields(j, "preflight", report.preflight)
          report.blocked_reason.try { |r| CLI::Output.json_captured(j, "blocked_reason", r) }
          j.field "inputs" do
            j.array do
              report.results.each do |r|
                j.object do
                  j.field "kind", r.input.kind.header? ? "header" : "param"
                  CLI::Output.json_captured(j, "name", r.input.name)
                  CLI::Output.json_captured(j, "value", r.input.template)
                  j.field "canary", r.canary
                  j.field "verdict", r.verdict.label
                  j.field "poisoned", r.verdict.poisoned?
                  j.field "probe_cache", r.probe_cache.token
                  cache_poisoning_trial_fields(j, "poison", r.poison)
                  cache_poisoning_trial_fields(j, "probe", r.probe)
                  cache_poisoning_trial_fields(j, "control", r.control)
                  cache_poisoning_trial_fields(j, "anonymous", r.anonymous)
                end
              end
            end
          end
        end
      end

      private def self.cache_poisoning_trial_fields(j : JSON::Builder, name : String,
                                                    trial : Authorize::Trial?) : Nil
        return unless trial
        j.field name do
          j.object do
            j.field "status", trial.summary.status
            j.field "size", trial.summary.size
            j.field "cache", CacheStatus.classify(trial.response_head).token
            trial.summary.error.try { |e| CLI::Output.json_captured(j, "error", e) }
          end
        end
      end
    end
  end
end
