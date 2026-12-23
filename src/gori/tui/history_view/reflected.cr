# The Reflected values view of the detail's response panes: what the response repeats from its
# request (`Gori::Reflections`), drawn by `ReflectMarks`.
# Reopens Gori::Tui::HistoryView (see tui/history_view.cr).
class Gori::Tui::HistoryView
  @reflect_marks : ReflectMarks? = nil
  # The other half's, when a split draws the response beside the focused request.
  @companion_marks : ReflectMarks? = nil

  # The focused pane's marks: nil when the view is off, on a pane that is not a plain response,
  # and while hex or the whitespace view draws other lines than the ones a mark is placed on.
  # Dropped with the detail view.
  private def reflect_marks : ReflectMarks?
    return unless Settings.show_reflected? && @detail && !hex_view?
    dv = detail_view # first: a changed theme or schema drops the marks here
    return if reveal_active?(false, dv)
    @reflect_marks ||= build_reflect_marks(dv)
  end

  private def companion_marks(dv : DetailView) : ReflectMarks?
    return unless Settings.show_reflected?
    @companion_marks ||= build_reflect_marks(dv)
  end

  # Against the request as it went out: ORIGINAL RESP answers that one too, since the edit or
  # rule that changed the response ran after it.
  private def build_reflect_marks(dv : DetailView) : ReflectMarks?
    return unless (head = dv.reflect_head) && (detail = @detail)
    ReflectMarks.for({detail.request_head, detail.request_body}, head, 0, dv.body, dv.head.size, dv.source)
  end

  # On the border under the response. Unsplit, that border already carries the exchange's facts
  # on its left: the summary takes what they leave, and a mark under the caret takes what it
  # needs, down to the status. Split, the response card has a border of its own. The caret names
  # its mark only while the pane holds focus.
  private def render_reflect_readout(screen : Screen, rect : Rect, focused : Bool) : Nil
    caret = focused && detail_navigable? ? {@detail_read.cy, @detail_read.cx} : nil
    unless split_detail?(rect)
      left = @detail.try { |d| detail_stats_line(d).sum { |s| Screen.draw_width(s.text) } } || 0
      reflect_marks.try(&.draw_readout(screen, rect.bottom, rect.x + left + 4, rect.right - 1, caret, over: rect.x + 12))
      return
    end
    card, other = split_focus_cards(rect)
    reflect_marks.try(&.draw_readout(screen, card.bottom - 1, card.x + 2, card.right - 2, caret))
    @companion_marks.try(&.draw_readout(screen, other.bottom - 1, other.x + 2, other.right - 2)) if Settings.show_reflected?
  end
end
