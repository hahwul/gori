require "./picker_overlay"
require "./fmt"
require "../store"

module Gori::Tui
  # Saved runs for the active Fuzzer session, and those no session owns. It deliberately reuses
  # OverlayKind::Choice: the shell dispatches through the Overlay object, while the enum only
  # names the modal tier.
  class FuzzRunPicker < PickerOverlay
    record PendingAction, kind : Symbol, id : Int64

    getter rows : Array(Store::FuzzRunRecord)
    getter pending_action : PendingAction?

    def initialize(@rows : Array(Store::FuzzRunRecord))
      @pending_action = nil.as(PendingAction?)
    end

    def key : OverlayKind
      OverlayKind::Choice
    end

    def title : String
      "FUZZ RUN HISTORY"
    end

    def shortcut_hints : HintRow
      row = HintRow.new
      row.arrows("Select") if entry_count > 1
      if selected_row
        row.enter("Load", :essential)
        row.add("d", "Delete")
      end
      row.escape("Cancel")
      row
    end

    def entry_count : Int32
      @rows.size
    end

    def selected_row : Store::FuzzRunRecord?
      @rows[@selected]?
    end

    def arm_load : Bool
      return false unless row = selected_row
      @pending_action = PendingAction.new(:load, row.id)
      true
    end

    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      false
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      case
      when key.escape?  then :cancel
      when key.up?      then move(-1); :stay
      when key.down?    then move(1); :stay
      when page_key(ev) then :stay
      when key.enter?   then :commit
      else                   char_key(ev)
      end
    end

    # The bare letters: j/k walk, `d` deletes the selected saved run (through the shell's
    # confirm — see PendingAction).
    private def char_key(ev : Termisu::Event::Key) : Symbol
      return :stay unless (char = ev.char) && !ev.ctrl? && !ev.alt?
      case char
      when 'j' then move(1)
      when 'k' then move(-1)
      when 'd'
        if row = selected_row
          @pending_action = PendingAction.new(:delete, row.id)
          return :cancel
        end
      end
      :stay
    end

    def overlay_box(area : Rect) : Rect?
      return nil if @rows.empty?
      area.card?(96, {@rows.size + 2, 4}.max, 42, 4)
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - box.y - 1
      return nil if i < 0 || i >= box.h - 2
      return nil if mx <= box.x || mx >= box.right - 1
      idx = @scroll + i
      idx < @rows.size ? idx : nil
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        screen.text(area.x + 1, area.y, "no saved fuzz runs · esc to close", Theme.muted, Theme.bg)
        return
      end
      Frame.card(screen, box, title, border: Theme.border_focus)
      visible = box.h - 2
      ensure_visible(visible)
      visible.times do |i|
        idx = @scroll + i
        break if idx >= @rows.size
        draw_row(screen, box, box.y + 1 + i, @rows[idx], idx == @selected)
      end
    end

    private def draw_row(screen : Screen, box : Rect, y : Int32,
                         row : Store::FuzzRunRecord, active : Bool) : Nil
      bg = Frame.row_band(screen, box, y, active)
      proto = row.proto_label
      # A filtered archive (issue #1240) says so, so a small stored count reads as a policy.
      keep = row.filtered? ? " · keep:#{row.keep}" : ""
      # The result a `condition_met` run tripped on (issue #1270), the row a load lands beside.
      stop = FuzzerView.stop_chip(row.stop_idx)
      # A run no session owns says who saved it and what it was sent to.
      from = row.session_id ? "" : " · #{[row.surface, row.target].compact.join(' ')}"
      label = "##{row.id}  #{row.status.upcase}#{stop} · #{proto} · #{row.mode}#{keep}#{from}"
      # No rule judged it: the short half of `hit_label`, since the label shares the row.
      stats = row.match_rules == false ? "#{row.sent} sent" : row.hit_label
      sx = box.right - 2 - stats.size
      screen.text(box.x + 3, y, label, active ? Theme.text_bright : Theme.text, bg,
        width: {sx - box.x - 4, 1}.max)
      screen.text(sx, y, stats, row.matched > 0 && row.match_rules != false ? Theme.green : Theme.muted, bg)
    end
  end
end
