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

  # What each edit that also RETARGETED the tab replaced, newest last: the request text, TARGET,
  # the SNI override and the slot note as they were, and the TARGET the edit wrote. Two edits
  # do that: a followed hop that left the origin, and a Past sends… restore. Both put their
  # request in as one undoable edit, and the editor's undo knows only the text — so without
  # this, undoing a hop brought the old request back, credentials and all, under the FOREIGN
  # target, one `^R` from being sent there. `retarget_stepped` puts TARGET back with the request.
  #
  # Kept as long as the editor can still undo to it: only a load that resets the editor's own
  # undo stack clears it (`fresh_panes`). Capped like that stack (`TextArea`'s 100 steps); a
  # record undo can no longer reach is inert, since it is consulted only when the text is again
  # the request it holds and TARGET is still the one its edit wrote.
  RETARGET_UNDO_CAP = 100
  @retarget_undo = [] of {String, String, String, String?, String}
  # The same for redo: what each undone retarget had put in, and the TARGET its undo left.
  @retarget_redo = [] of {String, String, String, String?, String}

  # Did a followed hop withhold the slot for the origin TARGET names now?
  def redirect_slot_withheld? : Bool
    (t = @redirect_slot_off) ? t == @target : false
  end

  # Is the response in the pane a redirect this tab can take a hop off? An HTTP tab whose last
  # answer is a followed 3xx with a `Location` — the verb's availability gate. Whether the hop
  # can be BUILT (an unsafe or token-bearing `Location`, a hex buffer in the way) is
  # `redirect_hop`'s to say, with a reason.
  def redirect_followable? : Bool
    return false if ws_mode? || @grpc_mode || @field_list_mode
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
    if why = field_list_refusal
      return why
    end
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
    unless sent[2] == @http2 && sent[5] == @http3 && sent[4] == sni_override
      return "the transport (HTTP version or SNI) changed since this response — send again first"
    end
    nil
  end

  # Put `hop` into the tab: its request in the editor as ONE undoable edit (`replace_all`, as
  # Past sends… restores one), and — when it left the origin — its origin in TARGET with the SNI
  # override cleared on a change of host (both put back when that edit is undone,
  # `retarget_stepped`). A same-origin hop keeps TARGET as typed, tokens and
  # all. `slot_withheld` says this hop goes without the session slot, which later presses on
  # the same TARGET keep (`redirect_slot_withheld?`).
  def apply_redirect_hop(hop : Repeater::Redirect::Hop, note : String?, slot_withheld : Bool = false) : Nil
    if hop.cross_origin
      before = retarget_state
      @target = hop.origin_target
      record_retarget(before)
      @tcx = @target.size
      @target_field = :url
      unless (sent = @sent_request) && same_dial_host?(sent[0], hop.host)
        @sni = ""
        @scx = 0
      end
    end
    # Built from the request as it was sent, so its `§` are what they were in that send.
    replace_with_sent(String.new(hop.request), @sent_request ? @sent_markers : @markers_declared)
    @dirty = true
    @redirect_note = note
    @redirect_slot_off = slot_withheld ? @target : nil
  end

  # The request and where it goes, as an edit that retargets the tab is about to replace them.
  def retarget_state : {String, String, String, String?}
    {request_text, @target, @sni, @redirect_slot_off}
  end

  # Remember `before` for `retarget_stepped`, when the edit that followed it moved TARGET.
  def record_retarget(before : {String, String, String, String?}) : Nil
    return if before[1] == @target
    @retarget_undo << {before[0], before[1], before[2], before[3], @target}
    @retarget_undo.shift if @retarget_undo.size > RETARGET_UNDO_CAP
    @retarget_redo.clear
  end

  # What an undo or redo in the request pane is about to leave, or nil when no recorded edit
  # retargeted the tab. The first undo after a new edit has nothing to redo to yet, and neither
  # do the records of an older line of edits.
  private def retarget_left(ed : TextArea, redo : Bool) : {String, String, String, String?}?
    @retarget_redo.clear unless ed.redoable?
    retarget_state unless (redo ? @retarget_redo : @retarget_undo).empty?
  end

  # After an undo in the request pane, BEFORE anything else rewrites the text (the
  # Content-Length reflection would, when a `$ENV` value in the body changed since): when the
  # undo stepped back over an edit that retargeted the tab — the text is the request that edit
  # replaced and TARGET is still the one it wrote — TARGET, the SNI override and the slot note
  # go back with it, so the request and where it goes are again the pair the operator had. The
  # newest record that fits is taken and everything above it dropped; a TARGET edited since, or
  # text that is no recorded request, is left alone. A redo walks the same way from what the
  # undo `left`, so the request and its TARGET come back together too.
  private def retarget_stepped(left : {String, String, String, String?}, redo : Bool) : Nil
    from, to = redo ? {@retarget_redo, @retarget_undo} : {@retarget_undo, @retarget_redo}
    text = request_text
    at = from.rindex { |r| r[4] == @target && r[0] == text } || return
    _, target, sni, slot_off, _ = from[at]
    from.truncate(0, at)
    to << {left[0], left[1], left[2], left[3], target}
    @target = target
    @tcx = @target.size
    @sni = sni
    @scx = @sni.size
    @redirect_slot_off = slot_off
    @redirect_note = nil
  end

  # A fresh load resets the editor's undo stack, so no recorded request can come back.
  def forget_redirect_chain : Nil
    @redirect_slot_off = nil
    @retarget_undo.clear
    @retarget_redo.clear
  end

  private def same_dial_host?(target : String, host : String) : Bool
    _, h, _ = Repeater::FlowRequest.dial_target(target)
    h.compare(host, case_insensitive: true) == 0
  rescue Repeater::FlowRequest::DialTargetError
    false
  end
end
