require "./overlay"
require "./note_detail_overlay"
require "../display_columns"
require "../smuggling_confirm"

module Gori::Tui
  # What the smuggling confirm check saw: the verdict, and what a normal request got before and
  # after the attack. `Enter` saves the verdict to the finding and `r` opens the deciding pair in
  # the Repeater; both are the open-site's `on_commit` / `on_close`, which read `action`.
  class SmugglingReportOverlay < Overlay
    enum Action
      Save
      Repeater
    end

    MAX_W = 72
    MIN_W = 56
    MIN_H =  5
    # How long the card must have been on screen before it takes a key other than Esc. It opens
    # on its own when the check ends, so a key meant for the pane below may be on its way.
    ARM_AFTER = 400.milliseconds

    getter report : SmugglingConfirm::Report
    getter action : Action? = nil
    @flash : String? = nil
    @drawn_at : Time::Instant? = nil

    def initialize(@report, @arm_after : Time::Span = ARM_AFTER)
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::SmugglingReport
    end

    def title : String
      "SMUGGLING"
    end

    def shortcut_hints : HintRow
      row = HintRow.new
      @flash.try { |flash| row.feedback(flash) }
      row.enter("Save to finding", :essential) if savable?
      row.add("r", "Open in Repeater") if @report.attack
      row.add("y", "Copy", :secondary)
      row.escape("Close")
      row
    end

    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      false
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      @flash = nil
      return :cancel if ev.key.escape?
      return :stay unless armed?
      return savable? ? pick(Action::Save) : :cancel if ev.key.enter?
      return :stay if ev.ctrl? || ev.alt?
      case ev.char
      when 'r' then return pick(Action::Repeater) if @report.attack
      when 'y'
        Clipboard.copy(@report.lines.join('\n'))
        @flash = "copied"
      end
      :stay
    end

    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      box.nil? || !box.contains?(mx, my) ? :cancel : :stay
    end

    private def armed? : Bool
      @drawn_at.try { |at| Time.instant - at >= @arm_after } || false
    end

    private def pick(action : Action) : Symbol
      @action = action
      :commit
    end

    private def savable? : Bool
      !@report.verdict.severity.nil?
    end

    # --- rendering ---
    private def card_title : String
      "SMUGGLING #{@report.target.technique.label} · #{@report.verdict.title}"
    end

    private def prose(width : Int32) : Array({String, Color})
      lines = NoteDetailOverlay.wrap_text(@report.summary, width).map { |line| {line, verdict_color} }
      @report.note.try do |note|
        NoteDetailOverlay.wrap_text(DisplayColumns.display_safe(note), width).each { |line| lines << {line, Theme.muted} }
      end
      lines
    end

    private def table_width : Int32
      SmugglingConfirm::Report.table(@report.rows).max_of? { |cells| Screen.display_width(cells.join) + 3 } || 0
    end

    def overlay_box(area : Rect) : Rect?
      w = {table_width + 4, 60}.max.clamp(MIN_W, MAX_W)
      rows = @report.rows
      area.card?(w, prose({w, area.w}.min - 4).size + (rows.empty? ? 0 : rows.size + 2) + 2, MIN_W, MIN_H)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area) || return Overlay.too_small(screen, area, "the result needs a larger window")
      Frame.card(screen, box, card_title, border: Theme.border_focus)
      Frame.border_meta(screen, box, card_title, DisplayColumns.display_safe(@report.target.authority), bg: Theme.panel)
      y = box.y + 1
      prose(box.w - 4).each do |(line, color)|
        break if y >= box.bottom - 1
        screen.text(box.x + 2, y, line, color, Theme.panel, width: box.w - 4)
        y += 1
      end
      draw_table(screen, box, y + 1)
      @drawn_at ||= Time.instant
    end

    private def draw_table(screen : Screen, box : Rect, y : Int32) : Nil
      hits = @report.rows.map(&.hit)
      SmugglingConfirm::Report.table(@report.rows).each_with_index do |(who, normal, after), i|
        break if y + i >= box.bottom - 1
        hit = i > 0 && hits[i - 1]
        x = screen.text(box.x + 2, y + i, who, i == 0 ? Theme.muted : Theme.text, Theme.panel)
        x = screen.text(x, y + i, normal, Theme.muted, Theme.panel)
        room = box.right - 2 - x
        screen.text(x, y + i, after, i == 0 ? Theme.muted : (hit ? verdict_color : Theme.text), Theme.panel,
          hit ? Attribute::Bold : Attribute::None, width: room) if room > 0
      end
    end

    private def verdict_color : Color
      case @report.verdict
      in .confirmed?                    then Theme.red
      in .connection_only?              then Theme.yellow
      in .inconclusive?                 then Theme.yellow
      in .pipelining?, .not_reproduced? then Theme.text
      end
    end
  end
end
