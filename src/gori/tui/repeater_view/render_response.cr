# Drawing the RESPONSE column: its chrome, the WebSocket handshake card, the body (styled per
# visible line, gutter, selection, search), the transcript forms, the whitespace reveal and the
# diff. Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # The RESPONSE pane's top-border chrome: the right-aligned latency·size of the last send,
  # followed by the views that are ON (`diff`, `hex`, `pretty`, `unicode`). It used to carry a
  # keyed chip per toggle (` ⇧D:DIFF  ^X:HEX  p:PRETTY `) whether or not it was lit, so a
  # half-width pane spent twenty cells on keys before saying anything about the response. The
  # border now states what is showing; the keys are the pane's footer's (`body_hint`).
  private def render_response_chrome(screen : Screen, rect : Rect) : Nil
    chips_end = rect.x + 12 # clear of the " RESPONSE " title
    # The right-anchored read-outs chain leftwards from the corner: latency·size + the lit
    # views, then the ⚠ for a cut-short body, then the frozen-copy marker.
    right = if resending?
              draw_resending(screen, rect, chips_end)
            elsif result = shown_result
              draw_response_meta(screen, rect, result, chips_end)
            elsif (states = response_states).empty?
              rect.right - 1
            else
              Frame.border_meta(screen, rect, "", states.join(" · "), min_x: chips_end + 1) || rect.right - 1
            end
    draw_frozen_marker(screen, rect, right, chips_end)
  end

  # A send is out and the pane still holds the answer before it. An event stream that has begun
  # is the new answer (`@live_result`).
  private def resending? : Bool
    @inflight && @live_result.nil? && !@result.nil?
  end

  # The border while a send is out: the latency and size of the answer before it would read as
  # the new one's. The status line says "sending…" too, but the next key clears that.
  private def draw_resending(screen : Screen, rect : Rect, chips_end : Int32) : Int32
    clock = "sending #{Fmt.ago(@inflight_since)}"
    full = "#{clock} · previous answer"
    [([full] + response_states).join(" · "), full, clock].each do |meta|
      x = Frame.border_meta(screen, rect, "", meta, fg: Theme.yellow, min_x: chips_end + 1)
      return x if x
    end
    rect.right - 1
  end

  # The response views that are ON, as the border names them. Unicode decode counts only
  # while the plain response is visible and the JSON formatter found escaped codepoints.
  private def response_states : Array(String)
    resp_plain = !@resp_hex && @resp_mode != :diff
    states = [] of String
    states << "diff" if !@resp_hex && @resp_mode == :diff
    states << "hex" if @resp_hex
    states << "pretty" if resp_plain && !@reveal && resp_pretty_applied?
    states << "unicode" if resp_plain && resp_unicode_decoded?
    states << "reflected" if reflect_marks
    states
  end

  private def send_label : String
    return "Ctrl+R" unless registry = @menu_registry
    Shortcut.label(registry, "repeater.send") || "(unbound)"
  end

  # The empty RESPONSE pane. While a send is in flight it says so, with the clock, and names
  # Stop only when Stop can end it (`RepeaterController#stoppable?`: an HTTP/gRPC send holds a
  # live sink) and has not been pressed yet. It cannot say a dribbling head arrived: the sink sees a head only for an event
  # stream (`Repeater::LiveBody#open`).
  private def not_sent_hint : String
    return "— not sent yet — press #{send_label} to send —" unless @inflight
    stop = @live.try { |l| !l.stopped? } ? Hotkeys.expand_menu_paths(@menu_registry, " · {space:repeater.stop} stops it") : ""
    "— sending… #{Fmt.ago(@inflight_since)}#{stop} —"
  end

  # The pane after the operator stopped a send before any response head arrived.
  STOPPED_LINE = "— stopped before any response arrived —"

  # The latency·size read-out and the ⚠ beside it; answers where the next read-out to the
  # left must END. `min_x:` because this border's left stop is the CHIP cluster, not the
  # title.
  #
  # The ⚠ is a persistent amber marker for a response that was cut short (the body the
  # origin sent is incomplete) — the transient send toast scrolls away. Chained off where
  # the meta actually landed; when the meta did not fit there is nothing to hang it on, and
  # the row is already too tight to carry it.
  private def draw_response_meta(screen : Screen, rect : Rect, result : Repeater::Result, chips_end : Int32) : Int32
    meta = ([result_meta(result)] + response_states).join(" · ")
    meta_x = Frame.border_meta(screen, rect, "", meta, min_x: chips_end + 1)
    return rect.right - 1 unless meta_x
    return meta_x unless result.incomplete?
    warn = "⚠ incomplete"
    warn_x = meta_x - warn.size - 2
    # No room for the ⚠: nothing shorter may take its place — a marker about a copy must
    # not outrank the warning that the body in front of the operator is cut short.
    return chips_end unless warn_x > chips_end + 1
    screen.text(warn_x, rect.y, warn, Theme.yellow, Theme.bg)
    warn_x
  end

  # `1.0ms · 23B`, or the latency alone for a send that got no response.
  private def result_meta(result : Repeater::Result) : String
    total = (result.head.size + (result.body.try(&.size) || 0)).to_i64
    return Fmt.dur(result.duration_us) if total == 0
    "#{Fmt.dur(result.duration_us)} · #{Fmt.size(total)}"
  end

  # `frozen ×N` (#1038), in the hue the Issues detail badges a FROZEN row with, ending at
  # `right`. Drawn even with no result on the pane — a tab reopened after a restart has its
  # response restored, but a copy taken from it is a fact about the tab, not about the
  # current response. Dropped whole when it would run into the chips, like the ⚠.
  private def draw_frozen_marker(screen : Screen, rect : Rect, right : Int32, chips_end : Int32) : Nil
    mark = frozen_marker || return
    mark_x = right - Screen.draw_width(mark) - 2
    screen.text(mark_x, rect.y, mark, Theme.syn_header, Theme.bg) if mark_x > chips_end + 1
  end

  private def frozen_marker : String?
    @frozen_count > 0 ? "frozen ×#{@frozen_count}" : nil
  end

  # The HANDSHAKE RESPONSE card's one read-out row: the frozen-copy marker (#1038) and the
  # latency share it, because a WebSocket tab's frozen exchange IS this handshake. nil when
  # there is neither, so the border stays clean.
  private def handshake_meta : String?
    parts = [] of String
    frozen_marker.try { |m| parts << m }
    @result.try { |r| parts << result_meta(r) }
    parts.empty? ? nil : parts.join(" · ")
  end

  # The GRPC RESPONSE transcript's title, and where a chip cluster may start on its border:
  # past `Frame.card`'s " TITLE " (drawn from rect.x + 2) plus a column of air. ONE derivation,
  # read by the draw below and by `chrome_hit` — a chip drawn at one x and hit-tested at
  # another is a dead cell, which is the defect the WS ` KEY ` chip had.
  GRPC_TITLE = "GRPC RESPONSE"

  private def grpc_chip_x(rect : Rect) : Int32
    rect.x + 2 + Screen.draw_width(" #{GRPC_TITLE} ") + 1
  end

  # The chip's own label — the toggle names what `p` WILL do, `lit` (the same `@pretty`) the
  # state it is in. A method rather than a literal in each place for the reason `grpc_chip_x`
  # is one: the draw and the hit-test must not be able to disagree about its width.
  private def grpc_chip_label : String
    Frame.badge_text(@pretty ? "TREE" : "BYTES")
  end

  # …and where that chip must STOP. `Frame.chip` does not clip itself and this card is a
  # half-width split pane, so the stop is computed rather than assumed — and it clears the
  # LATENCY meta, not just the '╮'. `render_transcript` drew that meta first and this runs
  # after it, so an un-cleared chip would silently overpaint the duration of the send the
  # operator just made.
  #
  # The THIRD half of the one derivation, and the one that was missing: `chrome_hit` used to
  # pass its own `rect.right - 1` while claiming to share this draw's stop. Below ~64 columns
  # that difference is a live ` p:` region sitting on the duration text, and below ~56 one
  # sitting on a border where the draw painted nothing at all.
  private def grpc_chrome_limit(rect : Rect) : Int32
    if d = @result.try(&.duration_us)
      Frame.border_meta_x(rect, Fmt.dur(d)) # the meta's own left edge, padding included
    else
      rect.right - 1 # keep the corner
    end
  end

  # ` p:tree ` / ` p:bytes ` on the gRPC transcript border. The transcript is the one response
  # pane with no chrome of its own, and PRETTY is now live on it — it picks whether each
  # message payload renders as the schema-less protobuf tree or as a hex preview. A toggle
  # that changes the pane with nothing on screen naming it is how `p` would read otherwise.
  # `d:diff` / `^X:hex` are deliberately absent: neither is reachable in gRPC mode.
  private def render_grpc_chrome(screen : Screen, rect : Rect) : Nil
    label = grpc_chip_label
    x = grpc_chip_x(rect)
    return if x + Screen.draw_width(label) > grpc_chrome_limit(rect)
    Frame.chip(screen, x, rect.y, label, @pretty)
  end

  # The HANDSHAKE RESPONSE card (the 101 head). `active` says this card owns the response read
  # cursor, and it decides two things:
  #
  #   * the ANCHOR. Active, the card scrolls on the shared `@scroll`/`@scroll_sub` and publishes
  #     the metrics the hit-tests and scroll walkers read, so it is navigable like any other
  #     response pane. Inactive, it stays pinned to row 0 with a local layout and publishes
  #     nothing — the transcript owns the cursor then, and clobbering the metrics with this
  #     card's would send every click and wheel notch to the wrong geometry.
  #   * the CHROME. Only the active card paints the caret + selection band; the other one's
  #     cursor coordinates address a different document.
  private def render_ws_handshake(screen : Screen, rect : Rect, focused : Bool, active : Bool) : Nil
    return if rect.w < 2 || rect.h < 2
    Frame.card(screen, rect, "HANDSHAKE RESPONSE", bg: Theme.bg, border: Frame.pane_border(focused && active))
    if meta = handshake_meta
      # `rect.x + 22` used to stand in for "HANDSHAKE RESPONSE" — the title's width, copied
      # by hand into a guard that would not follow it if the title ever changed.
      Frame.border_meta(screen, rect, "HANDSHAKE RESPONSE", meta)
    end
    body = rect.inset(1, 1)
    rv = resp_view
    total = rv.total
    gw = Settings.show_gutter ? {Gutter.width(total), body.w}.min : 0
    cw = {body.w - gw, 0}.max
    lit = focused && active
    if active
      @resp_last_h = body.h
      resp_record_metrics(gw, cw)
    end
    return if cw <= 0
    line_text = ->(i : Int32) { resp_line_text(rv, i) }
    sel_spans = active ? resp_sel_spans_if(lit) : nil
    # Active: the shared anchor + wrap memo, so this card can be scrolled and the caret walked
    # through it. Inactive: pinned to row 0 with a local layout, which is what it always did
    # (it is 7 rows showing a 4-5 line head — there is nothing to scroll to).
    rows = active ? resp_rows(cw, body.h, total, line_text) : resp_static_rows(cw, body.h, total, line_text)
    xs = active ? resp_xscroll : 0
    # The search band's whole-line scan, kept per pane across rows and frames (a wrapped line
    # can fill the pane) — `Wrap::SearchMemo`.
    searching = resp_searching?
    rows.each_with_index do |vr, i|
      y = body.y + i
      draw_resp_gutter(screen, body.x, y, gw, vr, lit)
      # slice_chars is the identity for a row that IS the whole line, so an unwrapped
      # handshake header costs nothing extra.
      shown = Highlight.slice_chars(styled_resp_line(rv, vr.li), vr.a, vr.b)
      shown = Highlight.slice_left(shown, xs) if xs > 0
      Highlight.draw(screen, body.x + gw, y, shown, width: cw)
      next unless active
      text = line_text.call(vr.li)
      paint_resp_line_chrome(screen, body.x + gw, y, vr.li, text, lit, sel_spans, vr.a, vr.b,
        clip_x: body.x + gw, clip_w: cw)
      next unless searching
      Wrap.mark_search(screen, body.x + gw, y, text, vr.a, vr.b, @search_hl, body.x + gw + cw, xoff: xs, memo: @resp_search_memo)
    end
    return unless active
    Frame.scroll_gauge(screen, body, total, @scroll, lit) { |pos| seek_response(pos.top) }
    Frame.more_below(screen, body, lit) if @resp_more_below
  end

  private def seek_response(top : Int32) : Nil
    # A scrollbar seek is in logical lines. Focus the pane before testing
    # navigability so wrapped text never takes the visual-row scroll path.
    focus_pane(:response) unless @focus == :response
    if resp_navigable?
      if resp_wrap? && @resp_last_cw > 0
        size, drawn_at, _ = resp_drawn_source
        @scroll, @scroll_sub = Wrap.scroll_anchor(top, size, @resp_last_h, resp_layout_fn(@resp_last_cw, drawn_at))
      else
        @scroll, @scroll_sub = top, 0
      end
      @resp_cursor.scroll_without_selecting { resp_scroll_view(0) }
    else
      scroll(top - @scroll)
    end
  end

  private def render_response(screen : Screen, rect : Rect, focused : Bool) : Nil
    return if rect.w < 2 || rect.h < 2
    @resp_more_below = false
    if ws_mode?
      handshake_rect, transcript_rect = ws_resp_split(rect)
      on_handshake = @resp_pane == :handshake
      render_ws_handshake(screen, handshake_rect, focused, active: on_handshake)
      # A live session (#1630) names its state in the card title; a scripted transcript keeps
      # the plain one.
      title = if ws_session_active?
                ws_connected? ? "TRANSCRIPT  ● open #{ws_open_duration_label}" : "TRANSCRIPT  ✗ closed"
              else
                "TRANSCRIPT"
              end
      render_transcript(screen, transcript_rect, focused, title, ws_transcript_lines,
        @ws_result.try(&.duration_us), active: !on_handshake)
      return
    end
    if @grpc_mode
      render_transcript(screen, rect, focused, "GRPC RESPONSE", grpc_transcript_lines, @result.try(&.duration_us))
      render_grpc_chrome(screen, rect)
      return
    end
    Frame.card(screen, rect, "RESPONSE", bg: Theme.bg, border: Frame.pane_border(focused))
    render_response_chrome(screen, rect)
    body = rect.inset(1, 1)
    if @resp_hex
      render_resp_hex(screen, body)
    elsif @resp_mode == :diff
      render_diff(screen, body, focused)
    elsif @reveal && (rl = reveal_lines)
      render_reveal(screen, body, rl, focused)
    else
      render_response_body(screen, body, focused)
    end
    draw_response_border(screen, rect, body, focused)
  end

  # What rides the frame once the rows are drawn: the reflected-value readout, the scroll gauge
  # and, at the right of the bottom border, the mark for rows below the pane.
  private def draw_response_border(screen : Screen, rect : Rect, body : Rect, focused : Bool) : Nil
    right = @resp_more_below ? body.right - Frame::MORE_BELOW.size : rect.right - 2
    reflect_marks.try(&.draw_readout(screen, rect.bottom - 1, rect.x + 2, right, focused ? {@resp_cursor.cy, @resp_cursor.cx} : nil))
    Frame.scroll_gauge(screen, body, resp_line_count, @scroll, focused) { |pos| seek_response(pos.top) }
    Frame.more_below(screen, body, focused) if @resp_more_below
  end

  private def render_resp_hex(screen : Screen, body : Rect) : Nil
    if b = resp_hex_bytes
      cols = HexView.cols(body.w)
      @scroll = @scroll * @resp_hex_cols // cols # a resize keeps the same bytes on top
      @resp_hex_cols = cols
      if @resend_unsettled
        @resend_unsettled = false
        @scroll = @scroll.clamp(0, {HexView.rows(b.size, cols) - body.h, 0}.max)
      end
      HexView.render(screen, body, b, @scroll)
    elsif result = shown_result
      stopped = @result_stopped && result.head.empty?
      msg = stopped ? STOPPED_LINE : result.error ? "repeater error: #{result.error}" : "— no response —"
      color = result.error && !stopped ? Theme.red : Theme.muted
      screen.text(body.x, body.y, msg, color)
    else
      screen.text(body.x, body.y, not_sent_hint, Theme.muted)
    end
  end

  # Shared windowed renderer for the WS / gRPC transcript panes (a list of
  # {text, colour} rows, scrolled by @scroll). `dur_us` rides the top border.
  #
  # `active` is only ever false for the WS transcript while the HANDSHAKE RESPONSE card above
  # it owns the cursor — gRPC fills the whole column and is always
  # active. It gates the same two things it gates on the handshake card: the shared anchor +
  # published metrics, and the caret/selection chrome. Both cards render every frame, so
  # whichever one wrote the metrics LAST would otherwise win regardless of which one the
  # cursor is actually on.
  private def render_transcript(screen : Screen, rect : Rect, focused : Bool,
                                title : String, lines : Array({String, Color}), dur_us : Int64?,
                                active : Bool = true) : Nil
    lit = focused && active
    Frame.card(screen, rect, title, bg: Theme.bg, border: Frame.pane_border(lit))
    # The frozen-copy marker (#1038) shares the one read-out row with the latency, as it does
    # on the handshake card: a gRPC tab can be frozen too, and the branch that draws
    # it must say so.
    parts = [] of String
    frozen_marker.try { |m| parts << m }
    dur_us.try { |d| parts << Fmt.dur(d) }
    Frame.border_meta(screen, rect, title, parts.join(" · ")) unless parts.empty?
    body = rect.inset(1, 1)
    return if body.h <= 0
    if lines.empty?
      screen.text(body.x, body.y, not_sent_hint, Theme.muted)
      return
    end
    gw = Settings.show_gutter ? {Gutter.width(lines.size), body.w}.min : 0
    cw = {body.w - gw, 0}.max
    if active
      @resp_last_h = body.h
      resp_record_metrics(gw, cw)
    end
    return if cw <= 0
    sel_spans = active ? resp_sel_spans_if(lit) : nil
    line_text = ->(i : Int32) { lines[i][0] }
    rows = active ? resp_rows(cw, body.h, lines.size, line_text) : resp_static_rows(cw, body.h, lines.size, line_text)
    xs = active ? resp_xscroll : 0
    searching = resp_searching?
    # Unstyled response lines are the captured body, drawn with `screen.text`.
    screen.verbatim do
      rows.each_with_index do |vr, i|
        text, color = lines[vr.li]
        y = body.y + i
        draw_resp_gutter(screen, body.x, y, gw, vr, lit)
        shown = text[vr.a...vr.b]
        shown = Highlight.slice_left_text(shown, xs) if xs > 0
        screen.text(body.x + gw, y, shown, color, width: cw)
        next unless active
        paint_resp_line_chrome(screen, body.x + gw, y, vr.li, text, lit, sel_spans, vr.a, vr.b,
          clip_x: body.x + gw, clip_w: cw)
        next unless searching
        Wrap.mark_search(screen, body.x + gw, y, text, vr.a, vr.b, @search_hl, body.x + gw + cw, xoff: xs, memo: @resp_search_memo)
      end
    end
    return unless active
    Frame.scroll_gauge(screen, body, lines.size, @scroll, lit) { |pos| seek_response(pos.top) }
    Frame.more_below(screen, body, lit) if @resp_more_below
  end

  # Windowed render of revealed (whitespace-visible) response lines.
  private def render_reveal(screen : Screen, rect : Rect, lines : Array(String), focused : Bool) : Nil
    total = lines.size
    @resp_last_h = rect.h
    gw = Settings.show_gutter ? {Gutter.width(total), rect.w}.min : 0
    cw = {rect.w - gw, 0}.max
    resp_record_metrics(gw, cw)
    return if cw <= 0
    sel_spans = resp_sel_spans_if(focused)
    # Reveal substitutes a 1-column marker for every control char (tab → '→', CR → '␍'),
    # which is exactly what `Screen.grapheme_cols` already scores them, so the wrap of the
    # RAW line and the wrap of the revealed line are the same break — no second layout.
    rows = resp_rows(cw, rect.h, total, ->(i : Int32) { lines[i] })
    xs = resp_xscroll
    searching = resp_searching?
    rows.each_with_index do |vr, i|
      y = rect.y + i
      line = lines[vr.li]
      draw_resp_gutter(screen, rect.x, y, gw, vr, focused)
      # `last` only on the row that actually ends the line — the ␊ marker belongs at the
      # true end of the line, not at every wrap break inside it.
      eol = vr.b >= line.size && vr.li < total - 1
      styled = Reveal.styled(line[vr.a...vr.b], eol, cw + xs)
      styled = Highlight.slice_left(styled, xs) if xs > 0
      Highlight.draw(screen, rect.x + gw, y, styled, width: cw)
      paint_resp_line_chrome(screen, rect.x + gw, y, vr.li, line, focused, sel_spans, vr.a, vr.b,
        clip_x: rect.x + gw, clip_w: cw, reveal: true)
      next unless searching
      Wrap.mark_search(screen, rect.x + gw, y, line, vr.a, vr.b, @search_hl, rect.x + gw + cw, xoff: xs,
        memo: @resp_search_memo, reveal: true)
    end
  end

  # Revealed response lines, cached + rebuilt only when the response bytes change.
  private def reveal_lines : Array(String)?
    bytes = resp_hex_bytes
    return nil unless bytes
    cached = @reveal_lines
    return cached if cached && @reveal_lines_src == bytes.to_unsafe
    @reveal_lines_src = bytes.to_unsafe
    @reveal_lines = Reveal.lines(bytes)
  end

  # Ceiling on the styled-body memo. A visible window is ~tens of lines, so this covers
  # many screens of local scroll while capping memory on a huge response; on overflow the
  # whole memo is dropped (the next frame re-styles just the visible window — cheap).
  RESP_STYLED_CACHE_CAP = 2048

  # The styled line at absolute index `li`, memoized for BODY lines. Head lines are already
  # materialised (RespView#line_at returns the pre-built array), so they skip the memo.
  private def styled_resp_line(rv : RespView, li : Int32) : Highlight::Line
    return rv.line_at(li) if li < rv.head.size
    if cached = @resp_styled_cache[li]?
      return cached
    end
    @resp_styled_cache.clear if @resp_styled_cache.size >= RESP_STYLED_CACHE_CAP
    @resp_styled_cache[li] = rv.line_at(li)
  end

  # Steady-scroll hot path: only materialises/styles VISIBLE lines. Selection spans
  # are computed once per frame (lazy line_at over the selected range only).
  private def render_response_body(screen : Screen, rect : Rect, focused : Bool) : Nil
    rv = resp_view
    total = rv.total
    @resp_last_h = rect.h
    gw = Settings.show_gutter ? {Gutter.width(total), rect.w}.min : 0
    cw = {rect.w - gw, 0}.max
    resp_record_metrics(gw, cw)
    return if cw <= 0
    sel_spans = resp_sel_spans_if(focused)
    # The wrap is computed on the PLAIN text (`line_text`) and the styled overlay is then
    # sliced to the same char range — Highlight is a 1:1 colour overlay, so one layout
    # describes both and the colours cannot land a column off the glyphs.
    rows = resp_rows(cw, rect.h, total, ->(i : Int32) { resp_line_text(rv, i) })
    xs = resp_xscroll
    searching = resp_searching?
    marks = reflect_marks
    rows.each_with_index do |vr, i|
      li = vr.li
      y = rect.y + i
      need_plain = (focused && resp_navigable? && (li == @resp_cursor.cy || sel_spans)) || searching
      text = need_plain ? resp_line_text(rv, li) : nil
      draw_resp_gutter(screen, rect.x, y, gw, vr, focused)
      row = Highlight.slice_chars(styled_resp_line(rv, li), vr.a, vr.b)
      shown = xs > 0 ? Highlight.slice_left(row, xs) : row
      Highlight.draw(screen, rect.x + gw, y, shown, width: cw)
      marks.try { |m| m.paint(screen, rect.x + gw, y, row, li, vr.a, vr.b, cw, xs) { resp_line_text(rv, li) } }
      paint_resp_line_chrome(screen, rect.x + gw, y, li, text, focused, sel_spans, vr.a, vr.b,
        clip_x: rect.x + gw, clip_w: cw) if text
      if (t = text) && searching
        Wrap.mark_search(screen, rect.x + gw, y, t, vr.a, vr.b, @search_hl, rect.x + gw + cw, xoff: xs, memo: @resp_search_memo)
      end
    end
  end

  # Response-pane gutter: the row number rides the FIRST visual row of a logical row only
  # (Burp style); a continuation gets a blank of the same width so the text column stays
  # put and no stale digits survive there.
  private def draw_resp_gutter(screen : Screen, x : Int32, y : Int32, gw : Int32,
                               vr : Wrap::Row, focused : Bool) : Nil
    return if gw <= 0
    if vr.sub == 0
      Gutter.draw(screen, x, y, vr.li, gw, current: focused && vr.li == @resp_cursor.cy)
    else
      screen.text(x, y, " " * {gw - 1, 0}.max, Theme.muted, width: gw)
    end
  end

  # Selection tint + block caret for ONE drawn row. `rs`/`re` bound the row's slice of the
  # line (the whole line when nothing wrapped), so a selection spanning a wrap break is
  # painted on each row it covers and the caret paints on exactly one of them — the row
  # that STARTS at its column, matching Wrap::Layout#row_of.
  # `clip_x`/`clip_w` bound the pane's visible content column, which the h-scroll offset can
  # push the caret and the tint outside of (0/0 ⇒ no clip, which is what every wrapped row
  # wants — it cannot exceed the width it was laid out at). They are passed rather than
  # derived from `x`, because the diff pane's `x` is the TEXT's start, two columns inside the
  # pane, and clipping there would blank two cells that are on screen.
  private def paint_resp_line_chrome(screen : Screen, x : Int32, y : Int32, li : Int32, line : String,
                                     focused : Bool, sel_spans : Array({Int32, Int32, Int32})? = nil,
                                     rs : Int32 = 0, re : Int32 = -1,
                                     clip_x : Int32 = 0, clip_w : Int32 = 0,
                                     reveal : Bool = false) : Nil
    return unless focused && resp_navigable?
    re = line.size if re < 0
    if spans = sel_spans
      spans.each do |(l, x0, x1)|
        next unless l == li
        a = {x0, rs}.max
        b = {x1, re}.min
        paint_char_span_bg(screen, x, y, line, a, b, Theme.accent_bg, rs, clip_x, clip_w,
          reveal: reveal) if a < b
      end
    end
    return unless li == @resp_cursor.cy
    cx = @resp_cursor.cx.clamp(0, line.size)
    return unless cx >= rs && (cx < re || re >= line.size)
    px = x + Wrap.row_col(line, nil, rs, cx, reveal: reveal) - resp_xscroll
    # Clipped only while the pane is PANNED: with no offset the caret is inside the row by
    # construction, except for an end-of-line caret on a row exactly as wide as the pane —
    # which lands on the border cell and has always been drawn there. Clipping that one
    # unconditionally would trade a caret a column too far right for no caret at all.
    return if resp_xscroll > 0 && clip_w > 0 && (px < clip_x || px >= clip_x + clip_w)
    ch = cx < line.size ? Screen.caret_glyph(line, cx) : ' '
    shown = reveal ? (Reveal.visible_grapheme(ch.to_s) || ch) : ch
    screen.cell(px, y, shown, Theme.bg, Theme.accent_bg)
    screen.cursor(px, y)
  end

  # Selection spans once per frame (lazy line_at; only selected range materialised).
  private def resp_sel_spans_if(focused : Bool) : Array({Int32, Int32, Int32})?
    return nil unless focused && resp_navigable? && @resp_cursor.selection?
    size, line_at = resp_line_source
    @resp_cursor.highlight_spans(size, line_at)
  end

  # The diff pane draws a 2-column "+ "/"- " decoration in front of each line, so the
  # wrapped row is a slice of `full` (decoration + text) while the caret, selection and
  # search all address `text`. The two coordinate systems differ by exactly 2 characters
  # of width 1 each — that constant is the ONLY place they are reconciled, here.
  DIFF_PREFIX_COLS = 2

  private def render_diff(screen : Screen, rect : Rect, focused : Bool) : Nil
    data = diff_lines
    gw = Settings.show_gutter ? {Gutter.width(data.size), rect.w}.min : 0
    cw = {rect.w - gw, 0}.max
    @resp_last_h = rect.h
    resp_record_metrics(gw, cw)
    return if cw <= 0
    sel_spans = resp_sel_spans_if(focused)
    # The pane scrolls in rows of the DECORATED line, so that is what the anchor, the wrap
    # memo and the click inverse all index — `resp_line_source` hands out the bare text,
    # which is 2 columns narrower and would wrap at different offsets. `resp_drawn_source`
    # is the single definition of that; using it here keeps render and hit-testing on one
    # grid instead of two that agree until a line is exactly pane-wide.
    _, decorated, _ = resp_drawn_source
    rows = resp_rows(cw, rect.h, data.size, decorated)
    xs = resp_xscroll
    searching = resp_searching?
    rows.each_with_index do |vr, i|
      d = data[vr.li]
      y = rect.y + i
      color = case d.kind
              when .add? then Theme.green
              when .del? then Theme.red
              else            Theme.muted
              end
      draw_resp_gutter(screen, rect.x, y, gw, vr, focused)
      shown = decorated.call(vr.li)[vr.a...vr.b]
      shown = Highlight.slice_left_text(shown, xs) if xs > 0
      screen.text(rect.x + gw, y, shown, color, width: cw)
      # Re-base the row onto `text`: on the first row the text starts DIFF_PREFIX_COLS in,
      # on a continuation it starts at the pane edge. The h-scroll offset is NOT folded in
      # here — the chrome subtracts it itself, in the decorated line's column space, which is
      # where it was measured.
      tx = rect.x + gw + {DIFF_PREFIX_COLS - vr.a, 0}.max
      ts = {vr.a - DIFF_PREFIX_COLS, 0}.max
      te = {vr.b - DIFF_PREFIX_COLS, 0}.max
      paint_resp_line_chrome(screen, tx, y, vr.li, d.text, focused, sel_spans, ts, te,
        clip_x: rect.x + gw, clip_w: cw)
      # Mark only the line text, so the highlights match what response_search_lines
      # counts (d.text) rather than the diff decoration.
      next unless searching
      Wrap.mark_search(screen, tx, y, d.text, ts, te, @search_hl, rect.x + gw + cw, xoff: xs, memo: @resp_search_memo)
    end
  end

  # Whether a ^F query is live. An empty one frees the memo's whole-line scans (`Wrap::SearchMemo`).
  private def resp_searching? : Bool
    return true unless @search_hl.empty?
    @resp_search_memo.clear
    false
  end
end
