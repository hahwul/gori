require "../smuggling_confirm"
require "../display_columns"
require "./jobs"
require "./notifications"

module Gori::Tui
  # The TUI adapter for the smuggling confirm check. The engine is `SmugglingConfirm`, as for
  # `gori run probe confirm` and MCP `probe_confirm`; this class asks first, runs the check off the
  # UI fiber and keeps its report until the Runner can open the result card.
  #
  # One check at a time: two on one target would meet each other's hidden requests.
  class SmugglingChecks
    record Finished, issue_id : Int64, report : SmugglingConfirm::Report

    private record Done, issue_id : Int64, job_id : Int32, target : SmugglingConfirm::Target,
      outcome : SmugglingConfirm::Report | String?

    def initialize(@host : Host)
      @results = Channel(Done).new(1)
      @running = false
      @stop = false
      @finished = nil.as(Finished?)
    end

    # The consent card for a finding, or why there is nothing to check. Asked again while a check
    # runs, it offers to stop that one.
    def ask(issue : Store::ProbeIssue) : Nil
      return ask_stop if @running
      target = SmugglingConfirm.target_for(@host.session.store, issue)
      return @host.status(DisplayColumns.display_safe(target)) if target.is_a?(String)
      @host.confirm("CONFIRM SMUGGLING · #{target.technique.label}",
        "→ POST #{DisplayColumns.display_safe(target.url)}\n\n#{SmugglingConfirm.consent.join('\n')}",
        confirm_label: "send", danger: true) { start(issue.id, target) }
    end

    def running? : Bool
      @running
    end

    # Project exit: a running check stops before its next request.
    def stop_all : Nil
      @stop = true
    end

    # Apply a finished check on the UI fiber. True when one landed.
    def drain : Bool
      select
      when done = @results.receive
        apply(done)
        true
      else
        false
      end
    end

    # The report the result card has not shown yet, handed out once.
    def take_finished : Finished?
      finished = @finished
      @finished = nil
      finished
    end

    private def ask_stop : Nil
      @host.confirm("STOP CHECK", "A smuggling check is still running. Stop it?\nNothing it found is saved.",
        confirm_label: "stop", danger: false) { @stop = true }
    end

    private def start(issue_id : Int64, target : SmugglingConfirm::Target) : Nil
      return if @running
      outbound = Outbound.interactive(@host.session.scope)
      senders = SmugglingConfirm.senders(target, outbound, Settings.verify_upstream?, @host.session.host_overrides)
      subject = "#{target.technique.label} on #{DisplayColumns.display_safe(target.authority)}"
      job = @host.jobs.start(:smuggling, "confirm smuggling #{subject}")
      @running = true
      @stop = false
      @host.status("confirming #{subject}…")
      results = @results
      spawn(name: "gori-smuggling-check") do
        outcome = begin
          SmugglingConfirm.check(target, senders[0], senders[1], -> { @stop })
        rescue ex
          ex.message || "check failed"
        ensure
          senders.each(&.close)
          outbound.close
        end
        results.send(Done.new(issue_id, job, target, outcome))
      end
    end

    private def apply(done : Done) : Nil
      @running = false
      head = "smuggling #{done.target.technique.label} on #{DisplayColumns.display_safe(done.target.authority)}"
      case outcome = done.outcome
      in Nil
        @host.jobs.finish(done.job_id, :stopped, "stopped")
        @host.status("smuggling check stopped, nothing was saved")
      in String
        @host.jobs.finish(done.job_id, :error, outcome)
        @host.notifications.push(:error, "#{head}: failed: #{DisplayColumns.display_safe(outcome)}", source: "probe")
        @host.status("smuggling check failed: #{DisplayColumns.display_safe(outcome)}")
      in SmugglingConfirm::Report
        verdict = outcome.verdict.title.downcase
        @host.jobs.finish(done.job_id, :done, verdict)
        # Closing the card must not lose the result: a second run would take the same risk again.
        @host.notifications.push(outcome.verdict.confirmed? ? :success : :info, "#{head}: #{verdict}", source: "probe",
          detail: outcome.lines.join('\n') { |line| DisplayColumns.display_safe(line) })
        @finished = Finished.new(done.issue_id, outcome)
      end
    end
  end
end
