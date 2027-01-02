# The content model behind the response pane: the windowed styled view, the diff lines, the
# per-result caches all of that is memoized in, and the byte→line helpers everything reads
# through. Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # --- content ------------------------------------------------------------

  # Bytes per response hex row, as the last frame drew them.
  @resp_hex_cols : Int32 = HexView::COLS

  # The visible line count of the active response view (drives the scroll bound + the gauge).
  private def resp_line_count : Int32
    if resp_handshake_active?
      {resp_view.total, 1}.max
    elsif ws_mode?
      {ws_transcript_lines.size, 1}.max
    elsif @grpc_mode
      {grpc_transcript_lines.size, 1}.max
    elsif resp_hex_active?
      (bytes = resp_hex_bytes) ? HexView.rows(bytes.size, @resp_hex_cols) : 1
    elsif @resp_mode == :diff
      diff_lines.size
    elsif resp_reveal? && (rl = reveal_lines)
      rl.size
    else
      resp_view.total
    end
  end

  # Windowed response: the head is styled eagerly; the body stays as lazy BodyLines
  # and is styled ONE VISIBLE LINE AT A TIME at render, so a multi-MiB replayed
  # response opens instantly instead of allocating/tokenising every off-screen line.
  # (For the not-sent / error placeholders the whole content is the bounded `head`.)
  # Mirrors the History detail windowing.
  private record RespView,
    head : Array(Highlight::Line),
    body : Highlight::BodyLines,
    kind : Symbol,
    decoded_ranges : Array(Highlight::DecodedRange) = [] of Highlight::DecodedRange,
    trailer : Array(Highlight::Line) = [] of Highlight::Line,
    unicode_escape_count : Int32 = 0,
    # The decoded body `body` was made from, and the line the response head starts on.
    source : Bytes? = nil,
    head_at : Int32 = 0 do
    def total : Int32
      head.size + body.size + trailer.size
    end

    def line_at(i : Int32) : Highlight::Line
      return head[i] if i < head.size
      body_i = i - head.size
      if body_i < body.size
        line = Highlight.body_styled(body[body_i], kind)
        ranges = Highlight.decoded_ranges_for(decoded_ranges, body_i)
        return Highlight.emphasize(line, ranges) unless ranges.empty?
        return line
      end
      trailer[body_i - body.size]
    end

    # Plain text of line `i` for searching — body lines raw (no re-styling).
    def line_text(i : Int32) : String
      return head[i].map(&.text).join if i < head.size
      body_i = i - head.size
      return body[body_i] if body_i < body.size
      trailer[body_i - body.size].map(&.text).join
    end
  end

  # Memoized + dropped only when a new result is applied (reset_result_caches), so
  # a held Repeater tab isn't re-parsed / re-highlighted / re-diffed 20×/sec.
  private def reset_result_caches : Nil
    resp_wrap_reset # the wrap memo describes the OLD rows; a new result replaces them
    drop_resp_view_cache
    @diff_lines_cache = nil
    drop_resp_wire_cache
    @ws_lines_cache = nil
    @grpc_lines_cache = nil
  end

  # The transcript caches bake Theme colours into each row, so a runtime palette
  # switch (Theme.revision bump) must drop them — mirrors resp_view's guard — else
  # the transcript keeps the old theme's colours until the next send.
  # …and on a `.proto` schema being loaded or cleared (#823): the gRPC transcript bakes its
  # rows through whatever lens was in effect, so a descriptor set loaded from the Project pane
  # has to reach the tab already on screen. Same trap, same answer as the theme revision.
  private def drop_transcript_cache_on_theme_change : Nil
    schema_rev = Gori::Protobuf::Schemas.revision
    return if @transcript_rev == Theme.revision && @transcript_schema_rev == schema_rev
    @ws_lines_cache = nil
    @grpc_lines_cache = nil
    @transcript_rev = Theme.revision
    @transcript_schema_rev = schema_rev
  end

  # Drop the styled response view AND the per-line styled-body memo together — the memo
  # holds Lines built from the current view (theme colours + pretty/raw body), so the two
  # MUST move in lockstep. Every site that invalidates the response view goes through here.
  private def drop_resp_view_cache : Nil
    @resp_word_press = nil
    @resp_view_cache = nil
    @reflect_marks = nil # placed on this view's lines
    @resp_styled_cache.clear
    @resp_text_i = -1 # same keying, same hazard — see `resp_line_text`
  end

  @resp_hint : String? = nil

  private def resp_view : RespView
    drop_resp_view_cache if @resp_view_rev != Theme.revision # theme switched → rebuild with new colours
    @resp_view_rev = Theme.revision
    # The empty pane's hint carries a send's clock, so it is part of the key.
    hint = shown_result ? nil : not_sent_hint
    drop_resp_view_cache if hint != @resp_hint
    @resp_hint = hint
    @resp_view_cache ||= begin
      result = shown_result
      @resp_pretty_applied = false
      if !result
        RespView.new([[Highlight::Span.new(hint || not_sent_hint, Theme.muted)]], Highlight::BodyLines.empty, :text)
      elsif !result.ok? && result.head.empty?
        line = @result_stopped ? Highlight::Span.new(STOPPED_LINE, Theme.muted) : Highlight::Span.new("repeater error: #{result.error}", Theme.red)
        RespView.new([[line]], Highlight::BodyLines.empty, :text)
      else
        build_resp_view(result)
      end
    end
  end

  private def build_resp_view(result : Repeater::Result) : RespView
    src = display_body(result.head, result.body)
    # Pretty-print the response body (display only). The DIFF path uses `display_body`
    # directly, so both diff sides stay on the same unformatted bytes.
    pretty = formatted_resp_body(result.head, src)
    @resp_pretty_applied = @pretty && (pretty.try(&.reflowed) || false)
    decoded_ranges = pretty.try(&.decoded_ranges) || [] of Highlight::DecodedRange
    protected_linefeeds = pretty.try(&.protected_linefeeds) || [] of Int32
    win = Highlight.message_windowed(result.head, pretty.try(&.bytes) || src, request: false,
      kind: pretty.try(&.kind), decoded_ranges: decoded_ranges,
      protected_linefeeds: protected_linefeeds)
    count = pretty.try(&.unicode_escape_count) || Pretty.unicode_escape_count(result.head, src)
    head_lines = win.head.dup
    if err = result.error
      head_lines.unshift(Highlight::Line.new)
      head_lines.unshift([Highlight::Span.new("repeater error: #{err}", Theme.red)] of Highlight::Span)
    end
    RespView.new(head_lines, win.body, win.kind, decoded_ranges, resp_unicode_trailer(pretty), count,
      source: src, head_at: head_lines.size - win.head.size)
  end

  private def formatted_resp_body(head : Bytes, src : Bytes?) : Pretty::Result?
    if @pretty
      sse_pretty(head, src) || Pretty.format(head, src, decode_unicode: @decode_unicode)
    elsif @decode_unicode
      Pretty.decode_unicode_json(head, src)
    end
  end

  private def resp_unicode_trailer(pretty : Pretty::Result?) : Array(Highlight::Line)
    return [] of Highlight::Line unless pretty
    return [] of Highlight::Line unless @decode_unicode
    return [] of Highlight::Line unless pretty.unicode_escape_count > 0
    [Highlight::Line.new, [Highlight::Span.new("— #{pretty.note} —", Theme.accent)]]
  end

  private def diff_lines : Array(Repeater::DiffLine)
    @diff_lines_cache ||= begin
      result = @result
      if !(result && result.ok?)
        [Repeater::DiffLine.new(Repeater::DiffKind::Same, "send the request (#{send_label}) to see a diff")]
      elsif !(baseline = diff_baseline)
        [Repeater::DiffLine.new(Repeater::DiffKind::Same, "— first send: resend (#{send_label}) to diff against the previous response —")]
      else
        diff = Repeater::MessageDiff.compare(baseline, Repeater::MessageDiff::Side.decoded(result.head, result.body))
        rows = diff.rows
        # The Comparer tab has always shown this; the Repeater diff tab rendered a CUT diff
        # with nothing to say so, and an empty diff then reads as "the payload changed
        # nothing". Prepended rather than appended: at the cap the row list is long, and a
        # marker at the bottom is the one an operator scrolls past.
        if diff.truncated?
          rows.unshift(Repeater::DiffLine.new(Repeater::DiffKind::Same,
            "— diff truncated to #{Repeater::Diff::MAX_LINES} lines/side; later lines were not compared —"))
        end
        # Same place for the other fact the rows cannot show: they are not the response's lines.
        if note = diff.short_note
          rows.unshift(Repeater::DiffLine.new(Repeater::DiffKind::Same, "— #{note} —"))
        end
        rows
      end
    end
  end

  # What the current response is diffed against: the IMMEDIATELY PREVIOUS
  # send's response, falling back to the original captured response on the first
  # resend of a History-loaded flow. nil → nothing to diff against yet.
  private def diff_baseline : Repeater::MessageDiff::Side?
    if (prev = @prev_result) && prev.ok?
      Repeater::MessageDiff::Side.decoded(prev.head, prev.body)
    elsif @diffable
      @original.try(&.side)
    end
  end

  # Whether there is one, without decoding it.
  private def diff_baseline? : Bool
    @prev_result.try(&.ok?) || (@diffable && !@original.nil?)
  end

  private def build_target(scheme : String, host : String, port : Int32) : String
    Repeater::FlowRequest.build_target(scheme, host, port) # shared with the engine (was duplicated)
  end

  # The captured request as editor text: `FlowRequest.build`'s bytes, the seed every headless
  # surface stores, so only an absolute-form request line is rewritten and a body the capture
  # cap cut is re-framed to a Content-Length over what is left. Seeding the raw bytes put a
  # truncated chunked stream on the wire under its chunked head, and the origin waited for a
  # 0-chunk that no longer exists. A pseudo-header head (`build` refuses it) loads as stored.
  private def origin_form_text(detail : Store::FlowDetail) : String
    String.new(Repeater::FlowRequest.build(detail).bytes)
  rescue Repeater::FlowRequest::PseudoHeaderHead
    String.new(combine(detail.request_head, detail.request_body))
  end

  private def combine(head : Bytes, body : Bytes?) : Bytes
    return head unless body && !body.empty?
    head + body
  end

  # The shared projection (`Repeater::MessageLines`), so the diff tab tells two same-size binary
  # bodies apart by digest instead of reading them as equal (#1162).
  private def message_lines(head : Bytes?, body : Bytes?) : Array(String)
    Repeater::MessageLines.of(head, body, decode: false)
  end

  # A RESPONSE body decoded for display (gzip/deflate/br/zstd + de-chunk), or the
  # raw body when there's nothing to decode. Used only for the read-only response
  # view + diff baseline — NEVER for the request editor / resend bytes, which must
  # stay byte-exact. Decoding the same (head, body) identically keeps the styled
  # and plain response views 1:1 in line count.
  private def display_body(head : Bytes?, body : Bytes?) : Bytes?
    decoded, _ = Proxy::Codec::ContentDecode.decode(head, body)
    decoded || body
  end
end
