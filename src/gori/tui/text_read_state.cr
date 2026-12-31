require "./read_cursor"
require "./text_area"
require "./gutter"
require "../verb"

module Gori::Tui
  # Read-mode navigation + selection for a TextArea (shared by Repeater, Fuzzer, Notes, …).
  class TextReadState
    getter cursor : ReadCursor

    # The document this state last spoke to: the editor and the `edits` revision it was at.
    # `bind` compares against it on every call that takes an editor — see there.
    @doc : TextArea?
    @doc_rev : Int32
    @scrollbar_revision = 0_u64
    @line_mode = false

    def initialize
      @cursor = ReadCursor.new
      @doc = nil
      @doc_rev = -1
    end

    # THE hand-over seam: a read state whose selection anchor indexes a document that is no
    # longer the one on screen drops that selection, here, before it answers anything.
    #
    # The anchor is a (line, column) pair with no notion of which buffer it was made in. Two
    # owners hand this state a DIFFERENT document without going through it: Notes keeps one
    # read state for a strip of sub-tabs, each with its own `TextArea` (a `^2` swaps the
    # editor under the state), and every owner's peer reload / `^E` hand-back / project
    # switch replaces the bytes inside the same editor (`set_text`, `replace_from_outside`).
    # Either way the band was painted at the old coordinates over the new text, and `y` put
    # the wrong document's characters on the clipboard — the operator never selected in it.
    #
    # `IssuesView#open_detail_issue` states the rule ("the READ SELECTION, whose anchor
    # indexes the document being handed over") and fixed it at one caller with an explicit
    # `clear_selection`. That caller is still needed — a skip-if-unchanged seed hands over a
    # new row whose bytes match the old, which no counter can see — but a rule that each new
    # hand-over site has to remember is how this bug reached five of them. So the state keeps
    # the identity of the editor it last synced against and that editor's `edits` revision,
    # and treats a change in either as the hand-over. `edits` is the editor's own monotonic
    # content counter (every splice, `set_text`, `undo`); the read state moves the caret only
    # through `place_cursor` and the buffer-edge jumps, none of which bump it, so an unchanged
    # revision means exactly "the text the anchor was made in is still the text".
    #
    # Rebinding also re-syncs the caret from the editor: the old position may index past the
    # end of the new document, and every caller reads `@cursor` right after this.
    private def bind(editor : TextArea) : Nil
      doc = @doc
      return if doc && doc.same?(editor) && @doc_rev == editor.edits && @scrollbar_revision == editor.scrollbar_revision
      @cursor.clear_selection
      @cursor.sync(editor.cy, editor.cx)
      @doc = editor
      @doc_rev = editor.edits
      @scrollbar_revision = editor.scrollbar_revision
    end

    # --- the READ-mode over-paint ----------------------------------------------
    # The NORMAL-mode selection band + block caret, drawn on top of the frame the editor just
    # laid down. It lives HERE because all five owners of a read-mode editor — the Repeater's
    # request pane, the Fuzzer template, Notes, an Issue's notes, the Project description —
    # had grown their own copy of exactly this loop, and the copies had already drifted: two
    # measured the band on the raw line (blind to the concealed `¦chain` runs, see the
    # READ-mode over-paint seam in `text_area.cr`), one omitted the `sync_from` the other four
    # carry against a peer edit shrinking the buffer under a stale cursor, and every one of
    # them derived the screen row as `li - editor.scroll`.
    #
    # That last sum is what soft wrap retires. A wrapped logical line is N drawn rows, so
    # `li - scroll` names the row the line STARTS on and paints every one of its rows there —
    # the band and the caret drifting further off with each wrap above them. `last_rows` is
    # the row list the editor ACTUALLY drew, so inverting it cannot disagree with the draw.
    #
    # `rect` must be the same interior the editor was rendered into. Both the band and the
    # caret go through the EDITOR (`paint_read_band` / `read_caret_cell`), which owns the
    # concealed-run map and the column measure the base draw advanced by.
    def paint_chrome(screen : Screen, rect : Rect, editor : TextArea, active : Bool = true) : Nil
      return unless active
      lines = editor.lines_view
      return if lines.empty?
      # Before painting, not after: a peer edit (a 2nd session, an MCP `update_note`, `^E`'s
      # external editor) can reload a shorter buffer, which re-clamps the EDITOR's caret and
      # deliberately leaves this cursor alone — a stale `cy` past the new end then indexes
      # off the end of `lines` and takes the whole render down.
      sync_from(editor)
      rows = editor.last_rows
      return if rows.empty?
      gw = editor.gutter? ? {Gutter.width(lines.size), rect.w}.min : 0
      cw = {rect.w - gw, 0}.max
      cy, cx = editor.cy, editor.cx
      selecting = @cursor.selection?
      # Never more rows than `rect` has: rows drawn into a taller rect must not paint below this
      # one, and an empty rect (whose render drew no rows) paints none (#1433).
      {rows.size, rect.h}.min.times do |row|
        vr = rows[row]
        next unless selecting || vr.li == cy
        y = rect.y + row
        line = lines[vr.li]? || ""
        # Every span is clipped to its ROW, so a selection crossing a wrap break is tinted to
        # the end of one row and resumed on the next — clipping to the LINE instead paints it
        # once, at the first row's columns, and the rest reads as unselected.
        if selecting && (span = @cursor.highlight_span(vr.li, line.size, lines.size))
          editor.paint_read_band(screen, rect.x + gw, y, vr.li, span[0], span[1], vr.a, vr.b, cw)
        end
        # The caret belongs to exactly one row: the one whose slice contains it, with the end
        # of a wrapped row losing to the row it starts (`Wrap::Layout#row_of`'s rule, spelled
        # out here because `ReadCursor` holds no layout of its own).
        next unless caret_on_row?(vr, cy, cx, line.size)
        col, ch = editor.read_caret_cell(vr.li, cx, vr.a, cw)
        next unless (0...cw).covers?(col)
        px = rect.x + gw + col
        screen.cell(px, y, ch, Theme.bg, Theme.accent_bg)
        screen.cursor(px, y)
      end
    end

    private def caret_on_row?(row, cy, cx, length) : Bool
      row.li == cy && cx >= row.a && (cx < row.b || row.b >= length)
    end

    def clear_selection : Nil
      @cursor.clear_selection
    end

    # Whether a READ band is live IN `editor`. Takes the editor on purpose: a selection made in
    # another document is not a selection here, and the owners that branch on this to offer
    # "Copy selection" then hand the same editor to `copy_text` — the two must agree.
    def selection?(editor : TextArea) : Bool
      bind(editor)
      @cursor.selection?
    end

    # The READ selection in `editor` as an ordered span, nil when there is none. Bound first,
    # like `selection?`: an anchor made in another document is not a span in this one.
    def selection_span(editor : TextArea) : {Int32, Int32, Int32, Int32}?
      bind(editor)
      @cursor.selection_span(editor.lines_view)
    end

    # `line_mode` is vim's `V`: an unshifted vertical step grows the selection rather than
    # leaving it. The keyset is the caller's to name, because the playground's practice pad answers
    # in the keyset it has highlighted, not the saved one.
    def select_line(editor : TextArea, line_mode : Bool = Verb::Keyset.active.vim?) : Nil
      lines = editor.lines_view
      return if lines.empty?
      sync_from(editor)
      @line_mode = line_mode
      @cursor.select_line(lines)
      apply(editor, lines)
    end

    # ↑/↓ step one VISUAL row whenever the editor soft-wraps, matching what the same arrow
    # does in INSERT mode. Stepping logical lines here jumped the caret over every
    # continuation row of a long header or a minified body — past everything the pane was
    # showing between one line number and the next — so the two modes disagreed about what
    # "down" means in the one pane that wraps.
    #
    # The destination comes from the editor because the editor owns the wrap layout;
    # `visual_row_target` is nil for every non-wrapping owner, which then keeps the plain
    # logical step it always had. Horizontal moves are unaffected: a wrapped row has no
    # sideways.
    def move(editor : TextArea, dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      lines = editor.lines_view
      return if lines.empty?
      bind(editor)
      @cursor.sync(editor.cy, editor.cx)
      if dr != 0 && @cursor.linewise? && (selecting || @line_mode)
        # A line selection grows by whole lines, ⇧↑ included. Under `vim` a plain ↑/↓ (`k`/`j`)
        # does it too, which is `V` then `j`: that keyset's select-line is a mode, not a span.
        @cursor.extend_lines(dr, lines.size, lines)
      elsif dr != 0 && (target = editor.visual_row_target(dr))
        @cursor.move_to(target[0], target[1], selecting: selecting)
      else
        @cursor.move(dr, dc, lines, selecting: selecting)
      end
      apply(editor, lines)
    end

    # ⌥/⌃←→ in READ (and `vim`'s `w` / `b`): the editor's own word motion, so READ and
    # INSERT agree about where a word ends. The read caret is put on the editor first, the
    # step runs there, and `sync_to` brings it back extending or collapsing the selection.
    def word_move(editor : TextArea, dir : Int32, selecting : Bool = false) : Nil
      lines = editor.lines_view
      return if lines.empty?
      apply(editor, lines)
      dir < 0 ? editor.word_left : editor.word_right
      sync_to(editor, selecting)
    end

    # The notes and description panes use the editor's Home/End keymap, including
    # modified buffer jumps. READ owns the selection across successive shifted motions.
    def handle_motion_key(editor : TextArea, ev : Termisu::Event::Key) : Bool
      key = ev.key
      case
      when key.home? || key.end?
        sync_from(editor)
        editor.handle_motion_key(ev)
        sync_to(editor, selecting: ev.shift?)
        editor.clear_selection
      when key.page_up?   then move(editor, -editor.page_rows, 0, selecting: ev.shift?)
      when key.page_down? then move(editor, editor.page_rows, 0, selecting: ev.shift?)
      else                     return false
      end
      true
    end

    # Home / End on the READ caret (`dir` -1 / 1), through the editor's own line edges.
    def line_edge(editor : TextArea, dir : Int32) : Nil
      lines = editor.lines_view
      return if lines.empty?
      apply(editor, lines)
      dir < 0 ? editor.home : editor.end_of_line
      sync_to(editor)
    end

    # vim's `⇧V` still held: a line selection made in line mode. A plain ↑/↓ then grows it, so a
    # pane must not spend that key on leaving (see `TabController#editor_line_held?`).
    def line_mode_held?(editor : TextArea) : Bool
      @line_mode && linewise?(editor)
    end

    # Is the READ selection in `editor` a line selection (`select_line`, grown by whole lines)?
    def linewise?(editor : TextArea) : Bool
      bind(editor)
      @cursor.linewise? && @cursor.selection_span(editor.lines_view) != nil
    end

    def sync_from(editor : TextArea) : Nil
      bind(editor)
      @cursor.sync(editor.cy, editor.cx)
    end

    # READ-mode top / bottom of the buffer (`dir < 0` = first line). Routed through the
    # EDITOR's own `to_buffer_start`/`to_buffer_end` rather than a big `move` step: those two
    # already exist (⌃Home/⌃End in INS — `TextArea#handle_motion_key`), they land on the
    # right column, and `sync_from` pulls the result back onto the read cursor. So this adds a
    # spelling for a motion the editors have, not a motion.
    # A line selection grows to the edge instead (vim's `V` then `G`), as a step grows it.
    def to_edge(editor : TextArea, dir : Int32) : Nil
      lines = editor.lines_view
      return if lines.empty?
      bind(editor)
      if @cursor.linewise?
        @cursor.extend_lines_to(dir < 0 ? 0 : lines.size - 1, lines.size, lines)
        apply(editor, lines)
        return
      end
      dir < 0 ? editor.to_buffer_start : editor.to_buffer_end
      @cursor.clear_selection
      sync_from(editor)
    end

    # Leaving INSERT: carry the editor's own ⇧arrow selection over to this mode, so `esc`
    # then `y` copies what was selected while typing.
    #
    # Without this the selection was simply lost. INS grew ⇧arrow selection (the shared
    # `TextArea#handle_motion_key`) and replace-on-type (`TextArea#insert` cuts the selection
    # before splicing), but no way to COPY — the copy verbs were READ-only and `esc` routed
    # through `apply` → `place_cursor`, which drops `@sel_anchor` on purpose. So the operator
    # could build a selection, could destroy it with the next keystroke, and could not copy it
    # by any means.
    #
    # This is NOT `place_cursor`'s job: that method is also the read-cursor write-back for
    # ordinary NOR navigation, where clearing the stale INS anchor is correct (see the note
    # there). Only the INS→READ transition hands over; every other path still clears.
    #
    # AUTHORITATIVE in both directions: after this call the READ selection is exactly the INS
    # selection that existed at `esc` time, empty included. That is what keeps the round trip
    # honest — READ-select, `i`, type, `esc` must not resurrect the band from before the edit,
    # which a plain `sync_from` (it leaves the read anchor alone) would do. It is also why
    # RepeaterView#exit_request_insert! can route here instead of hard-clearing: the reason it
    # cleared was that an INS band is painted only while INS is on, so leaving the anchor set
    # HID a live selection. Handing it to this mode — whose band is painted in READ — keeps it
    # visible instead, so there is no longer a hidden state to dismiss.
    #
    # Returns true when a selection was actually adopted. `apply` runs last on purpose — it
    # calls `place_cursor`, which retires the editor-side anchor, so the span lives in exactly
    # one place afterwards and cannot come back the next time `i` is pressed.
    def adopt_editor_selection(editor : TextArea) : Bool
      bind(editor) # INS typing moved `edits` — bind BEFORE adopting, or the next paint drops it
      span = editor.selection_span
      lines = editor.lines_view
      if span.nil? || lines.empty?
        editor.clear_selection # retire a collapsed anchor so `i` cannot revive it
        @cursor.clear_selection
        sync_from(editor)
        return false
      end
      y0, x0, y1, x1 = span
      @cursor.select_range(y0, x0, y1, x1)
      apply(editor, lines)
      true
    end

    # Adopt the EDITOR's caret as this mode's, extending the read selection to it when
    # `selecting` (⇧Home/⇧End, which move the editor caret directly) and collapsing it
    # otherwise. `sync_from`'s counterpart for a key that went through the editor first.
    def sync_to(editor : TextArea, selecting : Bool = false) : Nil
      bind(editor)
      @cursor.move_to(editor.cy, editor.cx, selecting: selecting)
    end

    # Mouse press / drag. The HIT TEST is the editor's (it owns the wrap layout, the gutter
    # and the concealed `¦chain` runs — a second inverse here would drift from the caret the
    # click lands on); the SELECTION is the read cursor's, which is what this mode paints.
    # `selecting` is the drag half: the anchor stays where the press left it.
    def click(editor : TextArea, rect : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      lines = editor.lines_view
      return if lines.empty?
      bind(editor)
      @cursor.sync(editor.cy, editor.cx) # the press position — the anchor a drag extends from
      editor.click_to_cursor(rect, mx, my, gauge: !selecting)
      editor.take_word_character if selecting
      @cursor.move_to(editor.cy, editor.cx, selecting: selecting)
      apply(editor, lines)
    end

    # Double-click: place the caret through the editor's hit test, then spread to the word
    # boundaries. False when the pointer is on whitespace or past the end of the line (there
    # is no token to take), so the caller can leave the plain click's result standing.
    def select_word(editor : TextArea, rect : Rect, mx : Int32, my : Int32) : Bool
      lines = editor.lines_view
      return false if lines.empty?
      bind(editor)
      unless character = editor.word_character_at(rect, mx, my)
        sync_to(editor)
        return false
      end
      select_word_at_cursor(editor, lines, character: character)
    end

    # The word spread WITHOUT the hit test, for a caller whose caret is already at the pointer
    # (the press of a double-click placed it). `ReadCursor` and `TextArea` both carry this pair;
    # the reason is a layout that can move BETWEEN the two presses — a Repeater split column
    # resizes both of its cards when press 1 adopts the lower one, so a second hit-test would
    # invert the same screen row against a rect that has since shifted.
    def select_word_at_cursor(editor : TextArea, lines : Array(String)? = nil, *, character : Int32 = editor.cx) : Bool
      lines ||= editor.lines_view
      return false if lines.empty?
      bind(editor)
      @cursor.sync(editor.cy, editor.cx)
      return false unless @cursor.select_word_at_cursor(lines, character: character)
      apply(editor, lines)
      true
    end

    def apply(editor : TextArea, lines : Array(String)? = nil) : Nil
      lines ||= editor.lines_view
      return if lines.empty?
      bind(editor)
      cx = @cursor.cx.clamp(0, lines[@cursor.cy].size)
      editor.place_cursor(@cursor.cy, cx)
    end

    def copy_text(editor : TextArea) : String
      lines = editor.lines_view
      return "" if lines.empty?
      sync_from(editor)
      @cursor.selection_text(lines) || lines[editor.cy]? || ""
    end

    def copy_all(editor : TextArea) : String
      editor.text
    end
  end
end
