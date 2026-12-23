require "../plural"
require "../repeater/flow_request"
require "../repeater/ws_engine"
require "./plan"

# What the headless surfaces take from their callers: steps by position, edits as text, and
# captured requests to build a scenario from.
module Gori::Steps
  EDIT_FORMS = "skip:STEP, repeat:STEP:TIMES, move:STEP:POSITION, as:STEP:SLOT"

  # One edit as typed, against the scenario as it stands. A String says what is wrong with it.
  def self.read_edit(text : String, steps : Array(Store::StepsItem)) : Edit | String
    word, _, rest = text.strip.partition(':')
    at, _, arg = rest.partition(':')
    why = "expected one of #{EDIT_FORMS}"
    if word.in?("skip", "repeat", "move", "as")
      item = at.strip.to_i?.try { |n| steps.find(&.position.==(n)) }
      why = "no step #{at.inspect} (this scenario has #{Gori.plural(steps.size, "step")})"
      edit = item ? edit_of(word, item, arg.strip, steps.size) : why
      return edit if edit.is_a?(Edit)
      why = edit
    end
    "#{text.inspect}: #{why}"
  end

  private def self.edit_of(word : String, item : Store::StepsItem, arg : String, steps : Int32) : Edit | String
    case word
    when "skip"
      arg.empty? ? Edit.skip(item.id) : "skip takes only a step"
    when "repeat"
      n = arg.to_i? || 0
      2 <= n <= Edit::MAX_REPEAT ? Edit.repeat(item.id, n) : "repeat takes 2 to #{Edit::MAX_REPEAT} times"
    when "move"
      n = arg.to_i? || 0
      return "the step is already there" if n == item.position
      1 <= n <= steps ? Edit.move(item.id, n) : "move takes a position from 1 to #{steps}"
    else
      arg.empty? ? "as takes the name of a session slot" : Edit.send_as(item.id, arg)
    end
  end

  # The variant those edits make, or why not.
  def self.read_variant(texts : Array(String), steps : Array(Store::StepsItem), slots : Array(String)) : Array(Edit) | String
    return "a variant needs at least one change (#{EDIT_FORMS})" if texts.empty?
    edits = [] of Edit
    texts.each do |text|
      edit = read_edit(text, steps)
      return edit if edit.is_a?(String)
      if edit.kind.slot? && !slots.includes?(edit.slot)
        have = slots.empty? ? "the project has none" : "the project has #{slots.join(", ")}"
        return "no session slot named #{edit.slot.inspect} (#{have})"
      end
      edits << edit
    end
    edits.count(&.kind.skip?) >= steps.size ? "it leaves nothing to send" : edits
  end

  # Repeater sessions holding these captured requests, one each, or why none was made.
  def self.sessions_from(store : Store, flow_ids : Array(Int64)) : Array(Int64) | String
    details = flow_ids.map { |id| store.get_flow(id) || return "no flow with id #{id}" }
    built = details.map_with_index do |detail, i|
      Repeater::FlowRequest.build(detail)
    rescue ex : Gori::Error
      return "flow ##{flow_ids[i]} cannot be sent again: #{ex.message}"
    end
    # The tab for it would be a WebSocket session, which no step can send.
    if at = built.index { |b| Repeater::WsEngine.replayable?(String.new(b.bytes).scrub) }
      return "flow ##{flow_ids[at]} is a WebSocket handshake, and a step is one request and one response"
    end
    position = store.next_repeater_position
    built.map_with_index do |b, i|
      at = position < Int32::MAX - i ? position + i : Int32::MAX
      id = store.insert_repeater(target: b.target, request: b.bytes, http2: b.http2, http3: b.http3, auto_cl: true,
        flow_id: flow_ids[i], position: at, sni: b.sni)
      return "the Repeater session for flow ##{flow_ids[i]} could not be saved (project busy or unwritable)" if id == 0
      id
    end
  end
end
