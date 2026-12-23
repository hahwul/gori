require "db"
require "json"
require "../steps/compare"
require "../steps/edit"
require "../steps/outcome"

module Gori
  class Store
    # --- Steps scenarios, their variants and runs (V60) ----------------------
    #
    # A scenario is an ordered list of Repeater sessions, by reference: it sends what the tab
    # holds when it runs. A variant is a list of `Steps::Edit`s over it. `repeaters.id` is never
    # reused (V40), so a step whose session was deleted simply finds none.

    record StepsScenario,
      id : Int64,
      position : Int32,
      name : String,
      created_at : Int64,
      # When its steps last changed: a run before this describes another flow.
      changed_at : Int64

    record StepsItem, id : Int64, scenario_id : Int64, position : Int32, repeater_id : Int64

    # `edits` is nil when a newer gori wrote one this build cannot read.
    record StepsVariant,
      id : Int64,
      scenario_id : Int64,
      position : Int32,
      name : String,
      edits : Array(Steps::Edit)?

    record StepsRun,
      id : Int64,
      scenario_id : Int64,
      started_at : Int64,
      finished_at : Int64,
      surface : String?,
      requests : Int32,
      # Why the run ended early, or what the operator should know about it. nil when it is clean.
      note : String?

    # One step of one pass of a run. `variant_id` is 0 for the normal run and -1 for its second
    # pass. Labels are copied: a run is read after the tab was renamed or closed.
    record StepsCell,
      variant_id : Int64,
      variant : String,
      step_id : Int64,
      step : String,
      method : String,
      url : String,
      slot : String?,
      nth : Int32,
      times : Int32,
      outcome : Steps::Outcome,
      status : Int32?,
      duration_us : Int64?,
      bytes : Int64,
      changes : Array(Steps::Change),
      changed : Int32,
      unsteady : Array(String),
      binds : Array(String),
      detail : String?,
      flow_id : Int64?

    # Why a scenario write did not happen.
    enum StepsWrite
      Ok
      Gone # the row (or the scenario it belongs to) was deleted meanwhile
      Busy # the batch never committed
    end

    # Runs kept per scenario.
    STEPS_RUNS_KEPT = 20

    # Create a scenario over `repeater_ids`, in that order. 0 when it could not be written.
    def create_steps_scenario(name : String, repeater_ids : Array(Int64)) : Int64
      ts = now_us
      row_id = 0_i64
      ok = exec_task_ok ->(c : DB::Connection) {
        pos = c.scalar("SELECT COALESCE(MAX(position), -1) + 1 FROM steps_scenarios").as(Int64)
        c.exec("INSERT INTO steps_scenarios (position, name, created_at, changed_at) VALUES (?,?,?,?)", pos, name, ts, ts)
        row_id = c.scalar("SELECT last_insert_rowid()").as(Int64)
        repeater_ids.each_with_index { |rid, i| insert_steps_item(c, row_id, i + 1, rid) }
        nil
      }
      ok ? row_id : 0_i64
    end

    def steps_scenarios : Array(StepsScenario)
      list = [] of StepsScenario
      @db.query("SELECT id, position, name, created_at, changed_at FROM steps_scenarios ORDER BY position, id") do |rs|
        rs.each { list << read_steps_scenario(rs) }
      end
      list
    end

    def get_steps_scenario(id : Int64) : StepsScenario?
      @db.query("SELECT id, position, name, created_at, changed_at FROM steps_scenarios WHERE id = ?", id) do |rs|
        return read_steps_scenario(rs) if rs.move_next
      end
      nil
    end

    def rename_steps_scenario(id : Int64, name : String) : Bool
      exec_row("UPDATE steps_scenarios SET name = ? WHERE id = ?", name, id)
    end

    def delete_steps_scenario(id : Int64) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("DELETE FROM steps_cells WHERE run_id IN (SELECT id FROM steps_runs WHERE scenario_id = ?)", id)
        %w[steps_runs steps_variants steps_items].each { |t| c.exec("DELETE FROM #{t} WHERE scenario_id = ?", id) }
        c.exec("DELETE FROM steps_scenarios WHERE id = ?", id)
        nil
      }
    end

    # The strip's order, as ids. An id left out keeps its position.
    def reorder_steps_scenarios(ids : Array(Int64)) : Bool
      exec_task_ok ->(c : DB::Connection) {
        ids.each_with_index { |id, i| c.exec("UPDATE steps_scenarios SET position = ? WHERE id = ?", i, id) }
        nil
      }
    end

    # ── steps ─────────────────────────────────────────────────────────────────

    def steps_items(scenario_id : Int64) : Array(StepsItem)
      list = [] of StepsItem
      @db.query("SELECT id, scenario_id, position, repeater_id FROM steps_items WHERE scenario_id = ? " \
                "ORDER BY position, id", scenario_id) do |rs|
        rs.each { list << StepsItem.new(rs.read(Int64), rs.read(Int64), rs.read(Int64).to_i, rs.read(Int64)) }
      end
      list
    end

    # Append sessions to a scenario.
    def add_steps_items(scenario_id : Int64, repeater_ids : Array(Int64)) : StepsWrite
      steps_write do |c|
        next StepsWrite::Gone unless steps_scenario_row?(c, scenario_id)
        pos = c.scalar("SELECT COALESCE(MAX(position), 0) FROM steps_items WHERE scenario_id = ?", scenario_id).as(Int64).to_i
        repeater_ids.each_with_index { |rid, i| insert_steps_item(c, scenario_id, pos + i + 1, rid) }
        touch_steps_scenario(c, scenario_id)
        StepsWrite::Ok
      end
    end

    # Take one step out. A variant that edits it stays, and refuses to run by name: dropping the
    # edit would leave a variant that sends the normal flow under the old name.
    def remove_steps_item(id : Int64) : StepsWrite
      steps_write do |c|
        scenario_id = steps_item_scenario(c, id) || next StepsWrite::Gone
        c.exec("DELETE FROM steps_items WHERE id = ?", id)
        repack_steps_items(c, scenario_id, steps_item_ids(c, scenario_id))
        StepsWrite::Ok
      end
    end

    # Move one step to `to` (1-based, clamped).
    def move_steps_item(id : Int64, to : Int32) : StepsWrite
      steps_write do |c|
        scenario_id = steps_item_scenario(c, id) || next StepsWrite::Gone
        ids = steps_item_ids(c, scenario_id)
        ids.delete(id)
        ids.insert((to - 1).clamp(0, ids.size), id)
        repack_steps_items(c, scenario_id, ids)
        StepsWrite::Ok
      end
    end

    # ── variants ──────────────────────────────────────────────────────────────

    def steps_variants(scenario_id : Int64) : Array(StepsVariant)
      list = [] of StepsVariant
      @db.query("SELECT id, scenario_id, position, name, edits FROM steps_variants WHERE scenario_id = ? " \
                "ORDER BY position, id", scenario_id) do |rs|
        rs.each { list << StepsVariant.new(rs.read(Int64), rs.read(Int64), rs.read(Int64).to_i, rs.read(String), Steps::Edit.parse_list(rs.read(String))) }
      end
      list
    end

    # Append variants, `{name, edits}` each; an empty name takes one from the edits when shown.
    # The new ids, empty when nothing was written.
    def add_steps_variants(scenario_id : Int64, variants : Array({String, Array(Steps::Edit)})) : Array(Int64)
      ids = [] of Int64
      wrote = steps_write do |c|
        next StepsWrite::Gone unless steps_scenario_row?(c, scenario_id)
        pos = c.scalar("SELECT COALESCE(MAX(position), 0) FROM steps_variants WHERE scenario_id = ?", scenario_id).as(Int64).to_i
        variants.each_with_index do |(name, edits), i|
          c.exec("INSERT INTO steps_variants (scenario_id, position, name, edits) VALUES (?,?,?,?)",
            scenario_id, pos + i + 1, name, edits.to_json)
          ids << c.scalar("SELECT last_insert_rowid()").as(Int64)
        end
        StepsWrite::Ok
      end
      wrote.ok? ? ids : [] of Int64
    end

    def rename_steps_variant(id : Int64, name : String) : Bool
      exec_row("UPDATE steps_variants SET name = ? WHERE id = ?", name, id)
    end

    def delete_steps_variant(id : Int64) : Bool
      exec_row("DELETE FROM steps_variants WHERE id = ?", id)
    end

    # ── runs ──────────────────────────────────────────────────────────────────

    # One finished run and its cells, then the scenario's oldest runs past `STEPS_RUNS_KEPT`.
    def record_steps_run(run : StepsRun, cells : Array(StepsCell)) : Int64
      row_id = 0_i64
      wrote = steps_write do |c|
        next StepsWrite::Gone unless steps_scenario_row?(c, run.scenario_id)
        c.exec("INSERT INTO steps_runs (scenario_id, started_at, finished_at, surface, requests, note) VALUES (?,?,?,?,?,?)",
          run.scenario_id, run.started_at, run.finished_at, run.surface, run.requests, run.note)
        row_id = c.scalar("SELECT last_insert_rowid()").as(Int64)
        cells.each_with_index { |cell, i| insert_steps_cell(c, row_id, i, cell) }
        old = "SELECT id FROM steps_runs WHERE scenario_id = ? ORDER BY id DESC LIMIT -1 OFFSET ?"
        c.exec("DELETE FROM steps_cells WHERE run_id IN (#{old})", run.scenario_id, STEPS_RUNS_KEPT)
        c.exec("DELETE FROM steps_runs WHERE id IN (#{old})", run.scenario_id, STEPS_RUNS_KEPT)
        StepsWrite::Ok
      end
      wrote.ok? ? row_id : 0_i64
    end

    private STEPS_RUN_COLS = "id, scenario_id, started_at, finished_at, surface, requests, note"

    # Newest first.
    def steps_runs(scenario_id : Int64, limit : Int32 = STEPS_RUNS_KEPT) : Array(StepsRun)
      list = [] of StepsRun
      @db.query("SELECT #{STEPS_RUN_COLS} FROM steps_runs WHERE scenario_id = ? ORDER BY id DESC LIMIT ?", scenario_id, limit) do |rs|
        rs.each { list << read_steps_run(rs) }
      end
      list
    end

    def get_steps_run(id : Int64) : StepsRun?
      @db.query("SELECT #{STEPS_RUN_COLS} FROM steps_runs WHERE id = ?", id) do |rs|
        return read_steps_run(rs) if rs.move_next
      end
      nil
    end

    # A run's cells, in the order they were sent.
    def steps_cells(run_id : Int64) : Array(StepsCell)
      list = [] of StepsCell
      @db.query("SELECT variant_id, variant, step_id, step, method, url, slot, nth, times, outcome, status, duration_us, " \
                "bytes, changes, changed, unsteady, binds, detail, flow_id FROM steps_cells WHERE run_id = ? ORDER BY seq", run_id) do |rs|
        rs.each { list << read_steps_cell(rs) }
      end
      list
    end

    def delete_steps_run(id : Int64) : Bool
      exec_task_ok ->(c : DB::Connection) {
        c.exec("DELETE FROM steps_cells WHERE run_id = ?", id)
        c.exec("DELETE FROM steps_runs WHERE id = ?", id)
        nil
      }
    end

    # ── rows ──────────────────────────────────────────────────────────────────

    private def steps_write(&block : DB::Connection -> StepsWrite) : StepsWrite
      status = StepsWrite::Busy
      ok = exec_task_ok ->(c : DB::Connection) {
        status = block.call(c)
        nil
      }
      ok ? status : StepsWrite::Busy
    end

    private def steps_scenario_row?(c : DB::Connection, id : Int64) : Bool
      c.scalar("SELECT COUNT(*) FROM steps_scenarios WHERE id = ?", id).as(Int64) > 0
    end

    private def touch_steps_scenario(c : DB::Connection, id : Int64) : Nil
      c.exec("UPDATE steps_scenarios SET changed_at = ? WHERE id = ?", now_us, id)
    end

    private def insert_steps_item(c : DB::Connection, scenario_id : Int64, position : Int32, repeater_id : Int64) : Nil
      c.exec("INSERT INTO steps_items (scenario_id, position, repeater_id) VALUES (?,?,?)", scenario_id, position, repeater_id)
    end

    private def steps_item_scenario(c : DB::Connection, id : Int64) : Int64?
      c.query_one?("SELECT scenario_id FROM steps_items WHERE id = ?", id, as: Int64)
    end

    private def steps_item_ids(c : DB::Connection, scenario_id : Int64) : Array(Int64)
      c.query_all("SELECT id FROM steps_items WHERE scenario_id = ? ORDER BY position, id", scenario_id, as: Int64)
    end

    private def repack_steps_items(c : DB::Connection, scenario_id : Int64, ids : Array(Int64)) : Nil
      ids.each_with_index { |id, i| c.exec("UPDATE steps_items SET position = ? WHERE id = ?", i + 1, id) }
      touch_steps_scenario(c, scenario_id)
    end

    private def insert_steps_cell(c : DB::Connection, run_id : Int64, seq : Int32, cell : StepsCell) : Nil
      changes = cell.changes.map { |ch| {ch.key, ch.was, ch.now} }.to_json
      c.exec("INSERT INTO steps_cells (run_id, seq, variant_id, variant, step_id, step, method, url, slot, nth, times, " \
             "outcome, status, duration_us, bytes, changes, changed, unsteady, binds, detail, flow_id) " \
             "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        run_id, seq, cell.variant_id, cell.variant, cell.step_id, cell.step, cell.method, cell.url, cell.slot, cell.nth, cell.times,
        cell.outcome.label, cell.status, cell.duration_us, cell.bytes, changes, cell.changed, cell.unsteady.to_json, cell.binds.to_json,
        cell.detail, cell.flow_id)
    end

    private def read_steps_scenario(rs : DB::ResultSet) : StepsScenario
      StepsScenario.new(rs.read(Int64), rs.read(Int64).to_i, rs.read(String), rs.read(Int64), rs.read(Int64))
    end

    private def read_steps_run(rs : DB::ResultSet) : StepsRun
      StepsRun.new(rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(Int64), rs.read(String?), rs.read(Int64).to_i, rs.read(String?))
    end

    private def read_steps_cell(rs : DB::ResultSet) : StepsCell
      StepsCell.new(rs.read(Int64), rs.read(String), rs.read(Int64), rs.read(String), rs.read(String), rs.read(String),
        rs.read(String?), rs.read(Int64).to_i, rs.read(Int64).to_i, Steps::Outcome.from_label(rs.read(String)),
        rs.read(Int64?).try(&.to_i), rs.read(Int64?), rs.read(Int64), read_steps_changes(rs.read(String)), rs.read(Int64).to_i,
        read_string_list(rs.read(String)), read_string_list(rs.read(String)), rs.read(String?), rs.read(Int64?))
    end

    private def read_steps_changes(raw : String) : Array(Steps::Change)
      Array({String, String?, String?}).from_json(raw).map { |(key, was, now)| Steps::Change.new(key, was, now) }
    rescue JSON::ParseException
      [] of Steps::Change
    end

    private def read_string_list(raw : String) : Array(String)
      Array(String).from_json(raw)
    rescue JSON::ParseException
      [] of String
    end
  end
end
