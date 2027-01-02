# The Reflected values view of the RESPONSE pane: what the response repeats from the request it
# answers (`Gori::Reflections`), drawn by `ReflectMarks`.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # The bytes of the send in flight, set by its fiber from what the socket gets. nil for a group
  # member, whose wire is built inside the sender.
  property sent_wire : Bytes? = nil

  # A request a response answers, and the TARGET it went to. `wire` is false for editor text,
  # whose tokens and markers are as typed: a stored row's, or a group member's, whose bytes are
  # built inside the sender.
  private record Answered, target : String, request : Bytes, wire : Bool

  # The request `@result` answers. Kept with the result rather than read off the editor, which
  # holds the operator's NEXT request by the time they look.
  @answered : Answered? = nil
  @reflect_marks : ReflectMarks? = nil

  # The request on the wire, or the editor's text of it as `sent_request` took it.
  private def sent_side : Answered?
    target = @sent_request.try(&.[0]) || @target
    if wire = @sent_wire
      Answered.new(target, wire, true)
    elsif sent = @sent_request
      Answered.new(target, sent[1].to_slice, false)
    end
  end

  # The request the response on screen answers.
  private def shown_answered : Answered?
    @live_result ? sent_side : @answered
  end

  # Only over the plain response: a hex dump, a diff, the whitespace view and a transcript each
  # draw other lines than the ones a mark is placed on.
  private def reflect_shown? : Bool
    Settings.show_reflected? && !@resp_hex && @resp_mode != :diff && !@reveal && !ws_mode? && !@grpc_mode
  end

  # nil when the view is off or there is no response to mark. Dropped with the response view,
  # whose lines the marks are placed on.
  private def reflect_marks : ReflectMarks?
    return unless reflect_shown?
    rv = resp_view # first: a changed theme or response drops the marks here
    return @reflect_marks if @reflect_marks
    return unless (result = shown_result) && !result.head.empty?
    @reflect_marks = ReflectMarks.for(shown_answered.try { |a| Env.split_head_body(a.request) }, result.head, rv.head_at,
      rv.body, rv.head.size, rv.source)
  end
end
