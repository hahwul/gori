# `^F` search and goto-line over both panes, plus the display toggles the Runner pushes in
# every frame (whitespace reveal, pretty-print, the per-pane highlight query).
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # ^G go-to-line in the request editor (no-op in hex mode — the TextArea is stale).
  # Pure navigation → does NOT dirty the tab (no content change to persist/lock).
  def goto_request_line(n : Int32, cx : Int32 = 0) : Nil
    return unless @focus == :request && !request_hex?
    req_editor.goto_line(n, cx)
  end

  # ^F search in the request editor: 0-based line indices containing `query`.
  def request_search_lines(query : String) : Array(Int32)
    request_search_hits(query).map(&.[0]).uniq!
  end

  # ^F hits per occurrence as `{line, char index}` (see `Wrap.search_hits`).
  def request_search_hits(query : String) : Array({Int32, Int32})
    return [] of {Int32, Int32} if request_hex?
    req_editor.search_hits(query)
  end

  # ^F find&replace over the request editor. Hex mode is excluded like the search
  # above (the TextArea is stale there, so a write would clobber the real bytes).
  def request_match_count(query : String) : Int32
    return 0 if request_hex?
    req_editor.match_count(query)
  end

  def request_replace_matches(query : String, replacement : String) : Int32
    return 0 if request_hex?
    n = req_editor.replace_matches(query, replacement)
    mark_req_edit if n > 0
    n
  end

  # Whitespace reveal toggle — response renders from raw bytes; the request editor
  # shows within-line whitespace too.
  def reveal=(on : Bool) : Nil
    return if @reveal == on # the controller pushes this every frame; guard so @scroll isn't zeroed each render
    revealed = resp_reveal?
    @reveal = on
    @editor.reveal = on
    @decoded.reveal = on # the decode split's payload editor honours reveal too
    unless @resp_hex || resp_reveal? == revealed
      @scroll = 0 # reveal renders the response from RAW bytes → a different line count; reset like pretty=/x/d
      resp_wrap_reset
    end
    @reveal_lines = nil unless on
  end

  # Pretty toggle feeds `resp_view` AND the gRPC transcript (where it picks the protobuf tree
  # over a hex preview), so a change drops both of those caches — the diff/hex caches are
  # unaffected, pretty touches neither. Change-detected because the runner pushes this every
  # frame. Missing the transcript cache here would leave a gRPC tab showing hex until the next
  # send, with a lit ` p:tree ` chip over it saying otherwise.
  def pretty=(on : Bool) : Nil
    return if @pretty == on
    @pretty = on
    @grpc_lines_cache = nil
    drop_resp_view_cache
    @scroll = 0 # reflow changes the line count → a stale offset could blank the pane (like x/d toggles)
    resp_wrap_reset
  end

  # Decode JSON Unicode escapes in the response body on demand. The original result bytes and
  # the search/copy text remain unchanged.
  def unicode_decoded? : Bool
    @decode_unicode
  end

  def toggle_unicode_decoding : Nil
    @decode_unicode = !@decode_unicode
    drop_resp_view_cache
    @scroll = 0
    resp_wrap_reset
  end

  # ^F highlight, scoped to the searched pane (the Runner picks which).
  def request_search_hl=(q : String) : Nil
    @editor.search_hl = q
    @decoded.search_hl = q
  end

  def response_search_hl=(q : String) : Nil
    @search_hl = q
  end

  # ⇧←/→ used to nudge the response/diff/reveal/transcript pane sideways. There is no
  # sideways any more: every one of those panes soft-wraps, so the content the operator was
  # panning to is already on the next row. The method, its binding and — as of the transcript
  # ←/→ fix — the footer hint that still advertised "⇧←/→ h-scroll" are all gone; ⇧←/→ now
  # extends the read selection by a character, in the transcript as much as in a plain
  # response (see `handle_repeater_response`). Nothing is left to delete.

  # ^G go-to-line in the response pane: scroll so 1-based line `n` is at the top
  # (interpreted in the currently-shown mode — response/diff/hex row). Hex mode has
  # no caret to move; in navigable (cursor-tracked) modes, sync @resp_cursor too —
  # otherwise the first ↑/↓ after the jump moves from the caret's stale pre-jump
  # position instead of the line just jumped to.
  #
  # `cx` is a ^F match's char index: the anchor lands on the VISUAL row holding it (see
  # `HistoryView#goto_detail_line`); ^G passes 0 and lands on the line's first row.
  def goto_response_line(n : Int32, cx : Int32 = 0) : Nil
    if resp_navigable?
      size, line_at = resp_line_source
      return if size <= 0
      cy = (n - 1).clamp(0, size - 1)
      line = line_at.call(cy)
      cx = Wrap.find_jump_cx(line, cx) unless resp_wrap? # too long to pan to: the line start
      @resp_cursor.sync(cy, cx > 0 ? cx.clamp(0, line.size) : 0)
      @scroll = cy
      @scroll_sub = resp_caret_sub
      ensure_resp_visible(@resp_last_h, find: cx > 0) if @resp_last_h > 0 # wrap off: the match mid-pane
    else
      @scroll = (n - 1).clamp(0, {resp_line_count - 1, 0}.max)
    end
  end

  # ^F search in the response pane: 0-based line indices containing `query` in the
  # CURRENTLY-shown mode (response text or diff). Empty in hex mode.
  # Through `resp_line_source`, not a fourth per-mode ladder of its own. That re-derivation
  # had already drifted twice over: it had no REVEAL branch, so searching a whitespace-revealed
  # response scanned the plain lines and returned indices into a document the pane was not
  # showing — and it would have needed a fifth branch for the WS handshake card. One source.
  def response_search_lines(query : String) : Array(Int32)
    response_search_hits(query).map(&.[0]).uniq!
  end

  # ^F hits per occurrence as `{line, char index}` (see `Wrap.search_hits`). An empty query
  # stands for the reflected values while those are marked.
  def response_search_hits(query : String) : Array({Int32, Int32})
    return reflect_marks.try(&.positions) || [] of {Int32, Int32} if query.empty?
    return [] of {Int32, Int32} if resp_hex_active?
    size, line_at = resp_line_source
    Wrap.search_hits(size, query) { |i| Wrap::SearchLine.new(line_at.call(i)) }
  end
end
