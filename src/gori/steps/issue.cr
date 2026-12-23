require "../retest"
require "./grid"

module Gori::Steps
  # A difference the operator judged to be a flaw, as a check its Issue can run again.
  module Finding
    # The variant's sends up to `step` as Retest steps: everything before it is setup, and the
    # step itself is the case under test, expected to answer `expect`. A String says why this
    # variant cannot be one.
    def self.retest(pass : Pass, step : Int64, expect : String) : Array({Store::RetestRole, Int64, String}) | String
      pass.problem.try { |why| return "the variant cannot be sent: #{why}" }
      last = pass.shots.rindex { |s| s.step.id == step } || return "the variant does not send that step"
      shots = pass.shots[0..last]
      if other = shots.find(&.slot)
        return "a retest sends every step as one identity, and #{other.step.label} goes out as #{other.slot}"
      end
      parsed = Retest::Assertion.parse(expect)
      return parsed if parsed.is_a?(String)
      shots.map_with_index do |shot, i|
        case_ = i == last
        {case_ ? Store::RetestRole::Variant : Store::RetestRole::Setup, shot.step.item.repeater_id, case_ ? parsed.to_s : ""}
      end
    end

    # What a target that is fixed would answer, as an assertion for the operator to correct. A
    # step sent too often should leave the state the normal run leaves; a flow with a step left
    # out, moved or sent as someone else should be refused.
    def self.expected(edits : Array(Edit), changes : Array(Change)) : String
      if edits.any?(&.kind.repeat?) && (change = changes.first?)
        value = change.was
        return "status:#{value}" if value && change.key == Reference::STATUS
        if value && !change.key.in?("", "body", "Location", "Content-Type", "Set-Cookie")
          text = "json:#{change.key}=#{plain(value)}"
          return text if Retest::Assertion.parse(text).is_a?(Retest::Assertion)
        end
      end
      "status:4xx"
    end

    # A JSON scalar without its quotes, as a Retest literal is written.
    private def self.plain(raw : String) : String
      raw.starts_with?('"') ? String.from_json(raw) : raw
    rescue JSON::ParseException
      raw
    end

    # `checkout: confirm differs with "no pay"`.
    def self.title(scenario : String, variant : String, step : String) : String
      Steps.clip("#{scenario}: #{step} differs with \"#{variant}\"")
    end

    def self.notes(pass : Pass, step : Step, changes : Array(Change)) : String
      String.build do |io|
        io << "Sent: " << pass.shots.map { |s| s.slot ? "#{s.step.label} (as #{s.slot})" : s.step.label }.join(" → ")
        pass.skipped.each { |s| io << "\nLeft out: " << s.label }
        io << "\n\n" << step.method << ' ' << step.url << " answered differently from the normal run:\n"
        changes.first(10).each { |c| io << "\n- " << c.summary }
      end
    end

    # What `file` made. `problem` is set when the Issue is there but its retest is not whole.
    record Filed, issue : Int64, title : String, expect : String, steps : Int32, problem : String? = nil

    # File the difference `variant` shows at `step` as an Issue with its retest, or say why not.
    def self.file(store : Store, grid : Grid, variant : Int64, step : Int64, *, expect : String? = nil, title : String? = nil,
                  severity : Store::Severity = Store::Severity::Info) : Filed | String
      pass = grid.plan.passes.find(&.id.==(variant)) || return "the scenario has no variant #{variant}"
      target = grid.plan.steps.find(&.id.==(step)) || return "the scenario has no such step"
      cell = grid.columns.find(&.id.==(variant)).try(&.cells(step).last?)
      return "#{pass.label} has not been run at #{target.label}" unless cell && cell.outcome.sent?
      return "#{target.label} answered as in the normal run" if cell.changed == 0
      expect ||= expected(pass.edits, cell.changes)
      steps = retest(pass, step, expect)
      return steps if steps.is_a?(String)
      name = Env.mask_secrets(title || title(grid.plan.scenario.name, pass.label, target.label))
      host = URI.parse(target.url).host rescue nil
      issue = store.insert_issue(name, severity, host, cell.flow_id, notes: Env.mask_secrets(notes(pass, target, cell.changes)))
      return "the Issue could not be saved (project busy or unwritable)" if issue == 0
      Filed.new(issue, name, expect, steps.size, attach(store, issue, steps))
    end

    # File the retest on `issue`. Every step or an error naming how far it got.
    def self.attach(store : Store, issue : Int64, steps : Array({Store::RetestRole, Int64, String})) : String?
      steps.each_with_index do |(role, repeater, assertion), i|
        _, status = store.add_retest_step(issue, role, Store::LinkRefKind::Repeater, repeater, assertion)
        return "only #{i} of #{steps.size} retest steps were saved (project busy or unwritable)" unless status.ok?
      end
      nil
    end
  end
end
