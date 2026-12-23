require "../choice_picker"
require "../name_prompt_overlay"
require "../subtab_picker"

# The Steps tab: ExecContext verb implementations, reopens Gori::Tui::Runner (see tui/runner.cr).
# The controller owns the scenarios and the run; the pickers and prompts that ask for a variant
# or a step are put up here.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  forward steps_new : Nil,
    steps_run_variant : Nil,
    steps_stop : Nil,
    steps_delete : Nil,
    steps_copy : Nil,
    steps_detail_readable? : Bool,
    to: steps_controller

  def steps_run_all : Nil
    steps_controller.steps_run
  end

  def steps_move(delta : Int32) : Nil
    steps_controller.steps_move(delta)
  end

  def steps_rename_subtab : Nil
    open_rename(current_subtab_index)
  end

  def steps_close_subtab : Nil
    steps_controller.request_close
  end

  def steps_scenario? : Bool
    !steps_controller.current.nil?
  end

  def steps_running? : Bool
    steps_controller.running?
  end

  def steps_step? : Bool
    !steps_controller.current.try(&.selected_step).nil?
  end

  def steps_variant? : Bool
    !steps_controller.current.try(&.selected_variant).nil?
  end

  def steps_flow? : Bool
    !steps_controller.current.try(&.selected_cell).try(&.flow_id).nil?
  end

  def steps_answered? : Bool
    steps_variant? && (steps_controller.current.try(&.selected_cell).try(&.outcome.sent?) || false)
  end

  def steps_has_runs? : Bool
    !(steps_controller.current.try(&.runs) || [] of Store::StepsRun).empty?
  end

  # --- making a scenario ------------------------------------------------------

  # CROSS-TAB: History's selection, each as a new Repeater sub-tab the step then sends. Oldest
  # first: that is the order the flow was browsed in.
  def steps_selected : Nil
    ids = history_target_flow_ids
    return (@toast = "select a flow first") if ids.empty?
    return unless ids = batch_within_cap(ids, "Steps")
    return if history_hidden_marks_gate?("SEND TO STEPS", "Open in Steps") { steps_selected }
    flows = ids.sort
    pick_scenario(flows.size, from_detail: detail_shown?) do
      made = Gori::Steps.sessions_from(@session.store, flows)
      if made.is_a?(String)
        @toast = "steps: #{made}"
        nil
      else
        repeater_controller.reconcile
        made
      end
    end
  end

  # CROSS-TAB: the marked Repeater sub-tabs in strip order, or the one in front.
  def steps_from_repeater : Nil
    repeater_controller.save_current_repeater
    ids = repeater_controller.target_subtab_indices.map { |i| repeater_controller.db_id_at(i) }
    sessions = ids.compact
    if sessions.size < ids.size
      n = ids.size - sessions.size
      @toast = "#{Gori.plural(n, "sub-tab")} not saved with the project (split, gRPC or WebSocket), so not a step"
      return
    end
    return (@toast = "no Repeater sub-tab to send") if sessions.empty?
    pick_scenario(sessions.size) { sessions }
  end

  SCENARIO_KEYS = "123456789"

  # Where the steps go: a new scenario, or the end of one that is there. `sessions` is asked for
  # once the answer is in, because making them writes to the project. `from_detail`: a flow
  # detail is up under the card, and is left once the steps are in (esc keeps it).
  private def pick_scenario(count : Int32, from_detail : Bool = false, &sessions : -> Array(Int64)?) : Nil
    scenarios = @session.store.steps_scenarios
    if scenarios.empty?
      sessions.call.try { |ids| place_steps(nil, ids, from_detail) }
      return
    end
    choices = [ChoicePicker::Choice.new("NEW SCENARIO", 'n', Theme.accent, 0)]
    scenarios.each_with_index do |s, i|
      choices << ChoicePicker::Choice.new("add to “#{s.name}”", SCENARIO_KEYS[i]?, Theme.text, i + 1)
    end
    picker = ChoicePicker.new("SEND #{Gori.plural(count, "request").upcase} TO", choices, -1, :steps_scenario)
    open_choice_picker(picker) do |p|
      into = p.selected_value == 0 ? nil : scenarios[p.selected_value - 1]
      if into && @session.store.get_steps_scenario(into.id).nil?
        @toast = "“#{into.name}” was deleted, nothing added"
        next
      end
      sessions.call.try { |ids| place_steps(into, ids, from_detail) }
    end
  end

  private def place_steps(into : Store::StepsScenario?, ids : Array(Int64), from_detail : Bool) : Nil
    placed = into ? steps_controller.add_steps(into.id, ids) : steps_controller.create(ids)
    history_controller.view.close_detail if placed && from_detail
  end

  # --- steps ------------------------------------------------------------------

  def steps_add_step : Nil
    view = steps_controller.current || return
    ctrl = repeater_controller
    rows = ctrl.subtab_search_rows.select { |r| ctrl.db_id_at(r.index) }
    return (@toast = "no Repeater sub-tab to add: send a request to the Repeater first") if rows.empty?
    ids = session_picker_ids(rows, ctrl)
    picker = SubtabPicker.new("ADD A STEP", rows, action: "add")
    scenario = view.scenario.id
    after = view.selected_step.try(&.item.position)
    picker.on_commit = -> {
      picked_session_id(picker, ids, ctrl).try { |id| steps_controller.add_steps(scenario, [id], after) }
      true
    }
    open_overlay(picker)
  end

  def steps_request : Nil
    step = steps_controller.current.try(&.selected_step) || return
    return if repeater_controller.reveal_session(step.item.repeater_id, -> { switch_tab(:repeater) })
    @toast = step.problem || "that Repeater sub-tab is not open"
  end

  # --- variants ---------------------------------------------------------------

  # What to change about the step under the cursor.
  def steps_add_variant : Nil
    view = steps_controller.current || return
    step = view.selected_step || return (@toast = "add a step first")
    choices = [
      ChoicePicker::Choice.new("SKIP it — the flow goes on without this step", 's', Theme.accent, 0),
      ChoicePicker::Choice.new("REPEAT it… — send it several times in a row", 'r', Theme.text, 1),
      ChoicePicker::Choice.new("MOVE it… — send it earlier or later", 'm', Theme.text, 2),
      ChoicePicker::Choice.new("SEND AS… — this step as another session slot", 'a', Theme.text, 3),
      ChoicePicker::Choice.new("SKIP EACH STEP — one variant per step", 'e', Theme.orange, 4),
    ]
    picker = ChoicePicker.new("CHANGE “#{step.label}”", choices, -1, :steps_variant)
    chosen = nil.as(Int32?)
    picker.on_commit = -> { chosen = picker.selected_value; true }
    # From `on_close`: three of the five ask one more question on a card of their own.
    picker.on_close = -> { chosen.try { |value| add_variant(view, step, value) }; nil }
    open_overlay(picker)
  end

  # Every card names the scenario it was opened for: the strip follows the project under it.
  private def add_variant(view : StepsView, step : Gori::Steps::Step, value : Int32) : Nil
    scenario = view.scenario.id
    case value
    when 0
      return (@toast = "a scenario of one step has nothing left without it") if view.steps.size < 2
      steps_controller.add_variants(scenario, [[Gori::Steps::Edit.skip(step.id)]])
    when 1 then prompt_repeat(scenario, step)
    when 2 then pick_position(view, step)
    when 3 then pick_step_slot(scenario, step)
    else
      existing = @session.store.steps_variants(scenario)
      steps_controller.add_variants(scenario, Gori::Steps.skip_each(view.steps, existing).map(&.[1]))
    end
  end

  private def prompt_repeat(scenario : Int64, step : Gori::Steps::Step) : Nil
    max = Gori::Steps::Edit::MAX_REPEAT
    prompt = NamePromptOverlay.new("REPEAT “#{step.label}”", "How many times it is sent in a row, 2 to #{max}", "2",
      action: "add", noun: "number")
    prompt.on_commit = -> {
      n = prompt.name.to_i? || 0
      if 2 <= n <= max
        steps_controller.add_variants(scenario, [[Gori::Steps::Edit.repeat(step.id, n)]])
        true
      else
        prompt.error = "enter a number from 2 to #{max}"
        false
      end
    }
    open_overlay(prompt)
  end

  private def pick_position(view : StepsView, step : Gori::Steps::Step) : Nil
    return (@toast = "the scenario has one step, so there is nowhere to move it") if view.steps.size < 2
    scenario = view.scenario.id
    rest = view.steps.reject { |s| s.id == step.id }
    choices = [] of ChoicePicker::Choice
    (1..view.steps.size).each do |to|
      next if to == step.item.position
      where = to == 1 ? "first, before “#{rest.first.label}”" : "after “#{rest[to - 2].label}”"
      choices << ChoicePicker::Choice.new(where, SCENARIO_KEYS[to - 1]?, Theme.text, to)
    end
    picker = ChoicePicker.new("MOVE “#{step.label}”", choices, -1, :steps_variant)
    open_choice_picker(picker) { |p| steps_controller.add_variants(scenario, [[Gori::Steps::Edit.move(step.id, p.selected_value)]]) }
  end

  private def pick_step_slot(scenario : Int64, step : Gori::Steps::Step) : Nil
    slots = @session.slots.slots.map(&.name)
    return (@toast = "no session slot in this project: #{Hotkeys.route(@session.registry, "session.slot")} adds one") if slots.empty?
    choices = slots.map_with_index { |name, i| ChoicePicker::Choice.new(name, SCENARIO_KEYS[i]?, Theme.text, i) }
    picker = ChoicePicker.new("SEND “#{step.label}” AS", choices, -1, :steps_variant)
    open_choice_picker(picker) { |p| steps_controller.add_variants(scenario, [[Gori::Steps::Edit.send_as(step.id, slots[p.selected_value])]]) }
  end

  # --- results ----------------------------------------------------------------

  def steps_open : Nil
    id = steps_controller.current.try(&.selected_cell).try(&.flow_id) || return
    open_flow_detail(id, "that request is no longer in History")
  end

  def steps_runs : Nil
    view = steps_controller.current || return
    runs = view.runs
    choices = [ChoicePicker::Choice.new("NEWEST result of each variant", 'n', Theme.accent, 0)]
    runs.each_with_index do |r, i|
      at = Time.unix_ms(r.started_at // 1000).to_local.to_s("%m-%d %H:%M:%S")
      line = "#{at} · #{Gori.plural(r.requests, "request")}#{r.note.try { |n| " · #{n}" }}"
      choices << ChoicePicker::Choice.new(line, SCENARIO_KEYS[i]?, Theme.text, i + 1)
    end
    current = view.shown_run.try { |shown| runs.index { |r| r.id == shown.id }.try(&.+(1)) } || 0
    picker = ChoicePicker.new("SHOW RUN", choices, current, :steps_run)
    open_choice_picker(picker) do |p|
      view.show_run(p.selected_value == 0 ? nil : runs[p.selected_value - 1])
      steps_controller.reload
    end
  end

  # File the answer under the cursor. What a fixed target answers is the operator's to say, so
  # the card opens on a guess they can correct.
  def steps_issue : Nil
    view = steps_controller.current || return
    grid, step, variant = view.grid, view.selected_step, view.selected_variant
    return (@toast = "nothing to file: pick a variant's answer") unless grid && step && variant
    # The cells on screen are the running ones, and the grid is still the run before.
    return (@toast = "the run is going: file once it has ended") if view.running?
    found = Gori::Steps::Finding.at(grid, variant.id, step.id)
    return (@toast = found) if found.is_a?(String)
    found.no_retest.try { |why| return confirm_issue(view.scenario.name, found, why) }
    prompt_issue(view.scenario.name, found)
  end

  # Without a retest there is no answer to ask for.
  private def confirm_issue(scenario : String, found : Gori::Steps::Finding::Case, why : String) : Nil
    confirm("FILE AS ISSUE", "File what “#{found.step.label}” answered with “#{found.pass.label}”?\nIt gets no retest: #{why}.",
      confirm_label: "file", danger: false) do
      filed = Gori::Steps::Finding.file(@session.store, scenario, found)
      @toast = filed.is_a?(String) ? filed : "issue ##{filed.issue} filed without a retest#{open_filed_issue(filed.issue)}"
    end
  end

  private def prompt_issue(scenario : String, found : Gori::Steps::Finding::Case) : Nil
    prompt = NamePromptOverlay.new("FILE AS ISSUE", "What “#{found.step.label}” answers once fixed: status:4xx, json:key=value",
      found.expect, action: "file", noun: "fixed answer")
    prompt.on_commit = -> {
      filed = Gori::Steps::Finding.file(@session.store, scenario, found, expect: prompt.value)
      if filed.is_a?(String)
        prompt.error = filed.lines.first.strip
        false
      else
        said = filed.problem.try { |why| ", but #{why}" } || " with #{Gori.plural(filed.steps, "retest step")}"
        @toast = "issue ##{filed.issue} filed#{said}#{open_filed_issue(filed.issue)}"
        true
      end
    }
    open_overlay(prompt)
  end
end
