require "./plan"

module Gori::Steps
  # How one cell of the grid reads: `200`, `200 ×3`, `skip`. `differs` puts the `≠` beside it.
  record Mark, text : String, differs : Bool = false do
    def to_s(io : IO) : Nil
      io << text
      io << " ≠" if differs
    end
  end

  # The cells of one step in one variant, one per repeat, as a mark. The last repeat decides
  # whether it differs: the first use of a coupon is the normal run's own.
  def self.mark(cells : Array(Store::StepsCell)) : Mark
    last = cells.last? || return Mark.new("·")
    texts = cells.map { |c| cell_text(c) }
    text = texts.uniq.size == 1 ? texts.first : texts.join(',')
    text += " ×#{cells.size}" if cells.size > 1 && texts.uniq.size == 1
    Mark.new(text, last.changed > 0)
  end

  private def self.cell_text(cell : Store::StepsCell) : String
    case cell.outcome
    in .sent?     then cell.status.try(&.to_s) || "?"
    in .skipped?  then "skip"
    in .error?    then "error"
    in .blocked?  then "refused"
    in .not_sent? then "·"
    end
  end

  # What a cell says below the grid, one row per line: `-` and `+` for a change, ' ' for a fact.
  def self.detail_rows(cells : Array(Store::StepsCell)) : Array({Char, String})
    cell = cells.last? || return [] of {Char, String}
    rows = cell.changes.flat_map(&.rows)
    hidden = cell.changed - cell.changes.size
    rows << {' ', "#{Gori.plural(hidden, "more change")}"} if hidden > 0
    cell.detail.presence.try { |d| rows << {' ', d} }
    rows
  end

  # Results as steps × variants. Each column is the newest kept run that has the variant, so
  # running one variant again leaves the others on the screen.
  class Grid
    record Column, id : Int64, label : String, run : Store::StepsRun?, cells : Hash(Int64, Array(Store::StepsCell)),
      problem : String? = nil do
      def base? : Bool
        id == Engine::BASE
      end

      def cells(step : Int64) : Array(Store::StepsCell)
        cells[step]? || [] of Store::StepsCell
      end
    end

    getter plan : Plan
    getter columns : Array(Column)
    # Newest first.
    getter runs : Array(Store::StepsRun)

    def initialize(@plan : Plan, @columns : Array(Column), @runs : Array(Store::StepsRun))
    end

    # `run` shows that run alone, with `cells` when its caller has them (a run that could not be
    # saved has them nowhere else). nil takes the newest for each column.
    def self.load(store : Store, scenario : Store::StepsScenario, slots : Array(String), run : Store::StepsRun? = nil,
                  cells : Array(Store::StepsCell)? = nil) : Grid
      plan = Plan.build(store, scenario, slots)
      runs = store.steps_runs(scenario.id)
      found = {} of Int64 => {Store::StepsRun, Array(Store::StepsCell)}
      if run
        (cells || store.steps_cells(run.id)).group_by(&.variant_id).each { |id, its| found[id] = {run, its} }
      else
        newest = store.steps_newest_runs(scenario.id)
        runs.each do |r|
          next unless newest.has_value?(r.id)
          store.steps_cells(r.id).group_by(&.variant_id).each { |id, its| found[id] = {r, its} if newest[id]? == r.id }
        end
      end
      columns = [column(Engine::BASE, "base", found)]
      plan.passes.each { |p| columns << column(p.id, p.label, found, p.problem) }
      new(plan, columns, runs)
    end

    private def self.column(id : Int64, label : String, found, problem : String? = nil) : Column
      run, cells = found[id]? || return Column.new(id, label, nil, {} of Int64 => Array(Store::StepsCell), problem)
      Column.new(id, label, run, cells.group_by(&.step_id), problem)
    end

    # The steps or their order changed after the run this column shows.
    def stale?(column : Column) : Bool
      column.run.try { |r| r.started_at < plan.scenario.changed_at } || false
    end

    def mark(column : Column, step : Int64) : Mark
      Steps.mark(column.cells(step))
    end

    # The binding names a step's answer sets on the normal run.
    def sets(step : Int64) : Array(String)
      columns.first.cells(step).last?.try(&.binds) || [] of String
    end

    # What a step's answers change by themselves, left out of its comparisons.
    def ignored(step : Int64) : Array(String)
      columns.first.cells(step).last?.try(&.unsteady) || [] of String
    end
  end
end
