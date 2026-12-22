require "./screen"
require "./theme"
require "./frame"
require "./text_field"
require "./picker_overlay"
require "./note_detail_overlay"
require "../saml"

module Gori::Tui
  # SAML ATTACKS: the signature-bypass variants of a Repeater tab's SAML response (`Saml.attacks`).
  # The NameID field names the user the forged copy claims, as `--name-id` and MCP `name_id` do.
  # A variant that does not fit is dimmed, says why, and cannot be picked. What the pick does is
  # the open-site's `on_commit`.
  class SamlAttackPicker < PickerOverlay
    LABEL    = "NameID"
    NAME_W   = 25 # the widest variant name and its gap
    LIST_TOP =  3 # NameID, divider
    NOTE_H   =  2 # the selected variant's note, wrapped
    MAX_W    = 96
    MIN_W    = 44
    MIN_LIST =  1
    # A note can quote a NameID of any length; the status row shows less than this.
    STATUS_MAX = 200
    FOOTER     = "Replaces DECODED. Undo brings the original back."
    NEXT       = "Built from the original. Undo returns the variant in DECODED now."
    REPLACES   = "Built from the original. Your edits are replaced; undo returns them."
    KEEP_USER  = "empty keeps the original user"

    getter attacks = [] of Saml::Attack
    # Why there is nothing to pick, in place of the list.
    getter error : String?

    def initialize(@source : RepeaterView::SamlAttackSource)
      @field = TextField.new(@source.name_id)
      @stale = false
      rebuild
      if last = @source.last
        @selected = @attacks.index(&.name.==(last)) || 0
      end
    end

    # As typed, spaces included: it is the operator's payload.
    def name_id : String
      @field.value
    end

    def selected_attack : Saml::Attack?
      @attacks[@selected]?
    end

    def entry_count : Int32
      @attacks.size
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::SamlAttacks
    end

    def title : String
      "SAML ATTACKS"
    end

    def shortcut_hints : HintRow
      return picker_hints("Use") if selected_attack.nil? || selected_attack.try(&.xml)
      row = HintRow.new
      row.arrows("Select", :primary)
      row.add("Esc", "Cancel", :exit)
      row
    end

    def text_fields : Array(TextField)
      [@field]
    end

    def set_preedit(text : String) : Nil
      @field.set_preedit(text)
    end

    def commit_blocker : String?
      attack = selected_attack
      return @error || "nothing to pick" unless attack
      "does not fit: #{attack.note[0, STATUS_MAX]}" unless attack.xml
    end

    # A paste arrives key by key; build the variants once it is in.
    def batch_ended : Nil
      super
      rebuild if @stale
    end

    # Letters belong to the field, so the list has the arrows and the page keys only.
    def handle_key(ev : Termisu::Event::Key) : Symbol
      key = ev.key
      unless (key.home? || key.end?) && (!name_id.empty? || ev.shift?)
        if outcome = nav_key(ev)
          return outcome unless outcome == :commit
          rebuild if @stale # ↵ in the same batch as the last typed key
          return :commit
        end
      end
      before = name_id
      if @field.handle_edit_key(ev) && name_id != before
        batching? ? (@stale = true) : rebuild
      end
      :stay
    end

    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      if my == box.y + 1
        click_text_field(mx, my)
        return :stay
      end
      rebuild if @stale # a press in the same batch as the last typed key
      super
    end

    private def rebuild : Nil
      @stale = false
      @error = nil
      @attacks = Saml.attacks(@source.xml, name_id.empty? ? nil : name_id)
    rescue ex : Gori::Error
      @attacks = [] of Saml::Attack
      message = ex.message || "cannot build SAML variants"
      message += ". The Redirect binding signs the URL, not the XML." if @source.redirect
      @error = message
    end

    # --- geometry ------------------------------------------------------------------------------
    # The whole body height when it is short: 80×24 leaves 18 rows, and the card wants 17.
    def overlay_box(area : Rect) : Rect?
      w = {area.w - 4, MAX_W}.min
      h = {area.h, LIST_TOP + Saml::ATTACK_NAMES.size + 1 + NOTE_H + 2}.min
      return nil if w < MIN_W || h < LIST_TOP + MIN_LIST + 1
      area.center(w, h)
    end

    # The note block goes first when the card is short: a list of one row picks nothing.
    private def note_rows(box : Rect) : Int32
      box.h >= LIST_TOP + 4 + 1 + NOTE_H + 2 ? NOTE_H + 2 : 0
    end

    private def list_height(box : Rect) : Int32
      box.h - LIST_TOP - 1 - note_rows(box)
    end

    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - (box.y + LIST_TOP)
      return nil if i < 0 || i >= list_height(box)
      return nil if mx <= box.x || mx >= box.right - 1
      idx = @scroll + i
      idx < entry_count ? idx : nil
    end

    # --- rendering -----------------------------------------------------------------------------
    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area) || return Overlay.too_small(screen, area, "the variants need a larger window")
      Frame.card(screen, box, title, border: Theme.border_focus)
      render_count(screen, box)
      render_field(screen, box)
      Frame.tee_divider(screen, box, box.y + 2)
      if why = @error
        return render_error(screen, box, why)
      end
      list_h = list_height(box)
      ensure_visible(list_h)
      (0...{list_h, entry_count - @scroll}.min).each { |i| render_row(screen, box, box.y + LIST_TOP + i, @scroll + i) }
      render_note(screen, box) if note_rows(box) > 0
    end

    private def render_count(screen : Screen, box : Rect) : Nil
      return if @attacks.empty?
      text = " #{@attacks.count(&.xml)} of #{@attacks.size} fit "
      screen.text(box.right - 2 - text.size, box.y, text, Theme.muted, Theme.panel)
    end

    private def render_field(screen : Screen, box : Rect) : Nil
      x = screen.text(box.x + 2, box.y + 1, "#{LABEL} › ", Theme.accent, Theme.panel)
      w = {box.right - 1 - x, 1}.max
      @field.render(screen, x, box.y + 1, w, true, Theme.text_bright, Theme.panel)
      screen.text(x + 2, box.y + 1, KEEP_USER, Theme.muted, Theme.panel, width: w - 2) if name_id.empty? && @field.preedit.empty?
    end

    private def render_row(screen : Screen, box : Rect, y : Int32, idx : Int32) : Nil
      attack = @attacks[idx]
      active = idx == @selected
      bg = Frame.row_band(screen, box, y, active)
      fits = !attack.xml.nil?
      x = box.x + 3
      screen.text(x, y, attack.name, fits ? (active ? Theme.text_bright : Theme.text) : Theme.muted, bg, width: NAME_W - 1)
      screen.text(x + NAME_W, y, attack.brief, Theme.muted, bg, width: box.right - 2 - x - NAME_W)
    end

    private def render_note(screen : Screen, box : Rect) : Nil
      top = box.bottom - 1 - NOTE_H - 1
      Frame.tee_divider(screen, box, top - 1)
      if attack = selected_attack
        w = box.w - 4
        # Only what the rows can show, and one more: wrapping a word re-measures its rest for
        # every row, seconds a frame for a captured NameID of some thousand wide characters.
        lines = NoteDetailOverlay.wrap_text(attack.note[0, NOTE_H * (w + 1) + 1], w)
        # Past the room, the last line keeps the rest so `Screen#text` can end it with `…`.
        lines = lines.first(NOTE_H - 1) << lines.skip(NOTE_H - 1).join(' ') if lines.size > NOTE_H
        lines.each_with_index { |line, i| screen.text(box.x + 2, top + i, line, Theme.text, Theme.panel, width: w) }
      end
      line, color = case @source.holds
                    in .original? then {FOOTER, Theme.muted}
                    in .variant?  then {NEXT, Theme.muted}
                    in .edited?   then {REPLACES, Theme.yellow}
                    end
      screen.text(box.x + 2, top + NOTE_H, line, color, Theme.panel, width: box.w - 4)
    end

    private def render_error(screen : Screen, box : Rect, why : String) : Nil
      NoteDetailOverlay.wrap_text(why, box.w - 4).first(box.h - LIST_TOP - 1).each_with_index do |line, i|
        screen.text(box.x + 2, box.y + LIST_TOP + i, line, Theme.text, Theme.panel, width: box.w - 4)
      end
    end
  end
end
