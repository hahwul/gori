require "./screen"
require "./theme"
require "./frame"
require "./picker_overlay"

module Gori::Tui
  # HOW to send the marked Repeater sub-tabs: `^R` with two or more marked asks here. A mode the
  # marked set cannot use is dimmed, says why, and cannot be picked. What the pick does is the
  # open-site's `on_commit` (`RepeaterController#repeater_send`).
  class RepeaterSendCard < PickerOverlay
    enum Mode
      Separately
      OneConnection
      AtOnce
      Timing
    end

    # `blocker` is why the mode cannot run on this set, or nil.
    record Row, mode : Mode, key : Char, name : String, detail : String, blocker : String? = nil

    NAME_W =  18 # the widest name and its gap
    MAX_W  = 100
    MIN_W  =  40

    getter rows : Array(Row)
    @drawn = false

    # `target` is where the group goes. `hidden` counts the marked sub-tabs the strip's filter is
    # hiding: the card must say so, because they are sent too.
    def initialize(@count : Int32, @target : String, @rows : Array(Row), selected : Mode = Mode::Separately,
                   @hidden : Int32 = 0)
      @selected = @rows.index { |r| r.mode == selected && r.blocker.nil? } || 0
    end

    def mode : Mode
      @rows[@selected].mode
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::RepeaterSend
    end

    def title : String
      "SEND #{@count} SUB-TABS"
    end

    def shortcut_hints : HintRow
      picker_hints("Send", keys: true)
    end

    def entry_count : Int32
      @rows.size
    end

    def commit_blocker : String?
      row = @rows[@selected]
      row.blocker.try { |why| "#{row.name}: #{why}" }
    end

    # A letter sends on the spot, so a clipboard may not press one.
    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      false
    end

    def handle_key(ev : Termisu::Event::Key) : Symbol
      if outcome = nav_key(ev)
        return outcome == :commit ? send_now : outcome
      end
      return :stay unless (c = ev.char) && !ev.ctrl? && !ev.alt?
      if idx = @rows.index(&.key.==(c.downcase))
        set_selected(idx)
        return send_now
      end
      case c
      when 'j' then move(1)
      when 'k' then move(-1)
      end
      :stay
    end

    # Keys can arrive in the same burst as the `^R` that opened the card. One nobody has seen
    # sends nothing.
    private def send_now : Symbol
      @drawn ? :commit : :stay
    end

    # --- geometry ------------------------------------------------------------------------------
    # The target, the hidden-marks line when there is one, and the divider.
    private def list_top : Int32
      @hidden > 0 ? 4 : 3
    end

    def overlay_box(area : Rect) : Rect?
      widest = {@rows.max_of { |r| 6 + NAME_W + Screen.display_width(r.blocker || r.detail) },
                4 + Screen.display_width(target_line), 4 + hidden_line.size}.max
      w = {area.w - 4, widest + 3, MAX_W}.min
      h = {area.h, list_top + @rows.size + 1}.min
      return nil if w < MIN_W || h < list_top + 2
      area.center(w, h)
    end

    private def list_height(box : Rect) : Int32
      box.h - list_top - 1
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - (box.y + list_top)
      return nil if i < 0 || i >= list_height(box)
      return nil if mx <= box.x || mx >= box.right - 1
      idx = @scroll + i
      idx < entry_count ? idx : nil
    end

    # --- rendering -----------------------------------------------------------------------------
    private def target_line : String
      "→ #{@target}"
    end

    private def hidden_line : String
      @hidden > 0 ? "#{@hidden} of them not on screen: the filter hides them" : ""
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area) || return Overlay.too_small(screen, area, "the send card needs a larger window")
      Frame.card(screen, box, title, border: Theme.border_focus)
      inner = box.w - 4
      screen.text(box.x + 2, box.y + 1, target_line, Theme.text, Theme.panel, width: inner)
      screen.text(box.x + 2, box.y + 2, hidden_line, Theme.yellow, Theme.panel, width: inner) if @hidden > 0
      Frame.tee_divider(screen, box, box.y + list_top - 1)
      list_h = list_height(box)
      ensure_visible(list_h)
      (0...{list_h, entry_count - @scroll}.min).each { |i| render_row(screen, box, box.y + list_top + i, @scroll + i) }
      @drawn = true
    end

    private def render_row(screen : Screen, box : Rect, y : Int32, idx : Int32) : Nil
      row = @rows[idx]
      active = idx == @selected
      bg = Frame.row_band(screen, box, y, active)
      ready = row.blocker.nil?
      name = ready ? (active ? Theme.text_bright : Theme.text) : Theme.muted
      x = box.x + 3
      screen.text(x, y, row.key.to_s, ready ? Theme.accent : Theme.muted, bg, Attribute::Bold)
      screen.text(x + 3, y, row.name, name, bg, width: NAME_W - 1)
      screen.text(x + 3 + NAME_W, y, row.blocker || row.detail, Theme.muted, bg, width: box.right - 2 - x - 3 - NAME_W)
    end
  end
end
