require "../store"
require "../markdown"
require "./planted"
require "./passive/second_order_reflection"

module Gori
  module Probe
    # Presentation-free triage actions over PERSISTED Probe issues (the `probe_issues` table
    # the live Analyzer fills), shared by the TUI Probe tab, `gori run probe`, and the MCP
    # probe_* tools. Every surface must reach the same verdicts, so the one non-trivial action
    # — promote — lives here rather than being re-derived per surface.
    #
    # Dismiss/delete/clear are single store calls and stay direct at the call sites; only the
    # multi-step promotion (insert Issue with report notes → link the affected flows / the
    # Repeater-only evidence → mark the source Confirmed) needs a shared home.
    module Triage
      extend self

      # Why a promotion did not produce a new Issue. Kept distinct because the two cases need
      # OPPOSITE responses from the operator: AlreadyPromoted is the desired end state and
      # needs no action; Failed means nothing was written and the call should be retried.
      enum Outcome
        Promoted
        AlreadyPromoted
        Failed
      end

      record Result, outcome : Outcome, issue_id : Int64? = nil do
        def promoted? : Bool
          outcome.promoted?
        end
      end

      # Promote a machine-found Probe issue to a human-confirmed Issue (the bridge to the
      # Issues report). Promotion marks the source Confirmed precisely so a second call cannot
      # mint a duplicate Issue for the same finding.
      def promote(store : Store, issue : Store::ProbeIssue) : Result
        return Result.new(Outcome::AlreadyPromoted, promoted_issue_id(store, issue)) if issue.status.confirmed?
        # Marks the source confirmed (= "promoted to an Issue") as well, so it leaves the default
        # open-only lens instead of lingering as unreviewed noise; still reachable via "show all".
        issue_id = store.insert_issue_for_finding(issue.id, issue.title, issue.severity, issue.host, issue.evidence_flow_id,
          report_notes(issue, description_for(store, issue.code)))
        # Another gori was faster, or the finding is gone and a retry says so.
        if issue_id.nil?
          return Result.new(Outcome::Failed) unless store.get_probe_issue(issue.id)
          return Result.new(Outcome::AlreadyPromoted, promoted_issue_id(store, issue))
        end
        # 0 — NOT nil — when the write never committed (busy/locked/closing store), and 0 is
        # TRUTHY in Crystal: without this guard evidence would be linked to a nonexistent issue #0
        # and a failed promotion reported as a success.
        return Result.new(Outcome::Failed) if issue_id == 0
        # Preserve Repeater-only evidence: with no source flow, link the Issue to the Repeater
        # tab that produced the finding so the evidence pointer survives promotion (insert_issue
        # only carries a flow id).
        if issue.sample_flow_id.nil? && (rid = issue.sample_repeater_id)
          store.add_link(Store::LinkOwnerKind::Issue, issue_id, Store::LinkRefKind::Repeater, rid)
        end
        # Every other affected URL's captured flow joins the issue as evidence, so the report
        # names each exchange the finding fired on, not only the one sample (#1377). Best
        # effort: the notes already list every URL, so a URL with no captured flow (a Repeater
        # send, a pruned row) or a failed link write costs a pointer, never the promotion.
        affected = affected_flow_ids(store, issue)
        # The issue opens on the request that proved it; the captured flow that request was built
        # from is linked beside it.
        built_from = issue.proof_flow_id ? [issue.sample_flow_id].compact : [] of Int64
        refs = (built_from + affected + planting_flow_ids(store, issue, affected)).map { |fid| {Store::LinkRefKind::Flow, fid} }
        store.add_links(Store::LinkOwnerKind::Issue, issue_id, refs)
        Result.new(Outcome::Promoted, issue_id)
      end

      # The Issue a Confirmed finding was promoted to, so a retried promote can name it. The
      # finding row keeps no pointer, so this reads the line `report_notes` opens with — nil once
      # the operator rewrites that line, or for a finding confirmed some other way. Newest first:
      # a deleted finding's id can be reused.
      private def promoted_issue_id(store : Store, issue : Store::ProbeIssue) : Int64?
        marker = "Promoted from Probe finding ##{issue.id} ("
        store.issues.select(&.notes.starts_with?(marker)).max_of?(&.id)
      end

      # The promoted issue's NOTES body: everything the finding knew that the Issue's own
      # columns cannot hold — the rule's text, CWE, detail and every affected URL — so the
      # issue is report-ready without reopening the finding (#1377). Notes are edited in place and
      # copied verbatim into the Markdown report, where nothing tells a captured byte from the
      # operator's own Markdown any more, so captured text is escaped here. `description` is the
      # built-in remediation, or a custom rule's own description (`description_for`).
      def report_notes(issue : Store::ProbeIssue, description : String) : String
        String.build do |io|
          io << "Promoted from Probe finding #" << issue.id << " (" << issue.code << ", "
          io << issue.category << "), seen " << issue.hit_count << "×.\n"
          if id = Probe.cwe_id(issue.code)
            io << '\n' << id
            Probe.cwe_name(issue.code).try { |name| io << ": " << name }
            io << '\n'
          end
          if ev = issue.evidence.presence
            io << "\nDetail: " << Markdown.escape(ev) << '\n'
          end
          unless description.empty?
            io << '\n' << (issue.code.starts_with?("custom_") ? "Description" : "Remediation") << ":\n"
            io << description << '\n'
          end
          unless issue.affected.empty?
            io << "\nAffected URLs (" << issue.affected.size << "):\n"
            issue.affected.each { |url| io << "- " << Markdown.exact(url) << '\n' }
          end
        end.chomp
      end

      # The rule's own words for a finding code: the built-in remediation sentence, or — for a
      # custom rule, which has none — the rule's description (empty once the rule is deleted).
      def description_for(store : Store, code : String) : String
        return Probe.remediation(code) unless code.starts_with?("custom_")
        Probe.custom_rules(store).find(&.code.==(code)).try(&.description) || ""
      end

      # The captured flow behind each affected URL, resolved the way the Probe tab's ↵ resolves
      # one (`Store#flow_id_for_url`, ranked on the sample flow's method), minus the sample flow
      # `insert_issue` already links. Distinct, in the list's order. The sample's own URL is
      # skipped, not only its id: `flow_id_for_url` picks the NEWEST flow there, which may be a
      # later request the finding never fired on (#1673).
      private def affected_flow_ids(store : Store, issue : Store::ProbeIssue) : Array(Int64)
        sample = issue.sample_flow_id.try { |fid| store.flow_row(fid) }
        method = sample.try(&.method)
        urls = sample ? issue.affected.reject(sample.url) : issue.affected
        ids = urls.compact_map { |url| store.flow_id_for_url(url, issue.host, method) }.uniq!
        {issue.sample_flow_id, issue.proof_flow_id}.each { |fid| ids.delete(fid) }
        ids
      end

      # A second-order finding has two ends, and the affected URLs are only the responses that
      # rendered a marker. The other end is the flow each marker was planted from. It is read
      # again from the rendering flows' own stored responses and the ledger, never from the
      # finding's evidence text, which is capped and keeps no token. `max_age: nil`: a
      # promotion long after the plant still names it while the row exists.
      private def planting_flow_ids(store : Store, issue : Store::ProbeIssue,
                                    affected : Array(Int64)) : Array(Int64)
        return [] of Int64 unless issue.code == Passive::SecondOrderReflection::CODE
        rule = Passive::SecondOrderReflection.new
        ledger = Planted.lookup(store, max_age: nil)
        ids = [] of Int64
        (issue.sample_flow_id.try { |fid| [fid] + affected } || affected).each do |fid|
          detail = store.get_flow(fid) || next
          rule.planted(Passive::Context.new(detail, planted: ledger)).each { |row| row.flow_id.try { |id| ids << id } }
        end
        ids.uniq!
        ids
      end

      # Toggle a Probe issue between dismissed (false-positive) and open — the one-key triage
      # action. Returns the status it landed on. Note the asymmetry: only an OPEN issue is
      # dismissed; anything else (including a Confirmed/promoted one) re-opens, so this doubles
      # as "un-dismiss" and as "undo a promotion's status change" without a second verb.
      # The status the row is ACTUALLY in afterwards — the issue's own when the write did not
      # commit, not the one that was intended. `promote` right above already takes this care
      # (its comment: "0 is TRUTHY … would report success — permanently blocking any retry");
      # this one returned the intent unconditionally, so MCP `probe_dismiss` and
      # `gori run probe dismiss` told the operator a security finding was muted while it was
      # still Open.
      def toggle_dismiss(store : Store, issue : Store::ProbeIssue) : Store::Status
        landed = issue.status.open? ? Store::Status::FalsePositive : Store::Status::Open
        store.update_probe_issue_status(issue.id, landed) ? landed : issue.status
      end
    end
  end
end
