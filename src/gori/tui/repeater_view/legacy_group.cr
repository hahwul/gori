# A tab saved with several requests in it, split on a lone `%%%` line (the old send-group
# syntax, `Repeater::LegacyGroup`), and why minimize cannot read this tab as one request.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # The requests an old `%%%` tab holds, or nil for an ordinary tab: `^R` offers to open each one
  # in a sub-tab of its own. Asked only where the pane is one HTTP request as text, and never of a
  # capture whose own body reads like a group — nobody authored that second request.
  def legacy_group : Array(String)?
    return nil if @req_hex_edit || @grpc_mode || ws_mode? || @decode_kind || @field_list_mode
    return nil if @evidence && Repeater::LegacyGroup.group?(@evidence_env_seed)
    Repeater::LegacyGroup.split(@editor.wire_text)
  end

  # Why an action that rewrites the tab as ONE request cannot run on an old `%%%` tab, or nil.
  # `loss` says what it would do to the others.
  private def legacy_group_refusal(loss : String) : String?
    return nil unless n = legacy_group.try(&.size)
    "this tab holds #{n} requests separated by %%%, so #{loss} — #{send_hint} opens each in its own sub-tab"
  end

  # "Minimize request" removes header/cookie/param lines from the plain-text request and
  # re-sends to verify the response is unchanged.
  #
  # Why minimize cannot run on this buffer, or nil (nil = minimizable). Public and NAMED because
  # these are different problems and "not minimizable" answers none of them; the predicate and
  # the sentence are one method, so they cannot drift.
  def minimize_refusal : String?
    return field_list_refusal if @field_list_mode
    if @req_hex_edit || @grpc_mode || ws_mode? || @decode_kind
      return "minimize needs a plain HTTP text request (not hex/gRPC/WS/decode)"
    end
    unless marker_regions.empty?
      return "minimize does not render §…§ markers — clear them first (line removal and chain resolution are ambiguous together)"
    end
    legacy_group_refusal("minimize would read them as one")
  end
end
