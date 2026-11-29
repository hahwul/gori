require "../../repeater/redirect"

# Follow redirect (`repeater.follow-redirect`): the last answer's 3xx as ONE hop — the request
# that was sent, re-targeted by `Repeater::Redirect` — put into this tab for the controller to
# send like `^R`. One hop per press, never a chain (DESIGN.md §7, 2026-11-29).
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # A note the next landed result appends to its status line, set by `apply_redirect_hop`.
  property redirect_note : String? = nil

  # The TARGET a followed hop left the site at, withholding the session slot's overlay. Later
  # presses keep it withheld while TARGET still says this — a hop inside the foreign origin is
  # same-origin to the request before it, and the slot is the identity for the origin the
  # operator named, not for this one. Cleared when the tab is retargeted: TARGET edited (it no
  # longer matches), or a request loaded, restored or synced in (`fresh_panes`,
  # `restore_send`, `apply_request_fields`). A plain `^R` never reads it.
  @redirect_slot_off : String? = nil

  # What each hop that left the origin replaced, newest last: the request text, TARGET, the SNI
  # override and the slot note as they were, and the TARGET the hop wrote. Undoing the hop's
  # edit brings the old request back, credentials and all — and the editor's undo knows only
  # the text, so without this the old `Cookie` came back under the FOREIGN target, one `^R`
  # from being sent there. `redirect_undone` puts TARGET back with the request. Cleared when the
  # tab is retargeted, like `@redirect_slot_off`.
  @redirect_undo = [] of {String, String, String, String?, String}

  # Did a followed hop withhold the slot for the origin TARGET names now?
  def redirect_slot_withheld? : Bool
    (t = @redirect_slot_off) ? t == @target : false
  end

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
  # holds now. Refused when TARGET or the transport has changed since that send, because a
  # same-origin hop is sent with the tab's live fields. Nothing changes here.
  def redirect_hop : Repeater::Redirect::Hop | String
    return "a send is in flight" if inflight?
    return "hex mode active — leave it first" if request_hex?
    return "not on a WebSocket, gRPC or decoded tab" unless send_history_kind?
    resp = shown_result.try(&.response)
    return "the response is not a redirect" unless resp
    if why = redirect_drift
      return why
    end
    text = (s = @sent_request) ? s[1] : request_text
    scheme, host, port = begin
      Repeater::FlowRequest.dial_target(@target)
    rescue ex : Repeater::FlowRequest::DialTargetError
      return "the target #{@target.inspect} does not name an origin (#{ex.message})"
    end
    # The authority is judged on the request as its env pass sends it (`Host: $ENV.API`), the
    # hop spliced into the text as written.
    case hop = Repeater::Redirect.next_hop(text.to_slice, Repeater::Plan.normalize_scheme(scheme), host, port, resp,
      expanded: expanded_text_to_bytes(text))
    in Repeater::Redirect::Hop     then hop
    in Repeater::Redirect::Refusal then hop.reason
    in Nil                         then "the response is not a redirect gori follows"
    end
  end

  # Why the tab no longer matches the send the shown response answered, or nil.
  private def redirect_drift : String?
    return nil unless sent = @sent_request
    return "the target changed since this response — send again first" unless sent[0] == @target
    unless sent[2] == @http2 && sent[4] == sni_override
      return "the transport (HTTP/2 or SNI) changed since this response — send again first"
    end
    nil
  end

  # Put `hop` into the tab: its request in the editor as ONE undoable edit (`replace_all`, as
  # Past sends… restores one), and — when it left the origin — its origin in TARGET with the SNI
  # override cleared on a change of host (both put back when that edit is undone,
  # `redirect_undone`). A same-origin hop keeps TARGET as typed, tokens and
  # all. `slot_withheld` says this hop goes without the session slot, which later presses on
  # the same TARGET keep (`redirect_slot_withheld?`).
  def apply_redirect_hop(hop : Repeater::Redirect::Hop, note : String?, slot_withheld : Bool = false) : Nil
    if hop.cross_origin
      before = {request_text, @target, @sni, @redirect_slot_off}
      @target = hop.origin_target
      @redirect_undo << {before[0], before[1], before[2], before[3], @target}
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
    @redirect_slot_off = slot_withheld ? @target : nil
  end

  # After an undo in the request pane: when it stepped back over a hop that left the origin —
  # the text is the request that hop replaced and TARGET is still the one it wrote — TARGET, the
  # SNI override and the slot note go back with it, so the request and where it goes are again
  # the pair the operator had. A TARGET edited since, or text that is not that request, is left
  # alone.
  def redirect_undone : Nil
    return unless last = @redirect_undo.last?
    text, target, sni, slot_off, hop_target = last
    return unless @target == hop_target && request_text == text
    @redirect_undo.pop
    @target = target
    @tcx = @target.size
    @sni = sni
    @scx = @sni.size
    @redirect_slot_off = slot_off
    @redirect_note = nil
  end

  # A retargeted tab (a request loaded, restored or synced in) has no hop to step back over.
  def forget_redirect_chain : Nil
    @redirect_slot_off = nil
    @redirect_undo.clear
  end

  private def same_dial_host?(target : String, host : String) : Bool
    _, h, _ = Repeater::FlowRequest.dial_target(target)
    h.compare(host, case_insensitive: true) == 0
  rescue Repeater::FlowRequest::DialTargetError
    false
  end
end
