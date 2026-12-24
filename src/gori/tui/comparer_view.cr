require "./screen"
require "./theme"
require "./frame"
require "./read_pane"
require "./highlight"
require "../url"
require "./subtab_clone"
require "./comparer_slot"
require "./traffic_empty_state"
require "../store"
require "../repeater/diff"
require "../repeater/side_by_side"
require "../repeater/message_diff"
require "../repeater/word_diff"
require "../repeater/subtab_filter"
require "./subtab_marks"

module Gori::Tui
  # The Comparer body: two flow "slots" (A, B) and a side-by-side line diff of
  # their requests or responses. Slots are filled by the FlowPicker overlay (a/b)
  # or the History "Send to Comparer" handoff; this view is pure state + rendering.
  # The diff reuses Repeater's LCS engine (Repeater::Diff) mapped to aligned columns
  # (Repeater::SideBySide), memoized so a held tab isn't re-diffed every frame.
  # Multiple views are held as session sub-tabs by ComparerController (in-memory;
  # no project DB) so History handoffs don't clobber prior pairs.
  class ComparerView
    include SubtabRef       # a sub-tab strip may hold a mark on this view (#683)
    getter pane : Symbol    # :request | :response — which half of the two flows we diff
    property name : String? # custom sub-tab chip label (nil = auto from slots)

    SEP_W = 3 # the centre marker band between the A and B columns

    # Shared with the unified diff. Diff.each_visible yields the source
    # indices needed to keep syntax and cursor positions aligned.
    FOLD_CONTEXT = Repeater::Diff::FOLD_CONTEXT

    # Ceiling on each style memo, mirroring `ReadPane::WRAP_CACHE_CAP` for the
    # same reason: a viewport is tens of rows, so this covers it many times over, while a
    # diff scrolled end-to-end can never accumulate an entry per changed row.
    STYLE_CACHE_CAP = 512

    # One DRAWN row: a diff row, or the marker standing in for a run of unchanged rows that
    # `fold` collapsed. Everything downstream — the row cursor, the copy projection, the
    # syntax overlay, the click hit-test — addresses THIS list, so the fold is one
    # transformation in one place rather than an offset every consumer has to apply.
    #
    # `a_index` is the row's line in slot A (−1 for an add-only row, which has none), so the
    # syntax overlay maps by index instead of replaying SideBySide's advance rule. `src` is
    # the row's index in the un-folded rows, which is how the cursor survives a fold toggle.
    record DisplayRow, row : Repeater::SideBySide::Row?, a_index : Int32, src : Int32, hidden : Int32 do
      def changed? : Bool
        (r = @row) ? !r.kind.same? : false
      end
    end

    # One half's diff: what was compared (the lines of both sides, whether the cap cut them,
    # whether a minified JSON body was laid out first), its rows side by side, and whether the
    # capture cap had already cut a body.
    private record Half,
      comparison : Repeater::MessageDiff::Comparison,
      rows : Array(Repeater::SideBySide::Row),
      source_cut : Bool

    def initialize
      @name = nil
      @slot_a = nil.as(ComparerSlot?)
      @slot_b = nil.as(ComparerSlot?)
      @pane = :response
      # Row cursor + selection + vertical scroll for the diff. `line_select_only`: a screen row
      # here is TWO columns of the same diff, so a char rectangle would address cells that are
      # not next to each other — selection is whole rows, and there is no word to double-click.
      # The pane draws NOTHING (this view paints two columns per row itself); it is called for
      # `viewport_top`, `row_marked?` and the gestures. Before it, the Comparer was the one tab
      # you could read a diff in and not get a single byte out of: no caret, no selection, no `y`.
      @rowsel = ReadPane.new(line_select_only: true)
      # Leftmost visible display COLUMN, shared by BOTH columns (⇧←/→). One offset, not
      # two: the rows are LCS-aligned, so moving A and B together is what keeps a long
      # line comparable — an independent per-column offset would break that alignment.
      @xscroll = 0
      @fill_next = :a # the slot the next "Send to Comparer" fills (rings A → B → A …)
      # What each half of the pair compares to, built when it is first shown and kept until a slot
      # changes: ←/→ between REQ and RES would otherwise decode, split and diff two whole
      # messages again on every press.
      @halves = {} of Symbol => Half
      # The drawn projection of the half's rows under the current fold setting. Separate from it
      # so toggling the fold re-lays the rows without re-running the diff.
      @display_cache = nil.as(Array(DisplayRow)?)
      # Collapse long runs of unchanged rows to a single marker (`f`). Off, which is what
      # this tab has always shown; on, a 900-line response whose diff is three lines fits on
      # one screen instead of being somewhere inside 900 rows of identical text.
      @fold = false
      @fold_anchor = nil.as(Int32?)
      # Style only rows that are drawn. Source indices survive folding.
      @syntax = nil.as(Highlight::Windowed?)
      @same_cache = {} of Int32 => Highlight::Line
      @word_cache = {} of Int32 => {Highlight::Line, Highlight::Line}
      @style_rev = Theme.revision
      @changes = [] of Int32 # sorted indices in the current display
    end

    # Chip label (custom name, or a compact A ⇄ B summary). Capped like Repeater/Decoder.
    def label(max : Int32 = 18) : String
      raw = if (n = @name) && !n.strip.empty?
              n.strip
            else
              auto_label
            end
      Screen.fit(raw, max)
    end

    # The sub-tab filter's searchable projection: the custom name + both slot summaries
    # (free text) with each slot's URL/method folded into target/method so `host:`/
    # `method:` narrow either side. See ComparerController#filter_subjects.
    def filter_subject : Repeater::SubtabFilter::Subject
      slots = [@slot_a, @slot_b].compact
      summ = slots.map(&.summary).join(" · ")
      targets = slots.map(&.target).join(' ') # full URL → host: substring-matches the authority
      methods = slots.map(&.method).join(' ')
      Repeater::SubtabFilter::Subject.new(@name, summ, targets, methods, [] of String)
    end

    # The ⌕ picker's searchable content: the REQUEST lines of both slots. Request-side only
    # — those are the memorable half (the header/param the operator chose to compare), and
    # `lines(:request)` is the cheap projection (no body decode/scrub), memoized so this
    # warms the very cache render is about to read.
    def search_text : String
      [@slot_a, @slot_b].compact.flat_map(&.lines(:request)).join('\n')
    end

    # Content-only clone: same slots/pane/fill ring + " copy" name. Shared FlowDetail
    # refs (snapshots are treated as immutable after set).
    def duplicate : ComparerView
      v = ComparerView.new
      v.copy_from(self)
      v.name = SubtabClone.copy_name(@name)
      v
    end

    # Copy slots/pane/fill ring from another view (does not copy scroll or name).
    def copy_from(other : ComparerView) : Nil
      @slot_a = other.@slot_a
      @slot_b = other.@slot_b
      @pane = other.@pane
      @fold = other.@fold
      @fill_next = other.@fill_next
      invalidate
      @halves = other.@halves.dup # the same two slots, so the same diffs
    end

    # Reset to a blank pair (used when closing the last sub-tab).
    def reset! : Nil
      @name = nil
      @slot_a = nil
      @slot_b = nil
      @pane = :response
      @fold = false
      @rowsel = ReadPane.new(line_select_only: true) # see initialize
      @fill_next = :a
      invalidate
    end

    private def auto_label : String
      a = @slot_a
      b = @slot_b
      case {a, b}
      when {nil, nil}
        "empty"
      when {ComparerSlot, nil}
        slot_short(a.not_nil!)
      when {nil, ComparerSlot}
        slot_short(b.not_nil!)
      else
        "#{slot_short(a.not_nil!)} ⇄ #{slot_short(b.not_nil!)}"
      end
    end

    # `s.label` — what the SOURCE calls these bytes — and not a method+path rebuilt here. The
    # two are the same string for a captured flow and a Repeater send, and only a source whose
    # rows SHARE a target can tell them apart: every row of a fuzz run is "GET /api", and
    # `#7 role=admin` is the only thing that names one. That label was being built and dropped.
    private def slot_short(s : ComparerSlot) : String
      Screen.fit(s.label, 12)
    end

    # --- slot management (controller + cross-tab handoff) -------------------

    def set_slot(slot : Symbol, s : ComparerSlot?) : Nil
      slot == :a ? (@slot_a = s) : (@slot_b = s)
      invalidate
    end

    # A captured flow still names a slot directly — the flow picker and History's handoff
    # both hand one over, and every other source arrives as a built `ComparerSlot`.
    def set_slot(slot : Symbol, detail : Store::FlowDetail?) : Nil
      set_slot(slot, detail ? ComparerSlot.from_flow(detail) : nil)
    end

    # Fill the next slot in the A → B → A ring; returns the slot that was set.
    def add_slot(s : ComparerSlot) : Symbol
      slot = next_fill
      set_slot(slot, s)
      @fill_next = slot == :a ? :b : :a
      slot
    end

    # The slot a "Send to Comparer" fills. An EMPTY column wins over the ring, because the
    # ring only tracks the sends that came through IT: picking A by hand (`a`, the flow
    # picker) leaves the ring pointing at A too, so the next send overwrote the pick and left
    # B empty — a half-filled comparison built out of two flows. With both sides holding
    # bytes there is no empty column and the ring decides, as it always did.
    private def next_fill : Symbol
      return :a if @slot_a.nil? && !@slot_b.nil?
      return :b if @slot_b.nil? && !@slot_a.nil?
      @fill_next
    end

    def add_flow(detail : Store::FlowDetail) : Symbol
      add_slot(ComparerSlot.from_flow(detail))
    end

    # Fill BOTH slots in one go — History's "exactly 2 marked → compare these" (#442).
    # Skips the next-slot ring entirely (and re-arms it at A), so the caller decides which
    # flow is the baseline instead of inheriting whatever the ring's phase happened to be.
    def set_pair(a : ComparerSlot, b : ComparerSlot) : Nil
      @slot_a = a
      @slot_b = b
      invalidate
      @fill_next = :a
    end

    def set_pair(a : Store::FlowDetail, b : Store::FlowDetail) : Nil
      set_pair(ComparerSlot.from_flow(a), ComparerSlot.from_flow(b))
    end

    def slot(which : Symbol) : ComparerSlot?
      which == :a ? @slot_a : @slot_b
    end

    def swap : Nil
      @slot_a, @slot_b = @slot_b, @slot_a
      # The ring names the column the next send REPLACES — the one holding the older bytes.
      # Swapping moves those to the other side, so a ring left where it was would refill the
      # side that just became the newer one.
      @fill_next = @fill_next == :a ? :b : :a
      invalidate(keep_column: true)
    end

    def toggle_pane : Nil
      @pane = @pane == :response ? :request : :response
      reset_display
    end

    def fold? : Bool
      @fold
    end

    # Collapse / expand the unchanged runs. The cursor is carried across on the row it was
    # ON, not on its index: folding renumbers every row after the first collapsed run, so
    # keeping the index would silently move the cursor somewhere else in the message.
    def toggle_fold : Bool
      current = display[@rowsel.cursor.cy]?
      keep = current.try(&.src)
      # A marker names the start of a run. Restore the original row only
      # if the cursor is still on the marker that contains it.
      if @fold && current && (anchor = @fold_anchor)
        keep = anchor if current.src <= anchor < current.src + current.hidden
      end
      @fold_anchor = @fold ? nil : keep
      @fold = !@fold
      @display_cache = nil
      display
      @rowsel.goto_line(keep ? row_covering(keep) : 0)
      @fold
    end

    # The drawn row that STANDS FOR source row `src` — itself when it survived the fold, and
    # otherwise the marker that collapsed it. `rindex`, because a fold marker is numbered by
    # the FIRST row of its run: the last row at or before `src` is the one whose span covers
    # it, while the first row at or after it is the next KEPT row — past the whole run, and
    # `|| 0` (the top of the message) when the run is the trailing one. Reading 30 rows down a
    # 60-line response and pressing `f` sent the cursor back to line 1.
    private def row_covering(src : Int32) : Int32
      display.rindex { |d| d.src <= src } || 0
    end

    # Whether the diff covers only part of the two messages — cut at `Diff::MAX_LINES`, or a
    # body the capture cap already cut — so "no changed row" is not "identical". Builds the
    # rows if they are not built yet.
    def truncated? : Bool
      rows
      past_cap? || source_cut?
    end

    # Move the row cursor to the next (`dir` 1) or previous (−1) CHANGED row, wrapping at
    # the ends. Returns false when the diff has no changed row at all, which is the one case
    # where the caller has something different to say ("identical").
    #
    # A diff's whole point is its changed rows, and reaching them was ↓ held down: a 900-line
    # response whose diff is one line put that line 400 rows from the top with no way to ask
    # for it. Folding hides the distance; this crosses it.
    def jump_change(dir : Int32) : Bool
      display
      return false if @changes.empty?
      cy = @rowsel.cursor.cy
      target = if dir >= 0
                 @changes.bsearch { |i| i > cy } || @changes.first
               else
                 index = @changes.bsearch_index { |i| i >= cy } || @changes.size
                 @changes[index - 1] # -1 wraps to the final change
               end
      @rowsel.goto_line(target)
      true
    end

    # 1-based position of the cursor among the changed rows, for the footer readout — nil
    # when the cursor is not sitting on one.
    def change_position : Int32?
      rs = display
      cy = @rowsel.cursor.cy
      return nil unless (r = rs[cy]?) && r.changed?
      @changes.bsearch_index { |i| i >= cy }.try(&.+(1))
    end

    # Jump straight to a half (mouse chip); no-op when already there.
    def set_pane(pane : Symbol) : Nil
      return unless pane == :request || pane == :response
      return if @pane == pane
      @pane = pane
      reset_display
    end

    # The diff BODY: below the A/B header and the REQ⇄RES divider, above the footer. One
    # derivation, so `render`, the row-cursor click and the drag all address the same rows.
    def body_rect(rect : Rect) : Rect
      top = rect.y + 2
      h = {(rect.bottom - 1) - top, 0}.max
      Rect.new(rect.x, top, rect.w, h)
    end

    # Hit-test the REQ / RES chips on the divider row (render_pane_selector geometry).
    def pane_chip_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      # `render` reads the same predicate to skip the whole chrome block, selector included.
      # One source, so the chips cannot be clickable on a row the renderer left to the card.
      return nil if blank?
      return nil if rect.h <= 2 || my != rect.y + 1
      geom = pane_selector_geom(rect)
      return nil unless geom
      _, start = geom
      Frame.left_chip_hit(mx, my, rect.y + 1, start, [
        {:request, " REQ "},
        {:response, " RES "},
      ] of {Symbol, String})
    end

    def both_set? : Bool
      !@slot_a.nil? && !@slot_b.nil?
    end

    # NEITHER side picked — the first-run state, distinct from `!both_set?` (which is also true
    # with one flow loaded). Read by `render` to hand the whole rect to the onboarding card and
    # by `pane_chip_at` to stop the mouse reaching chrome that branch does not draw.
    def blank? : Bool
      @slot_a.nil? && @slot_b.nil?
    end

    # --- scrolling ---------------------------------------------------------

    # The row cursor, for the controller + the verbs.
    def rowsel : ReadPane
      @rowsel
    end

    def move_rows(delta : Int32, selecting : Bool) : Nil
      display
      @rowsel.move(delta, 0, selecting: selecting)
    end

    # A wheel notch scrolls the viewport without moving the cursor — the same split every other
    # read pane makes between a reading gesture and a cursor gesture.
    def wheel(delta : Int32) : Nil
      display
      @rowsel.scroll_view(delta)
    end

    def motion_key(ev : Termisu::Event::Key) : Bool
      display
      @rowsel.motion_key(ev)
    end

    def select_row_line : Nil
      display
      @rowsel.select_line
    end

    def clear_selection : Nil
      @rowsel.clear_selection
    end

    def selection? : Bool
      @rowsel.selection?
    end

    # The selected rows (or the cursor's row) as unified-diff text — see `unified_lines`.
    def copy_text : String
      display
      @rowsel.copy_text
    end

    def copy_all : String
      display
      @rowsel.copy_all
    end

    # Place the row cursor at a click inside the diff BODY (`body_rect`), `selecting` for a drag.
    def click_row(body : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      display
      @rowsel.click(body, mx, my, selecting)
    end

    # ⇧←/→: shift BOTH columns by the same amount, 4 columns per step (Repeater/History/
    # Intercept/Decoder/Fuzzer all use that step). Render clamps the ceiling against the
    # widest row currently on screen.
    def hscroll(delta : Int32) : Nil
      @xscroll = (@xscroll.to_i64 + delta.to_i64 * 4).clamp(0, Int32::MAX).to_i
    end

    def at_top? : Bool
      @rowsel.at_top?
    end

    # Current h-offset — for the footer readout and specs.
    def xscroll : Int32
      @xscroll
    end

    # --- diff (memoized; rebuilt only on a slot/pane change) ----------------
    # The rows hold plain text (theme-independent — colours are applied at draw
    # time), so the cache survives theme switches.

    private def invalidate(*, keep_column : Bool = false) : Nil
      @halves.clear
      reset_display(keep_column: keep_column)
    end

    # Everything that belongs to the rows on screen, for when others take their place.
    private def reset_display(*, keep_column : Bool = false) : Nil
      @xscroll = 0 unless keep_column
      @fold_anchor = nil
      @changes.clear
      @rowsel.source(0, ->(_i : Int32) { "" }) # reset alone retains the old row provider
      @display_cache = nil
      reset_styles
      @rowsel.reset # a new pair (or the other half of it) renumbers every row
    end

    # ONE row projected to ONE line of unified-diff text — what a copy produces, and the reason
    # the row cursor can address a two-column draw at all: the projection is 1:1 with the screen
    # rows, so row N of the copy is row N of the diff.
    #
    # `~` (changed) carries BOTH sides, because that is the row's information; a `- `/`+ ` pair
    # would double the line count and break that 1:1.
    private def unified_line(d : DisplayRow) : String
      r = d.row
      return "@@ #{d.hidden} unchanged line#{d.hidden == 1 ? "" : "s"} @@" unless r
      case r.kind
      when .same?     then "  #{r.left}"
      when .del_only? then "- #{r.left}"
      when .add_only? then "+ #{r.right}"
      else                 "~ #{r.left}  →  #{r.right}" # changed
      end
    end

    private def rows : Array(Repeater::SideBySide::Row)
      return [] of Repeater::SideBySide::Row unless (a = @slot_a) && (b = @slot_b)
      half = @halves[@pane] ||= begin
        cmp = compare(a, b)
        Half.new(cmp, Repeater::SideBySide.rows(cmp.rows), a.cut?(@pane) || b.cut?(@pane))
      end
      half.rows
    end

    # nil until the half on screen is built.
    private def comparison : Repeater::MessageDiff::Comparison?
      @halves[@pane]?.try(&.comparison)
    end

    private def source_cut? : Bool
      @halves[@pane]?.try(&.source_cut) == true
    end

    # The engine `gori run compare` and MCP `compare_flows` use, so one pair reads the same on
    # all three. A slot that is only text has no body to lay out: its lines are the message.
    private def compare(a : ComparerSlot, b : ComparerSlot) : Repeater::MessageDiff::Comparison
      if (sa = a.side(@pane)) && (sb = b.side(@pane))
        return Repeater::MessageDiff.compare(sa, sb)
      end
      al = a.lines(@pane)
      bl = b.lines(@pane)
      Repeater::MessageDiff::Comparison.new(al, bl, Repeater::Diff.lines(al, bl),
        Repeater::Diff.truncated?(al, bl), Repeater::MessageDiff::Layout::Raw)
    end

    private def past_cap? : Bool
      comparison.try(&.truncated?) == true
    end

    # The rows as drawn — see `DisplayRow`. Memoized separately from `rows` so a fold toggle
    # re-lays them without re-running the diff.
    private def display : Array(DisplayRow)
      @display_cache ||= begin
        # ReadPane.source drops its caches and retains its provider. Bind it
        # once per projection, including for gestures before the first draw.
        data = build_display
        @rowsel.source(data.size, ->(i : Int32) { unified_line(data[i]) })
        data
      end
    end

    private def build_display : Array(DisplayRow)
      rs = rows
      @changes.clear
      acc = Array(DisplayRow).new(@fold ? 0 : rs.size)
      ai = 0
      Repeater::Diff.each_visible(rs, @fold ? FOLD_CONTEXT : nil) do |i, hidden|
        if hidden > 0
          acc << DisplayRow.new(nil, -1, i, hidden)
          ai += hidden # folded lines are all present on both sides
        else
          row = rs[i]
          @changes << acc.size unless row.kind.same?
          acc << DisplayRow.new(row, row.kind.add_only? ? -1 : ai, i, 0)
          ai += 1 unless row.kind.add_only?
        end
      end
      acc
    end

    private def reset_styles : Nil
      @syntax = nil
      @same_cache.clear
      @word_cache.clear
      @style_rev = Theme.revision
    end

    # Keep the message header and type information, but defer the body
    # overlay until an unchanged row actually reaches the viewport.
    private def styled_same(index : Int32) : Highlight::Line
      if hit = @same_cache[index]?
        return hit
      end
      syntax = @syntax ||= begin
        # The lines the rows index: re-indented JSON when the diff is of re-indented JSON.
        al = comparison.try(&.a) || [] of String
        request = @pane == :request
        Highlight.from_lines_windowed(al, request: request, env_tokens: request)
      end
      @same_cache.clear if @same_cache.size >= STYLE_CACHE_CAP
      @same_cache[index] = syntax.line_at(index)
    end

    # Cache one-sided rows too, so scrolling past a run of additions
    # does not allocate a fresh span for every line on each frame.
    private def word_lines(idx : Int32, r : Repeater::SideBySide::Row) : {Highlight::Line, Highlight::Line}
      if hit = @word_cache[idx]?
        return hit
      end
      pair = if r.kind.changed?
               la, lb = Repeater::WordDiff.pieces(r.left || "", r.right || "")
               {word_spans(la, Theme.red), word_spans(lb, Theme.green)}
             elsif left = r.left
               {[Highlight::Span.new(left, Theme.red)], Highlight::Line.new}
             else
               {Highlight::Line.new, [Highlight::Span.new(r.right || "", Theme.green)]}
             end
      @word_cache.clear if @word_cache.size >= STYLE_CACHE_CAP
      @word_cache[idx] = pair
      pair
    end

    private def word_spans(pieces : Array(Repeater::WordDiff::Piece), accent : Color) : Highlight::Line
      pieces.map do |p|
        p.changed ? Highlight::Span.new(p.text, accent, Attribute::Bold) : Highlight::Span.new(p.text, Theme.muted)
      end
    end

    # --- rendering ---------------------------------------------------------

    def render(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.empty?
      # Neither side picked: the two column headers would only say "empty" twice and the
      # REQ⇄RES selector switches a view of nothing, so the whole rect goes to the onboarding
      # card — which is also the only way it is wide and tall enough to carry its figure.
      # `pane_chip_at` declines on the same predicate, so the selector cannot be clicked while
      # it is not drawn.
      if blank?
        TrafficEmptyState.render(screen, rect, variant: :comparer)
        return
      end
      left_w = {(rect.w - SEP_W) // 2, 0}.max
      right_w = {rect.w - SEP_W - left_w, 0}.max
      sep_x = rect.x + left_w
      right_x = sep_x + SEP_W

      draw_header(screen, rect, rect.y, left_w, right_x, right_w)
      if rect.h > 2
        Frame.inner_divider(screen, rect, rect.y + 1, border: Frame.pane_border(focused))
        render_pane_selector(screen, rect)
        draw_delta(screen, rect)
      end

      body = body_rect(rect)
      body_top = body.y
      body_h = body.h
      footer_y = rect.bottom - 1

      # Exactly one side picked. The headers stay — the one that IS set names a real flow, which
      # is worth reading — so the card goes in the body and its title names the side still
      # missing rather than repeating the generic headline.
      unless both_set?
        TrafficEmptyState.render(screen, body, variant: :comparer,
          title: @slot_a.nil? ? "pick flow A to compare against" : "pick flow B to compare against")
        return
      end

      return if rect.w < SEP_W || rect.h < 3
      data = display
      reset_styles if @style_rev != Theme.revision
      return draw_footer(screen, rect, footer_y) if body_h == 0
      top = @rowsel.viewport_top(body_h) # the state half of ReadPane#render — this view draws its own rows
      clamp_hscroll(data, body_h, left_w, right_w)
      (0...body_h).each do |i|
        di = top + i
        break if di >= data.size
        marked = focused && @rowsel.row_marked?(di)
        draw_diff_row(screen, rect.x, body_top + i, left_w, sep_x, right_x, right_w, data[di], marked)
      end
      Frame.scroll_gauge(screen, Rect.new(rect.x, body_top, rect.w, body_h), data.size, top, focused) { |pos| @rowsel.seek_scrollbar(pos.top) }
      draw_footer(screen, rect, footer_y)
    end

    private def draw_header(screen : Screen, rect : Rect, y : Int32, left_w : Int32,
                            right_x : Int32, right_w : Int32) : Nil
      draw_slot_header(screen, rect.x, y, left_w, "A", @slot_a, @slot_b) if left_w > 0
      draw_slot_header(screen, right_x, y, right_w, "B", @slot_b, @slot_a) if right_w > 0
    end

    # One column's header: the slot summary on the left, its status · size · time readout
    # right-aligned on the same row. The meta is the first thing an operator wants from a
    # comparison — a 403 against a 200, a response that grew by 16 bytes — and reading it
    # used to mean going back to History for each side. It is DROPPED, not truncated, when
    # the column can't hold both: a half-printed "12" is worse than no readout.
    private def draw_slot_header(screen : Screen, x : Int32, y : Int32, w : Int32,
                                 tag : String, s : ComparerSlot?, other : ComparerSlot?) : Nil
      unless s
        screen.text(x, y, "#{tag}: — empty (press #{tag.downcase} to pick) —", Theme.muted, width: w)
        return
      end
      meta = s.meta.line
      mw = Screen.display_width(meta)
      label_w = w
      if mw > 0 && w >= mw + 12
        screen.text(x + w - mw, y, meta, s.status_color, width: mw)
        label_w = w - mw - 1
      end
      screen.text(x, y, "#{tag}: #{s.header(label_w - 3, other)}", Theme.accent, attr: Attribute::Bold, width: label_w)
    end

    # The A→B delta, on the LEFT of the divider row the REQ/RES chips already ride. It is a
    # per-PAIR fact, so it belongs between the two column headers and the diff rather than in
    # either column — and it costs no body row there.
    private def draw_delta(screen : Screen, rect : Rect) : Nil
      a = @slot_a
      b = @slot_b
      return unless a && b
      text = ComparerSlot.delta(a, b)
      return unless text
      # Stop short of the pane selector (or the frame's right edge when it doesn't fit).
      limit = (pane_selector_geom(rect).try(&.[0]) || rect.right) - (rect.x + 2)
      return if limit < 8
      screen.text(rect.x + 2, rect.y + 1, text, Theme.muted, Theme.bg, width: limit)
    end

    # The REQ ⇄ RES pane selector, right-aligned on the divider row: ←/→ switches which
    # half of the two flows is diffed; the active side is lit, the other muted — so the
    # mode + its keys ride the chrome instead of only the footer prose.
    private def render_pane_selector(screen : Screen, rect : Rect) : Nil
      geom = pane_selector_geom(rect)
      return unless geom
      sx, _ = geom
      x = screen.text(sx, rect.y + 1, "←/→ ", Theme.muted, Theme.bg)
      # `+ 1` after each chip matches Frame.left_chip_hit's 1-col gap contract (as
      # Repeater/History/Intercept do) so pane_chip_at lands on the drawn cells.
      x = Frame.chip(screen, x, rect.y + 1, " REQ ", @pane == :request) + 1
      Frame.chip(screen, x, rect.y + 1, " RES ", @pane == :response)
    end

    # Divider-row geometry of the REQ/RES selector, shared by render + hit-test so the
    # two can't drift (they did — the RES chip's click zone was one column off). Returns
    # {hint x, first chip x}, or nil when the frame is too narrow for the selector.
    private def pane_selector_geom(rect : Rect) : {Int32, Int32}?
      hint_w = Screen.display_width("←/→ ")
      total = hint_w + 11 # " REQ " + 1-col gap + " RES "
      sx = rect.right - total - 1
      return nil if sx <= rect.x + 1
      {sx, sx + hint_w}
    end

    # `marked` = this row is under the row cursor, or inside a selection. It tints the WHOLE row
    # (both columns and the marker band) rather than a character span, because that is the only
    # honest highlight for a two-column diff — see the `line_select_only` note on `@rowsel`.
    private def draw_diff_row(screen : Screen, x : Int32, y : Int32, left_w : Int32,
                              sep_x : Int32, right_x : Int32, right_w : Int32,
                              d : DisplayRow,
                              marked : Bool = false) : Nil
      bg = marked ? Theme.accent_bg : Theme.bg
      if marked
        # Fill first, so a shorter line's tail carries the band too and the row reads as one
        # selected unit instead of a ragged highlight the width of its text.
        screen.text(x, y, " " * {left_w + SEP_W + right_w, 0}.max, Theme.text, bg)
      end
      unless r = d.row
        # A fold marker spans BOTH columns: it stands for rows that were identical on each
        # side, so splitting it down the middle would suggest a per-column fact it isn't.
        screen.text(x, y, "⋯ #{d.hidden} unchanged line#{d.hidden == 1 ? "" : "s"} ⋯",
          Theme.border, bg, width: {left_w + SEP_W + right_w, 0}.max)
        return
      end
      glyph, color = case r.kind
                     when .same?     then {'│', Theme.border}
                     when .changed?  then {'~', Theme.yellow}
                     when .del_only? then {'-', Theme.red}
                     else                 {'+', Theme.green}
                     end
      screen.cell(sep_x + 1, y, glyph, color, bg)
      if r.kind.same?
        left = right = styled_same(d.a_index)
      else
        left, right = word_lines(d.src, r)
      end
      Highlight.draw(screen, x, y, left, bg: bg, width: left_w, start_col: @xscroll) unless left.empty?
      Highlight.draw(screen, right_x, y, right, bg: bg, width: right_w, start_col: @xscroll) unless right.empty?
    end

    private def draw_footer(screen : Screen, rect : Rect, y : Int32) : Nil
      return if y <= rect.y + 1 # no room: header + divider already fill the frame
      note = change_note
      if laid_out = comparison.try(&.short_note)
        note += " · #{laid_out}"
      end
      note += " · folded" if @fold
      note += " · truncated to #{Repeater::Diff::MAX_LINES}/side" if past_cap?
      note += " · body cut at capture" if source_cut?
      note += " · col #{@xscroll}" if @xscroll > 0                              # only when scrolled: otherwise it's noise
      screen.text(rect.x + 1, y, note, Theme.muted, width: {rect.w - 2, 1}.max) # pane + ←/→ moved to the divider selector
    end

    private def change_note : String
      changed = @changes.size
      # Past the line cap nothing was compared, so zero changes there is "none in the compared
      # part", not "identical" (#1162) — the cap note below says where the cut is.
      note = if changed > 0
               "#{changed} changed line#{changed == 1 ? "" : "s"}"
             elsif past_cap? || source_cut?
               "no changes in the compared part"
             else
               "identical"
             end
      # Which change the cursor is on, so ⇧N/⇧P reads as progress through the diff rather than
      # as an unanchored jump.
      if changed > 0 && (pos = change_position)
        note += " · #{pos}/#{changed}"
      end
      note
    end

    # Only measure while scrolled. Stop once either side needs the full
    # requested offset. An odd spare cell belongs to the right side only.
    private def clamp_hscroll(data : Array(DisplayRow), body_h : Int32, left_w : Int32, right_w : Int32) : Nil
      return if @xscroll == 0
      max_offset = 0
      body_h.times do |i|
        d = data[@rowsel.scroll + i]?
        break unless d
        next unless r = d.row
        { {r.left, left_w}, {r.right, right_w} }.each do |text, width|
          next unless text && width > 0
          limit = Math.min(@xscroll.to_i64 + width, Int32::MAX).to_i
          offset = Screen.draw_width_upto(text, limit) - width
          return if offset >= @xscroll
          max_offset = Math.max(max_offset, offset)
        end
      end
      @xscroll = max_offset
    end
  end
end
