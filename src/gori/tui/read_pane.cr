require "./screen"
require "./theme"
require "./frame"
require "./gutter"
require "./highlight"
require "./read_cursor"
require "./geometry"
require "./wrap"
require "../settings"

module Gori::Tui
  # A scrollable READ-ONLY text pane: the state (`ReadCursor` + vertical scroll + horizontal
  # scroll + last drawn height), the draw (gutter, h-slice, selection band, block caret, scroll
  # gauge) and every gesture (arrows, ⇧arrows, Home/End/PgUp/PgDn, wheel, click, drag,
  # double-click, select-line, copy) in one place.
  #
  # WHY THIS EXISTS. Three panes had already grown their own copy of exactly this — the Decoder
  # OUTPUT, the Fuzzer RESULT detail and the History detail — each ~90 lines of the same
  # arithmetic, and the drift between them was a real bug: `DecoderView#output_scroll_view`
  # clamped `cx` against the line the caret was LEAVING while `FuzzerView#detail_scroll_view`,
  # the same method over the same widget, clamped it against the line it lands on (and carried a
  # comment about the `IndexError` that costs). Six MORE panes are scrollable and readable today
  # with nothing selectable — Comparer, Miner detail, Sequencer analysis/detail, Probe detail,
  # OAST callback detail, the Intercept read-only preview, Rewriter preview-out — so the choice
  # was one home or nine.
  #
  # THE SOURCE IS `(size, line_at)`, NEVER AN ARRAY. `ReadCursor` carries both shapes and says
  # why: the lazy provider is what keeps caret moves, wheel notches and selection painting from
  # materialising every off-screen line of a multi-MiB body. The Intercept preview reads through
  # a `Highlight::Windowed`; a pane holding `Array(String)` would have to build one.
  #
  # The PLAIN text is what the caret addresses, the selection spans and a copy produces.
  # `styled_at` is an OPTIONAL second provider for the draw only — the Fuzzer detail's coloured
  # overlay, the Intercept preview's syntax highlighting — because the two must be allowed to
  # disagree about colour while agreeing exactly about columns. Where a pane has only styled
  # lines (the windowed message views), `Highlight.plain` is the bridge.
  #
  # `styled_at` must be COLOUR ONLY: its span texts have to concatenate back to the same line
  # `line_at` returns, which is `Highlight`'s own cardinal rule (see its header). The component
  # leans on it — the block caret paints `plain[cx]`, and that is the glyph the reader sees
  # precisely because the two agree. A provider that changed the characters would put a different
  # letter in the caret cell than in the row around it.
  class ReadPane
    @word_press = nil.as({Int32, Int32, Int32, Int32?}?)
    # Ceiling on the per-line wrap memo — mirrors `TextArea::WRAP_CACHE_CAP` and exists for the
    # same reason: a viewport is tens of rows, so this covers it many times over while a pane
    # scrolled through a huge body can never accumulate an entry per line.
    WRAP_CACHE_CAP = 512

    getter cursor : ReadCursor
    # First visible line, clamped by `render` against the height it actually drew. Under wrap it
    # is the first half of the `(line, sub-row)` anchor — see `scroll_sub`.
    getter scroll : Int32 = 0
    # Which VISUAL row of line `scroll` sits on the pane's top line. Always 0 without wrap.
    #
    # The pair is the anchor rather than a flat visual-row index for the reason `Wrap`'s header
    # gives: a flat index can only be produced by wrapping every line from the top of the
    # document, an O(document) pass on every width change over bodies that reach multiple MB.
    # Every walk below is O(the rows it is asked to move).
    getter scroll_sub : Int32 = 0
    # Horizontal offset in display columns. On a hand-scrolled pane (⇧←/→, `hscroll`) `render`
    # clamps it to the widest row on screen, so a long line that scrolls off can always be
    # scrolled back. On a `wrap` pane it is 0 while wrapping — nothing sits off to the side of a
    # wrapped row — and caret-driven while the Display preference has wrap off.
    getter xscroll : Int32 = 0
    # Interior height of the last `render`. `0` before the first frame — every gesture that
    # needs a viewport (page, wheel) is inert until then, which is what the panes did already.
    getter last_h : Int32 = 0
    # Content width (past the gutter) of the last `render`. The wrap mappings that run OUTSIDE
    # render — a caret step, a wheel notch, `at_top?` — all need it, and guessing one would put
    # the caret on a different row than the draw did.
    getter last_cw : Int32 = 0
    # The rows `render` last laid down, for a caller that needs to invert the draw.
    getter last_rows : Array(Wrap::Row) = [] of Wrap::Row

    @size = 0
    @line_at : (Int32 -> String) = ->(_i : Int32) { "" }
    # Active ^F query → its matches are banded in `render`. Empty is the resting state: a
    # pane carries no query until the shell opens a find prompt over it, and `close_search`
    # pushes "" back. Owned here rather than in each pane so every ReadPane-backed view gets
    # the band from one place — the hand-rolled `Wrap.mark_search` call sites this component
    # was extracted from are exactly the drift that argument is about.
    @search_hl = ""
    @search_memo = Wrap::SearchMemo.new

    # `gutter` draws 1-based line numbers (`Gutter`), like the Decoder OUTPUT and the Repeater
    # panes; a pane whose rows are not source lines (the Comparer's diff rows, a field list)
    # leaves it off.
    #
    # `line_select_only` drops the horizontal half of the selection: ←/→ still move the caret,
    # but a selection is always whole lines and a double-click takes nothing. For a pane whose
    # screen row is not one run of text — the Comparer draws TWO columns per row — a char
    # rectangle would address cells that are not next to each other on screen.
    #
    # `wrap` turns on Burp-style soft wrap: a line too wide for the pane spills onto
    # continuation rows and the line number rides the first of them. It is opt-in, and it is
    # mutually exclusive with the `viewport_top` self-drawing shape below — those panes place
    # their own rows from a logical line index, so a wrapped anchor would name a row they never
    # draw. Every pane that calls `render` should take it; the four that self-draw must not.
    #
    # The flag is the pane's OPT-IN, not the answer: `Settings.wrap_lines?` can turn it off for
    # the whole app (Preferences ▸ Appearance ▸ Display), and then a pane that asked for wrap
    # falls back to the one-row-per-line model with the h-scroll it carried before wrap existed
    # — see `wrapping?` and `ensure_visible_x`.
    def initialize(*, @gutter : Bool = false, @line_select_only : Bool = false,
                   @wrap : Bool = false, @words : Bool = false)
      @cursor = ReadCursor.new
      # Per-line wrap memo, keyed on the content width it was built for. Dropped by `source`
      # (the content is different text now) and by a width change.
      @wrap_cache = {} of Int32 => Wrap::Layout
      @wrap_w = -1
    end

    # Point the pane at its text. Call this when the CONTENT changes (a recompute, a new
    # selection in the list above, a mode flip), not every frame: it is the one place the
    # caret's bounds come from, and `reset_cursor` is how a pane says "this is different text".
    #
    # It also drops the wrap memo, which is why "not every frame" is worth more than style here:
    # a pane that re-points itself each frame re-wraps its visible window each frame. That is
    # still correct and still bounded by the viewport — the three panes that do it hold a URL
    # list, a callback dump and a preview sample — but the two that can hold megabytes (the
    # Decoder output, the Intercept preview) call this only when the bytes actually change, and
    # they are the ones the memo is for.
    def source(size : Int32, line_at : Int32 -> String) : Nil
      @word_press = nil
      @size = {size, 0}.max
      @line_at = line_at
      # A replacement document can be shorter or have a cluster across
      # the old column. Keep the caret valid before any layout or motion.
      if empty?
        @cursor.reset
      elsif @cursor.cx != 0 || @cursor.cy >= @size
        sync_caret(@cursor.cy.clamp(0, @size - 1), @cursor.cx)
      end
      drop_text_caches
    end

    def source(lines : Array(String)) : Nil
      source(lines.size, ->(i : Int32) { lines[i]? || "" })
    end

    def size : Int32
      @size
    end

    def empty? : Bool
      @size <= 0
    end

    def line(i : Int32) : String
      i >= 0 && i < @size ? @line_at.call(i) : ""
    end

    # The ^F query to band in `render`. "" clears it.
    # An empty query frees the memo's whole-line scans now, not at this pane's next render: a
    # pane that is not drawn again (the Repeater's hidden decoded/editor twin) would keep them.
    def search_hl=(q : String) : Nil
      @search_hl = q
      @search_memo.clear if q.empty?
    end

    # ^F search: 0-based indices of the lines containing `query`, case-insensitively.
    #
    # Materialises every line through `line_at`, which is why this is an ACTION rather than
    # something the render path does: the two panes wired to it back `line_at` with an
    # `Array(String)` already in hand, so a call is an index rather than an allocation. A
    # pane whose provider builds its lines lazily (`Highlight::BodyLines`) would pay per line
    # here — fine for one keystroke, and the reason this is not called per frame.
    def search_lines(query : String) : Array(Int32)
      Wrap.search_lines(@size, query) { |i| Wrap::SearchLine.new(@line_at.call(i)) }
    end

    # ^F hits per occurrence as `{line, char index}` (see `Wrap.search_hits`).
    def search_hits(query : String) : Array({Int32, Int32})
      Wrap.search_hits(@size, query) { |i| Wrap::SearchLine.new(@line_at.call(i)) }
    end

    # Drop the caret, the selection and both scroll offsets — the pane is showing different
    # text now, so a line index from the old text means nothing in the new one.
    def reset : Nil
      @word_press = nil
      @cursor.reset
      @scroll = 0
      @scroll_sub = 0
      @xscroll = 0
      drop_text_caches
    end

    # Where the reader is: the viewport anchor and the caret. A pane that swaps one text for a
    # comparable one (the Authorize detail, one identity's response for the next) carries it
    # across `source`, which only keeps what the new text is long enough to hold.
    record Place, scroll : Int32, sub : Int32, cy : Int32, cx : Int32

    def place : Place
      Place.new(@scroll, @scroll_sub, @cursor.cy, @cursor.cx)
    end

    # Clamped to the text in hand, and with no selection: that belonged to the other text.
    def place=(at : Place) : Nil
      @word_press = nil
      return if empty?
      cy = at.cy.clamp(0, @size - 1)
      text = line(cy)
      @cursor.move_to(cy, Screen.cluster_start(text, at.cx.clamp(0, text.size)))
      @scroll = at.scroll.clamp(0, @size - 1)
      @scroll_sub = @scroll == at.scroll ? at.sub : 0
    end

    # --- keyboard -------------------------------------------------------------

    def move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      return if empty?
      if @line_select_only && dr != 0 && selecting
        # Whole-line growth, asked for explicitly. This used to lean on `ReadCursor#move`'s
        # selecting branch parking the caret at EOL, which only produced a line selection
        # going DOWN and from column 0 — see `ReadCursor#move`. `extend_lines` sets both
        # boundary columns by direction, so ⇧↑ selects whole lines too.
        #
        # This arm is checked FIRST, and it never wraps: a `line_select_only` pane draws its
        # own rows through `viewport_top`, so `wrapping?` is false there by construction.
        @cursor.extend_lines(dr, @size, @line_at)
      elsif dr != 0 && (target = visual_row_target(dr))
        # ↑/↓ step one VISUAL row under wrap, matching what the arrow does in every other
        # wrapped pane. Stepping a logical LINE would jump the caret over every continuation
        # row the pane is drawing between one line number and the next — rows that are on
        # screen and that nothing but this arrow could reach.
        @cursor.move_to(target[0], target[1], selecting: selecting && !@line_select_only)
      else
        @cursor.move(dr, dc, @size, @line_at, selecting: selecting && !@line_select_only)
      end
      ensure_visible
    end

    # Park the caret on line `i` (clamped) and drag the viewport to it. For a pane whose rows
    # are reachable by something other than a keystroke — the Comparer's jump to the next
    # changed row — where `move`'s relative step would have to be computed by the caller from
    # a `scroll` it does not own. Drops any selection: the caret did not walk there.
    def goto_line(i : Int32, cx : Int32 = 0) : Nil
      return if empty?
      @cursor.clear_selection
      li = i.clamp(0, @size - 1)
      if cx > 0 # a ^F match's char index; ^G passes 0
        line = @line_at.call(li)
        cx = cx.clamp(0, line.size)
        cx = Wrap.find_jump_cx(line, cx) if @wrap && !wrap_on? # too long to pan to: the line start
        cx = Screen.cluster_start(line, cx)
      end
      @cursor.move_to(li, {cx, 0}.max)
      ensure_visible(find: cx > 0)
    end

    # Home / End / PageUp / PageDown, with ⇧ extending. Returns false when `ev` is none of
    # them, so a caller can fall through to its own keymap.
    #
    # Home/End are LOGICAL line ends, not visual row ends — matching `TextArea#home` /
    # `#end_of_line`, so the two modes of a pane that has both agree. On a wrapped line that
    # means End lands on its LAST row and Home on its first, and the shared `ensure_visible`
    # below scrolls the anchor to whichever visual row the caret ended up on.
    #
    # ⌃/⌥ + Home/End take the BUFFER's edges, as they do in every text editor's two modes
    # (`TextArea#handle_motion_key`, `TextReadState#handle_motion_key`) and the Repeater's
    # response (#1425). These arms ignored the modifier and stopped at the line's edge.
    #
    # The two page arms `return true` early ON PURPOSE: they go through `move`, which already
    # ran `ensure_visible` (and, on a wrapping pane, paged by DRAWN rows rather than logical
    # lines — the reason ↑/↓ step visual rows too). Falling through would run it twice.
    def motion_key(ev : Termisu::Event::Key) : Bool
      return false if empty?
      key = ev.key
      shift = ev.shift?
      page = {@last_h - 2, 1}.max
      cy = (ev.ctrl? || ev.alt?) ? (key.home? ? 0 : @size - 1) : @cursor.cy.clamp(0, @size - 1)
      case
      when key.home?      then @cursor.move_to(cy, 0, selecting: shift)
      when key.end?       then @cursor.move_to(cy, line(cy).size, selecting: shift)
      when key.page_up?   then move(-page, 0, selecting: shift); return true
      when key.page_down? then move(page, 0, selecting: shift); return true
      else                     return false
      end
      ensure_visible
      true
    end

    def select_line : Nil
      return if empty?
      @cursor.select_line(@size, @line_at)
      ensure_visible
    end

    def clear_selection : Nil
      @cursor.clear_selection
    end

    def selection? : Bool
      @cursor.selection?
    end

    # The selection, or — with nothing selected — the caret's own line. The `y` payload every
    # read pane in the tree offers.
    def copy_text : String
      return "" if empty?
      @cursor.selection_text(@size, @line_at) || @cursor.current_line(@size, @line_at)
    end

    # Every line, for the "copy the whole pane" fallback. Materialises the text on purpose —
    # it is going to the clipboard, which is one string either way.
    def copy_all : String
      return "" if empty?
      String.build do |io|
        (0...@size).each do |i|
          io << '\n' if i > 0
          io << @line_at.call(i)
        end
      end
    end

    # Viewport scroll (the wheel), independent of the caret: shift the window, then pull the
    # caret into it so `render`'s `ensure_visible` cannot snap the view back. `cy` is clamped
    # into the window BEFORE `cx` is measured, so the column is measured against the line the
    # caret lands on — the `IndexError` `FuzzerView#detail_scroll_view` documents.
    def scroll_view(step : Int32) : Nil
      return if @last_h <= 0
      if wrapping?
        scroll_view_wrapped(step)
        return
      end
      return if @size <= @last_h
      @scroll = (@scroll + step).clamp(0, @size - @last_h)
      lo = @scroll
      hi = {@scroll + @last_h - 1, @size - 1}.min
      cy = @cursor.cy.clamp(lo, hi)
      sync_caret(cy, @cursor.cx)
    end

    # ⇧←/→. Floored at 0 here; `render` clamps the upper bound to the widest row on screen.
    # Inert on a wrapping pane: nothing sits off to the side of a wrapped row, and a stored
    # offset the renderer no longer reads would only fight the clamp every frame.
    def hscroll(step : Int32) : Nil
      return if wrap_on?
      @xscroll = {@xscroll + step * 4, 0}.max
    end

    # At the top of the pane — the test a controller uses to decide whether ↑ should leave for
    # the pane above rather than move the caret.
    #
    # Under wrap that is the first VISUAL row, not the first logical line: a caret three rows
    # into a wrapped line 0 still has three rows above it inside this pane, and stealing its ↑
    # would make exactly those rows unreachable from the keyboard.
    def at_top? : Bool
      return false unless @scroll <= 0 && @scroll_sub <= 0 && @cursor.cy <= 0
      return true unless wrapping?
      layout_of(0, @last_cw).row_of(@cursor.cx) == 0
    end

    # …and the other end: the test a controller uses to decide whether ↓ should leave for the
    # pane BELOW. `at_top?`'s mirror, and it owes the same wrap correction — a caret on the
    # last logical line but three visual rows short of its end still has rows under it here.
    #
    # It does NOT test `@scroll`, which is the asymmetry with `at_top?` and is deliberate: the
    # top edge is reached by scrolling to it, but a pane shorter than its viewport never
    # scrolls at all, so a bottom test gated on the scroll offset would answer false forever
    # on exactly the short content this is asked about. The caret's position is the whole
    # question; `ensure_visible` guarantees the window follows it.
    #
    # An EMPTY pane answers true — the same choice `IssuesView#links_at_bottom?` makes, since a
    # pane with no rows has no caret to move and the key must not become a no-op. It needs no
    # arm of its own: `@size == 0` puts `last` at -1, which any caret clears, and `wrapping?`
    # is already false without content. `spec/tui/read_pane_wrap_spec.cr` pins the answer so
    # this stays true if either changes.
    # `visual` is the half `at_top?` never needed a switch for, and it must match how the
    # CALLER'S ↓ steps. A pane whose ↓ is `move` walks visual rows, so its bottom edge is the
    # last row of the last line (`visual: true`). A pane whose ↓ is `goto_line` — Probe's
    # AFFECTED URLS, where one row is one URL and the wrapped remainder is the same entry —
    # steps LOGICAL lines, and asking the visual question there answers false on a wrapped
    # last URL forever: `goto_line` has clamped, so the caret cannot advance, and the visual
    # test says there is still somewhere to go. The key does nothing at all.
    def at_bottom?(visual : Bool = true) : Bool
      last = @size - 1
      return false unless @cursor.cy >= last
      return true unless visual && wrapping?
      lay = layout_of(last, @last_cw)
      lay.row_of(@cursor.cx) >= lay.rows - 1
    end

    # --- mouse ----------------------------------------------------------------

    # Place the caret at (mx, my) inside `rect` — the SAME rect `render` was given.
    # `selecting` is the drag half: the anchor stays where the press left it.
    def click(rect : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      @word_press = nil
      return if empty? || rect.empty?
      # The scroll gauge rides `rect.right` (see render) — a click on that column scrolls
      # instead of placing the read caret, for every ReadPane at once: History detail, Probe
      # AFFECTED, the Miner FINDING, the Comparer, the Fuzzer result. Through `scroll_view`,
      # which pulls the caret into the new window so `ensure_visible` cannot snap it back.
      # Not on a DRAG — a selection extending past the right edge must keep growing.
      if !selecting && (top = Frame.scroll_gauge_top(rect, @size, mx, my))
        seek_scrollbar(top)
        return
      end
      # A drag that has left the pane through the TOP scrolls the view up under it, one row per
      # motion report, so a selection can be grown past the first visible row. Downward already
      # worked — the hit test puts the caret past the window's last row and `ensure_visible`
      # follows it — while upward pinned to row 0 and stopped there, so a range taller than the
      # pane could only ever be dragged in one direction. The anchor is moved DIRECTLY rather
      # than through `scroll_view`, which ends by pulling the caret into the window and would
      # undo the placement two lines below.
      #
      # Under wrap the step is in VISUAL rows, walked through the anchor: `@scroll + row` is a
      # logical line index, and on a wrapped pane that skips a whole line's worth of rows per
      # motion report instead of one.
      row = my - rect.y
      if row < 0 && selecting
        if wrapping?
          @scroll, @scroll_sub = Wrap.step_back(@scroll, @scroll_sub, -row, layout_fn(@last_cw))
        else
          @scroll = {@scroll + row, 0}.max
        end
      end
      character = place_caret_at(rect, mx, my, selecting)
      @word_press = {mx, my, @cursor.cy, character} unless selecting
      # A line-select pane has no meaningful column, so a drag there grows whole lines — from
      # the row the PRESS landed on. It used to call `select_line`, which re-anchors at the
      # caret's own row: every motion event destroyed the press anchor, so dragging across
      # eight rows of the Comparer selected (and copied) only the row under the pointer.
      @cursor.extend_lines_to(@cursor.cy, @size, @line_at) if @line_select_only && selecting
      ensure_visible
    end

    # Double-click: take the word under the pointer. Always false in `line_select_only` mode —
    # there is no single run of text under the pointer to take.
    def select_word(rect : Rect, mx : Int32, my : Int32) : Bool
      return false if empty? || rect.empty? || @line_select_only
      press = @word_press
      @word_press = nil
      character = if press && press[0] == mx && press[1] == my && press[2] == @cursor.cy
                    press[3]
                  else
                    place_caret_at(rect, mx, my, false)
                  end
      took = character ? @cursor.select_word_at_cursor(@size, @line_at, character: character) : false
      ensure_visible
      took
    end

    # The caret half of both mouse gestures. Without wrap this is `ReadCursor`'s own hit test;
    # with it, the row list the draw laid down is inverted instead.
    private def place_caret_at(rect : Rect, mx : Int32, my : Int32, selecting : Bool) : Int32?
      gw = gutter_w(rect)
      unless wrapping?
        return @cursor.click_to_cursor(rect, mx, my, @scroll, @size, @line_at, gw, @xscroll, selecting)
      end
      row = my - rect.y
      # A drag above the pane pins to its first visible row (the pointer left the top edge with
      # the button down); a plain click there belongs to whatever is drawn above.
      if row < 0
        return nil unless selecting
        row = 0
      end
      # Rebuilt from the same rect and the same anchor `render` used rather than read off
      # `last_rows`, so the mapping also holds for a click that arrives before the first frame
      # and there is exactly one definition of where a row begins.
      cw = {rect.w - gw, 0}.max
      rows = visible_rows(cw, rect.h)
      return nil if rows.empty?
      vr = rows[row]? || rows[rows.size - 1]
      # `Wrap.row_index` is the exact inverse of `Wrap.row_col`, the measure the draw, the
      # caret and the band all share — so a click lands on the cell the caret would paint, on
      # a continuation row as much as on a first one. It clamps to the row's own end, so a
      # click past the text of a wrapped row stops at the break instead of running into the
      # next row's characters.
      #
      # `nearest: true` because this is a POINTER: it rounds to the closer edge of the cluster
      # the column lands in, so the right half of a wide glyph resolves to the position AFTER
      # it. Without it half of every pointer position over CJK or Hangul lands a character
      # short. Same rule the unwrapped branch gets from `Screen.column_for_click`, and the same
      # one `TextArea#click_to_cursor` passes; the caret's own ↓ deliberately does not (a goal
      # column rounded up drifts one glyph right per row).
      hit = Wrap.row_pointer(line(vr.li), nil, vr.a, vr.b, mx - (rect.x + gw), width: cw)
      @cursor.move_to(vr.li, hit.caret, selecting: selecting)
      hit.character if rows[row]?
    end

    # --- render ---------------------------------------------------------------

    # The state half of `render`, for a pane that draws its OWN rows and so never calls it: the
    # Comparer paints two diff columns per row, and the Miner / Probe / Sequencer details paint
    # label-and-value fields. They still need a viewport height (pages, the wheel and the
    # selection-follow scroll are all measured in it) and they still need `scroll` clamped to the
    # text — so they call this where `render` would have gone, then read `scroll` and `cursor` to
    # place their own rows and their own band.
    #
    # Returns the first visible line, which is what such a painter loops from. A pane on this
    # path must not enable `wrap`: it maps a logical line index straight onto a screen row, and
    # under wrap that mapping is exactly the one that stops holding.
    def viewport_top(h : Int32) : Int32
      @last_h = h
      @scroll = @scroll.clamp(0, {@size - h, 0}.max)
      @scroll
    end

    # Whether `li` is inside the selection (or, with nothing selected, is the caret's row) — the
    # row-band test for a self-drawing pane. Char columns are deliberately not exposed here: a
    # pane that draws its own rows is one whose screen row is not a single run of the text.
    def row_marked?(li : Int32) : Bool
      if r = @cursor.selected_line_range
        li >= r[0] && li <= r[1]
      else
        li == @cursor.cy
      end
    end

    # Draw the pane into `rect` (the framed INTERIOR — pass what a `Frame.card` left inside).
    # `styled_at` supplies a coloured overlay per line; without it the plain line is drawn in
    # `fg`. The caret and the band are painted from the PLAIN line either way, so they land on
    # the cells the draw advanced over.
    def render(screen : Screen, rect : Rect, focused : Bool,
               styled_at : (Int32 -> Highlight::Line)? = nil,
               fg : Color = Theme.text, bg : Color = Theme.bg) : Nil
      if rect.empty?
        @last_rows.clear
        @last_cw = @last_h = 0
        @word_press = nil
        return
      end
      @last_h = rect.h
      gw = gutter_w(rect)
      cw = {rect.w - gw, 0}.max
      @last_cw = cw
      clamp_anchor(cw, rect.h)
      ensure_visible if focused

      rows = visible_rows(cw, rect.h)
      @last_rows = rows
      clamp_xscroll(rows, cw)
      # `line_at` is called once per LOGICAL line, not once per drawn row: a wrapped line can
      # fill the whole viewport, and materialising it per row would multiply the cost of the one
      # case wrap exists to display.
      cached_li = -1
      cached_line = ""
      # `mark_search` scans the WHOLE logical line; the pane's memo keeps that scan across the
      # rows and frames that draw the same line (see `Wrap::SearchMemo`).
      @search_memo.clear if @search_hl.empty?
      # …and the STYLED line, which had been left out of that rule even though it is the more
      # expensive of the two providers: `styled_at` tokenises the line where `line_at` only
      # materialises it, and `draw_row` was calling it once per DRAWN ROW. A wrapped 4 KB JSON
      # line filling the viewport was therefore re-tokenised ~`rect.h` times per frame — the
      # exact multiplication `TextArea#styled_line` already memoises away for its own draw.
      # Only the per-row SLICE of it is row-specific, and that stays in `draw_row`.
      cached_styled = nil.as(Highlight::Line?)
      rows.each_with_index do |vr, i|
        if vr.li != cached_li
          cached_li = vr.li
          cached_line = @line_at.call(vr.li)
          cached_styled = styled_at.try(&.call(vr.li))
        end
        draw_row(screen, rect, rect.y + i, vr, cached_line, gw, cw, focused, cached_styled, fg, bg)
        # Between the text and the chrome ON PURPOSE: the band goes OVER the drawn glyphs (it
        # is what makes a match findable at a glance) and UNDER the caret/selection, so the
        # match the ^F prompt just jumped to still shows where the cursor sits inside it.
        unless @search_hl.empty?
          Wrap.mark_search(screen, rect.x + gw, rect.y + i, cached_line, vr.a, vr.b,
            @search_hl, rect.x + gw + cw, xoff: @xscroll, memo: @search_memo)
        end
        paint_chrome(screen, rect.x + gw, rect.y + i, vr, cached_line, cw) if focused
      end
      # The gauge stays in LOGICAL lines under wrap — a deliberate approximation, matching
      # `TextArea#render`: it is a proportion indicator, not a coordinate.
      Frame.scroll_gauge(screen, rect, @size, @scroll, focused, bg: bg) { |pos| seek_scrollbar(pos.top) }
    end

    # The vertical anchor, clamped to the text: a plain line index without wrap, the
    # `(line, sub-row)` pair with it.
    private def clamp_anchor(cw : Int32, h : Int32) : Nil
      if wrapping?
        @xscroll = 0 # `wrap` has no sideways — pinned here as well as in `hscroll`
        clamp_wrapped_anchor(cw, h)
      else
        @scroll_sub = 0 # no continuation rows to anchor into; the twin of the `xscroll` pin above
        @scroll = @scroll.clamp(0, {@size - h, 0}.max)
      end
    end

    # The h-scroll ceiling for a pane the OPERATOR scrolls by hand (`hscroll`): the widest row
    # currently on screen, so one whose long line scrolled off can always be scrolled back.
    #
    # Skipped entirely for a `wrap` pane, in both of its modes. Wrapped there is nothing off to
    # the side; unwrapped the offset is caret-driven, and this ceiling is one column short of
    # what an end-of-line caret needs (it sits one past the last char) — so on the widest row
    # on screen the two would fight and the caret would be clipped away. `ensure_visible_x`
    # self-clamps, which is why it can be the only writer.
    #
    # draw_width_upto, not display_width: these rows go out through `screen.text` /
    # `Highlight.draw`, which advance ≥1 cell per grapheme. A control byte scores 0 on the raw
    # measure, which used to pin the clamp short and leave the tail of such a line unreachable.
    # `_upto` keeps the per-frame early exit on a huge single line.
    private def clamp_xscroll(rows : Array(Wrap::Row), cw : Int32) : Nil
      return if @wrap
      widest = rows.max_of? { |vr| Screen.draw_width_upto(@line_at.call(vr.li), @xscroll + cw + 1) } || 0
      @xscroll = @xscroll.clamp(0, {widest - cw, 0}.max)
    end

    # One drawn row: its gutter cell and its slice of `plain`, coloured through `styled` when
    # the caller supplied a `styled_at` provider. `styled` is the WHOLE logical line, already
    # resolved once by the caller (see the memo in `render`) — this only slices it to the row.
    # The chrome (band + caret) goes over the top of it separately.
    private def draw_row(screen : Screen, rect : Rect, y : Int32, vr : Wrap::Row, plain : String,
                         gw : Int32, cw : Int32, focused : Bool,
                         styled : Highlight::Line?, fg : Color, bg : Color) : Nil
      if gw > 0
        # The line number rides the FIRST visual row of a logical line and nothing else (Burp
        # style). A continuation row gets a blank of the same width rather than no write at all,
        # so the text column stays put and no stale digits survive there.
        if vr.sub == 0
          Gutter.draw(screen, rect.x, y, vr.li, gw, current: focused && vr.li == @cursor.cy)
        else
          screen.text(rect.x, y, " " * {gw - 1, 0}.max, Theme.muted, width: gw)
        end
      end
      whole = vr.a == 0 && vr.b >= plain.size
      if sl = styled
        # Char offsets, not columns: `Wrap::Layout` decided the break by walking clusters and
        # handed back char indices, so slicing by column here would re-derive it with a second
        # measure — and the colours would land off the glyphs they belong to.
        sl = Highlight.slice_chars(sl, vr.a, vr.b) unless whole
        sl = Highlight.slice_left(sl, @xscroll) if @xscroll > 0
        Highlight.draw(screen, rect.x + gw, y, sl, bg: bg, width: cw)
      else
        text = whole ? plain : plain[vr.a...vr.b]
        text = Highlight.slice_left_text(text, @xscroll) if @xscroll > 0
        screen.text(rect.x + gw, y, text, fg, bg, width: cw)
      end
    end

    # The selection band + the block caret for one drawn row, over whatever the base draw put
    # there. Both measure the PLAIN line with `Wrap.row_col`, which is what `screen.text` and
    # `Highlight.draw` advance by — so the tint covers the glyphs it addresses.
    private def paint_chrome(screen : Screen, x : Int32, y : Int32, vr : Wrap::Row, plain : String,
                             cw : Int32) : Nil
      return if cw <= 0
      # Clip the selected columns to this visual row. A multi-line drag
      # must never fetch off-screen lines just to paint the viewport.
      if span = @cursor.highlight_span(vr.li, plain.size, @size)
        paint_span_bg(screen, x, y, plain, span, vr, cw)
      end
      return unless vr.li == @cursor.cy
      cx = @cursor.cx.clamp(0, plain.size)
      # The caret belongs to exactly one row: the one whose slice contains it, with the end of
      # a wrapped row losing to the row it starts (`Wrap::Layout#row_of`'s rule, spelled out
      # here because `ReadCursor` holds no layout of its own).
      return unless cx >= vr.a && (cx < vr.b || vr.b >= plain.size)
      cx = Screen.cluster_start(plain, cx)
      px = x + Wrap.row_col(plain, nil, vr.a, cx) - @xscroll
      return if px < x || px >= x + cw
      ch = Screen.caret_glyph(plain, cx)
      # A continuation cell or expanded badge must stay inside the pane.
      ch = ' ' if px + Screen.grapheme_cols(ch.to_s) > x + cw
      screen.cell(px, y, ch, Theme.bg, Theme.accent_bg)
      screen.cursor(px, y)
    end

    # Cluster-wise, matching the base draw and the caret. Summing `draw_width` over single
    # CHARS is the retired per-codepoint measure: it drifts right by each cluster's inflation
    # (1 column for a skin tone, 9 for a ZWJ family) and drawing char-by-char also shreds a
    # cluster across cells. Span edges snap outward so the tint covers whole glyphs.
    #
    # Row boundaries are already complete glyphs. Only selection endpoints
    # inside the row need to be checked against the original line.
    private def paint_span_bg(screen : Screen, x : Int32, y : Int32, plain : String,
                              span : {Int32, Int32}, vr : Wrap::Row, cw : Int32) : Nil
      x0, x1 = span
      return if x0 >= vr.b || x1 <= vr.a
      a = x0 <= vr.a ? vr.a : Screen.cluster_start(plain, x0)
      b = x1 >= vr.b ? vr.b : Screen.cluster_end(plain, x1)
      px = x + Wrap.row_col(plain, nil, vr.a, a) - @xscroll
      Wrap.each_cluster(plain, a, b) do |seg|
        break if px >= x + cw
        w = Screen.draw_width(seg)
        break if px + w > x + cw
        screen.text(px, y, seg, Theme.text, Theme.accent_bg) if px >= x
        px += w
      end
    end

    private def gutter_w(rect : Rect) : Int32
      @gutter ? {Gutter.width(@size), rect.w}.min : 0
    end

    # Keep the caret's line inside the window. Selection-follow, like every list in the tree.
    private def ensure_visible(*, find : Bool = false) : Nil
      return if @last_h <= 0
      if wrapping?
        cw = @last_cw
        @scroll = @scroll.clamp(0, {@size - 1, 0}.max)
        csub = layout_of(@cursor.cy, cw).row_of(@cursor.cx)
        @scroll, @scroll_sub = Wrap.ensure_visible(@scroll, @scroll_sub, @cursor.cy, csub, @last_h, layout_fn(cw))
        return
      end
      ensure_visible_x(find)
      cy = @cursor.cy
      if cy < @scroll
        @scroll = cy
      elsif cy >= @scroll + @last_h
        @scroll = cy - @last_h + 1
      end
      @scroll = @scroll.clamp(0, {@size - @last_h, 0}.max)
    end

    # Horizontal companion to `ensure_visible`, and the ONLY way sideways on a pane whose wrap
    # the Display preference turned off: the h-scroll bindings those panes carried were deleted
    # when they started wrapping, so ⇧←/→ moves the caret and the view has to come with it.
    #
    # Gated on `@wrap` rather than on `!wrapping?` alone. A pane that never asked for wrap keeps
    # a horizontal offset the operator placed by hand (`hscroll`), and dragging that offset back
    # to a caret nobody moved is exactly the two-measures-fighting-per-frame failure the History
    # detail's retired reveal clamp had.
    #
    # `Wrap.row_col`, cluster-wise, because that is the measure `Highlight.slice_left` consumes
    # the offset in and the one the draw advances by — a second measure beside it is this
    # module's standing hazard, and on a tabbed line the two disagreeing left the caret unable
    # to scroll into view at all.
    #
    # The "does the line even need scrolling" test goes through `draw_width_upto`, which stops
    # counting at `cw + 1` columns: a minified body line reaches megabytes, and measuring it
    # whole every frame to conclude "wider than 80" is the one O(line) question this pane has
    # no reason to ask.
    # `find`: a ^F jump seats the match mid-pane (`Wrap.find_xscroll`), not at the edge.
    private def ensure_visible_x(find : Bool = false) : Nil
      return unless @wrap # opt-in pane, wrap switched off app-wide
      cw = @last_cw
      if cw <= 0 || empty?
        @xscroll = 0
        return
      end
      line = line(@cursor.cy.clamp(0, @size - 1))
      cx = Screen.cluster_start(line, @cursor.cx.clamp(0, line.size))
      if cx == line.size
        # The blank end caret needs a column even on an exact fit. On
        # resize restore as much preceding text as the pane can hold.
        @xscroll = {Screen.draw_width(line) + 1 - cw, 0}.max
        return
      end
      if Screen.draw_width_upto(line, cw + 1) <= cw
        @xscroll = 0
        return
      end
      curx = Wrap.row_col(line, nil, 0, cx)
      cols = Screen.grapheme_cols(Screen.caret_glyph(line, cx).to_s)
      cols = 1 if cols > cw # paint_chrome draws a blank in this case
      @xscroll = Wrap.find_xscroll(curx, cw) if find
      @xscroll = @xscroll.clamp({curx + cols - cw, 0}.max, curx)
    end

    # --- soft-wrap layout ------------------------------------------------------
    # Everything below is inert (or trivially one-row-per-line) while `wrap` is off.

    # Wrap is only meaningful once a render has told us how wide the content column is — every
    # mapping outside render needs that width, and guessing one would put the caret on a
    # different row than the draw did.
    private def wrapping? : Bool
      wrap_on? && @last_cw > 0 && @size > 0
    end

    # The pane's opt-in AND the app-wide preference. Read live rather than latched at
    # construction: the Display toggle has to reach panes that were built at startup, and every
    # mapping here derives from `wrapping?` per call, so a flip is one frame away. Nothing is
    # invalidated on the flip — a `Wrap::Layout` is a pure function of (line, width), so a memo
    # built while wrapping stays correct if wrap comes back — but `xscroll` and `scroll_sub` are
    # each other's dead state, and the branch that owns them zeroes the other one.
    private def wrap_on? : Bool
      @wrap && Settings.wrap_lines?
    end

    private def drop_text_caches : Nil
      @search_memo.clear
      @wrap_cache.clear
      @wrap_w = -1
    end

    # The wrap of line `li` at content width `cw`, memoized on (content, cw). See `source` for
    # what invalidates it and why the invalidation is the caller's to time.
    private def layout_of(li : Int32, cw : Int32) : Wrap::Layout
      if @wrap_w != cw
        @wrap_cache.clear
        @wrap_w = cw
      end
      if hit = @wrap_cache[li]?
        return hit
      end
      @wrap_cache.clear if @wrap_cache.size >= WRAP_CACHE_CAP
      @wrap_cache[li] = Wrap.layout(line(li), cw, words: @words)
    end

    private def layout_fn(cw : Int32) : Int32 -> Wrap::Layout
      ->(i : Int32) { layout_of(i, cw) }
    end

    # The rows the pane shows, top to bottom. Without wrap this is the identity it always was:
    # one row per logical line from `@scroll`, `sub` 0, the whole line.
    private def visible_rows(cw : Int32, h : Int32) : Array(Wrap::Row)
      unless wrapping?
        rows = Array(Wrap::Row).new({h, 0}.max)
        return rows if h <= 0
        (0...h).each do |i|
          li = @scroll + i
          break if li >= @size
          rows << Wrap::Row.new(li, 0, 0, line(li).size)
        end
        return rows
      end
      @scroll = @scroll.clamp(0, @size - 1)
      Wrap.rows(@scroll, @scroll_sub, h, @size, layout_fn(cw))
    end

    # The wrapped equivalent of clamping `@scroll` to `size - h`: refuse an anchor further down
    # than the one that puts the buffer's LAST visual row on the pane's bottom line. Found by
    # walking back one viewport from that row, so it costs O(h) and never counts the document.
    private def clamp_wrapped_anchor(cw : Int32, h : Int32) : Nil
      @scroll = @scroll.clamp(0, @size - 1)
      mli, msub = Wrap.max_anchor(@size, h, layout_fn(cw))
      if @scroll > mli || (@scroll == mli && @scroll_sub > msub)
        @scroll = mli
        @scroll_sub = msub
      end
    end

    # The gauge measures logical lines. Jump directly to the anchor, then
    # let the usual viewport clamp and caret reconciliation handle wrapping.
    def seek_scrollbar(top : Int32) : Nil
      return if @last_h <= 0 || @size <= @last_h
      @scroll, @scroll_sub = wrapping? ? Wrap.scroll_anchor(top, @size, @last_h, layout_fn(@last_cw)) : {top, 0}
      @cursor.scroll_without_selecting { scroll_view(0) }
    end

    # Wheel under soft wrap: `step` is VISUAL rows, so one notch moves one drawn row even when
    # that row is the middle of a wrapped line. The anchor walks; nothing counts the buffer's
    # total rows.
    private def scroll_view_wrapped(step : Int32) : Nil
      cw = @last_cw
      return if cw <= 0
      fn = layout_fn(cw)
      @scroll, @scroll_sub = if step < 0
                               Wrap.step_back(@scroll, @scroll_sub, -step, fn)
                             else
                               Wrap.step_forward(@scroll, @scroll_sub, step, @size, fn)
                             end
      clamp_wrapped_anchor(cw, @last_h)
      # Pull the caret into the new window so `render`'s `ensure_visible` doesn't snap the view
      # straight back (mirrors the unwrapped branch). The comparison has to be in VISUAL rows: a
      # caret on line 0 is "inside" a window starting at row 3 of line 0 only by logical-line
      # arithmetic, and that arithmetic is what made the wheel fight `ensure_visible` to a halt.
      rows = visible_rows(cw, @last_h)
      return if rows.empty?
      first = rows[0]
      last = rows[rows.size - 1]
      cy, cx = @cursor.cy, @cursor.cx
      if cy < first.li || (cy == first.li && cx < first.a)
        cy, cx = first.li, first.a
      elsif cy > last.li || (cy == last.li && layout_of(last.li, cw).row_of(cx) > last.sub)
        cy, cx = last.li, last.a
      end
      sync_caret(cy, cx)
    end

    private def sync_caret(cy : Int32, cx : Int32) : Nil
      text = line(cy)
      @cursor.sync(cy, Screen.cluster_start(text, cx.clamp(0, text.size)))
    end

    # Where the caret would land `dr` VISUAL rows away, or nil when this pane has nothing to
    # wrap (soft wrap off, or no render has measured the content width yet) — in which case a
    # visual row IS a logical line and the caller's plain step is already right.
    private def visual_row_target(dr : Int32) : {Int32, Int32}?
      return nil unless wrapping?
      return nil if dr == 0
      cw = @last_cw
      Wrap.step_caret(@cursor.cy, @cursor.cx, dr, @size, @line_at, layout_fn(cw))
    end
  end
end
