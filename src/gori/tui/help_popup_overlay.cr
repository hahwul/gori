require "./screen"
require "./theme"
require "./frame"
require "./overlay"
require "./help_view"
require "./viewport"
require "../verb"

module Gori::Tui
  # Help's two reference pages — the keyboard cheat-sheet and the QL reference — as a popup
  # over whatever you were already doing: bare `?` opens the cheat-sheet, and the Query page
  # comes from the command palette or `?` on an empty filter bar.
  #
  # It exists because the answer lived a tab switch away. Wondering "what key sends this?"
  # mid-Repeater meant leaving the Repeater: the pane, the selection and the place you were
  # in all go, and coming back means finding them again. The palette already floats over the
  # body without disturbing it, so routing Help through it costs nothing to open and nothing
  # to close — esc puts the operator back on the exact pane they asked from.
  #
  # The rows are HelpView's OWN rows (`HelpView.shortcut_rows` / `.query_rows`), painted with
  # HelpView's own `draw_row`. Nothing about the content lives here. That is deliberate and it
  # is the same rule the Query page itself was written under (help_view.cr's note on
  # FILTER_HINT/QUERY_HINT): a second hand-authored copy of a reference drifts from the first,
  # and the drift is invisible from either side.
  #
  # Read-only, so there is no `on_commit` and `handle_key` never answers :commit.
  class HelpPopupOverlay < Overlay
    # ^P leaves for the command palette, like every other list overlay. Injected because
    # raising another modal is the shell's job (see Runner#open_help_shortcuts).
    property on_palette : Proc(Nil)?

    # `?` again, in browse mode, leaves for the full Help tab — the popup is what bare `?`
    # opens, so the second press is the way through to the pages it does not carry. Unset
    # (the Query reference, which `?` on a filter bar opens) the key does nothing.
    property on_full : Proc(Nil)?

    # Wider than the 72 the rule forms share and the 60 the palette uses, and NOT a round
    # number picked by eye: these rows are a key gutter plus a description written for the full
    # width of a tab body, and a card sized like a form cuts them mid-sentence — a reference
    # that truncates the sentence explaining the key is worse than no popup.
    #
    # `draw_row` gives a description `box.w - 27` columns (2 pad + KEY_W + KEY_GAP on the left,
    # 1 + the two borders on the right), so 126 is the widest SECTIONS description (98, the
    # Repeater's `^V`) plus that overhead, rounded up. A spec pins it against the real table so
    # a longer row added later fails there rather than silently truncating here.
    #
    # It is still a CAP, not the width: a narrower pane gets `area.w - 4` and a wider one keeps
    # the card at 126 rather than sprawling across a 200-column monitor.
    MAX_W = 126
    MIN_W =  44
    # 40 terminal columns minus the shell padding and the card margins.
    SHORTCUT_MIN_W = 32
    MIN_H          =  8

    # The card's interior rows above the list: the filter bar (+1) and its divider (+2).
    # Mirrors FilterPickerOverlay::LIST_OFFSET, which lays out the same two bands.
    LIST_OFFSET = 3

    getter query : String

    def searching? : Bool
      @searching
    end

    def self.shortcuts(view : HelpView, tab : Symbol) : self
      lines = view.popup_lines
      index = landing_scroll(view.rows, tab)
      new("SHORTCUTS", view.rows, HelpView::KEY_W, lines.landing(index), lines, view.rows[index].a, view)
    end

    # The QL reference. `title`/`rows` are supplied by the caller rather than derived here so
    # this file needs no knowledge of — and no `require` on — the surfaces that have their own
    # field vocabulary; the Runner knows them all already and does the mapping (see
    # Runner#help_query_overlay).
    def self.query_reference(title : String = "QUERY LANGUAGE",
                             rows : Array(HelpView::Row) = HelpView.query_rows) : self
      new(title, rows, HelpView::QUERY_KEY_W, 0)
    end

    # Help itself and unknown tabs start at GLOBAL.
    def self.landing_scroll(rows : Array(HelpView::Row), tab : Symbol) : Int32
      title = HelpView.tab_section(tab)
      rows.index { |row| row.kind == :head && row.a == title } || 0
    end

    @search_lines = HelpView::ShortcutLines.new

    # Preserve the unfiltered layout so Esc can restore the original row
    # even if the terminal changed width during a search.
    private def active_lines : HelpView::ShortcutLines
      @rows.same?(@all) ? @shortcut_lines : @search_lines
    end

    private def display_size : Int32
      lines = active_lines.lines
      @key_w == HelpView::KEY_W && !lines.empty? ? lines.size : @rows.size
    end

    def initialize(@title : String, @all : Array(HelpView::Row), @key_w : Int32, @scroll : Int32,
                   @shortcut_lines : HelpView::ShortcutLines = HelpView::ShortcutLines.new,
                   @section : String? = nil, @help : HelpView? = nil)
      @rows = @all
      @query = ""
      @qcx = 0
      @preedit = "" # live IME composition on the filter (e.g. Hangul jamo)
      @searching = false
      @search_origin_scroll = @scroll
    end

    # --- Overlay contract (see overlay.cr) ---
    def key : OverlayKind
      OverlayKind::Help
    end

    def title : String
      @title
    end

    def shortcut_hints : HintRow
      row = HintRow.new
      @searching ? row.note("Type to search") : row.add("/", "Search")
      row.add("?", "Help tab", :primary) if !@searching && on_full
      unless @rows.empty?
        row.arrows("Scroll", :primary)
        row.add("PgUp/PgDn", "Page", :secondary, compact: "⇞/⇟")
      end
      # Both routes leave this card. Reserve them together before the
      # companion takes space, with Esc first for a very narrow status bar.
      row.add("Esc", @searching ? "Clear" : "Close", :exit)
      row.command("p", "Palette", :exit) if on_palette
      row
    end

    # Read-only: never :commit. `/` enters the explicit search mode; esc there clears the
    # search and returns to the landing scroll, while esc in browse closes the card.
    #
    # There is deliberately no j/k/g/G arm. Those are the motions this app uses everywhere
    # else, and that is exactly why they cannot be here: in search mode, a letter arm above
    # the printable arm eats that letter out of every query an operator types (`g` and `k` are
    # in "graphql" and "key"). ProjectPicker learned the same rule from the other side — its
    # `t`/⇧T marks had to become Tab/⇧Tab because the search box claims printables first.
    #
    # `!ev.ctrl? && !ev.alt?` on that arm is load-bearing, not defensive: `Event::Key#char`
    # falls back to `key.to_char`, so ^P arrives carrying 'p'. Without the guard the palette
    # hop below is unreachable and ^P silently types a `p` into the filter instead.
    def handle_key(ev : Termisu::Event::Key) : Symbol
      k = ev.key
      case
      when ev.ctrl? && k.lower_p?
        on_palette.try(&.call)
      when k.escape?
        return :cancel unless @searching
        cancel_search
      when handle_navigation_key(k)
      when search_edit(ev)
      when k.backspace?
        backspace if @searching
      else
        handle_printable_key(ev)
      end
      :stay
    end

    # A paste is text for the search box and nothing else: while browsing, a pasted `/` would
    # open the search and a pasted `?` would leave for the Help tab, taking the pane with it.
    def takes_pasted?(ev : Termisu::Event::Key) : Bool
      @searching && super
    end

    private def handle_navigation_key(key) : Bool
      case
      when key.up?        then move(-1)
      when key.down?      then move(1)
      when key.page_up?   then move(-page_step)
      when key.page_down? then move(page_step)
      when key.home?      then @scroll = 0
      when key.end?       then @scroll = display_size
      when key.enter?     then nil # read-only: nothing to commit in either mode
      else                     return false
      end
      true
    end

    private def handle_printable_key(ev : Termisu::Event::Key) : Nil
      return unless c = LineEdit.typed_char(ev)
      return query_char(c) if @searching
      return begin_search if c == '/'
      on_full.try(&.call) if c == '?'
    end

    private def begin_search : Nil
      @search_origin_scroll = @scroll
      @searching = true
      @query_undo.clear
      @query = ""
      @qcx = 0
      @preedit = ""
      @rows = @all
    end

    private def cancel_search : Nil
      @searching = false
      @query = ""
      @qcx = 0
      @preedit = ""
      @rows = @all
      @scroll = @search_origin_scroll
    end

    # Live IME composition, shown under the filter caret without touching the committed query
    # — the same model TextField and the palette use.
    def set_preedit(text : String) : Nil
      return unless @searching
      @preedit = text
    end

    @query_undo = LineUndo.new

    private def query_char(ch : Char) : Nil
      @preedit = "" # a committed char ends any in-progress composition
      @query, @qcx = LineEdit.insert(ch, @query, @qcx, @query_undo)
      refilter
    end

    def backspace : Nil
      return unless @searching
      return if @qcx == 0
      @preedit = ""
      @query, @qcx = LineEdit.apply(:backspace, @query, @qcx, @query_undo)
      refilter
    end

    # The caret's other moves while searching — ⌃/⌥←→ by word, Delete, ⌥⌫ (`LineEdit`; Home
    # and End stay the list's, taken by `handle_navigation_key` first) and the bare ←/→.
    private def search_edit(ev : Termisu::Event::Key) : Bool
      return false unless @searching
      key = ev.key
      if act = LineEdit.action(ev)
        @query, @qcx = LineEdit.apply(act, @query, @qcx, @query_undo)
        @preedit = ""
        refilter if LineEdit.mutating?(act)
      elsif key.left?
        @qcx = LineEdit.move(@query, @qcx, -1)
      elsif key.right?
        @qcx = LineEdit.move(@query, @qcx, 1)
      else
        return false
      end
      true
    end

    # Substring, case-insensitive, over both columns — NOT the fuzzy subsequence the palette
    # scores commands with. A palette row is a short title where a subsequence is a good guess
    # at intent; these rows are prose sentences, where almost any few letters appear in almost
    # any of them and fuzzy matching narrows nothing.
    #
    # A shortcut section can also be found by name. Otherwise a match
    # from the current tab leads the same hits the Help tab would show.
    # A surviving item keeps its section head, so a hit still says WHERE the key applies —
    # `y` means different things in HISTORY and in JWT. Heads whose section emptied are
    # dropped, and the :gap spacers go with them (they separate sections that are no longer
    # adjacent).
    private def refilter : Nil
      if @query.empty?
        @rows = @all
        @scroll = @search_origin_scroll
        return
      end
      @rows = HelpView.search_rows(@all, @query, shortcuts: !@section.nil?, preferred: @section, help: @help)
      @scroll = 0
    end

    def rows : Array(HelpView::Row)
      @rows
    end

    # ↑/↓ and the wheel. The top is clamped here and the bottom at render, where the card
    # height is known — the same split HelpView#move / #clamp_scroll uses.
    def move(d : Int32) : Nil
      @scroll = {@scroll + d, 0}.max
    end

    def scroll : Int32
      @scroll
    end

    # A whole viewport less one row of overlap, so ⇞/⇟ keeps a line of context.
    #
    # Read from `@page`, which `render` stamps with the real list height — the same trick
    # `PaletteState#ensure_visible` uses and for the same reason: the card's height is a
    # function of the area the shell hands it, so it is only known on the draw path. The hint
    # promises "page", and a hardcoded 10 would move a quarter of a 40-row card while saying
    # so; this repo already carries two specs about hints drifting from behaviour.
    #
    # The seed is the smallest card this overlay will draw (MIN_H less its two chrome bands),
    # so the one keypress that could land before the first frame still moves a plausible page
    # rather than a made-up number.
    @page : Int32 = MIN_H - LIST_OFFSET - 1

    private def page_step : Int32
      {@page - 1, 1}.max
    end

    # A click on the gauge scrolls; anywhere else inside the card is inert (there is nothing to
    # select); outside dismisses. Never :commit — a read-only card that closed itself on a
    # click would look like it had done something.
    def handle_click(area : Rect, mx : Int32, my : Int32) : Symbol
      box = overlay_box(area)
      return :cancel if box.nil? || !box.contains?(mx, my)
      # scroll_gauge_top, not scroll_gauge_row: this card's scroll is a real offset the
      # operator owns, not a window derived from a selection that a re-render would restore.
      if top = Frame.scroll_gauge_top(list_rect(box), display_size, mx, my)
        @scroll = top
      end
      :stay
    end

    def overlay_box(area : Rect) : Rect?
      area.card?(MAX_W, area.h - 2, @key_w == HelpView::KEY_W ? SHORTCUT_MIN_W : MIN_W, MIN_H)
    end

    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      unless box
        # No card, but the overlay still owns the screen: clear the caret the pane underneath
        # drew (the QL card opens with `?` straight off a filter bar), or it blinks on through
        # the "larger window" message.
        screen.desired_cursor = nil
        Overlay.too_small(screen, area, "#{@title.downcase} needs a larger window")
        return
      end
      # At its widest the card stops two columns short of the body, and what shows in that
      # sliver is the frame, scrollbar and cursor bar of the pane underneath: a second box
      # drawn around this one. Wider terminals leave real context there, and keep it.
      clear_margins(screen, area, box) if box.w + 4 >= area.w
      Frame.card(screen, box, @title, border: Theme.border_focus)
      Frame.border_meta(screen, box, @title, meta_label, bg: Theme.panel)
      render_filter(screen, box)
      Frame.tee_divider(screen, box, box.y + 2)

      list = list_rect(box)
      return if list.h <= 0
      @page = list.h # what ⇞/⇟ steps by — only knowable here (see page_step)
      lines = @rows
      if @key_w == HelpView::KEY_W
        lines, @scroll = active_lines.layout(@rows, list.w, @scroll)
      end
      @scroll = Viewport.clamp_scroll(@scroll, list.h, lines.size)
      if lines.empty?
        HelpView.no_matches(focused: true).render(screen, list, bg: Theme.panel)
        return
      end
      (0...list.h).each do |i|
        li = @scroll + i
        break if li >= lines.size
        HelpView.draw_row(screen, list, list.y + i, lines[li], @key_w)
      end
      Frame.scroll_gauge(screen, list, lines.size, @scroll, true, Theme.panel) { |pos| @scroll = pos.top }
    end

    # Frame.card clears the entire box. Only the four strips of the
    # underlying pane outside that box still need to be erased.
    private def clear_margins(screen : Screen, area : Rect, box : Rect) : Nil
      screen.fill(Rect.new(area.x, area.y, area.w, box.y - area.y), Theme.bg)
      screen.fill(Rect.new(area.x, box.bottom, area.w, area.bottom - box.bottom), Theme.bg)
      screen.fill(Rect.new(area.x, box.y, box.x - area.x, box.h), Theme.bg)
      screen.fill(Rect.new(box.right, box.y, area.right - box.right, box.h), Theme.bg)
    end

    # A shortcut popup owns a snapshot: a keymap reload replaces
    # the view's array. Query tables supplied by callers can change.
    @shortcut_count : Int32?
    @shortcut_label : String?

    # Row count on the border, so a filter that narrows 300 rows to 4 says so without the
    # operator counting. Matches how PassthroughOverlay states its host count.
    private def meta_label : String
      # Both branches count ITEMS. `@all.size` would count the section heads and the blank
      # spacers too, so the border read "189 rows" at rest and "N of 156" the moment a key was
      # typed — two different denominators for the same list, which reads as rows vanishing.
      if @help
        total = @shortcut_count ||= @all.count { |r| r.kind == :item }
        return @shortcut_label ||= "#{total} rows" if @query.empty?
      else
        total = @all.count { |r| r.kind == :item }
        return "#{total} rows" if @query.empty?
      end
      # An ACTIONS row is not one of the sheet's, so it is counted apart from them.
      items = 0
      actions = 0
      @rows.each_with_index do |row, i|
        if row.kind == :head && row.a == HelpView::ACTIONS_HEAD
          actions = @rows.size - i - 1
          break
        end
        items += 1 if row.kind == :item
      end
      "#{items} of #{total}#{" · #{Gori.plural(actions, "action")}" if actions > 0}"
    end

    # The search row is idle until `/` claims it. Only active search owns a terminal cursor;
    # otherwise the popup is a navigable read-only card, not an editor.
    private def render_filter(screen : Screen, box : Rect) : Nil
      if @searching
        px = screen.text(box.x + 2, box.y + 1, "search › ", Theme.accent, Theme.panel)
        screen.input_line(px, box.y + 1, @query, @qcx, @preedit, Theme.text_bright,
          Theme.panel, width: {box.right - 2 - px, 1}.max)
      else
        prompt = @section ? "/ search tab, key or action" : "/ search"
        screen.text(box.x + 2, box.y + 1, prompt, Theme.muted, Theme.panel, width: {box.w - 4, 1}.max)
        screen.desired_cursor = nil # clear any editor caret drawn by the pane underneath
      end
    end

    # The card's interior list band: below the filter divider, above the bottom border. The
    # gauge draws on `list.right`, which is the card's right hairline.
    private def list_rect(box : Rect) : Rect
      Rect.new(box.x + 1, box.y + LIST_OFFSET, box.w - 2, {box.bottom - 1 - (box.y + LIST_OFFSET), 0}.max)
    end
  end
end
