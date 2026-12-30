require "./screen"
require "./theme"
require "./frame"
require "./picker_overlay"

module Gori::Tui
  # A type-to-filter picker over a tab's sub-tabs — search the open sessions by
  # their chip label / request line, ↑/↓ select, ↵ jump to the chosen one. The
  # structural twin of FlowPicker (in-memory substring filter, IME preedit,
  # selection-follow scroll, mouse hit-test) but lists sub-tabs instead of flows.
  # Generic over any sub-tab strip (only Repeater wires it today).
  #
  # A dumb form object on the Overlay seam: the pick's effect is the injected
  # `on_commit`, so one picker serves both sub-tab search (jump to the session,
  # Runner#subtab_search_open) and the entity-link flow (attach the repeater/fuzz/miner
  # session to an issue or note, opened as a child of LinksOverlay).
  class SubtabPicker < FilterPickerOverlay
    # `index` is the sub-tab's absolute position — the value handed back on commit;
    # `label` is the chip text, `detail` the dim searchable request line. `extra` is
    # searched but never drawn — request/template content far too long for a column
    # (TabController#subtab_search_extras fills it, capped at SEARCH_EXTRA_MAX).
    record Row, index : Int32, label : String, detail : String, extra : String = ""

    # Doubles as `Overlay#title` on purpose: the pre-seam `focus_label` read this field
    # (`@subtab_picker.try(&.title)`), so "FIND SUB-TAB" / "PICK REPEATER" is both the card
    # heading and the focus badge. Intended here — but a field quietly satisfying an
    # abstract method is a real hazard in Crystal (no `override`), so it is spelled out.
    getter title : String
    getter action : String # verb shown in the ↵ hint ("jump" for search, "link" when picking a link target)
    @filtered : SearchRows(Row)

    def initialize(@title : String, @rows : Array(Row), @action : String = "jump")
      @filtered = SearchRows.new(@rows) { |row| "#{row.label} #{row.detail} #{row.extra}".downcase }
    end

    # The absolute sub-tab index of the highlighted row (nil when nothing matches).
    def selected_index : Int32?
      @filtered[@selected]?.try(&.index)
    end

    def entry_count : Int32
      @filtered.size
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::RepeaterSubtab
    end

    # The ↵ verb varies with the open-site ("jump" vs "link").
    def shortcut_hints : HintRow
      picker_hints(@action.capitalize, filter: true)
    end

    # Recompute the visible rows from the precomputed haystacks: every whitespace-
    # separated term must appear (case-insensitive). An all-digit term ("3", or "3:" as
    # the chip spells it) ALSO matches the row whose number it is: the labels had their
    # `N:` stripped (subtab_search_rows), so without this arm the one name every chip
    # advertises was the one string the picker could not find. A widening only — the
    # substring arm still runs, so "8080" keeps matching a port in a request line.
    # Resets the cursor to the top, or to the row a lone number names: `2` finds every tab with
    # a 2 in its URL as well, and `f 2 ↵` has to open tab 2 and not the first of those.
    protected def refilter : Nil
      folded = query.downcase
      terms = folded.split.map { |t| {t, chip_index(t)} }
      @filtered.filter(terms.empty? ? "" : folded, narrow: terms.last?.try(&.[1]).nil?) do |row, hay|
        terms.all? { |(t, n)| n == row.index || contains_term?(hay, t) }
      end
      lone = terms.size == 1 ? terms[0][1] : nil
      @selected = lone.try { |n| @filtered.index { |row| row.index == n } } || 0
      @scroll = 0
    end

    # Chip numbering is decimal, one-based, with no padding or sign.
    # Keep the original spelling for the independent substring match.
    private def chip_index(term : String) : Int32?
      return unless first = term.byte_at?(0)
      return unless '1'.ord <= first <= '9'.ord
      return if term.bytesize > 11
      digits = term.rchop(':')
      return unless digits.to_slice.all? { |b| '0'.ord <= b <= '9'.ord }
      digits.to_i?.try { |n| n - 1 }
    end

    def render(screen : Screen, area : Rect) : Nil
      box, list_top, list_h = render_card(screen, area, @title) || return

      if @filtered.empty?
        list = Rect.new(box.x + 1, list_top, box.w - 2, list_h)
        guide = @rows.empty? ? empty_picker("No open sub-tabs", "Open sub-tabs appear here.") : empty_picker("No matching sub-tabs", "Try a name or number.")
        guide.render(screen, list, bg: Theme.panel)
        return
      end

      each_visible_row(list_top, list_h, @filtered.size) do |ry, ri|
        draw_row(screen, box, ry, @filtered[ri], ri == @selected)
      end
    end

    private def draw_row(screen : Screen, box : Rect, ry : Int32, row : Row, active : Bool) : Nil
      bg = active ? Theme.accent_bg : Theme.panel
      fg = active ? Theme.text_bright : Theme.text
      screen.fill(Rect.new(box.x + 1, ry, box.w - 2, 1), bg)
      screen.cell(box.x + 1, ry, active ? '▎' : ' ', Theme.accent, bg)

      num_x = box.x + 3
      label_x = num_x + 4
      label_w = {box.w // 3, 16}.max
      detail_x = label_x + label_w + 1
      detail_w = {box.right - 1 - detail_x, 1}.max

      screen.text(num_x, ry, "#{row.index + 1}", Theme.accent, bg, width: 3)
      screen.text(label_x, ry, row.label, fg, bg, Attribute::Bold, width: label_w)
      screen.text(detail_x, ry, row.detail, Theme.muted, bg, width: detail_w)
    end
  end
end
