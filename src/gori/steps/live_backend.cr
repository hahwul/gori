require "../bindings"
require "../flow_source"
require "../host_overrides"
require "../outbound"
require "../repeater/history_record"
require "../repeater/plan"
require "../session_refresh/hook"
require "./engine"

module Gori::Steps
  # The `Backend` that dials: each step as its Repeater tab sends it, on a connection of its own,
  # through the project's scope, Sandbox and request budget.
  #
  # The run reads and rebinds a COPY of the project's bindings (`Bindings#fork`), a fresh one per
  # pass. The project's own table would carry one pass's login into the next, and a Repeater tab
  # sent meanwhile would go out as whoever the run last logged in.
  #
  # `Outbound#sweep_block` and not the Repeater's `send_block`: the variants are requests nobody
  # typed one by one, so an explicit scope exclude holds for them, as it does for a macro's steps.
  class LiveBackend < Backend
    # Per-step connect + idle ceiling, as a retest step's: a step that hangs stalls all after it.
    DEFAULT_TIMEOUT = 20.seconds

    @seed : Bindings?
    @table : Bindings?
    @scenario : String
    # Every identity a variant sends as, beside the run's own.
    @slots : Array(String)
    # Whether a step's request is still the capture it was made from, by session.
    @evidence = {} of Int64 => Bool

    def initialize(@store : Store, @outbound : Gori::Outbound, plan : Plan, *,
                   @surface : FlowSource::Surface, @overrides : HostOverrides? = nil, @verify : Bool = true,
                   @timeout : Time::Span = DEFAULT_TIMEOUT)
      @scenario = plan.scenario.name
      @slots = plan.runnable.flat_map(&.shots.compact_map(&.slot)).uniq!
    end

    def begin_pass(forget : Set(String)) : Nil
      seed = @seed ||= seed_table || return
      table = seed.fork
      forget.each { |name| table.forget(name) }
      @table = table
    end

    # The project's bindings as the run starts, once every identity the run sends as had the
    # chance to renew its token. After that they are the run's own.
    private def seed_table : Bindings?
      live = Env.layer.as?(Bindings) || return nil
      SessionRefresh.before_send(live.active_slot_name)
      @slots.each { |name| SessionRefresh.before_send(name) }
      live.fork
    end

    def send(shot : Shot, pass : String) : Answer
      rec = shot.step.session || return Answer.new(blocked: shot.step.problem || "the step has no request")
      if refusal = send_as(shot.slot)
        return Answer.new(blocked: refusal)
      end
      evidence = @evidence.put_if_absent(rec.id) { Repeater::DraftMarkers.evidence?(@store, rec) }
      plan = begin
        Repeater::Plan.build(options(rec, evidence), @outbound)
      rescue ex : Repeater::PlanError
        return Answer.new(blocked: Steps.clip("the request could not be built: #{ex.message}"))
      end
      verdict = @outbound.check_request(plan.scheme, plan.host, Outbound.request_target(plan.scope_requests.first), plan.port)
      return Answer.new(blocked: Steps.clip(@outbound.refusal(verdict))) if verdict.blocked?
      reads = shot.step.reads(@table.try(&.slots).try(&.active), evidence)
      held = held(reads, shot.slot)
      wire = admitted_wire(plan)
      return Answer.new(blocked: Steps.clip(wire)) if wire.is_a?(String)
      sent_at = Time.utc.to_unix_ms * 1000_i64
      result = plan.send_wire(wire, admitted: true)
      flow_id, note = record(plan, result, sent_at, wire, shot, pass)
      answer(plan, result, flow_id, note).copy_with(reads: reads, held: held)
    end

    # The names in `reads` that still have the value they had as the run started.
    private def held(reads : Array(String), slot : String?) : Array(String)
      seed, table = @seed, @table
      return [] of String unless seed && table && !reads.empty?
      now, before = table.values, slot ? seed.slot_values(slot) : seed.values
      reads.select { |name| now[name]? && now[name]? == before[name]? }.map { |name| Env.spell(name, Env::Namespace::Bind) }
    end

    # The pass's table answers as `slot`, or as the identity the run started with.
    private def send_as(slot : String?) : String?
      slots = @table.try(&.slots)
      return slot ? "session slot #{slot.inspect} cannot be used: the project's slots are not loaded" : nil unless slots
      name = slot || @seed.try(&.active_slot_name)
      slots.activate(name) ? nil : "session slot #{name.inspect} no longer exists"
    end

    # The step's bytes once it has its place in the project's budget, or why it may not go. The
    # place comes first, so a wait for it does not age a one-time code in the request.
    private def admitted_wire(plan : Repeater::Plan) : Bytes | String
      plan.admit.try { |reason| return reason }
      wire = plan.wire_bytes
      if reason = @outbound.sweep_block(plan.scheme, plan.host, Outbound.request_target(wire), plan.port)
        @outbound.refund(1)
        return reason
      end
      wire
    end

    private def options(rec : Store::RepeaterRecord, evidence : Bool) : Repeater::PlanOptions
      Repeater::PlanOptions.new([rec.request],
        evidence: evidence,
        default_target: rec.target,
        http2: rec.http2?,
        http3: rec.http3?,
        sni: rec.sni,
        timeout: @timeout,
        auto_content_length: rec.auto_content_length?,
        verify: @verify,
        overrides: @overrides,
        tls_preset: rec.tls_preset,
        layer: @table,
        # An event stream is read as a sweep reads one: a step is compared, not watched.
        sse: Repeater::StreamBound::SWEEP)
    end

    private def answer(plan : Repeater::Plan, result : Repeater::Result, flow_id : Int64?, note : String?) : Answer
      status = result.response.try(&.status)
      status = nil if status == 0
      error = result.error.try { |e| Steps.clip(e) }
      error ||= "the response body was incomplete" if result.incomplete?
      unset = plan.unresolved_bind
      note = [note, unset.empty? ? nil : "sent as text: #{unset.join(", ")}"].compact.join(" · ").presence
      Answer.new(
        reply: status ? Reply.wire(status, result.head, result.body) : nil,
        error: error,
        duration_us: result.duration_us,
        bytes: (result.head.size + (result.body.try(&.size) || 0)).to_i64,
        flow_id: flow_id,
        bound: plan.extracted.compact_map { |(name, why)| name if why.nil? },
        unset: unset,
        note: note)
    end

    private def record(plan : Repeater::Plan, result : Repeater::Result, sent_at : Int64, wire : Bytes,
                       shot : Shot, pass : String) : {Int64?, String?}
      id = Repeater::HistoryRecord.record(@store, plan, result, sent_at, wire, surface: @surface, kind: FlowSource::Kind::Steps,
        source_ref: Steps.clip("scenario #{@scenario} · #{pass} · step #{shot.step.item.position}"))
      {id, nil}
    rescue ex : Gori::Error
      {nil, "not recorded in History (#{Steps.clip(ex.message || "project busy")})"}
    end

    def finish : Nil
      @outbound.close
    end

    # The run's stop also ends a wait for the project budget.
    def halt=(stop : Proc(Bool)?) : Nil
      @outbound.halt = stop
    end
  end
end
