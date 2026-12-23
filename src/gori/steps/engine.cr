require "./compare"
require "./outcome"
require "./plan"

module Gori::Steps
  # What one send came back with.
  record Answer,
    reply : Reply? = nil,
    error : String? = nil,
    # gori declined to send it.
    blocked : String? = nil,
    duration_us : Int64? = nil,
    bytes : Int64 = 0_i64,
    flow_id : Int64? = nil,
    # The binding names its response set, and the `$BIND` tokens that went out as text.
    bound : Array(String) = [] of String,
    unset : Array(String) = [] of String,
    # The binding names it refers to, and those that still had the value from before the run.
    reads : Array(String) = [] of String,
    held : Array(String) = [] of String,
    note : String? = nil

  # Where a run's sends come from. The live one dials; a spec's answers from a table.
  abstract class Backend
    # A new pass begins. It starts from the bindings the run started with, less `forget`: the
    # names the flow sets for itself (`Steps.own_names`), so a pass that skips the login does not
    # go out as whoever was logged in before the run.
    abstract def begin_pass(forget : Set(String)) : Nil
    abstract def send(shot : Shot, pass : String) : Answer

    def finish : Nil
    end

    def halt=(stop : Proc(Bool)?) : Nil
    end
  end

  # One step of one pass, as it was decided.
  record Cell,
    pass : Int64,
    pass_label : String,
    shot : Shot,
    outcome : Outcome,
    answer : Answer = Answer.new,
    comparison : Comparison? = nil,
    detail : String? = nil

  record Report,
    cells : Array(Cell),
    started_at : Int64,
    finished_at : Int64,
    requests : Int32,
    # Why it ended early, or what makes its comparisons less certain.
    note : String?,
    # What differed between the two normal runs, per step: left out of every comparison.
    unsteady : Hash(Int64, Array(String))

  # The names a flow sets before any of its requests refers to them, from what each request, in
  # order, `{refers to, sets}`. Only these are the flow's own. A cookie the first request already
  # sends came from before the flow, even if every answer renews it.
  def self.own_names(sends : Array({Array(String), Array(String)})) : Set(String)
    seen = Set(String).new
    own = Set(String).new
    sends.each do |(reads, sets)|
      seen.concat(reads)
      own.concat(sets.reject { |name| seen.includes?(name) })
    end
    own
  end

  # Sends the normal flow twice, then each variant, one request after another, and compares every
  # answer with the normal run's answer to the same step.
  #
  # It reports differences. Whether one is a flaw depends on what the target promises, so there
  # is no verdict (P4).
  class Engine
    BASE   =  0_i64
    SECOND = -1_i64
    # The second normal run starts this long after the first, so a clock that counts seconds is
    # seen to move.
    GAP = 1100.milliseconds
    # Passes in a row that ended in a send with no answer: the target is gone, not the step.
    MAX_DEAD_PASSES = 2

    @stop : Proc(Bool)?
    @on_cell : Proc(Cell, Nil)?

    # `keep_going` runs the variants even when the normal run's first pass got a 4xx or 5xx.
    def initialize(@plan : Plan, @backend : Backend, *, @keep_going : Bool = false, @gap : Time::Span = GAP,
                   @stop : Proc(Bool)? = nil, @on_cell : Proc(Cell, Nil)? = nil)
      @cells = [] of Cell
      @requests = 0
      # Set once the run must end: nothing is sent after it.
      @note = nil.as(String?)
      @warning = nil.as(String?)
      @unsteady = {} of Int64 => Array(String)
      @base_answers = {} of Int64 => Answer
    end

    def run : Report
      started_at = now_us
      @backend.halt = @stop
      begin
        send_all
      ensure
        @backend.finish
      end
      Report.new(@cells, started_at, now_us, @requests, @note || @warning, @unsteady)
    end

    private def send_all : Nil
      shots = @plan.steps.map { |s| Shot.new(s) }
      began = Time.instant
      first = pass(BASE, "base", shots, Set(String).new, nil)
      return unless ready_for_variants?(first)
      own = Steps.own_names(first.map { |c| {c.answer.reads, c.answer.bound} })
      wait_for_second(began)
      second = pass(SECOND, "base", shots, own, nil)
      return if @note
      references = references(first, second)
      references.each { |step, ref| @unsteady[step] = ref.unsteady unless ref.unsteady.empty? }
      @warning = second_run_warning(first, second)
      dead = 0
      @plan.runnable.each do |variant|
        cells = pass(variant.id, variant.label, variant.shots, own, references)
        variant.skipped.each { |s| emit(Cell.new(variant.id, variant.label, Shot.new(s), Outcome::Skipped)) }
        return if @note
        dead = cells.any?(&.outcome.error?) ? dead + 1 : 0
        next if dead < MAX_DEAD_PASSES
        @note = "stopped after #{dead} variants in a row got no answer"
        return
      end
    end

    # The variants are only worth sending against a normal run that worked. A login refused five
    # times over is also how an account gets locked.
    private def ready_for_variants?(first : Array(Cell)) : Bool
      return false if @note
      if dead = first.find(&.outcome.error?)
        @note = "the normal run got no answer at #{dead.shot.step.label}: #{dead.answer.error}"
        return false
      end
      return true if @keep_going
      refused = first.find { |c| (c.answer.reply.try(&.status) || 0) >= 400 } || return true
      @note = "the normal run answered #{refused.answer.reply.try(&.status)} at #{refused.shot.step.label}, so no variant was sent"
      false
    end

    private def wait_for_second(began : Time::Instant) : Nil
      while (left = @gap - (Time.instant - began)) > Time::Span.zero
        return if stopped?
        sleep({left, 100.milliseconds}.min)
      end
    end

    private def references(first : Array(Cell), second : Array(Cell)) : Hash(Int64, Reference)
      by_step = {} of Int64 => Reference
      first.each do |cell|
        reply = cell.answer.reply || next
        again = second.find { |c| c.shot.step.id == cell.shot.step.id }.try(&.answer.reply)
        by_step[cell.shot.step.id] = Reference.new(reply, again)
      end
      by_step
    end

    # What makes the second normal run a poor guide to what moves by itself.
    private def second_run_warning(first : Array(Cell), second : Array(Cell)) : String?
      if dead = second.find(&.answer.reply.nil?)
        return "the second normal run got no answer at #{dead.shot.step.label}, so values that change on every run are reported from there on"
      end
      first.each_with_index do |a, i|
        was, now = a.answer.reply.try(&.status), second[i]?.try(&.answer.reply).try(&.status)
        next if was == now
        return "the normal run does not repeat: #{a.shot.step.label} answered #{was || "nothing"}, then #{now || "nothing"}"
      end
      nil
    end

    # Send one pass. It ends at the first send that got no answer; a refusal by gori ends the run.
    private def pass(id : Int64, label : String, shots : Array(Shot), forget : Set(String),
                     references : Hash(Int64, Reference)?) : Array(Cell)
      @backend.begin_pass(forget)
      done = [] of Cell
      ended = nil.as(String?)
      shots.each do |shot|
        @note ||= "stopped" if stopped?
        if why = ended || @note
          done << emit(Cell.new(id, label, shot, Outcome::NotSent, detail: why))
          next
        end
        cell = judge(id, label, shot, @backend.send(shot, label), references)
        done << emit(cell)
        case cell.outcome
        when .blocked? then @note = blocked_note(cell)
        when .error?   then ended = "not sent: #{shot.step.label} got no answer"
        end
        # The normal run is only a normal run while it works; see `ready_for_variants?`.
        ended = "not sent: the normal run was refused before it" if id == BASE && refused?(cell)
        Fiber.yield
      end
      done
    end

    private def refused?(cell : Cell) : Bool
      !@keep_going && (cell.answer.reply.try(&.status) || 0) >= 400
    end

    private def blocked_note(cell : Cell) : String
      return "stopped" if stopped?
      "gori refused to send #{cell.shot.step.label}: #{cell.answer.blocked}"
    end

    private def judge(id : Int64, label : String, shot : Shot, answer : Answer,
                      references : Hash(Int64, Reference)?) : Cell
      return Cell.new(id, label, shot, Outcome::Blocked, answer, detail: answer.blocked) if answer.blocked
      @requests += 1
      reply = answer.reply
      return Cell.new(id, label, shot, Outcome::Error, answer, detail: answer.error || "no response") unless reply
      comparison = references.try(&.[shot.step.id]?).try(&.compare(reply))
      # What the normal run did too is said once, there.
      @base_answers[shot.step.id] = answer if id == BASE
      base = @base_answers[shot.step.id]? unless id == BASE
      said = answer.note unless base && base.note == answer.note
      notes = [said, base.try { |b| held_note(b, answer) }, answer.error, comparison.try(&.note)].compact
      Cell.new(id, label, shot, Outcome::Sent, answer, comparison, notes.empty? ? nil : notes.join(" · "))
    end

    # A variant that leaves out what renews a value goes on with the one from before the run.
    private def held_note(base : Answer, answer : Answer) : String?
      held = answer.held - base.held
      "sent with #{held.join(", ")} from before the run" unless held.empty?
    end

    private def emit(cell : Cell) : Cell
      @cells << cell
      @on_cell.try(&.call(cell))
      cell
    end

    private def now_us : Int64
      (Time.utc - Time::UNIX_EPOCH).total_microseconds.to_i64
    end

    private def stopped? : Bool
      @stop.try(&.call) || false
    end
  end
end
