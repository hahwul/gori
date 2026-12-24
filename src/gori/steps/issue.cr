require "../bindings"
require "../markdown"
require "../retest"
require "./engine"
require "./grid"

module Gori::Steps
  # An answer the operator judged to be a flaw, as an Issue with a check that can run again.
  module Finding
    # One cell as it can be filed: the variant's sends up to that answer.
    record Case, pass : Pass, step : Step, cell : Store::StepsCell, shots : Array(Shot),
      # Why a retest would send something else than the variant did.
      no_retest : String? do
      # What a fixed target answers, as a guess to correct.
      def expect : String
        Finding.expected(pass.edits, cell.changes)
      end
    end

    # The answer `variant` got at `step`, or why there is none to file. One equal to the normal
    # run's counts: a step sent without the one that should come before it, or as another user,
    # is a flaw exactly when nothing changed.
    def self.at(grid : Grid, variant : Int64, step : Int64) : Case | String
      pass = grid.plan.passes.find(&.id.==(variant)) || return "the scenario has no variant #{variant}"
      target = grid.plan.steps.find(&.id.==(step)) || return "the scenario has no such step"
      column = grid.columns.find(&.id.==(variant))
      cell = column.try(&.cells(step).last?)
      return "#{pass.label} has not been run at #{target.label}" unless column && cell && cell.outcome.sent?
      return "the steps changed after #{pass.label} was run: run it again first" if grid.stale?(column)
      pass.problem.try { |why| return "the variant cannot be sent: #{why}" }
      last = pass.shots.rindex { |s| s.step.id == step } || return "the variant does not send that step"
      shots = pass.shots[0..last]
      Case.new(pass, target, cell, shots, no_retest(grid, shots))
    end

    private def self.no_retest(grid : Grid, shots : Array(Shot)) : String?
      if other = shots.find(&.slot)
        return "a retest sends every step as one identity, and #{other.step.label} goes out as #{other.slot}"
      end
      name, step = left_unset(grid, shots) || return
      "#{step.label} goes out without #{Env.spell(name, Env::Namespace::Bind)} here, and a retest would send the project's value"
    end

    # The sends as Retest steps: everything before the last is setup, and that one is the case
    # under test.
    private def self.retest(shots : Array(Shot), expect : Retest::Assertion) : Array({Store::RetestRole, Int64, String})
      shots.map_with_index do |shot, i|
        next {Store::RetestRole::Setup, shot.step.item.repeater_id, ""} if i < shots.size - 1
        {Store::RetestRole::Variant, shot.step.item.repeater_id, expect.to_s}
      end
    end

    # The first value the flow sets for itself that these sends refer to and do not set.
    private def self.left_unset(grid : Grid, shots : Array(Shot)) : {String, Step}?
      slot = Env.layer.as?(Bindings).try(&.slots).try(&.active)
      own = Steps.own_names(grid.plan.steps.map { |s| {s.reads(slot), grid.sets(s.id)} })
      shots.each do |shot|
        shot.step.reads(slot).find { |n| own.includes?(n) }.try { |name| return {name, shot.step} }
        own.subtract(grid.sets(shot.step.id))
      end
      nil
    end

    # What a target that is fixed would answer, as an assertion for the operator to correct. A
    # step sent too often should leave the state the normal run leaves; a flow with a step left
    # out, moved or sent as someone else should be refused.
    def self.expected(edits : Array(Edit), changes : Array(Change)) : String
      if edits.any?(&.kind.repeat?) && (change = changes.first?)
        value = change.was
        return "status:#{value}" if value && change.key == Reference::STATUS
        if value && whole?(value) && !change.key.in?("", "body", "Location", "Content-Type", "Set-Cookie", "grpc-status")
          text = "json:#{change.key}=#{plain(value)}"
          return text if Retest::Assertion.parse(text).is_a?(Retest::Assertion)
        end
      end
      "status:4xx"
    end

    # Not cut for display.
    private def self.whole?(value : String) : Bool
      value.size < Reference::MAX_VALUE && !value.starts_with?('…')
    end

    # A JSON scalar without its quotes, as a Retest literal is written.
    private def self.plain(raw : String) : String
      raw.starts_with?('"') ? String.from_json(raw) : raw
    rescue JSON::ParseException
      raw
    end

    # `checkout: confirm differs with "no pay"`.
    def self.title(scenario : String, variant : String, step : String, same : Bool = false) : String
      Steps.clip("#{scenario}: #{step} #{same ? "answers the same" : "differs"} with \"#{variant}\"")
    end

    def self.notes(pass : Pass, step : Step, changes : Array(Change)) : String
      String.build do |io|
        io << "Sent: " << pass.shots.map { |s| Markdown.escape(s.slot ? "#{s.step.label} (as #{s.slot})" : s.step.label) }.join(" → ")
        pass.skipped.each { |s| io << "\nLeft out: " << Markdown.escape(s.label) }
        io << "\n\n" << Markdown.exact(step.method) << ' ' << Markdown.exact(step.url)
        next io << " answered as in the normal run." if changes.empty?
        io << " answered differently from the normal run:\n"
        changes.first(10).each { |c| io << "\n- " << Markdown.escape(c.summary) }
      end
    end

    # What `file` made. `no_retest` says why the Issue has none; `problem`, that saving it broke off.
    record Filed, issue : Int64, title : String, expect : String, steps : Int32, no_retest : String? = nil, problem : String? = nil

    # File `found` as an Issue with its retest, or say why not.
    def self.file(store : Store, scenario : String, found : Case, *, expect : String? = nil, title : String? = nil,
                  severity : Store::Severity = Store::Severity::Info) : Filed | String
      assertion = Retest::Assertion.parse(expect || found.expect)
      return assertion if assertion.is_a?(String)
      cell, target = found.cell, found.step
      name = Env.mask_secrets(title || title(scenario, found.pass.label, target.label, cell.changed == 0))
      host = URI.parse(target.url).host rescue nil
      issue = store.insert_issue(name, severity, host, cell.flow_id, notes: Env.mask_secrets(notes(found.pass, target, cell.changes)))
      return "the Issue could not be saved (project busy or unwritable)" if issue == 0
      return Filed.new(issue, name, "", 0, no_retest: found.no_retest) if found.no_retest
      steps = retest(found.shots, assertion)
      Filed.new(issue, name, assertion.to_s, steps.size, problem: attach(store, issue, steps))
    end

    # The same from a cell's ids, for a surface that asks nothing in between.
    def self.file(store : Store, grid : Grid, variant : Int64, step : Int64, **options) : Filed | String
      found = at(grid, variant, step)
      found.is_a?(String) ? found : file(store, grid.plan.scenario.name, found, **options)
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
