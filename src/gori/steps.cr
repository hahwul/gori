require "./steps/engine"
require "./steps/grid"
require "./steps/issue"
require "./steps/live_backend"
require "./steps/redaction"
require "./steps/request"

module Gori
  # Steps: testing a flow of several requests by changing its order and state.
  #
  # A scenario is a list of Repeater sessions sent in order. Its normal run is the reference; a
  # variant sends the same flow with one thing changed (a step left out, repeated, moved, or sent
  # as another user) and every answer is compared with the normal one.
  #
  # Beside the neighbours it is easily taken for: Retest re-checks a finding against an expected
  # result, a send group is about requests that share a connection or an instant, and a macro
  # refreshes values for a run. Steps looks for the check a flow does without.
  module Steps
    DETAIL_MAX = 512
    # Changes kept per answer. The first few say what happened; the History flow has the rest.
    CHANGES_KEPT = 60

    # One readable line of bounded length.
    def self.clip(s : String) : String
      t = s.scrub.gsub(/[\r\n\t]+/, " ").strip
      t.size > DETAIL_MAX ? "#{t[0, DETAIL_MAX - 1]}…" : t
    end

    # Run `plan` and keep what it found. The row id is 0 when the run could not be saved.
    def self.execute(store : Store, plan : Plan, backend : Backend, *, surface : FlowSource::Surface,
                     keep_going : Bool = false, stop : Proc(Bool)? = nil, gap : Time::Span = Engine::GAP,
                     on_cell : Proc(Store::StepsCell, Nil)? = nil) : {Store::StepsRun, Array(Store::StepsCell)}
      hook = on_cell.try { |cb| ->(c : Cell) { cb.call(row(c, {} of Int64 => Array(String))) } }
      report = Engine.new(plan, backend, keep_going: keep_going, gap: gap, stop: stop, on_cell: hook).run
      cells = report.cells.map { |c| row(c, report.unsteady) }
      run = Store::StepsRun.new(0_i64, plan.scenario.id, report.started_at, report.finished_at, surface.token,
        report.requests, report.note.try { |n| clip(n) })
      {run.copy_with(id: store.record_steps_run(run, cells)), cells}
    end

    def self.row(c : Cell, unsteady : Hash(Int64, Array(String))) : Store::StepsCell
      step = c.shot.step
      changes = c.comparison.try(&.changes) || [] of Change
      Store::StepsCell.new(c.pass, clip(c.pass_label), step.id, clip(step.label), step.method, clip(step.url), c.shot.slot,
        c.shot.nth, c.shot.times, c.outcome, c.answer.reply.try(&.status), c.answer.duration_us, c.answer.bytes,
        changes.first(CHANGES_KEPT), changes.size, unsteady[step.id]? || [] of String, c.answer.bound, c.detail.try { |d| clip(d) },
        c.answer.flow_id)
    end
  end
end
