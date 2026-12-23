require "./screen"
require "./theme"
require "./frame"
require "./fmt"
require "./viewport"
require "./highlight"
require "./read_pane"
require "./empty_guidance"
require "./shortcut"
require "./subtab_marks"
require "../steps"

module Gori::Tui
  # One scenario of the Steps tab: its steps as rows, the normal run and the variants as
  # columns, and below them what the cell under the cursor says.
  class StepsView
    include SubtabRef

    alias Cells = Hash(Int64, Array(Store::StepsCell))

    # The body height from which the grid and the detail are drawn together.
    SPLIT_MIN_H  = 14
    DETAIL_MIN_H =  7
    LABEL_W      =  9
    # Cursor columns: the step itself, the normal run, then one per variant.
    STEP = 0
    BASE = 1

    getter scenario : Store::StepsScenario
    getter grid : Steps::Grid?
    getter pane : Symbol = :grid
    getter row = 0
    getter column = 0
    # A past run picked to be read alone; nil shows the newest result of each variant.
    getter shown_run : Store::StepsRun?
    # The operator chose to run the variants although the normal run is refused.
    property? keep_going : Bool = false
    # What the last accepted run card said: the same run is not asked about twice.
    property confirmed : String? = nil

    def initialize(@scenario : Store::StepsScenario, @registry : Verb::Registry? = nil)
      @scroll = 0
      @first = 1 # the first variant drawn, as an index into the grid's columns
      @live = nil.as(Hash(Int64, Cells)?)
      @sent = 0
      @detail = ReadPane.new(wrap: true)
      @detail_of = nil.as({Int64, Int64?}?)
      @lines = [] of {Symbol, String}
      @spans = [] of Span
    end

    # For the shell's rename prompt.
    def name : String?
      scenario.name
    end

    def scenario=(@scenario : Store::StepsScenario)
    end

    # --- data ---------------------------------------------------------------

    def load(store : Store, slots : Array(String)) : Nil
      at = {selected_step.try(&.id), selected_column.try(&.id)}
      @shown_run = @shown_run.try { |r| store.get_steps_run(r.id) }
      grid = @grid = Steps::Grid.load(store, scenario, slots, @shown_run)
      grid.plan.steps.index { |s| s.id == at[0] }.try { |i| @row = i }
      grid.columns.index { |c| c.id == at[1] }.try { |i| @column = i + 1 }
      clamp
      sync_detail
    end

    def show_run(run : Store::StepsRun?) : Nil
      @shown_run = run
    end

    def steps : Array(Steps::Step)
      @grid.try(&.plan.steps) || [] of Steps::Step
    end

    def columns : Array(Steps::Grid::Column)
      @grid.try(&.columns) || [] of Steps::Grid::Column
    end

    def runs : Array(Store::StepsRun)
      @grid.try(&.runs) || [] of Store::StepsRun
    end

    def cells(column : Steps::Grid::Column, step : Int64) : Array(Store::StepsCell)
      if live = @live.try(&.[column.id]?)
        return live[step]? || [] of Store::StepsCell
      end
      column.cells(step)
    end

    # --- a run in progress --------------------------------------------------

    def begin_run(plan : Steps::Plan) : Nil
      @shown_run = nil
      @sent = 0
      live = {Steps::Engine::BASE => Cells.new}
      plan.runnable.each { |p| live[p.id] = Cells.new }
      @live = live
      sync_detail
    end

    def add_cell(cell : Store::StepsCell) : Nil
      @sent += 1 if cell.outcome.sent? || cell.outcome.error?
      @live.try(&.[cell.variant_id]?).try { |by_step| (by_step[cell.step_id] ||= [] of Store::StepsCell) << cell }
      sync_detail
    end

    def end_run : Nil
      @live = nil
    end

    def running? : Bool
      !@live.nil?
    end

    getter sent : Int32

    # The step the normal run was refused at, when that ended the run before its variants.
    def refused_base : Store::StepsCell?
      grid = @grid || return nil
      run = grid.columns.first?.try(&.run) || return nil
      return nil if run.note.nil? || grid.columns.any? { |c| !c.base? && c.run.try(&.id) == run.id }
      grid.columns.first.cells.each_value do |cells|
        cells.each { |c| return c if (c.status || 0) >= 400 }
      end
      nil
    end

    # --- cursor -------------------------------------------------------------

    def move(rows : Int32, cols : Int32 = 0) : Nil
      @row += rows
      @column += cols
      clamp
      sync_detail
    end

    def put_cursor(row : Int32, column : Int32) : Nil
      @row, @column = row, column
      clamp
      sync_detail
    end

    # The variant `id` in front, once it was made.
    def select_variant(id : Int64) : Nil
      columns.index { |c| c.id == id }.try { |i| put_cursor(@row, i + 1) }
    end

    private def clamp : Nil
      @row = @row.clamp(0, {steps.size - 1, 0}.max)
      @column = @column.clamp(STEP, columns.size)
    end

    def at_top? : Bool
      @row <= 0
    end

    def selected_step : Steps::Step?
      steps[@row]?
    end

    # nil on the step's own column.
    def selected_column : Steps::Grid::Column?
      @column == STEP ? nil : columns[@column - 1]?
    end

    def selected_variant : Steps::Grid::Column?
      selected_column.try { |c| c unless c.base? }
    end

    # The variants that do something to `step`, by name.
    def changing(step : Steps::Step) : Array(String)
      passes = @grid.try(&.plan.passes) || return [] of String
      passes.select(&.edits.any?(&.step.==(step.id))).map(&.label)
    end

    def selected_cell : Store::StepsCell?
      step = selected_step || return nil
      selected_column.try { |c| cells(c, step.id).last? }
    end

    # --- detail -------------------------------------------------------------

    getter detail : ReadPane

    def focus_pane(pane : Symbol) : Bool
      return false if pane == :detail && steps.empty?
      @pane = pane
      true
    end

    def detail_focused? : Bool
      @pane == :detail && !steps.empty?
    end

    private def sync_detail : Nil
      step = selected_step
      @pane = :grid if step.nil?
      at = step.try { |s| {s.id, selected_column.try(&.id)} }
      @lines = step ? detail_lines(step) : [] of {Symbol, String}
      @detail.source(@lines.map(&.[1]))
      @detail.reset unless at == @detail_of
      @detail_of = at
    end

    private def detail_lines(step : Steps::Step) : Array({Symbol, String})
      lines = [] of {Symbol, String}
      column = selected_column
      return step_lines(lines, step) if column.nil?
      cells = cells(column, step.id)
      Steps.detail_rows(cells).each do |sign, text|
        kind = sign == '-' ? :was : sign == '+' ? :now : :text
        lines << {kind, kind == :text ? text : "#{sign} #{text}"}
      end
      cell = cells.last?
      if lines.empty? && (said = quiet_line(column, cell))
        lines << {:text, said}
      end
      add_variant_hint(lines) if column.base?
      cell_facts(lines, column, step, cells) if cell
      lines
    end

    # What a cell with nothing to report says.
    private def quiet_line(column : Steps::Grid::Column, cell : Store::StepsCell?) : String?
      if cell.nil?
        return "This variant cannot be sent: #{column.problem}" if column.problem
        return @live.try(&.has_key?(column.id)) ? "Waiting to be sent." : "Not run yet."
      end
      return "Left out in this variant." if cell.outcome.skipped?
      return if column.base? || !cell.outcome.sent?
      "Answered as in the normal run."
    end

    private def add_variant_hint(lines : Array({Symbol, String})) : Nil
      return if columns.size > 1
      r = @registry || return
      lines << {:text, ""} unless lines.empty?
      lines << {:text, Shortcut.expand(r, "No variant yet. {steps.add-variant} adds one: leave a step out, repeat it, move it, or send it as someone else.",
        compact: false)}
    end

    private def cell_facts(lines : Array({Symbol, String}), column : Steps::Grid::Column, step : Steps::Step,
                           cells : Array(Store::StepsCell)) : Nil
      grid = @grid || return
      cell = cells.last
      lines << {:text, ""} unless lines.empty?
      field(lines, "answers", cells.map { |c| c.status.try(&.to_s) || c.outcome.label }.join(", ")) if cells.size > 1
      field(lines, "answer", answer_line(cell)) if cell.status
      cell.slot.try { |slot| field(lines, "sent as", slot) }
      field(lines, "sets", cell.binds.join(", ")) unless cell.binds.empty?
      ignored = grid.ignored(step.id)
      field(lines, "ignored", "#{ignored.join(", ")} (different on every run)") unless ignored.empty?
      cell.flow_id.try { |id| field(lines, "flow", "##{id}") }
      return if running?
      column.run.try do |run|
        stale = grid.stale?(column) ? " · the steps changed after it" : ""
        field(lines, "run", "#{ago(run)}#{stale}")
      end
    end

    private def answer_line(cell : Store::StepsCell) : String
      parts = [cell.status.to_s]
      cell.duration_us.try { |us| parts << Fmt.dur(us) }
      cell.bytes.try { |n| parts << Fmt.size(n) }
      parts.join(" · ")
    end

    private def step_lines(lines : Array({Symbol, String}), step : Steps::Step) : Array({Symbol, String})
      step.problem.try { |why| lines << {:problem, "This step cannot be sent: #{why}"} << {:text, ""} }
      field(lines, "request", "#{step.method} #{step.url}")
      if s = step.session
        field(lines, "session", "Repeater ##{s.id}#{s.name.presence.try { |n| " “#{n}”" }}")
      end
      if grid = @grid
        sets = grid.sets(step.id)
        field(lines, "sets", sets.join(", ")) unless sets.empty?
        ignored = grid.ignored(step.id)
        field(lines, "ignored", "#{ignored.join(", ")} (different on every run)") unless ignored.empty?
      end
      add_variant_hint(lines)
      lines
    end

    private def field(lines : Array({Symbol, String}), label : String, text : String) : Nil
      lines << {:field, "#{label.ljust(LABEL_W)}#{text}"}
    end

    private def styled(index : Int32) : Highlight::Line
      kind, line = @lines[index]? || {:text, ""}
      case kind
      when :was     then [Highlight::Span.new(line, Theme.red)]
      when :now     then [Highlight::Span.new(line, Theme.green)]
      when :problem then [Highlight::Span.new(line, Theme.yellow)]
      when :field
        [Highlight::Span.new(line[0, LABEL_W], Theme.muted), Highlight::Span.new(line[LABEL_W..], Theme.text)]
      else [Highlight::Span.new(line, Theme.text)]
      end
    end

    def detail_title : String
      step = selected_step || return ""
      column = selected_column || return "#{@row + 1} · #{step.label}"
      "#{step.label} · #{column.label}#{" vs base" unless column.base?}"
    end

    # The detail's selection or all of it, or in the grid the changes of the cell.
    def copy_text : {String, String?}
      return {@detail.copy_text, nil} if detail_focused? && @detail.selection?
      return {@detail.copy_all, "all"} if detail_focused?
      changes = @lines.select { |kind, _| kind.in?(:was, :now) }.map(&.[1])
      return {changes.join('\n'), "changes"} unless changes.empty?
      step = selected_step || return {"", nil}
      {"#{step.method} #{step.url}", "request"}
    end

    # --- what the strip's right end says -------------------------------------

    def state_label(requests : Int32?) : {String, Color}
      return {"RUNNING · #{@sent}#{requests.try { |n| "/#{n}" }}", Theme.orange} if running?
      grid = @grid || return {"", Theme.muted}
      return {"not run yet", Theme.muted} if grid.runs.empty?
      if run = @shown_run
        n = grid.runs.index { |r| r.id == run.id }
        return {"one run of #{grid.runs.size}#{" (newest)" if n == 0} · #{ago(run)}", Theme.accent}
      end
      return {"steps changed since the last run", Theme.yellow} if grid.columns.first?.try { |c| grid.stale?(c) }
      {"#{Gori.plural(grid.runs.size, "run")} · #{ago(grid.runs.first)}", Theme.muted}
    end

    private def ago(run : Store::StepsRun) : String
      Fmt.ago_phrase(Time.utc - Time.unix_ms(run.started_at // 1000))
    end

    # The line under the rows: why nothing can be sent, or what the shown run said about itself.
    private def note : String?
      return if running?
      grid = @grid || return
      return if grid.plan.steps.empty?
      grid.plan.problem || (@shown_run || grid.runs.first?).try(&.note)
    end

    # --- geometry -----------------------------------------------------------

    # {grid card, detail card}. A body too short for both shows the focused one.
    def cards(rect : Rect) : {Rect?, Rect?}
      return {rect, nil} if steps.empty?
      return detail_focused? ? {nil, rect} : {rect, nil} if rect.h < SPLIT_MIN_H
      want = steps.size + 3 + (note ? 1 : 0)
      grid_h = want.clamp(DETAIL_MIN_H, rect.h - DETAIL_MIN_H)
      {Rect.new(rect.x, rect.y, rect.w, grid_h), Rect.new(rect.x, rect.y + grid_h, rect.w, rect.h - grid_h)}
    end

    private def rows_rect(card : Rect) : Rect
      inner = card.inset(1, 1)
      Rect.new(inner.x, inner.y + 1, inner.w, {inner.h - 1 - (note ? 1 : 0), 0}.max)
    end

    # The {row, cursor column} under the pointer.
    def cell_at(card : Rect, mx : Int32, my : Int32) : {Int32, Int32}?
      area = rows_rect(card)
      return nil unless area.contains?(mx, my)
      row = @scroll + my - area.y
      return nil if row >= steps.size
      span = @spans.find { |s| s.x - 1 <= mx < s.x + s.w }
      {row, span.try(&.column) || STEP}
    end

    def detail_rect(card : Rect) : Rect
      inner = card.inset(1, 1)
      Rect.new(inner.x + 1, inner.y, {inner.w - 2, 0}.max, inner.h)
    end

    # --- drawing ------------------------------------------------------------

    def render(screen : Screen, rect : Rect, focused : Bool) : Nil
      grid, detail = cards(rect)
      grid.try { |card| render_grid(screen, card, focused && !detail_focused?) }
      detail.try { |card| render_detail(screen, card, focused && detail_focused?) }
    end

    # One drawn column. `column` is the cursor column a press on it selects.
    private record Span, x : Int32, w : Int32, part : Symbol, column : Int32

    private def render_grid(screen : Screen, card : Rect, focused : Bool) : Nil
      title = steps.empty? ? nil : "STEPS"
      Frame.card(screen, card, title, bg: Theme.bg, border: Frame.pane_border(focused))
      inner = card.inset(1, 1)
      return if inner.empty?
      return render_empty(screen, inner) if steps.empty?
      area = rows_rect(card)
      @spans = lay_out(area)
      Frame.border_meta(screen, card, title || "", hidden_label)
      @spans.each { |s| draw_head(screen, inner.y, s) }
      @scroll = Viewport.scroll_to_show(@row, @scroll, area.h, steps.size)
      area.h.times do |i|
        break unless step = steps[@scroll + i]?
        draw_row(screen, area, area.y + i, step, @scroll + i, focused)
      end
      note.try { |text| screen.text(inner.x + 1, inner.bottom - 1, text, Theme.yellow, Theme.bg, width: inner.w - 2) }
      Frame.scroll_gauge(screen, area, steps.size, @scroll, focused) do |pos|
        put_cursor(pos.row, @column)
        @scroll = pos.top
      end
    end

    # The variants the width leaves out, on either side.
    private def hidden_label : String
      shown = @spans.count(&.part.==(:cell)) - 1
      total = columns.size - 1
      return Gori.plural(total, "variant") if shown >= total
      "#{"‹ " if @first > 1}#{shown} of #{total} variants#{" ›" if @first + shown <= total}"
    end

    NUMBER_W = 3

    private def lay_out(area : Rect) : Array(Span)
      x = area.x + 1
      spans = [Span.new(x, NUMBER_W, :number, STEP)]
      x += NUMBER_W + 1
      fixed_widths(area.w).each do |part, w|
        next if w <= 0
        spans << Span.new(x, w, part, STEP)
        x += w + 2
      end
      widths = columns.map { |c| cell_width(c) }
      spans << Span.new(x, widths[0], :cell, BASE)
      x += widths[0] + 2
      scroll_variants(widths, area.right - x)
      (@first...widths.size).each do |i|
        w = widths[i]
        # A column that does not fit is not drawn cut, unless it is the only one.
        break if x + w > area.right && i > @first
        spans << Span.new(x, w, :cell, i + 1)
        x += w + 2
      end
      spans
    end

    private def fixed_widths(w : Int32) : Array({Symbol, Int32})
      step = steps.max_of { |s| Screen.draw_width(s.label) }.clamp(4, w >= 90 ? 24 : 14)
      # A step without a name of its own is called by its request already.
      request = w >= 100 && steps.any? { |s| s.label != request_label(s) } ? steps.max_of { |s| Screen.draw_width(request_label(s)) }.clamp(7, 28) : 0
      sets = w >= 80 ? steps.max_of { |s| Screen.draw_width(sets_label(s)) } : 0
      [{:step, step}, {:request, request}, {:sets, sets > 0 ? sets.clamp(4, 16) : 0}]
    end

    private def cell_width(column : Steps::Grid::Column) : Int32
      marks = steps.max_of { |s| Screen.draw_width(cell_text(column, s)[0]) }
      {Screen.draw_width(column.label), marks}.max.clamp(5, 18)
    end

    # Keep the cursor's variant on screen, and no empty room while others are left out.
    private def scroll_variants(widths : Array(Int32), room : Int32) : Nil
      @first = @first.clamp(1, {widths.size - 1, 1}.max)
      cursor = @column - 1
      if cursor >= 1
        @first = cursor if cursor < @first
        while @first < cursor && span_of(widths, @first, cursor) > room
          @first += 1
        end
      end
      while @first > 1 && span_of(widths, @first - 1, widths.size - 1) <= room
        @first -= 1
      end
    end

    private def span_of(widths : Array(Int32), from : Int32, to : Int32) : Int32
      (from..to).sum { |i| widths[i] + 2 } - 2
    end

    private def request_label(step : Steps::Step) : String
      path = URI.parse(step.url).path.presence || "/" rescue step.url
      "#{step.method} #{path}"
    end

    private def sets_label(step : Steps::Step) : String
      @grid.try(&.sets(step.id).join(", ")) || ""
    end

    private def draw_head(screen : Screen, y : Int32, span : Span) : Nil
      text = case span.part
             when :number  then "#"
             when :step    then "STEP"
             when :request then "REQUEST"
             when :sets    then "SETS"
             else               columns[span.column - 1].label
             end
      here = span.part == :cell && span.column == @column
      screen.text(span.x, y, text, here ? Theme.text_bright : Theme.muted, Theme.bg, width: span.w)
    end

    private def draw_row(screen : Screen, area : Rect, y : Int32, step : Steps::Step, index : Int32, focused : Bool) : Nil
      here = index == @row
      screen.cell(area.x, y, '▎', Theme.accent, Theme.bg) if here
      @spans.each do |span|
        lit = here && span.column == @column && (span.part == :cell || span.part == :step)
        bg = lit ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
        screen.fill(Rect.new(span.x - 1, y, span.w + 2, 1), bg) if lit
        text, color = part_text(span, step, index)
        screen.text(span.x, y, text, lit ? Theme.text_bright : color, bg, width: span.w)
      end
    end

    private def part_text(span : Span, step : Steps::Step, index : Int32) : {String, Color}
      case span.part
      when :number  then {(index + 1).to_s.rjust(2), Theme.muted}
      when :step    then {step.label, step.problem ? Theme.yellow : Theme.text}
      when :request then {request_label(step), Theme.muted}
      when :sets    then {sets_label(step), Theme.accent}
      else               cell_text(columns[span.column - 1], step)
      end
    end

    private def cell_text(column : Steps::Grid::Column, step : Steps::Step) : {String, Color}
      cells = cells(column, step.id)
      last = cells.last?
      if last.nil?
        return {"…", Theme.muted} if @live.try(&.has_key?(column.id))
        return {column.problem ? "—" : "·", Theme.muted}
      end
      mark = Steps.mark(cells)
      stale = !running? && (@grid.try(&.stale?(column)) || false)
      color = case
              when stale                                      then Theme.muted
              when mark.differs                               then Theme.yellow
              when last.outcome.sent?                         then Theme.text
              when last.outcome.error?, last.outcome.blocked? then Theme.red
              else                                                 Theme.muted
              end
      {mark.to_s, color}
    end

    private def render_detail(screen : Screen, card : Rect, focused : Bool) : Nil
      Frame.card(screen, card, detail_title, bg: Theme.bg, border: Frame.pane_border(focused))
      @detail.render(screen, detail_rect(card), focused, ->(i : Int32) { styled(i) })
    end

    private def render_empty(screen : Screen, inner : Rect) : Nil
      guide = EmptyGuidance.new("No steps yet", "A step is a Repeater sub-tab. They are sent in order, one at a time.",
        "Add a step", @registry.try { |r| Shortcut.guide(r, "steps.add-step") })
      guide.render(screen, inner.center(inner.w, {EmptyGuidance::HEIGHT, inner.h}.min), centered: true)
    end
  end
end
