require "../../repeater/redirect"

# Follow redirect (`repeater.follow-redirect`): the last answer's 3xx as ONE hop — the request
# that was sent, re-targeted by `Repeater::Redirect` — put into this tab for the controller to
# send like `^R`. One hop per press, never a chain (DESIGN.md §7, 2026-11-29).
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # A note the next landed result appends to its status line, set by `apply_redirect_hop`.
  property redirect_note : String? = nil

  # Is the response in the pane a redirect this tab can take a hop off? An HTTP tab whose last
  # answer is a followed 3xx with a `Location` — the verb's availability gate. Whether the hop
  # can be BUILT (an unsafe or token-bearing `Location`, a hex buffer in the way) is
  # `redirect_hop`'s to say, with a reason.
  def redirect_followable? : Bool
    return false if ws_mode? || @grpc_mode
    resp = shown_result.try(&.response)
    !!resp && Repeater::Redirect::FOLLOWED.includes?(resp.status) && !resp.headers.get_all("location").empty?
  end

  # The hop off the shown response, or why there is none. Built from the request side as it was
  # SENT (`sent_request`), falling back to the tab's own when the answer was not sent from here
  # (a response restored with the row): the 3xx answered that request, not whatever the editor
  # holds now. Nothing changes here.
  def redirect_hop : Repeater::Redirect::Hop | String
    return "a send is in flight" if inflight?
    return "hex mode active — leave it first" if request_hex?
    return "not on a WebSocket, gRPC or decoded tab" unless send_history_kind?
    resp = shown_result.try(&.response)
    return "the response is not a redirect" unless resp
    target, text = (s = @sent_request) ? {s[0], s[1]} : {@target, request_text}
    scheme, host, port = begin
      Repeater::FlowRequest.dial_target(target)
    rescue ex : Repeater::FlowRequest::DialTargetError
      return "the target #{target.inspect} does not name an origin (#{ex.message})"
    end
    case hop = Repeater::Redirect.next_hop(text.to_slice, Repeater::Plan.normalize_scheme(scheme), host, port, resp)
    in Repeater::Redirect::Hop     then hop
    in Repeater::Redirect::Refusal then hop.reason
    in Nil                         then "the response is not a redirect gori follows"
    end
  end

  # Put `hop` into the tab: its request in the editor as ONE undoable edit (`replace_all`, as
  # Past sends… restores one), and — when it left the origin — its origin in TARGET with the SNI
  # override cleared on a change of host. A same-origin hop keeps TARGET as typed, tokens and all.
  def apply_redirect_hop(hop : Repeater::Redirect::Hop, note : String?) : Nil
    if hop.cross_origin
      @target = hop.origin_target
      @tcx = @target.size
      @target_field = :url
      unless (sent = @sent_request) && same_dial_host?(sent[0], hop.host)
        @sni = ""
        @scx = 0
      end
    end
    @editor.replace_all(String.new(hop.request), 0)
    @dirty = true
    @redirect_note = note
  end

  private def same_dial_host?(target : String, host : String) : Bool
    _, h, _ = Repeater::FlowRequest.dial_target(target)
    h.compare(host, case_insensitive: true) == 0
  rescue Repeater::FlowRequest::DialTargetError
    false
  end
end
