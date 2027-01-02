require "./screen"
require "./theme"
require "./highlight"
require "./reveal"
require "../utf8"

module Gori::Tui
  # Soft wrap: one LOGICAL line → N VISUAL rows, Burp-style (the line number is printed
  # once, on the first row; continuation rows keep a blank gutter and align under the text).
  #
  # The break is greedy and measured in DISPLAY COLUMNS via `Screen.grapheme_cols`, never
  # `String#size`. That is the whole contract of this module and the reason it exists as one:
  # the repo has repeatedly grown a second, subtly-different width measure next to the one
  # the draw uses, and every time the two drift the pane paints in the wrong cells (#278
  # tabs, #285 emoji). A cluster is the atom — it is placed whole on a row or moved whole to
  # the next — so a wide CJK glyph can never be split across the break, and neither can a
  # combining sequence, a ZWJ family or a keycap. A single cluster WIDER than the wrap width
  # still gets a row of its own rather than being cut in half.
  #
  # Positions are raw CHARACTER indices into the source line, matching `TextArea#cx` and
  # every other column index in this codebase, so `Screen.draw_width` / `Screen.column_for`
  # keep inverting each other at the row boundaries.
  module Wrap
    # One DRAWN row of a pane: the logical line it belongs to, its index WITHIN that line
    # (`sub`), and the `[a, b)` character slice of the line it shows.
    #
    # Without wrap there is exactly one row per logical line (`sub == 0`, `a == 0`,
    # `b == line.size`). With it, `sub` is the ONLY thing a gutter consults — number on row
    # 0, blank after — so the Burp-style "one line number per logical line" rule has a
    # single home instead of being re-derived by each painter.
    record Row, li : Int32, sub : Int32, a : Int32, b : Int32

    # The wrap of ONE line at ONE width. Immutable, cheap to keep, and — for the case that
    # actually matters for performance, a multi-MB minified ASCII body line — it holds no
    # per-row array at all: ASCII is exactly one column per character (see
    # `Screen.draw_width`'s fast path, which is exact rather than an approximation), so the
    # rows are a uniform grid and every query is arithmetic. A 5 MB line costs O(1) memory
    # and O(1) per row instead of a 65k-entry offset table.
    struct Layout
      # Number of visual rows. Always ≥ 1: an empty line still occupies one row (it is
      # where the caret goes), and every mapping below assumes row 0 exists.
      getter rows : Int32

      # `starts` nil ⇒ the uniform ASCII grid; otherwise the char index each row begins at,
      # ascending, `starts[0] == 0`.
      def initialize(@len : Int32, @width : Int32, @starts : Array(Int32)?)
        s = @starts
        @rows = s ? s.size : (@len <= 0 ? 1 : 1 + (@len - 1) // @width)
      end

      # Char index where visual row `r` begins (clamped into [0, len]).
      def start_of(r : Int32) : Int32
        return 0 if r <= 0
        return @len if r >= @rows
        if s = @starts
          s[r]
        else
          {r * @width, @len}.min
        end
      end

      # Char index one past the last char of visual row `r`. The last row always ends at
      # the end of the line, so `end_of(rows - 1) == len` no matter how the grid divides.
      def end_of(r : Int32) : Int32
        r + 1 >= @rows ? @len : start_of(r + 1)
      end

      # The visual row holding char index `cx`.
      #
      # A cx sitting exactly ON a break belongs to the row it STARTS, not the one it ends —
      # that is where the caret is drawn and where a click at column 0 of the continuation
      # row resolves to, so the two agree. The end of the buffer line is the exception: it
      # terminates the last row (there is no further row to start).
      def row_of(cx : Int32) : Int32
        return 0 if cx <= 0
        return @rows - 1 if cx >= @len
        if s = @starts
          # Binary search for the last start ≤ cx.
          lo = 0
          hi = s.size - 1
          while lo < hi
            mid = (lo + hi + 1) // 2
            s[mid] <= cx ? (lo = mid) : (hi = mid - 1)
          end
          lo
        else
          {cx // @width, @rows - 1}.min
        end
      end
    end

    # Wrap `line` to `width` display columns.
    #
    # `conceal` are line-local `[a, b)` char ranges that are HIDDEN from the draw (the
    # `¦chain` segment of a §…§ marker). They occupy no cells, so they must contribute no
    # width here either — otherwise the break lands short of the right edge by however many
    # bytes the chain holds, and the marker's own row is the one that mis-paints. Concealed
    # chars stay inside whichever row their neighbours land on: a run's edges are `¦`/`§`,
    # both Grapheme_Cluster_Break=Other, so a run never straddles a cluster and a break can
    # never fall inside one.
    #
    # `words` breaks prose after the last space that fits instead of mid-word (a description,
    # a note). A row never grows past `width` for its space — the drawer ends a too-wide row in
    # `…` — so a word that exactly fills a row moves down with the space after it, and with no
    # earlier space on the row that space opens the next one. A word longer than the row still
    # breaks by cluster. Wire bytes never take it.
    #
    # `limit` is for a reader that draws the line's first `limit` rows and asks nothing else of
    # it: the walk stops there, so the head of a multi-MB minified line does not cost the whole
    # line. Those rows are exact; the layout may end in one row more, which stands for the rest.
    def self.layout(line : String, width : Int32, conceal : Array({Int32, Int32})? = nil,
                    *, reveal : Bool = false, words : Bool = false, limit : Int32? = nil) : Layout
      len = line.size
      # A degenerate width can't be divided into; one row, clipped by the drawer as before.
      return Layout.new(len, {len, 1}.max, nil) if width <= 0
      ascii = Screen.printable_ascii?(line)
      if ascii && (conceal.nil? || conceal.empty?)
        # A `words` line with no space has nowhere to break but the grid, and one with spaces
        # takes a byte walk: a pasted body in a note must not cost a grapheme walk per keystroke.
        return Layout.new(len, width, nil) unless words && len > width && line.byte_index(0x20)
        return Layout.new(len, width, ascii_word_starts(line, width, limit))
      end
      # `reveal` is Reveal.styled's visible whitespace markers. Tabs and controls can be
      # narrower there than their default named badges, so wrap at what is actually drawn —
      # and printable ASCII has neither, so it wraps as it always does.
      reveal &&= !ascii
      Layout.new(len, width, wrap_starts(line, width, conceal, reveal, words, limit))
    end

    # Estimate a single column per character. Cap the initial reserve
    # because a long line can consist of just one compound glyph.
    private def self.row_capacity(length, width, limit)
      (limit || 2048).clamp(0, {length // width, 2048}.min) + 1
    end

    # The char index each row of `line` starts at — `layout`'s cluster walk.
    private def self.wrap_starts(line : String, width : Int32, conceal : Array({Int32, Int32})?,
                                 reveal : Bool, words : Bool, limit : Int32? = nil) : Array(Int32)
      starts = Array(Int32).new(row_capacity(line.size, width, limit)) << 0
      col = 0
      i = 0
      brk = 0     # `words`: char index just past the last space on this row (0 = none yet)
      brk_col = 0 # …and the row's width up to that index
      each_wrap_glyph(line, reveal) do |chars, cols, space|
        break if limit && starts.size > limit
        w = hidden?(conceal, i) ? 0 : cols
        if words && brk > starts.last && col > 0 && col + w > width
          starts << brk # carry the partial word down
          col -= brk_col
        end
        # `col > 0`: a cluster too wide for the whole row keeps its own row rather than
        # being split — the one case where a row overflows `width` on purpose.
        if col > 0 && col + w > width
          starts << i
          col = 0
        end
        col += w
        i += chars
        if words && space
          brk = i
          brk_col = col
        end
      end
      starts
    end

    # `wrap_starts(words: true)` for printable ASCII: one byte is one char is one column.
    private def self.ascii_word_starts(line : String, width : Int32, limit : Int32?) : Array(Int32)
      # A full grid is a lower bound on the number of word-wrapped
      # rows. Keep one extra boundary for the last requested row.
      rows = (line.bytesize - 1) // width
      # A few unused columns per row otherwise double the whole table
      # near its last entry. Bound the extra reserve on very long lines.
      rows += {rows // 8, 512}.min if width >= 8
      rows = limit.clamp(0, rows) if limit
      starts = Array(Int32).new(rows + 1) << 0
      bytes = line.to_slice
      row = 0
      # Only the last space in the available columns can affect the break.
      # Bound each reverse search to one row, including for very long words.
      while bytes.size - row > width
        break if limit && starts.size > limit
        space = bytes[row, width].rindex(0x20_u8)
        row += space ? space + 1 : width
        starts << row
      end
      starts
    end

    # Share the screen's measurement pass. In normal mode single characters
    # need neither a temporary string nor another grapheme walk.
    private def self.each_wrap_glyph(line : String, reveal : Bool, &)
      if reveal
        line.each_grapheme do |g|
          str = g.to_s
          yield g.size, Reveal.grapheme_cols(str), str == " " || str == "\t"
        end
      else
        Screen.each_measured_grapheme(line) do |glyph, width, _, chars|
          yield chars, {width, 1}.max, glyph == ' ' || glyph == '\t'
        end
      end
    end

    def self.draw_width(line : String, reveal : Bool = false) : Int32
      reveal ? Reveal.draw_width(line) : Screen.draw_width(line)
    end

    def self.draw_width_upto(line : String, limit : Int32, reveal : Bool = false) : Int32
      reveal ? Reveal.draw_width_upto(line, limit) : Screen.draw_width_upto(line, limit)
    end

    # Each grapheme cluster of the character span `[a, b)` of `line`, as the raw bytes
    # `line[i...e]` would give, in ONE forward walk. `a` and `b` must be cluster boundaries
    # (`Screen.cluster_start` / `cluster_end`), which is what a tint over a selection snaps
    # its edges to. The loop it replaces called `Screen.cluster_end(line, i + 1)` and
    # `line[i...e]` per cluster, and both re-walk a non-ASCII line from byte 0: a selected
    # minified body with one `é` in it repainted in O(line²) per frame.
    #
    # The grapheme walk supplies only each cluster's CHARACTER count; the bytes come from an
    # `Offsets` cursor. `each_grapheme` turns an invalid byte into U+FFFD, and the tint has to
    # paint the same text the base draw put there.
    def self.each_cluster(line : String, a : Int32, b : Int32, & : String ->) : Nil
      return if a >= b
      if 0 <= a && b <= line.bytesize && line.single_byte_optimizable?
        bytes = line.to_slice[a, b - a]
        if Screen.printable_ascii?(bytes)
          bytes.each { |byte| yield Screen::ASCII_CELL[byte] }
          return
        end
      end
      sub = Highlight.cut(line, a, b)
      cur = Offsets.new(sub)
      i = 0
      sub.each_grapheme do |g|
        e = i + g.size
        yield cur.slice(sub, i, e)
        i = e
      end
    end

    # --- the (line, sub-row) scroll anchor -----------------------------------
    # A pane scrolled by wrapped rows does NOT hold a flat visual-row index: producing one
    # means wrapping every line from the top of the document, which is an O(whole buffer)
    # pass on every width change and every edit, over bodies that reach multiple MB. It
    # holds a (logical line, sub-row) pair instead — Vim's topline+skipcol, VS Code's
    # line-map — and the three walkers below are all the arithmetic that needs. Each is
    # O(the number of rows it is asked to move), never O(document).
    #
    # `layout_at` hands back the Layout for a line; the caller memoizes it (see the wrap
    # caches in TextArea and RepeaterView) so a walk over a viewport is a handful of hash
    # hits rather than a re-wrap.

    # `h` rows starting at (li, sub), stopping at the end of the source.
    def self.rows(li : Int32, sub : Int32, h : Int32, size : Int32,
                  layout_at : Int32 -> Layout) : Array(Row)
      built = Array(Row).new({h, 0}.max)
      return built if h <= 0 || size <= 0
      li = li.clamp(0, size - 1)
      sub = {sub, 0}.max
      while li < size && built.size < h
        lay = layout_at.call(li)
        sub = 0 if sub >= lay.rows # an edit shrank the anchor line under us
        first = lay.start_of(sub)
        while sub < lay.rows && built.size < h
          last = lay.end_of(sub)
          built << Row.new(li, sub, first, last)
          first = last
          sub += 1
        end
        li += 1
        sub = 0
      end
      built
    end

    # The UNWRAPPED companion of `rows`: `h` rows from logical line `li`, one per line, each
    # holding the whole line. What a pane draws when soft wrap is switched off (Preferences ▸
    # Appearance ▸ Display) — the horizontal offset is then applied at the draw, so every
    # consumer of a `Row` (the click inverse, the caret, the band, the search overdraw) stays
    # on one model in both modes instead of growing a second one for the flat case.
    def self.plain_rows(li : Int32, h : Int32, size : Int32, line_at : Int32 -> String) : Array(Row)
      return [] of Row if h <= 0 || size <= 0
      i = li.clamp(0, size - 1)
      built = Array(Row).new({h, size - i}.min)
      while i < size && built.size < h
        built << Row.new(i, 0, 0, line_at.call(i).size)
        i += 1
      end
      built
    end

    # The position `back` visual rows ABOVE (li, sub), stopping at the top of the buffer.
    def self.step_back(li : Int32, sub : Int32, back : Int32,
                       layout_at : Int32 -> Layout) : {Int32, Int32}
      while back > 0
        if sub > 0
          step = {back, sub}.min
          sub -= step
          back -= step
        elsif li > 0
          li -= 1
          sub = layout_at.call(li).rows - 1
          back -= 1
        else
          break
        end
      end
      {li, sub}
    end

    # The position `fwd` visual rows BELOW (li, sub), stopping at the end of the buffer.
    def self.step_forward(li : Int32, sub : Int32, fwd : Int32, size : Int32,
                          layout_at : Int32 -> Layout) : {Int32, Int32}
      # Consume all remaining rows of a logical line in one lookup, even
      # when a single long line spans thousands of screens.
      while fwd > 0
        remaining = {layout_at.call(li).rows - 1 - sub, 0}.max
        step = {remaining, fwd}.min
        sub += step
        fwd -= step
        break if fwd == 0 || li >= size - 1
        li += 1
        sub = 0
        fwd -= 1
      end
      {li, sub}
    end

    # The anchor that puts the buffer's LAST visual row on the bottom line of an `h`-row
    # pane — the wrapped equivalent of clamping a scroll offset to `size - h`. Walks back
    # one viewport from that last row, so it costs O(h) and never counts the document.
    def self.max_anchor(size : Int32, h : Int32, layout_at : Int32 -> Layout) : {Int32, Int32}
      return {0, 0} if size <= 0
      last = size - 1
      step_back(last, layout_at.call(last).rows - 1, {h - 1, 0}.max, layout_at)
    end

    # The track uses logical lines. At its bottom, include the last
    # continuation row even when the final line alone fills several pages.
    def self.scroll_anchor(top : Int32, size : Int32, h : Int32, layout_at : Int32 -> Layout) : {Int32, Int32}
      top >= size - h ? max_anchor(size, h, layout_at) : {top, 0}
    end

    # The anchor that keeps the caret's visual row (cy, csub) inside an `h`-row viewport,
    # given the current anchor. Above the window the anchor simply becomes the caret's own
    # row. Below it, the forward walk counts rows and bails the moment it has seen a
    # viewport's worth — every logical line contributes at least one row, so that bound is
    # hit after at most `h` lines — and the anchor is then one viewport back from the caret.
    # O(h) whatever the document's size.
    def self.ensure_visible(li : Int32, sub : Int32, cy : Int32, csub : Int32, h : Int32,
                            layout_at : Int32 -> Layout) : {Int32, Int32}
      return {li, sub} if h <= 0
      return {cy, csub} if cy < li || (cy == li && csub < sub)
      # Starting at a logical line boundary, even the shortest possible
      # intervening lines already put the caret below the viewport.
      return step_back(cy, csub, h - 1, layout_at) if sub.zero? && cy - li >= h
      n = 0
      at = li
      while at <= cy
        from = at == li ? sub : 0
        to = at == cy ? csub : layout_at.call(at).rows - 1
        n += to - from + 1
        break if n > h
        return {li, sub} if at == cy # the caret's row is inside the window
        at += 1
      end
      step_back(cy, csub, h - 1, layout_at)
    end

    # --- the caret's own vertical step ---------------------------------------
    # ↑/↓ move the caret one VISUAL row, keeping its display column — the motion every
    # editor performs and the one soft wrap makes non-trivial, because a logical step
    # would jump the caret over every continuation row the pane is showing between here
    # and the next line number. Which is exactly the confusion soft wrap exists to remove.
    #
    # It lives HERE, next to `row_col` and `row_index`, rather than in each pane, because
    # it is those two composed: measure the column within the row the caret is on, walk
    # rows, then invert the measure on the row it landed on. A pane that re-derived the
    # walk would also re-derive the measure, which is this module's standing hazard (see
    # the header). One implementation serves the request editor (INSERT via
    # `TextArea#move_visual`, NORMAL via `TextReadState`) and the response pane alike.
    #
    # `line_at`/`layout_at` must describe the SAME text the pane draws — for the response
    # in diff mode that is the `"+ "`-prefixed line, so the caller converts its column
    # into those coordinates and back out again (see `RepeaterView#resp_visual_target`).
    #
    # Returns the destination `{line, char index}`, stopping at either end of the buffer.
    # The column is a display column, so a step onto a shorter row lands at that row's end
    # — and, `row_index` being cluster-wise, never inside a glyph or a concealed run.
    def self.step_caret(li : Int32, cx : Int32, dr : Int32, size : Int32,
                        line_at : Int32 -> String,
                        layout_at : Int32 -> Layout,
                        conceal_at : (Int32 -> Array({Int32, Int32})?)? = nil,
                        *, reveal : Bool = false) : {Int32, Int32}
      return {li, cx} if dr == 0 || size <= 0
      li = li.clamp(0, size - 1)
      lay = layout_at.call(li)
      sub = lay.row_of(cx)
      goal = row_col(line_at.call(li), conceal_at.try &.call(li), lay.start_of(sub), cx, reveal: reveal)
      if -sub <= dr < lay.rows - sub
        dest = li
        sub += dr
      else
        dest, sub = dr > 0 ? step_forward(li, sub, dr, size, layout_at) : step_back(li, sub, -dr, layout_at)
      end
      lay = layout_at.call(dest) unless dest == li
      li = dest
      target = line_at.call(li)
      {li, row_index(target, conceal_at.try &.call(li), lay.start_of(sub), lay.end_of(sub), goal,
        reveal: reveal)}
    end

    # Whether char index `i` falls inside a concealed run. Linear in the run count, which is
    # the marker count on one line — single digits in every real request.
    private def self.hidden?(conceal : Array({Int32, Int32})?, i : Int32) : Bool
      return false unless conceal
      conceal.any? { |(a, b)| i >= a && i < b }
    end

    # Overdraw ^F search matches on ONE visual row `[a, b)` of `line`, which was drawn
    # starting at content-x `x`; clipped to `max_x` (exclusive).
    #
    # `xoff` is how many display columns the base draw scrolled off to the LEFT — always 0
    # under soft wrap (a wrapped row has no sideways), non-zero only on a pane whose wrap the
    # operator turned off and is panning instead. A match straddling the left edge is CUT
    # there rather than dropped, the same way the base draw cuts it, so the overdraw
    # reproduces exactly the cells underneath it.
    #
    # Separate from `SearchHi.mark` — and NOT a call to it with the row's text — because
    # `SearchHi.mark` is given only the string it should scan and therefore cannot know that
    # something preceded it on the same logical line. Handed one wrapped row at a time it
    # highlights a match straddling the break on NEITHER row: the head is an incomplete
    # match at the end of one row, the tail an incomplete match at the start of the next.
    # Highlighted-nowhere is worse than the horizontal scrolling this replaces, which at
    # least showed the match once you scrolled to it. So the scan runs over the WHOLE
    # logical line and each match is clipped to the row — a straddling match is highlighted
    # on BOTH rows it occupies, which is also what the reader expects to see.
    #
    # The WHOLE-line work — the downcased copy, the match walk, the ASCII verdicts and the
    # char↔byte bookkeeping of every hit — is a `SearchScan`, built once per (line, query)
    # and kept across rows AND frames by the pane's `SearchMemo`. Every pane with a live
    # query calls this once per drawn row, and under wrap one minified body line fills the
    # viewport: doing that work per row cost 1-3 full passes of a 1.6 MB line × 40 rows, 60-150
    # ms a frame on the single scheduler the proxy runs on (P6). Per row what is left is a
    # binary search for the first hit that reaches the row and the hits that land in it.
    # Without a `memo` the scan is built for this one call, which is the same answer.
    def self.mark_search(screen : Screen, x : Int32, y : Int32, line : String,
                         a : Int32, b : Int32, query : String, max_x : Int32,
                         conceal : Array({Int32, Int32})? = nil, xoff : Int32 = 0,
                         memo : SearchMemo? = nil, *, reveal : Bool = false) : Nil
      return if query.empty? || line.empty? || a >= b || x >= max_x
      scan = memo ? memo.scan(line, query) : SearchScan.new(line, query)
      bytes = nil.as(Offsets?)
      each_visible_match(scan, a, b, conceal, xoff, reveal) do |ma, mb, index, column, plain|
        col = x + column - xoff
        break if col >= max_x
        if scan.src_ascii?
          seg = ascii_match(line, ma, mb, plain)
        else
          seek = (bytes ||= Offsets.new(line, false))
          scan.seat(seek, index)
          seg = seek.slice(line, ma, mb)
        end
        seg = strip_hidden(seg, conceal, ma) if conceal && !conceal.empty?
        shown = reveal ? Reveal.slice_left_text(seg, x - col) : Highlight.slice_left_text(seg, x - col)
        col = {col, x}.max
        screen.text(col, y, shown, Theme.bg, Theme.yellow, width: max_x - col) unless shown.empty?
      end
    end

    private def self.ascii_match(line, start, stop, plain) : String
      return Screen::ASCII_CELL[line.byte_at(start)] if plain && stop == start + 1
      line.byte_slice(start, stop - start)
    end

    private def self.each_visible_match(scan, lo, hi, conceal, xoff, reveal, &)
      src = scan.line
      # A match crossing a wrap is clipped to this row in original character coordinates.
      chars = scan.hit_chars
      return if chars.empty?
      plain = (conceal.nil? || conceal.empty?) && scan.src_printable?
      cutoff = plain && xoff > 0 ? lo + {xoff, hi - lo}.min : lo
      k = scan.first_ending_after(cutoff)
      return unless k
      cols = nil.as(ColRun?) # char index → display column, i.e. `row_col` carried forward
      while k < chars.size
        i = chars[k]
        k += 1
        break if i >= hi # matches only move right, so nothing after this one touches the row
        ma = {i, lo}.max
        mb = {scan.hit_end(k - 1), hi}.min
        next if ma >= mb # this match doesn't touch the row
        column = plain ? ma - lo : (cols ||= ColRun.new(src, conceal, lo, reveal, scan.src_printable?, scan.marks)).col_at(ma)
        # Columns increase monotonically. The drawer can stop at the first
        # clipped match without walking the rest of a long line.
        yield ma, mb, k - 1, column, plain
      end
    end

    # A ^F jump on a line drawn WITHOUT wrap pans to its match only below this many
    # chars; past it the caret lands on the line start (the match is still counted and its
    # line reached), as before #1938. Panning there is O(column): caret-follow's `row_col`
    # walks the line from char 0 and every frame's `Highlight.slice_left` re-walks every column
    # scrolled off. Measured on a non-ASCII JSON line, one History detail step (jump + frame):
    # release ≈ 20 ms at 50k chars, 38 ms at 100k, 610 ms at 1.6M; a debug build is ~10× that.
    FIND_PAN_MAX_CHARS = 50_000

    # The char index a ^F jump seats the caret at on a wrap-off line (`FIND_PAN_MAX_CHARS`).
    # Shared by the four panes that pan to a match: the History detail, the Repeater response,
    # `TextArea` and `ReadPane`.
    def self.find_jump_cx(line : String, cx : Int32) : Int32
      line.size > FIND_PAN_MAX_CHARS ? 0 : cx
    end

    # The horizontal offset a ^F jump seats a match at display column `curx` with: mid-pane,
    # so the whole match and context on both sides are in view whichever way the step went.
    # Caret-follow alone left a forward step's match on the right edge, one char of it shown.
    def self.find_xscroll(curx : Int32, cw : Int32) : Int32
      {curx - cw // 2, 0}.max
    end

    # A line list needs just the first match on each line. Building every
    # {line, column} pair first can cost millions of entries for one result.
    def self.search_lines(size : Int32, query : String, & : Int32 -> SearchLine) : Array(Int32)
      lines = [] of Int32
      return lines if query.empty?
      needle = query.downcase
      size.times { |i| lines << i if (yield i).includes?(needle) }
      lines
    end

    # One occurrence per stop, with columns in the original line as expected by goto_line.
    # Editors cache their search lines across keystrokes.
    def self.search_hits(size : Int32, query : String, & : Int32 -> SearchLine) : Array({Int32, Int32})
      hits = [] of {Int32, Int32}
      return hits if query.empty?
      q = query.downcase
      qn = q.size
      size.times do |i|
        (yield i).each_match(q, qn) { |start, _| hits << {i, start} }
      end
      hits
    end

    # Search in lowercase, but report ranges on the original text. Most letters keep
    # their character count. For a letter such as İ → i + combining dot, remember only
    # the extra lowercase character's position. Both halves belong to the same glyph.
    struct SearchLine
      getter? expanded : Bool
      getter? ascii : Bool
      @extra : Array(Int32)?

      def initialize(line : String)
        @ascii = line.single_byte_optimizable? && AsciiBytes.ascii_only?(line.to_slice)
        @lower = if @ascii && lowercase_ascii?(line.to_slice)
                   line
                 else
                   line.downcase
                 end
        @expanded = @lower.size != line.size
        if @expanded
          extras = [] of Int32
          line.each_char_with_index do |ch, i|
            first = true
            ch.downcase do |_|
              extras << i + extras.size + 1 unless first
              first = false
            end
          end
          @extra = extras
        end
      end

      # Called only for ASCII, so neither addition carries into adjacent bytes.
      # The high bits differ exactly when a byte is >= 'A' and < '['.
      private def lowercase_ascii?(bytes : Bytes) : Bool
        while bytes.size >= 8
          word = IO::ByteFormat::SystemEndian.decode(UInt64, bytes)
          flags = (word &+ 0x3f3f3f3f3f3f3f3f_u64) ^ (word &+ 0x2525252525252525_u64)
          return false unless (flags & 0x8080808080808080_u64).zero?
          bytes += 8
        end
        bytes.none? { |b| 0x41 <= b <= 0x5a }
      end

      def includes?(needle : String) : Bool
        !@lower.byte_index(needle).nil?
      end

      def each_match(needle : String, length : Int32, &) : Nil
        return if needle.empty?
        at = @lower.byte_index(needle)
        return unless at
        chars = @ascii ? nil : Offsets.new(@lower, false)
        passed = 0
        while at
          start = chars ? chars.char_at(at) : at
          last = start + length - 1
          if extra = @extra
            while passed < extra.size && extra[passed] <= start
              passed += 1
            end
            start -= passed
            while passed < extra.size && extra[passed] <= last
              passed += 1
            end
            last -= passed
          end
          yield start, last + 1
          at = @lower.byte_index(needle, at + needle.bytesize)
        end
      end
    end

    # One pane's ^F scan cache, carried across frames: the drawn rows of a logical line, and
    # the next frame's rows of it, share one `SearchScan`. Bounded to two entries — the last
    # line at least `BIG` bytes (the one worth keeping: a minified body filling the viewport)
    # and the last shorter one (the rows of a short wrapped line, cheap to rebuild) — so the
    # short lines drawn around a body cannot evict it on every frame. A new query on a line
    # already held keeps that line's query-independent half (`SearchText`), so typing into
    # the ^F prompt re-walks only the matches, not the downcase and the grapheme checkpoints.
    #
    # An entry is keyed by the line's CONTENT and the query, not a line index: the providers
    # hand back a fresh String for the same line after their own one-entry caches move on, and
    # an index would survive an edit of the line it names. Identity is tried first, so the
    # memcmp runs once per frame at most.
    class SearchMemo
      BIG = 4096

      @big : SearchScan? = nil
      @small : SearchScan? = nil

      def scan(line : String, query : String) : SearchScan
        big = line.bytesize >= BIG
        held = big ? @big : @small
        return held if held && held.for?(line, query)
        text = held && held.text.for?(line) ? held.text : SearchText.new(line)
        s = SearchScan.new(text, query)
        if big
          @big = s
        else
          @small = s
        end
        s
      end

      # Drop both entries; a pane calls this when its query goes away, so a closed ^F does
      # not keep a multi-MB body's downcased copy alive.
      def clear : Nil
        @big = nil
        @small = nil
      end
    end

    # Query-independent material kept by the painter across incremental searches.
    class SearchText
      getter line : String
      getter search_line : SearchLine
      getter? src_ascii : Bool
      @src_printable : Bool? = nil
      @marks : ClusterMarks? = nil

      def initialize(@line : String)
        @search_line = SearchLine.new(@line)
        @src_ascii = @search_line.ascii?
      end

      def for?(line : String) : Bool
        return true if line.same?(@line)
        return false unless line == @line
        @line = line
        true
      end

      def src_printable? : Bool
        v = @src_printable
        v.nil? ? (@src_printable = Screen.printable_ascii?(@line)) : v
      end

      def marks : ClusterMarks?
        return nil if src_printable?
        @marks ||= ClusterMarks.new(@line)
      end
    end

    class SearchScan
      getter text : SearchText
      getter query : String
      getter hit_chars = [] of Int32
      BYTE_STRIDE = 256

      @byte_offsets : Array(Int32)?
      @sampled = false
      @ends : Array(Int32)?
      @band_length : Int32

      delegate line, src_ascii?, src_printable?, marks, to: @text

      def self.new(line : String, query : String) : SearchScan
        new(SearchText.new(line), query)
      end

      def initialize(@text : SearchText, @query : String)
        needle = @query.downcase
        @band_length = needle.size
        # ASCII has fixed-length paint bands except for the CRLF cluster.
        if src_ascii? && !line.includes?("\r\n")
          @text.search_line.each_match(needle, @band_length) { |start, _| @hit_chars << start }
        else
          paint_bands(needle, @band_length)
        end
        @byte_offsets = byte_offsets unless src_ascii? || @hit_chars.empty?
      end

      # Keep the smaller index. Sparse matches get exact offsets. For dense
      # matches, one offset per BYTE_STRIDE source characters bounds the walk
      # to a hit without allocating an Int32 for every match on the line.
      private def byte_offsets : Array(Int32)
        seek = Offsets.new(line, false)
        count = @hit_chars.last // BYTE_STRIDE + 1
        @sampled = count < @hit_chars.size
        if @sampled
          Array(Int32).new(count) { |i| seek.byte_at(i * BYTE_STRIDE) }
        else
          @hit_chars.map { |start| seek.byte_at(start) }
        end
      end

      def seat(seek : Offsets, index : Int32) : Nil
        offsets = @byte_offsets || return
        start = @hit_chars[index]
        if @sampled
          block = start // BYTE_STRIDE
          seek.seat(block * BYTE_STRIDE, offsets[block])
        else
          seek.seat(start, offsets[index])
        end
      end

      # Search navigation keeps the exact character offsets. Only the overlay
      # expands to whole glyphs so it cannot replace a cluster with a fragment.
      # Matches arrive in order, so walk the source once and paint overlapping
      # bands (e.g. repeated combining marks on one base) just once.
      private def paint_bands(needle : String, query_length : Int32, source : String = line) : Nil
        clusters = nil
        left = right = 0
        @text.search_line.each_match(needle, query_length) do |start, stop|
          previous_end = right
          first = left
          while right < stop
            left = right
            first = left if left <= start
            cluster = (clusters ||= source.each_grapheme).next
            if cluster.is_a?(Iterator::Stop)
              # A prepend character and an invalid byte can masquerade
              # as a single replacement glyph. Recount on decoded text,
              # keeping byte offsets on the original line.
              decoded = source.scrub
              return if decoded.same?(source)
              @hit_chars.clear
              @ends = nil
              return paint_bands(needle, query_length, decoded)
            end
            right += cluster.size
          end
          if first < previous_end
            next if right == previous_end
            first = @hit_chars.pop
            @ends.try &.pop
          end
          add_band(first, right)
        end
      end

      # Even a query covering part of a glyph often paints a uniform length.
      # Keep explicit ends only for the suffix starting at the first different
      # length, so a late combining mark never needs a copy of the prefix.
      private def add_band(first : Int32, stop : Int32) : Nil
        length = stop - first
        @band_length = length if @hit_chars.empty?
        @ends ||= [] of Int32 if length != @band_length
        @hit_chars << first
        @ends.try &.push(stop)
      end

      def first_ending_after(pos : Int32) : Int32?
        return nil if @hit_chars.empty? || hit_end(@hit_chars.size - 1) <= pos
        return 0 if hit_end(0) > pos
        (0...@hit_chars.size).bsearch { |index| hit_end(index) > pos }
      end

      def hit_end(index : Int32) : Int32
        if ends = @ends
          offset = index - (@hit_chars.size - ends.size)
          return ends[offset] if offset >= 0
        end
        @hit_chars[index] + @band_length
      end

      def for?(line : String, query : String) : Bool
        query == @query && @text.for?(line)
      end
    end

    # Snapshots of ONE grapheme walk of `src` from its head, one every `STRIDE` chars, so a
    # row's column cursor starts at the nearest snapshot before the row instead of walking
    # every cluster in front of it. A snapshot is a `dup` of the iterator itself — its state
    # is the reader, the break state and the last char — so resuming from one yields exactly
    # the clusters the head walk would have, including the pairing state a regional-indicator
    # run carries across a boundary; `ColRun`'s answers cannot move. Filled lazily and only
    # forward: a row past the last snapshot extends the table as its walk goes.
    class ClusterMarks
      STRIDE = 256

      def initialize(src : String)
        @pos = [0]
        @its = [src.each_grapheme.as(Iterator(String::Grapheme))]
      end

      # A private iterator positioned where the head walk to `lo` stops — the first cluster
      # boundary at or past `lo` — and that boundary's char index.
      def seek(lo : Int32) : {Iterator(String::Grapheme), Int32}
        idx = (@pos.bsearch_index { |p| p > lo } || @pos.size) - 1
        it = @its[idx].dup
        p = @pos[idx]
        at_end = idx == @pos.size - 1
        while p < lo
          g = it.next
          break if g.is_a?(Iterator::Stop)
          p += g.size
          if at_end && p >= @pos.last + STRIDE
            @pos << p
            @its << it.dup
          end
        end
        {it, p}
      end
    end

    # A forward-only UTF-8 offset cursor: ONE walk of a string answers a non-decreasing
    # sequence of character↔byte index questions. Both stdlib inverses walk from byte 0 per
    # call (`String#index`'s character offset, `String#byte_index_to_char_index`, and every
    # char-index slice or `[]` on a non-ASCII string), which is a whole-prefix re-walk per
    # question — the shape `mark_search` asks in, once per match, is exactly the shape that
    # turns into O(line²).
    #
    # The two directions share one cursor and stay consistent because both only ever move
    # it forward; what a caller must not do is ask about a position it has already passed.
    #
    # A CLASS, not a struct: the cursor is reached through a nilable local (`chars ||= …`),
    # and a mutating call on a struct read out of a union would mutate the copy the union
    # hands back — the walk would silently restart from byte 0 per match, which is the very
    # cost this removes.
    #
    # Public for `Highlight`, whose span cutters (`emphasize`, `conceal`, the env overlay) ask
    # the same non-decreasing questions of one span and were quadratic the same way.
    class Offsets
      @bytes : Bytes
      @ascii : Bool
      @ci : Int32
      @bi : Int32

      # `ascii` is `s.ascii_only?` (1 byte == 1 char, so both directions are the identity),
      # passed in by a `SearchScan` that already knows it rather than re-walked per cursor.
      def initialize(s : String, @ascii : Bool = s.ascii_only?)
        @bytes = s.to_slice
        @ci = 0
        @bi = 0
      end

      # Start a forward walk at the first visible character, which may
      # be much closer to the end of a wrapped line than to its start.
      def self.at(line : String, start : Int32) : self
        cursor = new(line, line.single_byte_optimizable?)
        cursor.seat(start, Screen.byte_offset(line, start))
        cursor
      end

      # Re-seat the cursor on a (char index, byte offset) pair the same walk produced, so
      # the next question walks on from there. Only ever forward of the pair it replaces.
      def seat(ci : Int32, bi : Int32) : Nil
        return if @ascii || ci < @ci
        @ci = ci
        @bi = bi
      end

      # Character index of byte offset `at`, which must be a character boundary (a valid
      # UTF-8 needle can only match at one — UTF-8 is self-synchronising).
      def char_at(at : Int32) : Int32
        return at if @ascii
        while @bi < at && @bi < @bytes.size
          step
        end
        @ci
      end

      # Byte offset of character index `at`.
      def byte_at(at : Int32) : Int32
        return at if @ascii
        while @ci < at && @bi < @bytes.size
          step
        end
        @bi
      end

      # The character `[a, b)` slice of `s` (the string this cursor walks), cut by byte.
      # `a` must not be behind the last question asked.
      def slice(s : String, a : Int32, b : Int32) : String
        ba = byte_at(a)
        s.byte_slice(ba, byte_at(b) - ba)
      end

      # One character forward, counted the way `String#size` and every char index count it
      # (`Utf8.width_at`): a valid sequence is one character, and each byte of an invalid one
      # is a character of its own. Skipping every continuation byte after a lead instead
      # agrees on valid text and drifts on a captured binary line, where a stray continuation
      # byte is a character the stdlib counts and this would not.
      private def step : Nil
        w = Utf8.width_at(@bytes.to_unsafe, @bi, @bytes.size)
        @bi += w == 0 ? 1 : w
        @ci += 1
      end
    end

    # Forward-only `row_col`: the display column of char index `cx` within the visual row
    # that starts at `lo`, for a non-decreasing sequence of `cx`, in ONE walk of the row
    # rather than one walk per question. `row_col` measures FROM the row start every time
    # it is called, which is fine for the one-shot callers (a caret, a selection edge) and
    # quadratic for `mark_search`, which asks once per match.
    #
    # It is the same measure, not a second one — this module's standing hazard (see the
    # header) — and it reproduces `row_col`'s two answers that are not a plain cluster sum:
    # a `cx` inside a grapheme cluster scores the partial prefix as a cluster of its own,
    # the way `draw_width` of a slice ending there does, and a `cx` inside a concealed run
    # reports the run's own start column. `spec/tui/mark_search_spec.cr` asserts the two
    # agree over a corpus rather than trusting the claim.
    #
    # `lo` is assumed to be a cluster boundary, which is what `layout` hands every caller
    # (a break can never fall inside a cluster). A misaligned `lo` measures from the next
    # boundary instead of splitting the glyph — off by that glyph, never mid-cell.
    private class ColRun
      @len : Int32
      @lo : Int32
      @pos : Int32
      @col : Int32
      # Concealed runs already passed; they arrive sorted (`TextArea#line_conceal`).
      @ri : Int32
      @ascii : Bool
      @reveal : Bool
      @clusters : Iterator(String::Grapheme)?
      @pending : String::Grapheme?

      # `ascii` is `Screen.printable_ascii?(src)` and `marks` the scan's grapheme checkpoints
      # (nil on that ASCII path), both held by the `SearchScan` so neither is a per-row walk.
      def initialize(@src : String, @conceal : Array({Int32, Int32})?, lo : Int32,
                     @reveal : Bool, @ascii : Bool,
                     @marks : ClusterMarks? = nil)
        @len = @src.size
        @lo = lo.clamp(0, @len)
        @pos = @lo
        @col = 0
        @ri = 0
        @clusters = nil
        @pending = nil
      end

      # Display column of char index `cx`, measured from the row start. `cx` must be ≥ every
      # `cx` asked before — the cursor only moves forward, and asking backwards subtracts.
      def col_at(cx : Int32) : Int32
        cx = cx.clamp(@lo, @len)
        runs = @conceal
        if runs && !runs.empty?
          # `row_col`'s loop, with the run index and the running column carried instead of
          # restarted: the visible spans between the runs are what gets measured.
          while @ri < runs.size
            ra, rb = runs[@ri]
            if rb <= @lo
              @ri += 1
              next
            end
            break if ra >= cx
            s = {ra, @lo}.max
            w = s > @pos ? width_to(s) : @col
            return w if rb >= cx # cx lands inside the run → the run's own start column
            skip_to(rb) if rb > @pos
            @ri += 1
          end
        end
        width_to(cx)
      end

      # Advance the head to `t`, adding the columns crossed, and return `t`'s column. A `t`
      # INSIDE a cluster leaves the head on the boundary before it, so the partial prefix
      # it measures cannot leak into the next answer.
      private def width_to(t : Int32) : Int32
        if @ascii
          # 1 char == 1 cluster == 1 column: `Screen.draw_width`'s ASCII fast path is exact
          # (the only multi-char ASCII cluster is CRLF, which no rendered line holds), so
          # the whole answer is arithmetic and no grapheme walk is built at all.
          @col += t - @pos
          @pos = t
          return @col
        end
        it = clusters
        while @pos < t
          g = @pending || it.next
          break if g.is_a?(Iterator::Stop)
          e = @pos + g.size
          if e > t
            @pending = g
            return @col + Screen.draw_width(g.to_s[0, t - @pos])
          end
          @pending = nil
          @col += @reveal ? Reveal.grapheme_cols(g.to_s) : Screen.grapheme_cols(g.to_s)
          @pos = e
        end
        @col
      end

      # As `width_to` over a CONCEALED span: it occupies no cells, so it adds no columns.
      # A run's edges are `¦`/`§`, both Grapheme_Cluster_Break=Other, so a run never
      # straddles a cluster and the head lands back on a boundary (`layout` relies on the
      # same property).
      private def skip_to(t : Int32) : Nil
        if @ascii
          @pos = t
          return
        end
        it = clusters
        while @pos < t
          g = @pending || it.next
          break if g.is_a?(Iterator::Stop)
          @pending = nil
          @pos += g.size
        end
      end

      # The cluster walk, built on first use and only off the ASCII path. It starts at the
      # head of the string, so the clusters before the row are consumed once, contributing
      # no columns to this row.
      #
      # With `marks` the head walk resumes from the nearest checkpoint of that same walk, so
      # it stops on the same boundary with the same iterator state, minus the clusters before
      # the checkpoint — which on a row deep into a multi-MB line was nearly all of them.
      private def clusters : Iterator(String::Grapheme)
        it = @clusters
        return it if it
        if marks = @marks
          it, p = marks.seek(@lo)
        else
          it = @src.each_grapheme
          p = 0
          while p < @lo
            g = it.next
            break if g.is_a?(Iterator::Stop)
            p += g.size
          end
        end
        @clusters = it
        @pos = {p, @lo}.max
        it
      end
    end

    # Display column of raw char index `cx` measured from the start of the visual row that
    # begins at `a`, with concealed chars contributing no cells. `draw_width` semantics
    # (≥1 per cluster), matching what `Highlight.draw` / `Screen#text` actually advance —
    # so caret, selection tint, search overdraw and click all land on the same cells.
    def self.row_col(line : String, conceal : Array({Int32, Int32})?, a : Int32, cx : Int32,
                     *, reveal : Bool = false) : Int32
      lo = a.clamp(0, line.size)
      hi = cx.clamp(lo, line.size)
      return 0 if lo >= hi
      if conceal.nil? || conceal.empty?
        return draw_width(line, reveal) if lo.zero? && hi == line.size
        return hi - lo if printable_row_prefix?(line, lo, hi, hi - lo)
        return draw_width(Offsets.at(line, lo).slice(line, lo, hi), reveal) if lo > line.size - lo
        return draw_width(Highlight.cut(line, lo, hi), reveal)
      end
      w = 0
      pos = lo
      conceal.each do |(ra, rb)|
        next if rb <= lo
        break if ra >= hi
        s = {ra, lo}.max
        w += draw_width(Highlight.cut(line, pos, s), reveal) if s > pos
        return w if rb >= hi # cx lands inside the run → the run's own start column
        pos = {rb, pos}.max
      end
      w + draw_width(Highlight.cut(line, pos, hi), reveal)
    end

    # Inverse of `row_col` for click hit-testing: the raw char index whose drawn cell holds
    # display column `target` within the visual row `[a, b)`. Clamped to the row, so a click
    # past the end of a wrapped row lands on the break rather than running into the next
    # row's text, and never returns an index inside a concealed run (those cells aren't
    # drawn) nor inside a cluster (it steps by cluster, like the draw).
    #
    # `nearest` is what a POINTER passes: it rounds to the closer edge of the cluster the
    # column lands in rather than always to its start, which is `Screen.column_for_click`'s
    # rule and exists for the same reason (see there — the right half of a Hangul syllable
    # belongs to the position after it). A 1-column cluster is unaffected either way, so this
    # only ever moves a click over wide text. The CARET's own vertical step (`step_caret`)
    # leaves it off: a ↓ carries a goal column, and rounding it up would drift the caret one
    # glyph right per row over a column of CJK.
    #
    # ROUNDING UP is the one exit that can hand back the first index of a concealed run: the
    # skip above only guards indices the loop is about to MEASURE, and `e` leaves before the
    # next pass tests it. It is kept legal by hopping any run `e` opens, so the invariant above
    # holds for both settings rather than resting on the one caller that happens to re-snap
    # afterwards (`TextArea#click_to_cursor`'s `snap_cx_out_of_conceal`).
    def self.row_index(line : String, conceal : Array({Int32, Int32})?, a : Int32, b : Int32,
                       target : Int32, nearest : Bool = false, *, reveal : Bool = false) : Int32
      row_pointer(line, conceal, a, b, target, nearest: nearest, reveal: reveal).caret
    end

    # The caret can clamp to the end of a visual row. Word selection also needs to know
    # whether the pointer actually covered a glyph in the visible part of that row.
    def self.row_pointer(line : String, conceal : Array({Int32, Int32})?, a : Int32, b : Int32,
                         target : Int32, *, nearest : Bool = true, reveal : Bool = false,
                         left : Int32 = 0, width : Int32? = nil) : Screen::PointerHit
      lo = a.clamp(0, line.size)
      hi = b.clamp(lo, line.size)
      return Screen::PointerHit.new(lo, nil) if target < 0
      return Screen::PointerHit.new(lo, nil) if hi == lo
      if direct_hit?(lo, hi, line.size, reveal, conceal, nearest, width)
        hit = Screen.pointer_hit(line, target, left: left, width: width)
        return hit if nearest
        return Screen::PointerHit.new(hit.character || hit.caret, hit.character)
      end
      if (conceal.nil? || conceal.empty?) && printable_row_prefix?(line, lo, hi, target)
        if target >= hi - lo
          return Screen::PointerHit.new(past_row_end(line, hi, hi - 1), nil)
        end
        i = lo + target
        return hit_cluster({i, i + 1}, {target, 1}, {lo, hi}, nil, target, nearest, left, width)
      end

      col = 0
      last = lo
      space = nil
      each_visible_cluster(line, lo, hi, conceal, reveal) do |i, e, glyph|
        w = draw_width(glyph, reveal)
        if target < col + w
          return hit_cluster({i, e}, {col, w}, {lo, hi}, conceal, target, nearest, left, width)
        end
        col += w
        last = i
        space = glyph.byte_at(0) == 0x20
      end
      Screen::PointerHit.new(target == 0 ? lo : past_row_end(line, hi, last, space), nil)
    end

    # Whole unmodified lines already have a measured pointer path. A
    # floor hit needs the character even when clipping would hide it.
    private def self.direct_hit?(lo, hi, size, reveal, conceal, nearest, width) : Bool
      !reveal && lo.zero? && hi == size && (conceal.nil? || conceal.empty?) && (nearest || width.nil?)
    end

    # Where byte offsets equal character offsets, check only the part up
    # to the pointer, even on a continuation far into a long line.
    private def self.printable_row_prefix?(line : String, lo : Int32, hi : Int32, target : Int32) : Bool
      return false unless line.bytesize == line.size
      count = target < hi - lo ? target + 1 : hi - lo
      Screen.printable_ascii?(line.to_slice[lo, count])
    end

    # Match each_wrap_glyph: reveal uses Crystal's displayed grapheme
    # sizes, which can differ from source counts for malformed UTF-8.
    # Ordinary text uses the screen's source boundaries from the row.
    private def self.each_row_end(line : String, lo : Int32, start_byte : Int32, reveal : Bool, &) : Nil
      if reveal
        pos = 0
        line.each_grapheme do |g|
          pos += g.size
          yield pos if pos > lo
        end
      else
        Screen.each_cluster_boundary(line, lo, start_byte) { |pos| yield pos }
      end
    end

    # Keep slicing the original bytes, even for a partially hidden cluster.
    private def self.each_visible_cluster(line : String, lo : Int32, hi : Int32,
                                          conceal : Array({Int32, Int32})?, reveal : Bool, &) : Nil
      offsets = Offsets.at(line, lo)
      i = lo
      each_row_end(line, lo, offsets.byte_at(lo), reveal) do |pos|
        next if pos <= i
        if conceal && (run = conceal.find { |(ra, rb)| i >= ra && i < rb })
          i = run[1]
          break if i >= hi
          next if i >= pos
        end
        e = {pos, hi}.min
        yield i, e, offsets.slice(line, i, e)
        break if e == hi
        i = e
      end
    end

    private def self.hit_cluster(cluster : {Int32, Int32}, columns : {Int32, Int32}, row : {Int32, Int32},
                                 conceal : Array({Int32, Int32})?, target : Int32, nearest : Bool,
                                 left : Int32, width : Int32?) : Screen::PointerHit
      i, e = cluster
      col, cols = columns
      lo, hi = row
      round_up = nearest && target >= col + (cols + 1) // 2
      viewport_edge = width && width > 1 && col + cols == left + width
      after = round_up || viewport_edge ? end_outside_conceal(conceal, e, hi) : e
      caret = if target == 0
                lo
              elsif round_up
                after
              else
                i
              end
      character = i unless Screen.clipped_pointer?(col, cols, left, width) { after < hi }
      Screen::PointerHit.new(caret, character)
    end

    private def self.end_outside_conceal(conceal : Array({Int32, Int32})?, ending : Int32, hi : Int32) : Int32
      run = conceal.try &.find { |(a, b)| ending >= a && ending < b }
      run ? {run[1], hi}.min : ending
    end

    # Past the row's text: the break, `hi` — except on a row a `words` layout ended at its
    # space. That row is usually shorter than the pane, and `hi` is the next row's first index
    # (`Layout#row_of`), so a ↑/↓ or a click past the text landed on the wrong row. The space
    # is the break there, and it is still on this row.
    private def self.past_row_end(line : String, hi : Int32, last : Int32, space : Bool? = nil) : Int32
      return hi if hi == line.size
      # Avoid indexing the entire prefix again when we already saw the last glyph.
      space = line[last] == ' ' if space.nil?
      space ? last : hi
    end

    # `seg`, whose first char is at line index `off`, with the concealed chars removed.
    private def self.strip_hidden(seg : String, conceal : Array({Int32, Int32}), off : Int32) : String
      String.build do |io|
        seg.each_char_with_index do |c, k|
          io << c unless hidden?(conceal, off + k)
        end
      end
    end
  end
end
