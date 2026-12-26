require "../tab_controller"
require "../steps_view"
require "../jobs"
require "../../outbound"
require "../../settings"

module Gori::Tui
  # The Steps tab: scenarios (sub-tabs) of requests sent in order, their variants, and what each
  # answer changed. Scenarios live in the project, so the strip is rebuilt from the store and
  # `gori run steps` and an agent work on the same ones.
  #
  # A run is a background fiber. Its cells arrive through `@events` and are drained on the main
  # fiber, which alone touches the views and the Jobs registry.
  class StepsController < TabController
    private record RunEvent, gen : Int32, cell : Store::StepsCell? = nil,
      result : {Store::StepsRun, Array(Store::StepsCell)}? = nil, error : String? = nil, done : Bool = false

    private record Active, view : StepsView, gen : Int32, job : Int32, requests : Int32

    DRAIN_CAP = 256

    # Between the two normal runs (`Steps::Engine::GAP`). A spec has no clock to wait for.
    property gap : Time::Span = Steps::Engine::GAP

    def initialize(host : Host)
      super(host)
      @views = [] of StepsView
      @idx = 0
      @subtab_start = 0
      @events = Channel(RunEvent).new(64)
      @gen = 0
      @active = nil.as(Active?)
      @stop = false
    end

    def tab : Symbol
      :steps
    end

    def command_scope : Verb::Scope
      Verb::Scope::Steps
    end

    def command_section : Symbol
      view = current || return :common
      return :detail if view.detail_focused?
      :grid
    end

    def current : StepsView?
      @views[@idx]?
    end

    def view_at(idx : Int32) : StepsView?
      idx < 0 ? nil : @views[idx]?
    end

    def scenarios : Array(Store::StepsScenario)
      @views.map(&.scenario)
    end

    private def store : Store
      @host.session.store
    end

    private def slot_names : Array(String)
      @host.session.slots.slots.map(&.name)
    end

    # --- sub-tab strip ---

    def subtab_labels : Array(String)?
      max = Chrome::SUBTAB_LABEL_MAX
      @views.map_with_index do |v, i|
        name = v.scenario.name
        "#{i + 1}:#{name.size > max ? name[0, max - 1] + "…" : name}"
      end
    end

    def subtab_index : Int32
      @idx
    end

    # From the first scenario on: the chip is the only place its name is shown.
    def subtab_strip_shown? : Bool
      !@views.empty?
    end

    def move_subtab(dir : Int32) : Nil
      jump_subtab(@idx + dir) if 0 <= @idx + dir < @views.size
    end

    def jump_subtab(idx : Int32) : Nil
      return unless 0 <= idx < @views.size && idx != @idx
      @idx = idx
      load_current
    end

    # By scenario: the strip follows the project while the picker is open. Not through
    # `subtab_ref`, which would give this strip marks.
    def subtab_search_pick(rows : Array(SubtabPicker::Row)) : Proc(Int32, Int32?)
      views = rows.to_h { |r| {r.index, view_at(r.index)} }
      ->(idx : Int32) { views[idx]?.try { |view| @views.index(&.same?(view)) } }
    end

    def apply_rename(view : StepsView, name : String) : Nil
      name = name.strip
      return @host.status("a scenario needs a name") if name.empty?
      ok = store.rename_steps_scenario(view.scenario.id, name)
      reload
      @host.status(refusal(view.scenario.id, "NOT renamed")) unless ok
    end

    # Why a write to a scenario did not go in.
    private def refusal(scenario : Int64, what : String) : String
      store.get_steps_scenario(scenario) ? "#{what} (project busy)" : "that scenario was deleted"
    end

    def reveal_session(id : Int64, activate : Proc(Nil)) : Bool
      reload
      return false unless idx = @views.index(&.scenario.id.==(id))
      activate.call
      jump_subtab(idx)
      true
    end

    # --- lifecycle ---

    def on_enter : Nil
      reload
    end

    def on_external_change : Nil
      reload
    end

    # The strip as the store has it. A scenario keeps its view, and with it its cursor.
    def reload : Nil
      was = current
      held = @views.index_by(&.scenario.id)
      @views = store.steps_scenarios.map do |s|
        view = held[s.id]? || StepsView.new(s, @host.session.registry)
        view.scenario = s
        view
      end
      @idx = (was && @views.index(&.same?(was))) || @idx.clamp(0, {@views.size - 1, 0}.max)
      load_current
    rescue ex : DB::Error | SQLite3::Exception
      Log.warn(exception: ex) { "steps: reading the scenarios failed" }
      @host.status("could not read the scenarios, see gori.log")
    end

    private def load_current : Nil
      current.try(&.load(store, slot_names))
    end

    # --- rendering ---

    def body_shell? : Bool
      false
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      labels = subtab_strip_shown? ? subtab_labels : nil
      @subtab_start = BodyChrome.framed_body(screen, rect, false, focus == :subtabs, labels, @idx, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: nil, shell: body_shell?) do |content|
        if view = current
          view.render(screen, content, focus == :body)
        else
          render_empty(screen, content)
        end
      end
      render_state(screen, rect)
    end

    private def render_empty(screen : Screen, rect : Rect) : Nil
      guide = EmptyGuidance.new("No scenarios yet", "Test a flow of several requests by changing its order and state.",
        "Send marked Repeater sub-tabs or History requests here", Shortcut.guide(@host.session.registry, "repeater.steps"))
      guide.render(screen, rect.center(rect.w, {EmptyGuidance::HEIGHT, rect.h}.min), centered: true)
    end

    # What the results are, at the right end of the strip, dropped where the chips leave no room.
    private def render_state(screen : Screen, rect : Rect) : Nil
      view = current || return
      sidebar = SubtabSidebar.layout(tab, rect)
      strip = if sidebar
                Rect.new(sidebar.content.x, rect.y, sidebar.content.w, 1)
              else
                BodyChrome.strip_rect(rect, strip: true, shell: body_shell?) || return
              end
      text, color = view.state_label(@active.try { |a| a.requests if a.view.same?(view) })
      x = strip.right - 1 - Screen.draw_width(text)
      chips = sidebar ? 0 : (subtab_labels || [] of String).sum { |l| Screen.draw_width(l) + 3 }
      return if x < strip.x + chips + 6
      screen.text(x, strip.y, text, color, Theme.bg)
    end

    private def content(rect : Rect) : Rect
      BodyChrome.content_rect(rect, tab: tab, strip: subtab_strip_shown?, shell: body_shell?)
    end

    def body_badge : Symbol
      current.try(&.detail_focused?) ? :detail : :body
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu)
      view = current
      if view.nil?
        row.verb("steps.new", "New scenario")
      elsif view.detail_focused?
        row.arrows("Move")
        row.verb("steps.copy", "Copy")
        row.verb("steps.open", "Open flow", :secondary) if view.selected_cell.try(&.flow_id)
      elsif view.steps.empty?
        row.verb("steps.add-step", "Add step")
      else
        grid_hints(row, view)
      end
      row.menu_exit(view.try(&.detail_focused?) ? "Back" : "Strip")
      row
    end

    private def grid_hints(row : HintRow, view : StepsView) : Nil
      if running?
        row.verb("steps.stop", "Stop")
      else
        row.verb("steps.run", "Run")
      end
      row.verb("steps.add-variant", "Add variant")
      row.arrows("Select")
      row.enter("Detail", :secondary)
      cell = view.selected_cell
      row.verb("steps.issue", "Add issue", :secondary) if cell && cell.changed > 0 && !view.running?
      row.verb("steps.open", "Open flow", :secondary) if cell.try(&.flow_id)
      row.verb("steps.add-step", "Add step", :secondary)
    end

    # --- keys ---

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      return false if ev.ctrl? || ev.alt?
      view = current
      if view.nil?
        return false unless ev.key.escape? || nav_up?(ev)
        @host.request_focus(:menu)
        return true
      end
      view.detail_focused? ? detail_key(view, ev) : grid_key(view, ev)
    end

    private def grid_key(view : StepsView, ev : Termisu::Event::Key) : Bool
      case
      when ev.key.escape? then @host.request_focus(:subtabs)
      when nav_up?(ev)
        view.at_top? ? @host.request_focus(:subtabs) : view.move(-1)
      when nav_down?(ev)  then view.move(1)
      when nav_left?(ev)  then view.move(0, -1)
      when nav_right?(ev) then view.move(0, 1)
      when ev.key.enter?  then view.focus_pane(:detail)
      else                     return false
      end
      true
    end

    private def detail_key(view : StepsView, ev : Termisu::Event::Key) : Bool
      pane = view.detail
      case
      when ev.key.escape? then view.focus_pane(:grid)
      when nav_up?(ev)
        pane.at_top? && !ev.shift? ? view.focus_pane(:grid) : pane.move(-1, 0, selecting: ev.shift?)
      when nav_down?(ev) then pane.move(1, 0, selecting: ev.shift?)
      when ev.key.left?  then pane.move(0, -1, selecting: ev.shift?)
      when ev.key.right? then pane.move(0, 1, selecting: ev.shift?)
      else                    return pane.motion_key(ev)
      end
      true
    end

    def pane_advance(dir : Int32) : Bool
      view = current || return false
      return false if (dir > 0) == view.detail_focused?
      view.focus_pane(dir > 0 ? :detail : :grid)
    end

    def focus_first : Nil
      current.try(&.focus_pane(:grid))
    end

    def focus_last : Nil
      current.try(&.focus_pane(:detail))
    end

    def body_scroll(delta : Int32) : Bool
      view = current || return false
      view.detail_focused? ? view.detail.scroll_view(delta) : view.move(delta)
      true
    end

    def page_rows : Int32?
      current.try(&.page_rows)
    end

    # --- mouse ---

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      view = current || return true
      grid, detail = view.cards(content(rect))
      if detail && detail.contains?(mx, my)
        view.focus_pane(:detail)
        view.detail.click(view.detail_rect(detail), mx, my)
      elsif grid && grid.contains?(mx, my)
        view.focus_pane(:grid)
        view.cell_at(grid, mx, my).try { |row, column| view.put_cursor(row, column) }
      end
      true
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      view = current || return false
      grid, detail = view.cards(content(rect))
      return view.detail.select_word(view.detail_rect(detail), mx, my) if detail && detail.contains?(mx, my)
      return false unless grid && (at = view.cell_at(grid, mx, my))
      @host.focus_body
      view.put_cursor(at[0], at[1])
      view.focus_pane(:detail)
    end

    def supports_drag? : Bool
      current.try(&.detail_focused?) || false
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      view = current || return
      detail = view.cards(content(rect))[1] || return
      view.detail.click(view.detail_rect(detail), mx, my, selecting: true) if view.detail_focused?
    end

    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      view = current || return false
      detail = view.cards(content(rect))[1]
      detail && detail.contains?(mx, my) ? view.detail.scroll_view(step) : view.move(step)
      true
    end

    # --- READ-pane delegators ---

    def steps_detail_readable? : Bool
      current.try(&.detail_focused?) || false
    end

    def selection_active? : Bool
      steps_detail_readable? && (current.try(&.detail.selection?) || false)
    end

    def selection_text : String
      steps_detail_readable? ? current.try(&.detail.copy_text) || "" : ""
    end

    def select_line : Nil
      current.try(&.detail.select_line) if steps_detail_readable?
    end

    def clear_selection : Nil
      current.try(&.detail.clear_selection)
    end

    def steps_copy : Nil
      text, what = current.try(&.copy_text) || {"", nil}
      copy_text(text, what)
    end

    # --- scenarios ---

    # `scenario 3`: the first number no scenario has.
    def free_name : String
      taken = @views.map(&.scenario.name).to_set
      n = @views.size + 1
      while taken.includes?("scenario #{n}")
        n += 1
      end
      "scenario #{n}"
    end

    def steps_new : Nil
      create([] of Int64)
    end

    # A new scenario of these Repeater sessions, in front.
    def create(sessions : Array(Int64)) : Bool
      reload
      name = free_name
      id = store.create_steps_scenario(name, sessions)
      if id == 0
        @host.status("NOT created (project busy)")
        return false
      end
      open_scenario(id)
      sessions.empty? ? @host.status("new scenario: #{keys("{steps.add-step} adds a step")}") : said_added(sessions.size, name)
      true
    end

    def add_steps(scenario : Int64, sessions : Array(Int64), after : Int32? = nil) : Bool
      wrote = store.add_steps_items(scenario, sessions)
      unless wrote.ok?
        @host.status(wrote.gone? ? "that scenario was deleted, nothing added" : "NOT added (project busy)")
        return false
      end
      after.try { |at| place_last(scenario, at + 1) }
      open_scenario(scenario)
      # On the new step, so the next one added lands after it.
      current.try { |view| view.put_cursor(after || view.steps.size - 1, StepsView::STEP) }
      said_added(sessions.size, current.try(&.scenario.name) || "")
      true
    end

    private def place_last(scenario : Int64, position : Int32) : Nil
      last = store.steps_items(scenario).last? || return
      store.move_steps_item(last.id, position) if position < last.position
    end

    private def said_added(count : Int32, name : String) : Nil
      @host.status("#{Gori.plural(count, "step")} in “#{name}” · #{keys("{steps.add-variant} add variant · {steps.run} run")}")
    end

    private def open_scenario(id : Int64) : Nil
      @host.goto_tab(:steps)
      reload
      @views.index(&.scenario.id.==(id)).try { |i| jump_subtab(i) }
    end

    def request_close : Nil
      view = current || return
      return @host.status(keys("a run is going: {steps.stop} stops it")) if @active.try(&.view.same?(view))
      variants = {view.columns.size - 1, 0}.max
      held = [] of String
      held << Gori.plural(variants, "variant") if variants > 0
      held << Gori.plural(view.runs.size, "run") unless view.runs.empty?
      lost = held.empty? ? "" : "\nIts #{held.join(" and ")} are deleted. The Repeater sub-tabs and the captured flows stay."
      @host.confirm("DELETE SCENARIO", "Delete scenario “#{view.scenario.name}”?#{lost}", confirm_label: "delete", danger: true) do
        ok = store.delete_steps_scenario(view.scenario.id)
        reload
        @host.status(ok ? "scenario deleted: #{view.scenario.name}" : "scenario NOT deleted (project busy)")
        @host.resolve_subtab_focus
      end
    end

    def empty? : Bool
      @views.empty?
    end

    # --- steps and variants ---

    def steps_move(delta : Int32) : Nil
      view = current || return
      step = view.selected_step || return
      to = step.item.position + delta
      return if to < 1 || to > view.steps.size
      wrote = store.move_steps_item(step.id, to)
      reload
      @host.status(wrote.gone? ? "that step was removed" : "NOT moved (project busy)") unless wrote.ok?
    end

    # The variant under the cursor, or the step on its own columns.
    def steps_delete : Nil
      view = current || return
      if variant = view.selected_variant
        @host.confirm("DELETE VARIANT", "Delete variant “#{variant.label}”?", confirm_label: "delete", danger: true) do
          ok = store.delete_steps_variant(variant.id)
          reload
          @host.status(ok ? "variant deleted: #{variant.label}" : "variant NOT deleted (project busy)")
        end
      elsif step = view.selected_step
        used = view.changing(step)
        broken = used.empty? ? "" : " It leaves #{used.map { |name| "“#{name}”" }.join(", ")} unable to run."
        @host.confirm("REMOVE STEP", "Remove “#{step.label}” from the scenario?\nIts Repeater sub-tab stays.#{broken}",
          confirm_label: "remove", danger: true) do
          wrote = store.remove_steps_item(step.id)
          reload
          # Gone already is what was asked for.
          @host.status(wrote.ok? || wrote.gone? ? "step removed: #{step.label}" : "step NOT removed (project busy)")
        end
      end
    end

    # Add these variants to `scenario`, with the cursor on the first.
    def add_variants(scenario : Int64, edits : Array(Array(Steps::Edit))) : Nil
      return @host.status("every step already has a variant without it") if edits.empty?
      ids = store.add_steps_variants(scenario, edits.map { |e| {"", e} })
      return @host.status(refusal(scenario, "NOT added")) if ids.empty?
      open_scenario(scenario)
      view = current || return
      view.select_variant(ids.first)
      label = view.selected_variant.try(&.label) || "variant"
      what = ids.size == 1 ? "added “#{label}”" : "added #{ids.size} variants"
      @host.status("#{what} · #{keys("{steps.run} run all · {steps.run-variant} run this one")}")
    end

    # --- running ---

    def running? : Bool
      !@active.nil?
    end

    # Run the scenario, or only the variants in `only`.
    def steps_run(only : Array(Int64)? = nil) : Nil
      view = current || return
      return @host.status(keys("a run is already going: {steps.stop} stops it")) if running?
      plan = Steps::Plan.build(store, view.scenario, slot_names, only)
      if why = plan.problem || (plan.passes.first?.try(&.problem) if only)
        return @host.status("not run: #{why}")
      end
      ask(view, plan)
    end

    def steps_run_variant : Nil
      view = current || return
      view.selected_variant.try { |v| steps_run([v.id]) }
    end

    # Ask when the run sends something not accepted before: a card on every press is one nobody
    # reads.
    private def ask(view : StepsView, plan : Steps::Plan) : Nil
      left_out = plan.passes.compact_map { |p| p.problem.try { |why| "#{p.label}: #{why}" } }
      refused = refused_base(view.scenario.id) unless view.keep_going? || plan.runnable.empty?
      return start(view, plan) if refused.nil? && plan.sends.all? { |sends| view.accepted.includes?(sends) }
      body = "#{plan.confirm_note}#{"\nLeft out: #{left_out.join("; ")}." unless left_out.empty?}\nThey go out one at a time."
      if refused
        body = "The normal run answered #{refused.status} at #{refused.step} last time, so no variant was sent.\n\n#{body}"
      end
      @host.confirm_or_alt("RUN SCENARIO", body, confirm_label: "run", alt_label: refused ? "run variants anyway" : nil,
        danger: plan.state_changing > 0) do |anyway|
        view.keep_going = true if anyway
        view.accepted.concat(plan.sends)
        start(view, plan)
      end
    end

    # The step the newest run was refused at, when that ended it before its variants. Read from
    # the project: an older run may be the one on screen.
    private def refused_base(scenario : Int64) : Store::StepsCell?
      run = store.steps_runs(scenario, 1).first? || return
      cells = run.note ? store.steps_cells(run.id) : return
      return if cells.any? { |c| c.variant_id > Steps::Engine::BASE }
      cells.find { |c| (c.status || 0) >= 400 }
    end

    private def start(view : StepsView, plan : Steps::Plan) : Nil
      return if running?
      if store.get_steps_scenario(view.scenario.id).nil?
        reload
        return @host.status("that scenario was deleted, nothing sent")
      end
      session = @host.session
      # The operator's own flow, authored here: the up-front allowlist is waived as for a Repeater
      # send, and sandbox still refuses each request.
      outbound = Gori::Outbound.interactive(session.scope)
      backend = Steps::LiveBackend.new(store, outbound, plan, surface: Gori::FlowSource::Surface::Tui,
        overrides: session.host_overrides, verify: Settings.verify_upstream?)
      @stop = false
      gen = (@gen += 1)
      job = @host.jobs.start(:steps, view.scenario.name, Jobs::Goto.new(:steps, view.scenario.id))
      @active = Active.new(view, gen, job, plan.requests)
      view.begin_run(plan)
      left_out = plan.passes.size - plan.runnable.size
      @host.status("steps: sending #{Gori.plural(plan.requests, "request")}…" \
                   "#{" · #{Gori.plural(left_out, "variant")} cannot be sent" if left_out > 0}")
      launch(plan, backend, gen, view.keep_going?)
    end

    private def launch(plan : Steps::Plan, backend : Steps::LiveBackend, gen : Int32, keep_going : Bool) : Nil
      store = self.store
      events = @events
      gap = @gap
      stop = -> { @stop || gen != @gen }
      spawn(name: "steps-run") do
        result = Steps.execute(store, plan, backend, surface: Gori::FlowSource::Surface::Tui, keep_going: keep_going, stop: stop, gap: gap,
          on_cell: ->(c : Store::StepsCell) { StepsController.tell(events, RunEvent.new(gen, cell: c)) })
        StepsController.tell(events, RunEvent.new(gen, result: result))
      rescue ex
        StepsController.tell(events, RunEvent.new(gen, error: ex.message || "the run failed"))
      ensure
        # Always last: this, not a count, ends the run.
        StepsController.tell(events, RunEvent.new(gen, done: true))
      end
    end

    # Nobody reads a closed channel (`stop_all`), and the run still has to end and let go of its
    # connections.
    protected def self.tell(events : Channel(RunEvent), event : RunEvent) : Nil
      events.send(event)
    rescue Channel::ClosedError
    end

    def steps_stop : Nil
      return @host.status("nothing is running") unless running?
      @stop = true
      @host.status("steps: stopping after the request in flight…")
    end

    # Leaving the project: the fiber owns its sockets, so it is told to stop and its job is closed.
    def stop_all : Nil
      active = @active || return
      @stop = true
      @host.jobs.finish(active.job, :stopped, "project closed")
      @active = nil
      @events.close
      @events = Channel(RunEvent).new(64)
    end

    def drain_events : Bool
      drained = false
      DRAIN_CAP.times do
        break unless ev = poll(@events)
        drained = true
        active = @active
        next unless active && ev.gen == active.gen
        apply(active, ev)
      end
      drained
    end

    private def apply(active : Active, ev : RunEvent) : Nil
      if cell = ev.cell
        active.view.add_cell(cell)
        @host.jobs.progress(active.job, active.view.sent, active.requests)
      elsif result = ev.result
        # "Run variants anyway" was about a normal run that is refused, and holds while it is.
        base = result[1].select { |c| c.variant_id == Steps::Engine::BASE }
        active.view.keep_going = false if base.all? { |c| (c.status || 400) < 400 }
        finish(active, summary(*result), stopped: @stop)
      elsif error = ev.error
        finish(active, "steps: #{error}", failed: true)
      elsif ev.done
        finish(active, "steps: the run did not finish", failed: true)
      end
    end

    private def finish(active : Active, said : String, *, stopped : Bool = false, failed : Bool = false) : Nil
      @active = nil
      active.view.end_run
      @host.jobs.finish(active.job, failed ? :error : stopped ? :stopped : :done, said)
      reload
      @host.status(said)
    end

    # What the run found, as a lead: which variants answered differently, never that one is a flaw.
    private def summary(run : Store::StepsRun, cells : Array(Store::StepsCell)) : String
      said =
        if note = run.note
          "steps: #{note}"
        else
          variants = cells.reject { |c| c.variant_id <= Steps::Engine::BASE }.group_by(&.variant_id)
          differ = variants.count { |_, own| own.any? { |c| c.changed > 0 } }
          what = variants.empty? ? "the normal run answered" : "#{differ} of #{Gori.plural(variants.size, "variant")} answered differently"
          "steps: #{what} · #{Gori.plural(run.requests, "request")}"
        end
      run.id == 0 ? "#{said} · the results could NOT be saved (project busy)" : said
    end
  end
end
