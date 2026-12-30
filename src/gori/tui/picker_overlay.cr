require "../ascii_bytes"
require "./screen"
require "./empty_guidance"
require "./text_field"
require "./theme"
require "./frame"
require "./overlay"
require "./viewport"

module Gori::Tui
  # Shared base for the selection-list modals — copy-as, send-to, the Comparer flow
  # picker, the sub-tab search, and the link picker / links list.
  #
  # Each of them used to repeat the SAME dispatch by hand in runner.cr (esc cancels,
  # ↑/↓ move, ↵ picks, a row click selects-and-picks, a click outside dismisses, the
  # wheel scrolls), once per picker, thousands of lines apart. On the Overlay seam that
  # contract belongs to the type, so it lives here once: subclasses own their rows and
  # their card, this owns the cursor, the scroll window and the shell-facing outcome.
  abstract class PickerOverlay < Overlay
    getter selected : Int32 = 0
    @scroll = 0

    # Navigable rows, INCLUDING any pinned action row (LinkPicker keeps "+ New issue…" /
    # "+ New note…" above the list, so its count is two more than the filtered list).
    abstract def entry_count : Int32

    # Filtered lists can have no match. Pinned rows are still real choices.
    private def picker_hints(action : String, *, filter : Bool = false, keys : Bool = false) : HintRow
      row = HintRow.new
      row.note("Type to filter") if filter
      row.arrows("Select", :primary) if entry_count > 1
      if entry_count > 0
        row.enter(action, :essential)
        row.note("Key picks") if keys
      end
      row.add("Esc", "Cancel", :exit)
      row
    end

    # Row index under (mx, my) inside the card, or nil off the list.
    abstract def row_at(box : Rect, mx : Int32, my : Int32) : Int32?

    def move(step : Int32) : Nil
      n = entry_count
      return if n == 0
      @selected = (@selected + step).clamp(0, n - 1)
    end

    # PgUp/PgDn/Home/End ride `Overlay#page_key` (it was born here for the pickers — a
    # 500-flow FlowPicker had no other gait than one row at a time — and moved up to the
    # base once the list cards needed the same four keys).

    # The prelude every picker's `handle_key` opens with: esc → :cancel, ↵ → :commit, ↑/↓ and
    # the page keys move (→ :stay); nil for any other key, which the picker answers itself.
    private def nav_key(ev : Termisu::Event::Key) : Symbol?
      key = ev.key
      case
      when key.escape?  then :cancel
      when key.up?      then move(-1); :stay
      when key.down?    then move(1); :stay
      when page_key(ev) then :stay
      when key.enter?   then :commit
      end
    end

    def set_selected(idx : Int32) : Nil
      n = entry_count
      return if n == 0
      @selected = idx.clamp(0, n - 1)
    end

    # A click on a row picks it (same as ↵); a click outside the card dismisses; a click
    # inside but off the list is swallowed so it can't leak to the pane underneath.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      if idx = row_at(box, mx, my)
        set_selected(idx)
        return :commit
      end
      :stay
    end

    # Selection-follow scroll, like the History list: keep the cursor on-screen.
    # `entry_count` is the subclass's own navigable-row count — the FILTERED list plus any
    # pinned action row — which is exactly what its draw loop walks.
    private def ensure_visible(list_h : Int32) : Nil
      @list_last_h = list_h
      @scroll = Viewport.scroll_to_show(@selected, @scroll, list_h, entry_count)
    end
  end

  # The plain half of the family (copy-as, send-to, the OAST provider and session pickers):
  # no filter, just a centered card of one-line rows sized to the widest of them. The card,
  # its hit-test and the row chrome (background, selection bar) live here; a subclass draws
  # what is ON a row and says how wide its card wants to be.
  abstract class PlainPickerOverlay < PickerOverlay
    def empty? : Bool
      entry_count == 0
    end

    # The card's preferred width before the area clamp: the widest row plus its padding.
    # Only called on a non-empty list, so a `max_of` over the rows is safe.
    private abstract def card_w : Int32

    # Draw row `idx` at `ry`, over the background and selection bar already painted.
    private abstract def draw_row(screen : Screen, box : Rect, ry : Int32, idx : Int32,
                                  active : Bool, bg : Color) : Nil

    # The narrowest card worth drawing.
    private def min_w : Int32
      18
    end

    # The card heading. The focus badge by default; SendPicker heads its card with a sentence.
    private def card_title : String
      title
    end

    # Centered card geometry over `area`, the inverse of render's offset math. nil when
    # render would draw nothing. The empty guard comes first because `card_w` is a max_of
    # over the rows and PickerOverlay#handle_click calls this on EVERY click.
    def overlay_box(area : Rect) : Rect?
      return nil if empty?
      w = {area.w - 4, card_w}.min
      h = {entry_count + 2, area.h - 2}.min
      return nil if w < min_w || area.h < 5
      area.center(w, h)
    end

    # Row index under (mx,my), mirroring render's list loop; nil outside. Bound to the rows
    # ACTUALLY drawn, so a click on a height-clamped card's bottom border can't pick one that
    # was never there.
    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      rows = {box.h - 2, entry_count}.min
      i = my - (box.y + 1)
      return nil if i < 0 || i >= rows
      return nil if mx <= box.x || mx >= box.right - 1
      ci = @scroll + i
      ci < entry_count ? ci : nil
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        Overlay.too_small(screen, area, "picker needs a larger window")
        return
      end
      Frame.card(screen, box, card_title, border: Theme.border_focus)
      rows = {box.h - 2, entry_count}.min
      ensure_visible(rows)
      (0...rows).each do |i|
        ci = @scroll + i
        break if ci >= entry_count
        ry = box.y + 1 + i
        active = ci == @selected
        bg = Frame.row_band(screen, box, ry, active, prefilled: true)
        draw_row(screen, box, ry, ci, active, bg)
      end
    end
  end

  # The type-to-filter half of the family (flow / sub-tab / issue / note): a filter bar
  # above a `tee_divider`, an in-memory substring match over precomputed haystacks, and
  # live IME composition on the query. Every printable key that isn't a nav key filters.
  abstract class FilterPickerOverlay < PickerOverlay
    # A picker owns its rows for the lifetime of its card. Keep just
    # positions in the filtered list, and build the folded strings only
    # when there is a nonempty filter.
    class SearchRows(T)
      include Indexable(T)

      @terms : Array(String)?
      @positions = [] of Int32
      @previous = ""

      def initialize(@rows : Array(T), &@fold : T -> String)
      end

      def size : Int32
        @previous.empty? ? @rows.size : @positions.size
      end

      def unsafe_fetch(index : Int) : T
        @rows[@previous.empty? ? index : @positions[index]]
      end

      # Extending a folded substring query can only remove matches.
      # Numeric chip shortcuts can add a different row (e.g. 2 → 21).
      def filter(query : String, *, narrow = true, & : T, String -> Bool) : Nil
        if query.empty?
          @positions.clear
        else
          texts = @terms ||= @rows.map(&@fold)
          if narrow && !@previous.empty? && query.starts_with?(@previous)
            @positions.select! { |i| yield @rows[i], texts[i] }
          else
            @positions.clear
            @rows.each_with_index do |row, i|
              @positions << i if yield row, texts[i]
            end
          end
        end
        @previous = query
      end
    end

    # A literal term must start with its first byte. Avoid rolling a
    # string hash across every row when the character is absent.
    protected def contains_term?(text : String, term : String) : Bool
      first = text.byte_index(term.byte_at(0)) || return false
      return true if term.bytesize == 1
      return false if first > text.bytesize - term.bytesize
      return true if AsciiBytes.at?(text.to_slice, first, term.to_slice)
      !text.byte_index(term, first + 1).nil?
    end

    # The row the list starts on, measured from the card's top — the filter bar takes
    # row +1 and the divider row +2.
    LIST_OFFSET = 3
    MIN_CARD_H  = LIST_OFFSET + 2 # one result row plus the bottom border

    # The filter is a `TextField` (the `RowFilter` shape), so the bar answers every key a
    # card's field does — ⌃/⌥←→ by word, Home/End, Delete, ⌥⌫, ^Z — where it used to be
    # append-and-trailing-backspace with no caret at all. Live IME composition rides the
    # field's own preedit.
    @field = TextField.new

    # What has been typed into the filter.
    def query : String
      @field.value
    end

    def set_preedit(text : String) : Nil
      @field.set_preedit(text)
    end

    def query_char(ch : Char) : Nil
      return if ch.control?
      @field.insert(ch) # a committed char ends any in-progress composition
      refilter
    end

    def backspace : Nil
      return if @field.value.empty?
      @field.backspace
      refilter
    end

    def text_fields : Array(TextField)
      [@field]
    end

    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      if my == box.y + 1
        click_text_field(mx, my)
        return :stay
      end
      super
    end

    # esc cancels · ↑/↓ move · ↵ picks · ⌫ edits the filter · anything else printable
    # goes into the filter (query_char drops control chars itself).
    def handle_key(ev : Termisu::Event::Key) : Symbol
      # Home/End (and Shift+Home/End) belong to the filter text field whenever there is text
      # to move/select across; on an empty filter they still jump the list via nav_key.
      key = ev.key
      return :stay if key.enter? && entry_count.zero?
      if (key.home? || key.end?) && (!@field.value.empty? || ev.shift?)
        @field.handle_edit_key(ev)
        return :stay
      end
      if nav = nav_key(ev)
        return nav
      end
      # The field refuses a Ctrl/Alt chord itself (`TextField#handle_edit_key` — the
      # `Event::Key#char` fallback would otherwise type 'p' for ^P into the filter), and
      # ⇥, which a picker has no use for. Refilter only when the TEXT changed: a caret
      # motion must not reset the cursor to the top of the list.
      before = @field.value
      if @field.handle_edit_key(ev) && @field.value != before
        refilter
      end
      :stay
    end

    # Draw the filter bar + divider and return the list's first row. The bar carries no key
    # hint: the status row already draws `hint` for the open picker, and the copy that sat
    # here while the bar was empty was the same sentence twice on one screen.
    private def render_filter(screen : Screen, box : Rect) : Int32
      # Render via TextField#render so selection bands, caret windowing, and pointer hit-testing
      # stay in lockstep with every other card input.
      px = screen.text(box.x + 2, box.y + 1, "filter › ", Theme.accent, Theme.panel)
      @field.render(screen, px, box.y + 1, {box.right - 1 - px, 1}.max, true, Theme.text_bright, Theme.panel)
      Frame.tee_divider(screen, box, box.y + 2)
      box.y + LIST_OFFSET
    end

    # The card, its filter bar and the list window, as every filter picker opens its render:
    # `{box, list_top, list_h}`, or nil — after the too-small line — when there is no room.
    private def render_card(screen : Screen, area : Rect, title : String,
                            too_small : String = "picker needs a larger window") : {Rect, Int32, Int32}?
      unless box = overlay_box(area)
        Overlay.too_small(screen, area, too_small)
        return
      end
      Frame.card(screen, box, title, border: Theme.border_focus)
      list_top = render_filter(screen, box)
      list_h = list_height(box)
      ensure_visible(list_h)
      {box, list_top, list_h}
    end

    # Esc closes these pickers. Only offer to clear the filter when Ctrl+U
    # will remove the entire query. It deletes only up to the caret.
    private def empty_picker(title : String, detail : String) : EmptyGuidance
      if !query.empty? && @field.caret == query.size && !@field.selection?
        EmptyGuidance.new(title, detail, "Clear filter", Shortcut.new("Ctrl+U", "^U"))
      else
        EmptyGuidance.new(title, detail, "Close picker", Shortcut.new("Esc", "esc"))
      end
    end

    # Each visible list row's y and its index into the `count` navigable rows.
    private def each_visible_row(list_top : Int32, list_h : Int32, count : Int32, &) : Nil
      (0...list_h).each do |i|
        ri = @scroll + i
        break if ri >= count
        yield list_top + i, ri
      end
    end

    # Rows visible in the list area of `box`.
    private def list_height(box : Rect) : Int32
      box.bottom - 1 - (box.y + LIST_OFFSET)
    end

    # The card's widest, before the area clamp.
    private def card_max_w : Int32
      96
    end

    # Leave a row above and below when there is room. In a short body, keep room
    # for the filter, divider and one result before spending rows on margins.
    private def filter_card_height(area : Rect) : Int32
      {area.h, {area.h - 2, MIN_CARD_H}.max}.min
    end

    # Stable as the filter narrows. nil if the card cannot show an entire result row.
    def overlay_box(area : Rect) : Rect?
      w = {area.w - 4, card_max_w}.min
      h = filter_card_height(area)
      return nil if w < 30 || h < MIN_CARD_H
      area.center(w, h)
    end

    # Row index under (mx,my), mirroring the list loop under `render_filter`; nil off it.
    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      i = my - (box.y + LIST_OFFSET)
      return nil if i < 0 || i >= list_height(box)
      return nil if mx < box.x + 1 || mx >= box.right - 1
      ri = @scroll + i
      ri < entry_count ? ri : nil
    end

    # Recompute the visible rows for the current query and reset the cursor. Subclasses
    # own their row type, so each filters its own.
    protected abstract def refilter : Nil
  end
end
