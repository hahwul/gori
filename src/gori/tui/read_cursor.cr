require "./screen"
require "./line_edit"
require "./geometry"

module Gori::Tui
  # Cursor + optional anchor selection for read-only panes (Repeater response, request
  # READ mode). Plain-text lines are supplied by the owner; scroll is external.
  #
  # Two access shapes are supported:
  # - `Array(String)` — fine for small/bounded panes (WS transcript, diff, reveal)
  # - `(size, line_at)` — lazy provider used by BodyLines-backed req/resp views so
  #   caret move / wheel scroll / selection paint never materialise every off-screen
  #   line on a multi-MiB body.
  class ReadCursor
    # Both sources support indexing. Pass arrays directly to avoid a
    # capturing Proc on each key press, selection read and highlight.
    private alias Lines = Array(String) | Proc(Int32, String)

    getter cy : Int32
    getter cx : Int32

    # Whether the held selection came from `select_line` and is still WHOLE LINES by intent:
    # a vertical step then grows it a line at a time (`extend_lines`) instead of carrying the
    # caret's column into a char rectangle, and a delete or copy over it is linewise even where
    # the span's shape could not say so (an empty last line ends at column 0). Every other
    # write to the anchor drops it; `extend_lines_to` keeps it, since it keeps whole lines.
    getter? linewise : Bool = false

    def initialize
      @cy = 0
      @cx = 0
      @anchor = nil.as({Int32, Int32}?)
    end

    # Whether a NON-EMPTY selection is held. Emptiness matters for the same reason it does in
    # `TextArea#selection?`, which already answers this way: an anchor sitting exactly on the
    # caret — a drag that came back to the cell it started in, ⇧→ then ⇧← — selects no
    # characters, so `highlight_spans` paints nothing and there is nothing on screen to say a
    # selection exists. Reporting one anyway made `y` copy "" (the `|| current_line` fallback
    # in every `copy_text` never fired, because `selection_text` returned "" rather than nil)
    # and report "copied 0b to clipboard" over an invisible selection the operator could not
    # see to clear.
    def selection? : Bool
      a = @anchor
      return false unless a
      !(a[0] == @cy && a[1] == @cx)
    end

    def clear_selection : Nil
      @anchor = nil
      @linewise = false
    end

    # A scrollbar can pull the caret into its new viewport. Only drop the
    # anchor when that actually happens, so a scroll never extends the band.
    def scroll_without_selecting(&) : Nil
      before = {@cy, @cx}
      yield
      clear_selection if before != {@cy, @cx}
    end

    def reset : Nil
      @cy = 0
      @cx = 0
      @anchor = nil
      @linewise = false
    end

    # Sync from an external caret (e.g. TextArea cy/cx) without disturbing selection.
    def sync(cy : Int32, cx : Int32) : Nil
      @cy = cy
      @cx = cx
    end

    # Adopt an explicit anchor+caret pair as this cursor's selection. The one range SETTER —
    # `select_line` and `select_word_at_cursor` derive their span from the buffer, and `move`
    # grows one a step at a time, so a caller handing over a span computed elsewhere had no
    # way in. Used when leaving INSERT: the editor's own `@sel_anchor` selection is transferred
    # here so `esc` then `y` copies what was selected in INS, instead of dropping it (see
    # `TextReadState#adopt_editor_selection`).
    #
    # No clamping: the caller owns the buffer these coordinates came from, and both
    # `highlight_spans` and `selection_text` clamp per line as they read. An anchor equal to
    # the caret collapses the selection, which `selection?` already reports as none.
    def select_range(anchor_cy : Int32, anchor_cx : Int32, cy : Int32, cx : Int32) : Nil
      @linewise = false
      @anchor = {anchor_cy, anchor_cx}
      @cy = cy
      @cx = cx
    end

    # Select the entire current line (anchor at col 0, caret at EOL).
    def select_line(lines : Array(String)) : Nil
      select_line(lines.size, lines)
    end

    def select_line(size : Int32, line_at : Lines) : Nil
      return if size <= 0
      @cy = @cy.clamp(0, size - 1)
      @anchor = {@cy, 0}
      @cx = line_at[@cy].size
      @linewise = true
    end

    # Move the caret. `selecting` (shift held) grows/shrinks the selection from a fixed anchor.
    #
    # A VERTICAL step KEEPS THE COLUMN, clamped to the line it lands on — exactly what the
    # unshifted branch below does, so ⇧↓ ends where a plain ↓ would. It used to snap the caret
    # to the destination line's END instead, and that snap was wrong in both directions:
    #
    # - UPWARD it selected nothing. The boundary columns belong to their document-order lines
    #   (see `selection_text`), so a caret above the anchor puts the CARET column on the top
    #   line — and the caret was at that line's EOL, making the top line contribute `line[EOL..]`
    #   = "". From column 0, the whole of ⇧↑ was one "\n": `highlight_spans` painted no band at
    #   all and `y` copied a single byte. Live: ⇧↓⇧↓ in the Comparer copied 47b, ⇧↑ copied 1b.
    # - DOWNWARD it only LOOKED line-wise, and only when `cx` happened to be 0. Arrive on the
    #   line by pressing → a few times first and ⇧↓ started mid-line.
    #
    # `move_to`, the path a soft-wrapped pane already takes, has always kept the column and
    # states the rule this now shares: "⇧↓ has to end exactly where a plain ↓ would or the
    # selection covers rows the operator never crossed". The History detail runs on it and is
    # the pane where ⇧↑ works today; this is the same behaviour for everything else.
    #
    # A pane that wants WHOLE LINES from a vertical step wants `extend_lines`, which does it
    # correctly in both directions rather than as a side effect of an EOL snap.
    def move(dr : Int32, dc : Int32, lines : Array(String), selecting : Bool = false) : Nil
      move(dr, dc, lines.size, lines, selecting)
    end

    def move(dr : Int32, dc : Int32, size : Int32, line_at : Lines, selecting : Bool = false) : Nil
      return if size <= 0
      # Clamp `@cy` into the CURRENT document before anything reads a line off it. The owner
      # swaps the response document under this cursor on a re-send, a diff/hex toggle, a WS
      # transport flip and a reveal, zeroing scroll but NOT the caret — so a caret parked deep
      # in a long response, followed by a `→`/`l` after the reply came back short (or a 1-line
      # diff), reached the `dc != 0` branches below with a stale `@cy` and `line_at[@cy]`
      # raised `IndexError`. Three such raises inside 10s trip the tick-error limit and take
      # the whole TUI down (`Runner#absorb_tick_error`). The vertical branch already re-clamps;
      # this makes the horizontal one safe too, at the one place every `move` passes through.
      @cy = @cy.clamp(0, size - 1)
      if dr != 0
        cy = (@cy + dr).clamp(0, size - 1)
        line = line_at[cy]
        move_to(cy, Screen.cluster_start(line, @cx.clamp(0, line.size)), selecting)
      elsif dc != 0
        move_horizontal(dc, size, line_at, selecting)
      else
        move_to(@cy, @cx, selecting)
      end
    end

    # A plain arrow may cross a line boundary. Shift stops at the edge,
    # but both gestures step over the entire glyph in their direction.
    private def move_horizontal(dc : Int32, size : Int32, line_at : Lines, selecting : Bool) : Nil
      line = line_at[@cy]
      target = @cx + dc
      if !selecting && target < 0 && @cy > 0
        move_to(@cy - 1, line_at[@cy - 1].size)
      elsif !selecting && target > line.size && @cy + 1 < size
        move_to(@cy + 1, 0)
      else
        target = target.clamp(0, line.size)
        cx = dc > 0 ? Screen.cluster_end(line, target) : Screen.cluster_start(line, target)
        move_to(@cy, cx, selecting)
      end
    end

    # Grow a WHOLE-LINE selection by `dr` rows — the vertical gesture of a pane whose screen
    # row is not one run of text (the Comparer's two diff columns, the Miner/Sequencer field
    # lists), where a char rectangle would address cells that are not next to each other.
    #
    # It assigns BOTH boundary columns by direction, which is what an EOL snap could never do:
    # the end that is the TOP of the selection takes column 0 and the end that is the BOTTOM
    # takes its own line's EOL, so the span is whole lines whichever way the operator travelled
    # and whatever column the caret happened to carry in.
    def extend_lines(dr : Int32, size : Int32, line_at : Lines) : Nil
      return if size <= 0
      @anchor ||= {@cy, @cx}
      extend_lines_to(@cy + dr, size, line_at)
    end

    # `extend_lines` for a destination the owner resolved — the row a drag's pointer is over.
    # The anchor's ROW is kept (a drag must grow from where the press landed); only the two
    # columns are re-derived, so calling this per motion event is idempotent.
    def extend_lines_to(cy : Int32, size : Int32, line_at : Lines) : Nil
      return if size <= 0
      a = (@anchor ||= {@cy, @cx})
      ay = a[0].clamp(0, size - 1)
      @cy = cy.clamp(0, size - 1)
      if @cy < ay
        @anchor = {ay, line_at[ay].size} # anchor is the BOTTOM end → its line's EOL
        @cx = 0                          # caret is the TOP end → its line's start
      else
        @anchor = {ay, 0}
        @cx = line_at[@cy].size
      end
    end

    # Put the caret on an ALREADY-RESOLVED position, applying `move`'s anchor rules: shift
    # pins the far end where the caret stands now, an unmodified move collapses the
    # selection. For a destination only the owner can compute — the visual row a soft-wrapped
    # ↑/↓ lands on, which needs a layout this class deliberately does not have (see
    # `Wrap.step_caret`, and `RepeaterView#paint_request_read_chrome` on why it has none).
    #
    # Under wrap the caret stops mid-line at the display column it kept, and ⇧↓ has to end
    # exactly where a plain ↓ would or the selection covers rows the operator never crossed.
    # `move` now keeps the column on a vertical step for the same reason (it used to snap to
    # end-of-line — see there for what that cost), so the two agree and the char rectangle is
    # the single model. A pane that wants whole lines asks for them with `extend_lines`.
    def move_to(cy : Int32, cx : Int32, selecting : Bool = false) : Nil
      @linewise = false
      if selecting
        @anchor ||= {@cy, @cx}
      else
        @anchor = nil
      end
      @cy = cy
      @cx = cx
    end

    # `selecting` is the DRAG half: keep (or plant) the anchor and move the caret, so the
    # selection follows the pointer — the mouse spelling of ⇧arrows.
    def click_to_cursor(rect : Rect, mx : Int32, my : Int32, scroll : Int32,
                        size : Int32, line_at : Lines,
                        gutter_w : Int32 = 0, xscroll : Int32 = 0,
                        selecting : Bool = false) : Int32?
      return nil if rect.empty? || size <= 0
      row = my - rect.y
      # A drag above the pane pins to its first visible row (the pointer left the top edge
      # with the button down); a plain click there belongs to whatever is drawn above.
      if row < 0
        return nil unless selecting
        row = 0
      end
      selecting ? (@anchor ||= {@cy, @cx}) : (@anchor = nil)
      @linewise = false
      @cy = {scroll + row, size - 1}.min
      cx0 = rect.x + gutter_w
      line = line_at[@cy]
      hit = Screen.pointer_hit(line, mx - cx0 + xscroll, left: xscroll, width: rect.w - gutter_w)
      @cx = hit.caret
      hit.character if rect.contains?(mx, my) && mx >= cx0 && scroll + row < size
    end

    # The word half of `select_word_at`, without the hit test — for a caller that has already
    # placed the caret through a layout only IT can invert (a soft-wrapped editor pane).
    def select_word_at_cursor(lines : Array(String), *, character : Int32 = @cx) : Bool
      select_word_at_cursor(lines.size, lines, character: character)
    end

    def select_word_at_cursor(size : Int32, line_at : Lines, *, character : Int32 = @cx) : Bool
      return false if size <= 0
      @cy = @cy.clamp(0, size - 1)
      line = line_at[@cy]
      return false unless span = LineEdit.word_span(line, character)
      a, b = span
      @linewise = false
      @anchor = {@cy, a}
      @cx = b
      true
    end

    # The selection as a DOCUMENT-ORDERED {y0, x0, y1, x1}, or nil when there is none (or it is
    # empty, see `selection?`). Each end is clamped to the line it names, the way
    # `selection_text` clamps as it reads, so a caller can hand the span to an editor as is.
    def selection_span(lines : Array(String)) : {Int32, Int32, Int32, Int32}?
      a = @anchor
      return nil unless a && selection?
      return nil if lines.empty?
      ay = a[0].clamp(0, lines.size - 1)
      cy = @cy.clamp(0, lines.size - 1)
      ax = a[1].clamp(0, lines[ay].size)
      cx = @cx.clamp(0, lines[cy].size)
      return nil if ay == cy && ax == cx
      (ay < cy || (ay == cy && ax < cx)) ? {ay, ax, cy, cx} : {cy, cx, ay, ax}
    end

    # 0-based line indices spanned by a line-oriented selection (inclusive).
    def selected_line_range : {Int32, Int32}?
      a = @anchor
      return nil unless a
      ay = a[0]
      lo = {ay, @cy}.min
      hi = {ay, @cy}.max
      {lo, hi}
    end

    # Plain text for clipboard: line selection copies whole lines; char selection
    # copies the rectangular span from anchor to caret (LF-joined when multi-line).
    def selection_text(lines : Array(String)) : String?
      selection_text(lines.size, lines)
    end

    def selection_text(size : Int32, line_at : Lines) : String?
      a = @anchor
      return nil unless a
      return nil if size <= 0
      ay, ax = a
      # An EMPTY selection is NO selection — nil, not "". Every `copy_text` in the tree reads
      # `selection_text(…) || current_line(…)`, so returning "" here defeated the fallback and
      # `y` on an invisible zero-width selection copied nothing. See `selection?`.
      return nil if ay == @cy && ax == @cx
      y0, y1 = {ay, @cy}.min, {ay, @cy}.max
      y0 = y0.clamp(0, size - 1)
      y1 = y1.clamp(0, size - 1)
      if y0 == y1
        x0, x1 = {ax, @cx}.min, {ax, @cx}.max
        line = line_at[y0]
        return "" if x0 >= x1 && x0 >= line.size
        left = x0.clamp(0, line.size)
        right = x1.clamp(0, line.size)
        return line if left.zero? && right == line.size
        start = Screen.byte_offset(line, left)
        return line.byte_slice(start, Screen.byte_offset(line, right) - start)
      end
      # Multi-line char rectangle. Assign the boundary columns to the lines they
      # actually belong to in DOCUMENT order: an upward selection (caret above the
      # anchor) has the CARET column on the top line and the ANCHOR column on the
      # bottom — the reverse of a downward one. The old code assumed y0==anchor /
      # y1==caret unconditionally, so an upward selection copied the wrong text AND
      # sliced a short top line past its end (`line[ax..]` with ax > size → IndexError,
      # crashing the copy). Each column is clamped to its line's length because a
      # vertical select parks the caret at EOL, which can exceed a shorter neighbour.
      # A clean full-line selection (top col 0, bottom col ≥ EOL) falls out as whole lines.
      top_x, bot_x = @cy < ay ? {@cx, ax} : {ax, @cx}
      first = line_at[y0]
      start = Screen.byte_offset(first, top_x.clamp(0, first.size))
      # Size resident selections exactly. For a lazy source stream each
      # line once in document order, including the final boundary.
      capacity = first.bytesize - start + (y1 - y0)
      if line_at.is_a?(Array(String))
        (y0 + 1...y1).each { |i| capacity += line_at[i].bytesize }
        last = line_at[y1]
        stop = Screen.byte_offset(last, bot_x.clamp(0, last.size))
        capacity += stop
      end
      String.build(capacity) do |io|
        io.write(first.to_slice[start..])
        (y0 + 1...y1).each { |yi| io << '\n' << line_at[yi] }
        last ||= line_at[y1]
        stop ||= Screen.byte_offset(last, bot_x.clamp(0, last.size))
        io << '\n'
        io.write(last.to_slice[0, stop])
      end
    end

    def current_line(size : Int32, line_at : Lines) : String
      return "" if size <= 0 || @cy < 0 || @cy >= size
      line_at[@cy]
    end

    # Per-line highlight spans {line_index, x0, x1} for selection painting (x1 exclusive).
    # Only fetches lines in the selected range (lazy-friendly).
    def highlight_spans(lines : Array(String)) : Array({Int32, Int32, Int32})
      highlight_spans(lines.size, lines)
    end

    def highlight_spans(size : Int32, line_at : Lines) : Array({Int32, Int32, Int32})
      range = selected_line_range
      return [] of {Int32, Int32, Int32} unless range && size > 0
      first = range[0].clamp(0, size - 1)
      last = range[1].clamp(0, size - 1)
      # Lazy sources can contain huge stretches of empty lines.
      spans = Array({Int32, Int32, Int32}).new({last - first + 1, 4096}.min)
      (first..last).each do |li|
        if span = highlight_span(li, line_at[li].size, size)
          spans << {li, span[0], span[1]}
        end
      end
      spans
    end

    # A renderer already holds the visible line. Resolve its selection in
    # constant space without materialising the rest of a lazy document.
    def highlight_span(li : Int32, length : Int32, size : Int32) : {Int32, Int32}?
      anchor = @anchor
      return nil unless anchor && size > 0
      ay, ax = anchor
      y0 = {ay, @cy}.min.clamp(0, size - 1)
      y1 = {ay, @cy}.max.clamp(0, size - 1)
      return nil unless y0 <= li <= y1
      if y0 == y1
        left, right = {ax, @cx}.min, {ax, @cx}.max
      else
        left, right = @cy < ay ? {@cx, ax} : {ax, @cx}
      end
      x0 = li == y0 ? left.clamp(0, length) : 0
      x1 = li == y1 ? right.clamp(0, length) : length
      {x0, x1} if x0 < x1
    end
  end
end
