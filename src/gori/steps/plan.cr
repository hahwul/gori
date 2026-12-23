require "../env"
require "../evidence"
require "../plural"
require "../proxy/codec/http1"
require "../repeater/draft_markers"
require "../repeater/ws_engine"
require "../retest"
require "../session_slot"
require "../store"
require "./edit"

module Gori::Steps
  # One step of the scenario with the session it sends, read once: a tab edited or closed while
  # the run goes on does not change what the run sends.
  record Step,
    item : Store::StepsItem,
    session : Store::RepeaterRecord?,
    label : String,
    method : String,
    url : String,
    # Why it cannot be sent, or nil.
    problem : String? = nil do
    def id : Int64
      item.id
    end

    def state_changing? : Bool
      !Retest::SAFE_METHODS.includes?(method.upcase)
    end

    # The binding names its request and the identity it is sent as (`slot`) refer to. In a
    # request that is still a capture (`evidence`) a `$NAME` is the capture's own text.
    def reads(slot : SessionSlot?, evidence : Bool = false) : Array(String)
      texts = slot ? slot.set_headers.map(&.[1]) : [] of String
      session.try { |rec| texts << String.new(rec.request) } unless evidence
      texts.flat_map { |text| Env.token_refs(text).select { |ref| Settings.env_syntax.bare? || ref.ns.bind? }.map(&.name) }.uniq!
    end
  end

  # One send: a step, who it goes out as (nil is the run's own identity) and which repeat it is.
  record Shot, step : Step, slot : String? = nil, nth : Int32 = 1, times : Int32 = 1

  # One pass over the scenario. `id` is the variant's row id; the normal run has 0.
  record Pass, id : Int64, label : String, shots : Array(Shot), skipped : Array(Step) = [] of Step, problem : String? = nil,
    edits : Array(Edit) = [] of Edit

  # What a run will send, resolved against the project as it is now. Every surface's preflight
  # (the list, the request count, the refusals) is this one answer.
  class Plan
    # The normal run goes twice, and what differs between the two is not the variants' doing.
    BASE_PASSES = 2

    getter scenario : Store::StepsScenario
    getter steps : Array(Step)
    getter passes : Array(Pass)

    def initialize(@scenario : Store::StepsScenario, @steps : Array(Step), @passes : Array(Pass))
    end

    # `only` picks variants by id; nil takes them all. `slots` are the project's session slots
    # by name.
    def self.build(store : Store, scenario : Store::StepsScenario, slots : Array(String),
                   only : Array(Int64)? = nil) : Plan
      steps = store.steps_items(scenario.id).map { |item| resolve(store, item) }
      variants = store.steps_variants(scenario.id)
      variants = variants.select { |v| only.includes?(v.id) } if only
      new(scenario, steps, variants.map { |v| pass(v, steps, slots) })
    end

    def self.resolve(store : Store, item : Store::StepsItem) : Step
      rec = store.get_repeater(item.repeater_id)
      unless rec
        return Step.new(item, nil, "repeater ##{item.repeater_id}", "?", "?",
          "Repeater session ##{item.repeater_id} no longer exists")
      end
      head = rec.request[0, Env.head_body_boundary(rec.request)]
      method, target, _ = Proxy::Codec::Http1.authored_start_line(head)
      label = Steps.label(rec, method, target)
      problem =
        if method.empty?
          "it has no request line to send"
        elsif Repeater::DraftMarkers.live?(store, rec)
          "it holds §…§ markers, which only the Repeater tab renders"
        elsif Repeater::WsEngine.replayable?(String.new(head).scrub)
          "it is a WebSocket handshake; a step is one request and one response"
        end
      Step.new(item, rec, label, method.presence || "?",
        Evidence.repeater_url(rec.target, target), problem)
    end

    # A variant as the sends it makes.
    def self.pass(variant : Store::StepsVariant, steps : Array(Step), slots : Array(String)) : Pass
      edits = variant.edits
      name = Steps.variant_label(variant, steps)
      return Pass.new(variant.id, name, [] of Shot, problem: "a newer gori wrote this variant") unless edits
      if problem = trouble(edits, steps, slots)
        return Pass.new(variant.id, name, [] of Shot, problem: problem)
      end
      shots, skipped = apply(edits, steps)
      problem = "it leaves nothing to send" if shots.empty?
      Pass.new(variant.id, name, shots, skipped, problem, edits)
    end

    private def self.trouble(edits : Array(Edit), steps : Array(Step), slots : Array(String)) : String?
      return "it changes nothing" if edits.empty?
      edits.each do |e|
        return "it changes a step that was removed" unless steps.any?(&.id.==(e.step))
        return "session slot #{e.slot.inspect} no longer exists" if e.kind.slot? && !slots.includes?(e.slot)
      end
      nil
    end

    private def self.apply(edits : Array(Edit), steps : Array(Step)) : {Array(Shot), Array(Step)}
      order = steps.dup
      edits.each do |e|
        next unless e.kind.move?
        at = order.index! { |s| s.id == e.step }
        step = order.delete_at(at)
        order.insert((e.to - 1).clamp(0, order.size), step)
      end
      skipped, sent = order.partition { |s| edits.any? { |e| e.kind.skip? && e.step == s.id } }
      shots = sent.flat_map do |s|
        slot = edits.reverse_each.find { |e| e.kind.slot? && e.step == s.id }.try(&.slot)
        times = edits.reverse_each.find { |e| e.kind.repeat? && e.step == s.id }.try(&.count) || 1
        (1..times).map { |nth| Shot.new(s, slot, nth, times) }
      end
      {shots, skipped}
    end

    def runnable : Array(Pass)
      @passes.select(&.problem.nil?)
    end

    # Why nothing can be sent at all, or nil.
    def problem : String?
      return "the scenario has no steps" if @steps.empty?
      bad = @steps.find(&.problem) || return nil
      n = @steps.index!(bad) + 1
      "step #{n} (#{bad.label}) cannot be sent: #{bad.problem}"
    end

    # What each pass sends, one text per pass: the same text is the same requests to the same
    # places in the same order. For a surface that asks before it sends something new.
    def sends : Array(String)
      base = Pass.new(0_i64, "", @steps.map { |s| Shot.new(s) })
      [base, *runnable].map do |p|
        "#{p.id}\n" + p.shots.join('\n') { |s| "#{s.step.id} #{s.slot} #{s.nth} #{s.step.method} #{s.step.url}" }
      end
    end

    # Requests a full run puts on the wire.
    def requests : Int32
      @steps.size * BASE_PASSES + runnable.sum(&.shots.size)
    end

    def state_changing : Int32
      @steps.count(&.state_changing?) * BASE_PASSES + runnable.sum(&.shots.count(&.step.state_changing?))
    end

    # `33 requests: the normal run twice, then 4 variants. 20 of them change state.` — what every
    # surface's confirmation says.
    def confirm_note : String
      variants = runnable.size
      then_ = variants == 0 ? "" : ", then #{Gori.plural(variants, "variant")}"
      changing = case n = state_changing
                 when 0        then "None of them changes state"
                 when requests then "All of them change state"
                 else               "#{n} of them change state"
                 end
      "#{Gori.plural(requests, "request")}: the normal run twice#{then_}. #{changing}."
    end
  end

  # A step's name: the tab's, or `METHOD /path`.
  def self.label(rec : Store::RepeaterRecord, method : String, target : String) : String
    rec.name.presence.try(&.scrub) || "#{method} #{target.partition('?')[0]}".scrub.strip.presence || "repeater ##{rec.id}"
  end

  # A variant's name, or what its edits do.
  def self.variant_label(variant : Store::StepsVariant, steps : Array(Step)) : String
    variant.name.presence || describe(variant.edits || [] of Edit, steps).presence || "variant ##{variant.id}"
  end

  def self.describe(edits : Array(Edit), steps : Array(Step)) : String
    edits.map { |e| e.describe(steps.find(&.id.==(e.step)).try(&.label) || "removed step") }.join(" + ")
  end

  # One variant per step that leaves it out, without those `existing` already has: the quickest
  # way to ask which checks the flow does without.
  def self.skip_each(steps : Array(Step), existing : Array(Store::StepsVariant)) : Array({String, Array(Edit)})
    return [] of {String, Array(Edit)} if steps.size < 2
    has = existing.compact_map(&.edits).select { |e| e.size == 1 && e.first.kind.skip? }.map(&.first.step).to_set
    steps.reject { |s| has.includes?(s.id) }.map { |s| {"", [Edit.skip(s.id)]} }
  end
end
