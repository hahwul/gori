require "../cache_deception"
require "../cache_poisoning"
require "../display_columns"
require "../probe/issue"
require "./jobs"
require "./notifications"

module Gori::Tui
  # The TUI adapter for the two cache checks (#2276): cache deception on a History flow, cache
  # poisoning on a Miner finding. The engines are `CacheDeception` / `CachePoisoning`, as for
  # `gori run` and MCP; this class only runs one off the UI fiber and reports its verdict.
  #
  # A check is a few requests with no state to browse, so it has no tab: the verdict is a
  # notification whose long form is the per-trial breakdown, and an actionable verdict is
  # stored as a Probe finding, the TUI's issue candidate, which Probe's promote turns into an
  # Issue. Safe methods only; the unsafe-method opt-in stays on the CLI.
  class CacheChecks
    alias Outcome = CacheDeception::Report | CachePoisoning::Report | String?
    alias EngineFor = Proc(Outbound, Authorize::Engine)

    # A full buffer makes a finished fiber wait for the next drain (see `deliver`).
    RESULTS_BUFFER = 32

    DECEPTION_CODE = "cache_deception"
    POISONING_CODE = "cache_poisoning"

    private record Done, key : String, job_id : Int32, detail : Store::FlowDetail, outcome : Outcome

    # `engine_for` builds the engine on the UI fiber; specs hand in one over a fake backend.
    def initialize(@host : Host, engine_for : EngineFor? = nil)
      @engine_for = engine_for || live_engine
      @results = Channel(Done).new(RESULTS_BUFFER)
      @inflight = Set(String).new
      @stopping = false
    end

    # The session's live HostOverrides, not a `HostOverrides.load(store)` snapshot (see
    # `Authorize::Engine.live`).
    private def live_engine : EngineFor
      EngineFor.new do |outbound|
        Authorize::Engine.live(outbound, Settings.verify_upstream?, overrides: @host.session.host_overrides)
      end
    end

    def deception(detail : Store::FlowDetail) : Nil
      if reason = CacheDeception.skip_reason(detail, false)
        return refuse("cache deception", detail, reason, "cache-deception")
      end
      start("deception:#{detail.row.id}", "cache deception", "flow ##{detail.row.id}", detail) do |engine, stop|
        CacheDeception.check(engine, detail, stop)
      end
    end

    def poisoning(detail : Store::FlowDetail, input : CachePoisoning::Input) : Nil
      if reason = CachePoisoning.skip_reason(detail, false)
        return refuse("cache poisoning", detail, reason, "cache-poisoning")
      end
      subject = "flow ##{detail.row.id} (#{DisplayColumns.display_safe(input.label)})"
      start("poisoning:#{detail.row.id}:#{input.label}", "cache poisoning", subject, detail) do |engine, stop|
        CachePoisoning.check(engine, detail, [input], stop)
      end
    end

    def running? : Bool
      !@inflight.empty?
    end

    # Project exit: every running check stops before its next send.
    def stop_all : Nil
      @stopping = true
    end

    # Apply finished checks on the UI fiber. True when anything landed.
    def drain : Bool
      landed = false
      loop do
        done = select
        when d = @results.receive then d
        else
          nil
        end
        break unless done
        landed = true
        apply(done)
      end
      landed
    end

    private def refuse(what : String, detail : Store::FlowDetail, reason : Symbol, command : String) : Nil
      line = "#{what}: flow ##{detail.row.id} cannot be checked: #{Authorize::Passive.reason_label(reason)}"
      line += " (the TUI checks safe methods only: use `gori run #{command} --unsafe-methods`)" if reason == :unsafe_method
      @host.status(line)
    end

    private def start(key : String, what : String, subject : String, detail : Store::FlowDetail,
                      &check : Authorize::Engine, Proc(Bool) -> Outcome) : Nil
      return @host.status("#{what}: already checking #{subject}") if @inflight.includes?(key)
      outbound = Outbound.interactive(@host.session.scope)
      engine = @engine_for.call(outbound)
      job = @host.jobs.start(:cache_check, "#{what} #{subject}")
      @inflight << key
      @host.status("#{what}: checking #{subject}…")
      results = @results
      stop = -> { @stopping }
      spawn(name: "gori-cache-check") do
        outcome = begin
          check.call(engine, stop)
        rescue ex
          ex.message || "check failed"
        ensure
          outbound.close
        end
        deliver(results, Done.new(key, job, detail, outcome))
      end
    end

    # Waits while the buffer is full, since the UI drains it every tick: a dropped result would
    # leave its in-flight key and job behind. Gives up only once the project is closing and
    # nothing drains any more.
    private def deliver(results : Channel(Done), done : Done) : Nil
      loop do
        select
        when results.send(done) then return
        else
          return if @stopping
          sleep 20.milliseconds
        end
      end
    end

    private def apply(done : Done) : Nil
      @inflight.delete(done.key)
      what = done.key.starts_with?("deception") ? "cache deception" : "cache poisoning"
      head = "#{what} ##{done.detail.row.id}"
      case outcome = done.outcome
      in Nil
        @host.jobs.finish(done.job_id, :stopped, "stopped")
      in String
        @host.jobs.finish(done.job_id, :error, outcome)
        report(:error, "#{head}: failed: #{DisplayColumns.display_safe(outcome)}", nil, nil)
      in CacheDeception::Report
        @host.jobs.finish(done.job_id, job_state(outcome.verdict.label), outcome.verdict.label)
        candidate = outcome.verdict.deception? ? deception_candidate(done.detail, outcome) : nil
        report(level_for(outcome.verdict.deception?, outcome.verdict.label),
          "#{head}: #{outcome.verdict.label} — #{request_label(outcome.method, outcome.url)} (anonymous cache: #{outcome.cache.token})",
          deception_text(outcome), candidate)
      in CachePoisoning::Report
        result = outcome.results.first
        @host.jobs.finish(done.job_id, job_state(result.verdict.label), result.verdict.label)
        candidate = result.verdict.poisoned? ? poisoning_candidate(done.detail, outcome, result) : nil
        report(level_for(result.verdict.poisoned?, result.verdict.label),
          "#{head}: #{result.verdict.label} — #{DisplayColumns.display_safe(result.input.label)} · " \
          "#{request_label(outcome.method, outcome.url)} (probe cache: #{result.probe_cache.token})",
          poisoning_text(outcome, result), candidate)
      end
    end

    # `blocked` is an error too: gori refused every send, so the check measured nothing.
    private def job_state(label : String) : Symbol
      label.in?("errored", "blocked") ? :error : :done
    end

    private def level_for(actionable : Bool, label : String) : Symbol
      return :success if actionable
      {"errored" => :error, "blocked" => :warn}[label]? || :info
    end

    # The notification, plus the candidate stored in Probe when the verdict is actionable.
    private def report(level : Symbol, line : String, detail : String?, candidate : Probe::Detection?) : Nil
      line += candidate_line(candidate) if candidate
      # No `goto`: a note with a detail opens its card on ↵, so a jump would never fire.
      @host.notifications.push(level, line, source: "cache", detail: detail)
      @host.status(line)
    end

    # A committed upsert writes nothing for a (code, host) the operator deleted, and leaves a
    # dismissed or promoted finding as it was, so the open row is what says it is listed.
    private def candidate_line(candidate : Probe::Detection) : String
      store = @host.session.store
      return " — NOT recorded in Probe (project busy)" unless store.upsert_probe_issues([candidate])
      if store.open_probe_issue_count(candidate.code, candidate.host) > 0
        " — recorded as a Probe finding to promote"
      else
        " — not listed in Probe: this finding was deleted, dismissed or promoted for #{DisplayColumns.display_safe(candidate.host)}"
      end
    end

    private def deception_candidate(detail : Store::FlowDetail, report : CacheDeception::Report) : Probe::Detection
      Probe::Detection.new(DECEPTION_CODE, Probe::Category::ACTIVE, detail.row.host, report.url,
        "Web cache deception: an authenticated response served from cache without a session",
        Store::Severity::High, "anonymous cache: #{report.cache.token}", flow_id: detail.row.id)
    end

    private def poisoning_candidate(detail : Store::FlowDetail, report : CachePoisoning::Report,
                                    result : CachePoisoning::InputResult) : Probe::Detection
      Probe::Detection.new(POISONING_CODE, Probe::Category::ACTIVE, detail.row.host, report.url,
        "Web cache poisoning through an unkeyed input", Store::Severity::High,
        result.input.label, flow_id: detail.row.id)
    end

    private def request_label(method : String, url : String) : String
      "#{DisplayColumns.display_safe(method)} #{DisplayColumns.display_safe(url)}"
    end

    private def deception_text(report : CacheDeception::Report) : String
      lines = [request_label(report.method, report.url), "verdict: #{report.verdict.label}"]
      {"authenticated" => report.authenticated, "anonymous" => report.anonymous,
       "cache-busted" => report.control}.each { |name, trial| lines << "#{name}: #{trial_text(trial)}" }
      lines << "anonymous cache: #{report.cache.token}"
      report.blocked_reason.try { |r| lines << "blocked: #{DisplayColumns.display_safe(r)}" }
      lines.join('\n')
    end

    private def poisoning_text(report : CachePoisoning::Report, result : CachePoisoning::InputResult) : String
      lines = [request_label(report.method, report.url),
               "input: #{DisplayColumns.display_safe(result.input.label)}",
               "verdict: #{result.verdict.label}",
               "preflight: #{trial_text(report.preflight)}"]
      case report.buster_keyed
      when false then lines << "buster not keyed: a fresh cache buster drew a cache hit, so nothing was injected"
      when nil   then lines << "buster keying unknown: no cache signal, so an ignored buster cannot be ruled out"
      end
      {"poison" => result.poison, "probe" => result.probe, "control" => result.control,
       "anonymous" => result.anonymous}.each { |name, trial| lines << "#{name}: #{trial_text(trial)}" if trial }
      report.blocked_reason.try { |r| lines << "blocked: #{DisplayColumns.display_safe(r)}" }
      lines.join('\n')
    end

    private def trial_text(trial : Authorize::Trial?) : String
      return "—" unless trial
      cache = CacheStatus.classify(trial.response_head).token
      if e = trial.summary.error
        "error (#{DisplayColumns.display_safe(e)}), cache: #{cache}"
      else
        "#{trial.summary.status || "—"} #{trial.summary.size || 0}b, cache: #{cache}"
      end
    end
  end
end
