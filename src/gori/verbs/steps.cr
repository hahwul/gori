require "../verb"

module Gori
  module Verbs
    # The Steps tab: scenarios on the strip, their steps and variants in the grid.
    def self.register_steps(r : Verb::Registry) : Nil
      register_send_to_steps(r)
      register_steps_strip(r)
      register_steps_grid(r)
      register_steps_results(r)
    end

    private def self.register_send_to_steps(r : Verb::Registry) : Nil
      words = ["sequence repeater", "macro", "business logic", "workflow"]
      r.register Verb::Definition.new(
        "history.steps", "Send to Steps", "Test this flow of requests by changing its order and state",
        Verb::Scope::Body, intent: :to_steps, group: :send, keywords: words,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_id.nil? }) { |ctx| ctx.steps_selected; nil }
      r.register Verb::Definition.new(
        "detail.steps", "Send to Steps", "Add this request to a flow whose order and state are tested",
        Verb::Scope::HistoryDetail, intent: :to_steps, group: :send, keywords: words) { |ctx| ctx.close_detail; ctx.steps_selected; nil }
      r.register Verb::Definition.new(
        "repeater.steps", "Send to Steps", "Test the marked sub-tabs, or this one, as a flow sent in order",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :to_steps, keywords: words) { |ctx| ctx.steps_from_repeater; nil }
    end

    private def self.register_steps_strip(r : Verb::Registry) : Nil
      in_steps = ->(ctx : Verb::ExecContext) { ctx.current_tab == :steps }
      scenario = ->(ctx : Verb::ExecContext) { ctx.steps_scenario? }
      r.register Verb::Definition.new(
        "steps.new", "New scenario", "Start an empty scenario; its steps are Repeater sub-tabs",
        Verb::Scope::Steps, [Verb::Chord.new("n", ctrl: true)],
        available: in_steps, intent: :new, section: :subtab) { |ctx| ctx.steps_new; nil }
      r.register Verb::Definition.new(
        "steps.rename-subtab", "Rename scenario", "Rename the scenario in front",
        Verb::Scope::Steps, available: scenario, intent: :rename, section: :subtab) { |ctx| ctx.steps_rename_subtab; nil }
      r.register Verb::Definition.new(
        "steps.close-subtab", "Delete scenario", "Delete the scenario in front with its variants and runs (asks first)",
        Verb::Scope::Steps, [Verb::Chord.new("w", ctrl: true)],
        available: scenario, intent: :close, section: :subtab) { |ctx| ctx.steps_close_subtab; nil }
      r.register Verb::Definition.new(
        "steps.find-subtab", "Search scenarios", "Filter the scenarios and jump to one",
        Verb::Scope::Steps, available: scenario, intent: :find_subtab, section: :tab) { |ctx| ctx.subtab_search_open; nil }
    end

    private def self.register_steps_grid(r : Verb::Registry) : Nil
      scenario = ->(ctx : Verb::ExecContext) { ctx.steps_scenario? }
      step = ->(ctx : Verb::ExecContext) { ctx.steps_step? }
      variant = ->(ctx : Verb::ExecContext) { ctx.steps_variant? }

      r.register Verb::Definition.new(
        "steps.run", "Run scenario", "Send the normal flow twice, then every variant, and compare the answers",
        Verb::Scope::Steps, [Verb::Chord.new("r", ctrl: true)], group: :start, intent: :run, available: step) { |ctx| ctx.steps_run_all; nil }
      r.register Verb::Definition.new(
        "steps.stop", "Stop run", "Stop after the request in flight",
        Verb::Scope::Steps, [Verb::Chord.new("x", ctrl: true)], group: :start, intent: :stop,
        available: ->(ctx : Verb::ExecContext) { ctx.steps_running? }) { |ctx| ctx.steps_stop; nil }
      r.register Verb::Definition.new(
        "steps.run-variant", "Run this variant", "Send the normal flow twice, then only the variant under the cursor",
        Verb::Scope::Steps, [Verb::Chord.new("r", shift: true)], group: :start, mnemonic: 'R', section: :grid, chord_sections: [:grid],
        available: variant) { |ctx| ctx.steps_run_variant; nil }

      r.register Verb::Definition.new(
        "steps.add-variant", "Add variant…", "Skip, repeat or move the step under the cursor, or send it as another session slot",
        Verb::Scope::Steps, [Verb::Chord.new("m")], group: :triage, mnemonic: 'm', section: :grid, chord_sections: [:grid],
        available: step) { |ctx| ctx.steps_add_variant; nil }
      r.register Verb::Definition.new(
        "steps.add-step", "Add step…", "Pick a Repeater sub-tab and add it after the step under the cursor",
        Verb::Scope::Steps, [Verb::Chord.new("a", shift: true)], group: :triage, mnemonic: 'A', section: :grid, chord_sections: [:grid],
        available: scenario) { |ctx| ctx.steps_add_step; nil }
      r.register Verb::Definition.new(
        "steps.request", "Go to request", "Open the step's Repeater sub-tab, where its request is edited",
        Verb::Scope::Steps, [Verb::Chord.new("g")], group: :view, mnemonic: 'g', section: :grid, chord_sections: [:grid],
        available: step) { |ctx| ctx.steps_request; nil }
      r.register Verb::Definition.new(
        "steps.move-up", "Move step up", "Send the step under the cursor earlier in the normal flow",
        Verb::Scope::Steps, [Verb::Chord.new("k", shift: true)], intent: :move_up, section: :grid, menu: :palette, chord_sections: [:grid],
        available: step) { |ctx| ctx.steps_move(-1); nil }
      r.register Verb::Definition.new(
        "steps.move-down", "Move step down", "Send the step under the cursor later in the normal flow",
        Verb::Scope::Steps, [Verb::Chord.new("j", shift: true)], intent: :move_down, section: :grid, menu: :palette, chord_sections: [:grid],
        available: step) { |ctx| ctx.steps_move(1); nil }
      r.register Verb::Definition.new(
        "steps.delete", "Delete", "Delete the variant under the cursor, or on the step's own column remove the step",
        Verb::Scope::Steps, [Verb::Chord.new("d")], group: :danger, intent: :delete, section: :grid, chord_sections: [:grid],
        available: step) { |ctx| ctx.steps_delete; nil }
    end

    private def self.register_steps_results(r : Verb::Registry) : Nil
      flow = ->(ctx : Verb::ExecContext) { ctx.steps_flow? }
      r.register Verb::Definition.new(
        "steps.open", "Open flow", "Open the request this cell sent, in History",
        Verb::Scope::Steps, [Verb::Chord.new("o")], group: :view, intent: :open, available: flow) { |ctx| ctx.steps_open; nil }
      r.register Verb::Definition.new(
        "steps.runs", "Past runs…", "Show one run alone, or the newest result of each variant",
        Verb::Scope::Steps, [Verb::Chord.new("p")], group: :view, mnemonic: 'p',
        available: ->(ctx : Verb::ExecContext) { ctx.steps_has_runs? }) { |ctx| ctx.steps_runs; nil }
      r.register Verb::Definition.new(
        "steps.issue", "Add issue", "File this variant's answer as an Issue, with a retest that sends the variant again",
        Verb::Scope::Steps, [Verb::Chord.new("f", shift: true)], group: :triage, intent: :file_issue,
        available: ->(ctx : Verb::ExecContext) { ctx.steps_answered? }) { |ctx| ctx.steps_issue; nil }
      r.register Verb::Definition.new(
        "steps.copy", "Copy", "Copy the changes of this cell, or in the detail the selected text or all of it",
        Verb::Scope::Steps, [Verb::Chord.new("y")], group: :copy, intent: :copy,
        available: ->(ctx : Verb::ExecContext) { ctx.steps_step? }) { |ctx| ctx.read_copy; nil }
    end
  end
end
