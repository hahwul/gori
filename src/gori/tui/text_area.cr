require "./screen"
require "./line_edit"
require "./undo_history"
require "./theme"
require "./frame"
require "./highlight"
require "./wrap"
require "../env"
require "../utf8"
require "../settings"
require "./gutter"
require "./read_cursor"
require "./reveal"
require "./env_complete"
require "./env_peek"
require "./chain_peek"

module Gori::Tui
  # A minimal multi-line text editor for inline editing (e.g. the Repeater
  # request). Holds lines + a cursor; no modes — typing edits directly. Converts
  # back to bytes with CRLF line endings (HTTP wire form).
  class TextArea
    # Each step edits one contiguous span. The prefix and suffix survive the
    # edit, so their combined length tells us how many rows to replace on undo,
    # even after a paste or join. Keep the old lines and terminators together.
    private class UndoState
      getter cy : Int32
      getter cx : Int32
      getter retained_bytes : Int64
      @folded : Hash(Int32, String)?

      def initialize(@first : Int32, @untouched : Int32, @lines : Array(String),
                     @eols : Array(String), @cy : Int32, @cx : Int32)
        # Count the two array slots too, even on empty lines. This estimates
        # retained storage without depending on allocator or object headers.
        @retained_bytes = @lines.size.to_i64 * 2 * sizeof(String)
        @lines.each { |line| @retained_bytes += line.bytesize }
        @eols.each { |eol| @retained_bytes += eol.bytesize }
      end

      # A derived line can change outside the edited span without starting a
      # step. Keep its first value in post-edit coordinates until we undo.
      def fold(index : Int32, lines : Array(String)) : Nil
        return if @first <= index < @first + (lines.size - @untouched)
        fold(index, lines[index])
      end

      protected def fold(index : Int32, line : String) : Nil
        folded = @folded ||= {} of Int32 => String
        return if folded.has_key?(index)
        folded[index] = line
        @retained_bytes += line.bytesize + sizeof(String).to_i64
      end

      # The buffer before this step, and the step that puts back what restoring it takes away.
      def restore(lines : Array(String), eols : Array(String), cy : Int32, cx : Int32) : {Array(String), Array(String), UndoState}
        return {@lines, @eols, UndoState.new(0, 0, lines, eols, cy, cx)} if @untouched == 0
        count = lines.size - @untouched
        inverse = UndoState.new(@first, @untouched, lines[@first, count], eols[@first, count], cy, cx)
        @folded.try &.each do |index, value|
          # Rows below the span sit at another index once it is restored.
          inverse.fold(index < @first ? index : index + @lines.size - count, lines[index])
          lines[index] = value
        end
        lines[@first, count] = @lines
        eols[@first, count] = @eols
        {lines, eols, inverse}
      end
    end

    # The terminator a NEWLY typed line break gets (`insert_newline`). LF, not CRLF, because
    # the wire promotion of the HEAD is `Env.expand_wire`'s job and it is the only thing that
    # knows where the head ends — a break typed into a BODY is a body byte and must stay one.
    DEFAULT_EOL = "\n"

    # One DRAWN row — see `Wrap::Row`. Aliased rather than redeclared so this editor and
    # the Repeater's response pane cannot grow two slightly different ideas of a row.
    alias VRow = Wrap::Row

    # Ceiling on the per-line wrap memo. A visible window is tens of rows, so this covers
    # many screens of local scroll while capping memory; on overflow the whole memo is
    # dropped and the next frame re-wraps just the visible window (cheap — see `layout_of`).
    WRAP_CACHE_CAP = 512

    @lines : Array(String)
    @eols : Array(String)

    def initialize(text : String = "")
      @lines, @eols = TextArea.split_wire(text)
      @cy = 0
      @cx = 0
      @scroll = 0
      @xscroll = 0      # leftmost visible display COLUMN (horizontal scroll); only moves when @follow_x is on
      @find_x = false   # a ^F jump is pending its pan (`goto_line` → `ensure_visible_x`)
      @last_h = 0       # viewport height from the last render — lets scroll_view (wheel) clamp
      @last_cw = 0      # content width from the last render — the wrap mappings outside render need it
      @follow_x = false # follow the cursor horizontally (long lines scroll into view); off ⇒ legacy right-clip
      # --- soft wrap (opt-in; see `wrap=`) -------------------------------------
      # Off by default, so every editor that does NOT ask for it keeps @xscroll/@follow_x
      # and renders byte-for-byte as before. On, a logical line spills onto as many visual
      # rows as it needs and @xscroll is pinned at 0 — the two are mutually exclusive by
      # construction, not by convention.
      @wrap = false
      # THE scroll anchor when wrapping: the top visible row is row @scroll_sub of logical
      # line @scroll. A (line, sub-row) pair IS a visual-row coordinate — it is Vim's
      # topline+skipcol and VS Code's line-map — and it is deliberately not a FLAT visual
      # row index, because a flat index can only be produced by wrapping every line from the
      # top of the buffer. That is an O(whole document) pass on every width change and every
      # edit, over bodies that reach multiple MB; with the anchor, scrolling, ensure_visible
      # and hit-testing are all O(viewport height). Always 0 when @wrap is off, so @scroll
      # keeps its old meaning for the seven owners that read it.
      @scroll_sub = 0
      @wrap_cache = {} of Int32 => Wrap::Layout
      @wrap_w = -1 # content width the memo was built for
      @line_offs = nil.as(Array(Int32)?)
      @last_rows = [] of VRow
      @preedit = ""
      # Cached syntax-highlight overlay (1:1 with @lines), rebuilt only when the
      # buffer content changes — not on every render frame. @styled_kind tracks
      # which highlight symbol it was built for.
      @styled = nil.as(Highlight::Windowed?)
      # One-entry memo over `Windowed#line_at`. Under WRAP one logical line becomes N visual
      # rows and the draw loop asks for the same `li` once per row, and `line_at` re-runs the
      # body tokenizer every time — so a 4 KB minified JSON line filling a 40-row pane was 40
      # identical tokenisations per frame, where the old eager array cost nothing on a frame
      # that changed no text. Consecutive rows share `li`, so one slot is all it takes.
      # Cleared with @styled, whose identity is what makes the memo valid.
      @styled_line_li = -1
      @styled_line = nil.as(Highlight::Line?)
      @styled_kind = nil.as(Symbol?)
      @styled_rev = Theme.revision
      @styled_env_rev = Env.highlight_rev
      @gutter = false                     # left line-number gutter (on for the Repeater request body)
      @search_hl = ""                     # active ^F query → matches highlighted in render
      @search_memo = Wrap::SearchMemo.new # that query's whole-line scans, kept across frames
      @reveal = false                     # show whitespace (space ·, tab →) instead of syntax colours
      @lc_lines = nil.as(Array(Wrap::SearchLine)?)
      # Opt-in background tints: [start, end) FULL-buffer char offsets + colour, painted
      # UNDER the text (over syntax/plain, beneath search + cursor). Empty for every editor
      # except the Fuzzer template — Repeater/Notes never set it, so they're unaffected. The
      # widget knows nothing about §-markers; the owner supplies offsets + resolved colours.
      @bg_regions = [] of {Int32, Int32, Color}
      # Opt-in DISPLAY concealment: [start, end) FULL-buffer char offsets hidden from the
      # rendered line while kept verbatim in the buffer (so `to_bytes`/send are unchanged).
      # Empty for every editor except the Repeater/Fuzzer request editors, which hide the
      # `¦chain` segment of a §…§ marker (only `§value§` shows; the chain rides a tooltip +
      # the ^Q overlay). All column math (caret, click, h-scroll, marker band) is remapped
      # to the concealed line; when empty the widget is byte-for-byte unchanged.
      @conceal_spans = [] of {Int32, Int32}
      # The FIXED end of an INSERT-mode selection ({cy, cx}), or nil when nothing is
      # selected; the moving end is the caret itself, so there is exactly one copy of each
      # coordinate. nil for every editor that never calls `move(..., selecting: true)`, and
      # every path this adds is one nil check behind that — an editor without a selection
      # renders and edits byte-for-byte as before.
      #
      # This layer, not the owner's `ReadCursor`, is where an INS selection belongs, for
      # three reasons that all point the same way: deleting or replacing one is a BUFFER
      # mutation and undo/@edits/@styled/@conceal live here; painting one needs the wrap
      # layout (`layout_of`, `Wrap.row_col`), which only this file has; and the READ-mode
      # over-painter that draws the NOR selection is called with `focused && !insert`, so in
      # INS nothing outside this editor paints at all. The read-mode model stays exactly
      # where it is — the two never coexist (see `render`, which draws this one only when
      # the block caret is on, i.e. only in INS).
      @sel_anchor = nil.as({Int32, Int32}?)
      # The caret position the next typed character must land on to JOIN the undo step
      # already on the stack, or nil when no typing run is open — see `push_undo`.
      @coalesce = nil.as({Int32, Int32}?)
      @coalesce_len = 0
      @undo_stack = [] of UndoState
      # What undo took back, newest last. A new edit drops it (`remember_undo`).
      @redo_stack = [] of UndoState
      # Opt-in `$ENV` autocomplete popup (nil = disabled). Enabled only on the outbound
      # request editors (Repeater request, Fuzzer template) where env tokens are expanded on
      # send; every other editor keeps it nil so its edit path is byte-for-byte unchanged.
      # `$NAME`s this editor's OWNER will NOT substitute on send (empty for every editor that
      # substitutes them all). The peek and the syntax colour both consult it, so a token the
      # wire will carry literally is not painted — or tooltipped — as a resolved variable.
      # Fed by the Repeater's evidence baseline; see `RepeaterView#operator_env_vars`.
      @env_literal_names = Set(String).new
      # The bytes that set was derived FROM and the grammar revision it was derived UNDER (see
      # `env_literal_source=`): nil source ⇒ the set is whatever an owner assigned.
      @env_literal_source = nil.as(String?)
      @env_literal_rev = Env.highlight_rev
      # The namespaces this editor's send path actually resolves — all of them unless an owner
      # narrows it (`env_complete_namespaces=`).
      @env_complete_namespaces = Env::Namespace.values
      @env_complete = nil.as(EnvComplete?)
      # Opt-in `$ENV` value peek (nil = disabled). Paired with @env_complete — the same
      # request editors get it. Shows the resolved value of a COMPLETE `$KEY` token under
      # the caret (NORMAL or INSERT) once the autocomplete dropdown isn't offering matches.
      @env_peek = nil.as(EnvPeek?)
      # Opt-in chain tooltip (nil = disabled). Paired with @conceal_spans on the request
      # editors: reveals the hidden ¦chain of the §…§ marker under the caret. @chain_peek_text
      # is fed by the owner each frame (nil = caret not in a marker → no tooltip).
      @chain_peek = nil.as(ChainPeek?)
      @chain_peek_text = nil.as(String?)
      @chain_peek_hint = nil.as(HintRow?)
      # Characters the LAST `insert` replaced (0 when it replaced nothing). Read by the owner
      # right after the call, exactly the way owners already check `edits` around `backspace`
      # — this widget has no route to the shell and must not grow one, so it reports the fact
      # and the controller decides whether to say anything about it.
      @last_replaced = 0
      # Initial load counts as one edit, just like set_text.
      @edits = 1
    end

    setter gutter : Bool

    # An empty query frees the memo's whole-line scans now, not at this pane's next render: a
    # pane that is not drawn again (the Repeater's hidden decoded/editor twin) would keep them.
    def search_hl=(q : String) : Nil
      @search_hl = q
      clear_search_cache if q.empty?
    end

    # A hidden editor may never render or search again. Release the previous
    # document's derived data at the edit, while keeping the active query.
    private def content_changed(line : Int32? = nil) : Nil
      @edits += 1
      clear_highlight
      clear_search_cache
      @line_offs = nil
      # Only edits that preserve line indices can keep neighbouring layouts.
      # Conceal ranges are document offsets and may move even on other lines.
      if line && @conceal_spans.empty?
        @wrap_cache.delete(line)
      else
        @wrap_cache.clear unless @wrap_cache.empty?
      end
    end

    private def clear_highlight : Nil
      @styled = nil
      @styled_line = nil
      @styled_line_li = -1
    end

    private def clear_search_cache : Nil
      @lc_lines = nil
      @search_memo.clear
    end

    setter bg_regions : Array({Int32, Int32, Color})
    # Enable horizontal cursor-following (the Decoder/JWT inputs); off everywhere
    # else, so those editors keep @xscroll == 0 and their hot render path unchanged.
    # Ignored while wrap is on — a wrapped line has nothing off to the side.
    setter follow_x : Bool

    def reveal=(on : Bool) : Nil
      return if @reveal == on
      @reveal = on
      @wrap_cache.clear
      @xscroll = 0
    end

    # …and ON, unasked, for an editor that opted into wrap while the Display preference has
    # wrap switched off. Every one of those panes REPLACED a `follow_x` pan when it started
    # wrapping (their constructors say so), and the ⇧←/→ h-scroll bindings went with it — so
    # without this the operator would be left with a right-clipped line and no way to reach
    # its tail, which is neither of the two models on offer.
    private def follow_x? : Bool
      @follow_x || (@wrap && !Settings.wrap_lines?)
    end

    getter edits : Int32

    # READ mode owns a separate selection anchor. Tell it when the scrollbar
    # displaced the caret without counting the movement as an edit.
    getter scrollbar_revision : UInt64 = 0_u64

    # Characters the last `insert` replaced — see the ivar's note. Owners report a MULTI-char
    # replace ("^Z to undo"); a 1-char one is ordinary typing over a selection and stays quiet.
    getter last_replaced : Int32
    getter cy : Int32
    getter cx : Int32
    getter scroll : Int32
    getter? gutter : Bool
    getter? wrap : Bool
    # The rows this editor drew on its LAST frame, in screen order (index == row offset
    # from `rect.y`). Published so an owner that over-paints on top of the editor — the
    # Repeater's READ-mode selection tint and caret — inverts exactly the layout that was
    # drawn instead of re-deriving it and drifting. Empty before the first render.
    getter last_rows : Array(VRow)

    # Turn soft wrap on for THIS editor. Long lines spill onto continuation rows instead of
    # being clipped (or side-scrolled) at the right edge; the line number stays on the first
    # visual row only. Enabled for the Repeater request/decoded editors, where the whole
    # point of the pane is that a long header or a minified body is readable at a glance;
    # every other editor leaves it off and is unaffected.
    #
    # Turning it on pins @xscroll at 0 for good: with wrap there is nothing to the side of
    # the viewport, and leaving a stale offset behind would shift every row left by it.
    def wrap=(on : Bool) : Nil
      return if @wrap == on
      @wrap = on
      @xscroll = 0
      @scroll_sub = 0
      @wrap_cache.clear
    end

    getter? word_wrap : Bool = false

    # Prose editors (a description, a note) break at spaces instead of mid-word — see
    # `Wrap.layout(words:)`. Only meaningful with `wrap=` on.
    def word_wrap=(on : Bool) : Nil
      return if @word_wrap == on
      @word_wrap = on
      @wrap_cache.clear
    end

    # Conceal ranges arrive fresh from the owner every frame and are derived from the
    # buffer, but NOT always via an edit: toggling ^K (markers live ⇄ inert) swaps them
    # wholesale without touching @edits. The wrap memo normally clears on edit, so it has to be
    # dropped here too — a stale layout would keep reserving cells for a chain that is no
    # longer hidden (or hiding one that is).
    def conceal_spans=(spans : Array({Int32, Int32})) : Nil
      @wrap_cache.clear if @wrap && spans != @conceal_spans
      @line_offs = nil if spans.empty?
      @conceal_spans = spans
    end

    # The exact LF form `set_text` would store for `text` — the single source of truth for
    # "does this incoming string already match what the buffer holds?" **as a document**.
    #
    # Compare against `#text`, never `#wire_text`: this deliberately erases line endings, and
    # a caller that needs "would set_text be a no-op, byte for byte" wants `wire_text == s`
    # instead (the Repeater's reconcile, which persists wire form and so can be exact).
    #
    # The DOCUMENT reconcile paths (FuzzerView#session_side_matches? / #apply_peer_session,
    # NotesView#soft_merge_from) compare an incoming store string against `#text` BEFORE
    # calling set_text, because set_text zeroes the caret + scroll and CLEARS THE UNDO STACK.
    # `#text` is always LF while the store can hold wire CRLF — MCP create_note + update_note,
    # `gori run notes create` piping a raw request or a CRLF file, import, or a peer session
    # all write the body verbatim. So a raw `==` is falsely unequal on EVERY poll, the guard
    # never fires, and the caret is slammed back to 0,0 (and undo wiped) on every data_version
    # tick (~1.3×/s while capturing). Lives here, next to set_text, because set_text is what
    # defines the answer: the two cannot drift.
    #
    # Only a run of CRs directly before LF is part of a terminator.
    def self.normalize_lf(text : String) : String
      normalize_lf(text) { nil }
    end

    # Consult a caller's cache only when there is actual work to do.
    def self.normalize_lf(text : String, & : -> String?) : String
      first = next_crlf(text, 0) || return text
      if cached = yield
        return cached
      end
      String.build(text.bytesize) do |io|
        start = 0
        each_crlf(text, first) do |stop, lf|
          io.write(text.to_slice[start, stop - start])
          start = lf # leave the LF for the next unchanged run
        end
        io.write(text.to_slice[start..])
      end
    end

    # Count just the bytes normalization removes, without allocating
    # an unopened note to decide whether it fits the undo history.
    def self.normalized_lf_fits?(text : String, limit : Int32) : Bool
      size = text.bytesize
      return true if size <= limit
      first = next_crlf(text, 0) || return false
      each_crlf(text, first) do |stop, lf|
        size -= lf - stop
        return true if size <= limit
      end
      false
    end

    # LF-only files need just a single-byte search. On mixed input,
    # copy through unchanged line breaks instead of visiting every LF.
    private def self.next_crlf(text : String, start : Int32) : {Int32, Int32}?
      while cr = text.byte_index('\r', start)
        return {cr, cr + 1} if text.byte_at?(cr + 1) == 10
        # An isolated CR is content. Only the run touching the next
        # LF can be part of a terminator, even on an all-CR line.
        lf = text.byte_index('\n', cr + 1) || return
        stop = lf
        while stop > cr && text.byte_at(stop - 1) == 13
          stop -= 1
        end
        return {stop, lf} if stop < lf
        start = lf + 1
      end
      nil
    end

    private def self.each_crlf(text : String, first : {Int32, Int32}, &) : Nil
      stop, lf = first
      loop do
        yield stop, lf
        pair = next_crlf(text, lf + 1) || break
        stop, lf = pair
      end
    end

    # Share the byte boundaries with split_wire. CR and LF cannot be UTF-8
    # continuation bytes, and slicing here keeps even invalid text intact.
    protected def self.each_break(text : String, &) : Nil
      start = 0
      while lf = text.byte_index('\n', start)
        stop = lf
        while stop > start && text.byte_at(stop - 1) == 13
          stop -= 1
        end
        yield stop, lf
        start = lf + 1
      end
    end

    # set_text and normalize_lf use the same line boundaries.
    #
    # The `\r` stripped off each line is NOT discarded: it is moved into `@eols[i]`, the exact
    # terminator that followed line i in `text`. `@lines` stays the CR-FREE projection every
    # render/column/search path in this file already assumes, so nothing below changes; but
    # `#wire_text` can now hand back the bytes that came in, and it is the EXACT inverse of
    # this method.
    #
    # The old code destroyed those CRs outright, on the belief that a text editor's buffer is
    # a list of lines and a line ending is a rendering detail. That is true of the HEAD of an
    # HTTP message and false of its BODY, where 0x0D is data — and this editor holds both in
    # one buffer. So a captured `line1\r\nline2` came back as `line1\nline2`, `Content-Length`
    # was resynced DOWN to match, and the Repeater's "byte-exact resend" put a request on the
    # wire that the operator never captured. Request smuggling, CRLF-in-body and every binary
    # format that uses 0x0D were untestable from the TUI for exactly this reason.
    def set_text(text : String) : Nil
      @lines, @eols = TextArea.split_wire(text)
      @cy = 0
      @cx = 0
      @scroll = 0
      @scroll_sub = 0
      @xscroll = 0
      @preedit = ""
      content_changed
      @sel_anchor = nil # the anchor indexes the OLD buffer — it names nothing in this one
      @undo_stack.clear
      @redo_stack.clear
      # Drop stale conceal offsets — they index the OLD buffer; the owner re-feeds fresh
      # ones next render. Guards any move/place between now and that render.
      @conceal_spans = [] of {Int32, Int32} unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Preedit/composing text from IME (e.g. current Hangul syllable while typing jamo).
    # Rendered after the current line's text at cursor, with composing style (underline).
    # Cleared by the input handler when composition commits (final char arrives as normal insert).
    def set_preedit(text : String) : Nil
      @preedit = text
    end

    # Split `text` into the CR-free line projection + the exact terminator that followed each
    # line. `lines[i] + eols[i]` concatenated is `text`, byte for byte, always — including the
    # pathological `"a\r\r\n"` (line `"a"`, eol `"\r\r\n"`), which the old rstrip silently
    # collapsed to one CR.
    protected def self.split_wire(text : String) : {Array(String), Array(String)}
      return {[text], [""]} unless text.byte_index('\n')
      # Count delimiters without decoding each UTF-8 character.
      size = text.to_slice.count(10_u8) + 1
      lines = Array(String).new(size)
      eols = Array(String).new(size)
      start = 0
      TextArea.each_break(text) do |stop, lf|
        lines << text.byte_slice(start, stop - start)
        eols << case lf - stop
        when 0 then "\n"
        when 1 then "\r\n"
        else        text.byte_slice(stop, lf - stop + 1)
        end
        start = lf + 1
      end
      lines << text.byte_slice(start)
      eols << ""
      {lines, eols}
    end

    # The terminator after line `i`, defaulting for any index an edit path has yet to fill in.
    # Defensive on purpose: a desync between @lines and @eols must degrade to today's LF
    # behaviour, never raise inside a render or a send.
    private def eol_at(i : Int32) : String
      @eols[i]? || DEFAULT_EOL
    end

    def to_bytes : Bytes
      @lines.join("\r\n").to_slice
    end

    # The buffer with every line's ORIGINAL terminator — the exact inverse of `set_text`, and
    # the only accessor a send path may use.
    #
    # Distinct from both of its neighbours, and all three are needed. `#text` (LF) is the
    # document form: comparisons, search offsets, marker parsing, Notes. `#to_bytes` (CRLF)
    # is the "everything is a header line" form the hex snapshot and the first-line probes
    # want. `#wire_text` is what actually came in: CRLF where the capture had CRLF, LF where
    # it had LF, and a lone CR left wherever it sat. `Env.expand_wire` still promotes the head
    # afterwards, so a line the operator typed fresh (eol `\n`) is CRLF-terminated on the wire
    # if it is a header and stays LF if it is body — which is the split this editor could not
    # express before.
    def wire_text : String
      return @lines[0] if @lines.size == 1
      size = 0
      @lines.each_with_index { |l, i| size += l.bytesize + eol_at(i).bytesize }
      String.build(size) do |io|
        @lines.each_with_index do |l, i|
          io << l
          io << eol_at(i)
        end
      end
    end

    def wire_bytes : Bytes
      wire_text.to_slice
    end

    # `wire_text == wire`, without building it: a held message asks after every keystroke.
    def wire_is?(wire : Bytes) : Bool
      return @lines[0].to_slice == wire if @lines.size == 1
      at = 0
      @lines.each_with_index do |line, i|
        {line, eol_at(i)}.each do |part|
          return false if at + part.bytesize > wire.size || part.to_slice != wire[at, part.bytesize]
          at += part.bytesize
        end
      end
      at == wire.size
    end

    # `wire_text` through the blank line that ends a message's head, terminator included, and the
    # whole of it when no line is blank. For a caller that reads the head on every keystroke and
    # must not copy the body to get it; `wire_body_size` answers for the rest.
    def wire_head : String
      stop = wire_head_lines
      String.build { |io| stop.times { |i| io << @lines[i] << eol_at(i) } }
    end

    # How many bytes `wire_text` has after `wire_head`. The block sizes each line's text (its
    # terminator is counted here), for an owner that expands the line before it is sent.
    def wire_body_size(& : String -> Int32) : Int32
      size = 0
      (wire_head_lines...@lines.size).each { |i| size += yield(@lines[i]) + eol_at(i).bytesize }
      size
    end

    # Lines through the one that ends the head. An empty line the wire ends in `\r\r\n` does not
    # (`Env.head_body_separator`), and neither does one with nothing before it.
    private def wire_head_lines : Int32
      (1...@lines.size).each { |i| return i + 1 if @lines[i].empty? && eol_at(i).bytesize <= 2 }
      @lines.size
    end

    # Plain text (LF-joined) for non-wire uses (e.g. the Notes document).
    def text : String
      return @lines[0] if @lines.size == 1
      @lines.join("\n")
    end

    def lines_snapshot : Array(String)
      @lines.dup
    end

    # The live buffer, for a reader that is done with it before the next edit: READ mode asks
    # on every frame, and a copy is a pointer per line of the document. Never change it.
    def lines_view : Array(String)
      @lines
    end

    # The buffer's lines, lazily and without a copy — for a caller that reads a PREFIX of the
    # document (a title, a label) and must not pay `text`'s whole-buffer join to get it.
    def each_line : Iterator(String)
      @lines.each
    end

    # First line with non-whitespace content — used to derive a label/preview
    # (e.g. a Notes sub-tab title) without joining the whole buffer. nil when the
    # document is entirely blank.
    def first_nonblank_line : String?
      @lines.find { |l| !l.blank? }
    end

    def insert(ch : Char) : Nil
      # The ONE call that may join the step before it — see `push_undo`. A selection makes
      # this a replace, which is a step of its own however it was typed.
      push_selection_undo(force: !@sel_anchor.nil?)
      note_replaced
      # Replace-on-type: a printable typed over a selection REPLACES it. The cut runs after
      # push_undo and before the splice, so the pair is ONE undo step — ⌃Z brings back both
      # the deleted run and the character that displaced it, which is what "replace" means.
      #
      # One caveat, and it is the owner's to close, not this file's: `RepeaterView#edit_insert`
      # asks `Fuzz::Template.insert_breaks_marker?` about the caret BEFORE calling here, so
      # for a selection the answer describes the pre-cut buffer. It only bites when the typed
      # char is `§` or `¦` — the predicate returns false for everything else — so an ordinary
      # keystroke over a selection is exact and only a literal marker delimiter typed over a
      # selection can be escaped on a stale offset.
      cut_selection
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      @lines[@cy] = line.insert(cx, ch)
      # Forward-snap: the typed char can MERGE with what follows (typing `e` in front of a
      # lone U+0301 makes one `é` cluster), which would leave the caret inside it.
      @cx = cx + 1
      snap_cx_to_cluster(1)
      continue_run(ch) # the next character may join this step — see push_undo
      content_changed(@cy)
      refresh_env_complete
    end

    # Insert a whole string at the caret as ONE undo unit (cross-tab "insert OAST payload").
    # Single-line content by name; `insert_text` is the same operation without that promise,
    # and this is a call into it so the two cannot drift on caret placement or undo shape.
    def insert_string(str : String) : Nil
      insert_text(str)
    end

    # Splice MULTI-LINE `text` in at the caret as ONE undo unit, one `@edits` bump and one
    # highlight invalidation — the bulk form of typing it, and the reason a paste no longer
    # costs a full edit cycle (undo snapshot, syntax rebuild, owner's Content-Length resync,
    # frame) per character. A 244 KB request took minutes that way; the work is now
    # proportional to the paste, not to its square.
    #
    # `text` must already use `\n` for every line break: the Runner builds it from the key
    # events a bracketed paste produced, where `PasteNewline` has ALREADY collapsed each
    # CRLF into one Enter — so what arrives here is line breaks, not the wire's CR bytes, and
    # normalizing again here would be a second opinion about the same question.
    #
    # Line ENDINGS follow `insert_newline`'s rule exactly: every break the paste introduces is
    # new and gets `DEFAULT_EOL`, while the terminator that ended the split line rides down to
    # the TAIL, which is still the same line it always terminated. (`Env.expand_wire` promotes
    # a head's LF back to CRLF on send, so a pasted header is CRLF on the wire and a pasted
    # body byte stays exactly what it was — identical to typing the same paste in.)
    def insert_text(text : String) : Nil
      return if text.empty?
      push_selection_undo
      note_replaced
      cut_selection # replace-on-paste, one undo step — see `insert`
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      if text.byte_index('\n')
        head = line[0, cx]
        tail = line[cx..]
        parts = text.split('\n')
        parts[0] = Utf8.join(head, parts[0])
        last = parts.size - 1
        parts[last], @cx = splice(parts[last], tail)
        # Move the suffix once. Array slice assignment copies the references,
        # so the same scratch array can carry the new terminators.
        @lines[@cy, 1] = parts
        parts.fill(DEFAULT_EOL)
        parts[last] = eol_at(@cy)
        @eols[@cy, 1] = parts
        @cy += last
      elsif text.valid_encoding?
        # A complete UTF-8 insertion cannot fuse with either neighbour.
        @lines[@cy] = line.empty? ? text : line.insert(cx, text)
        @cx = cx + text.size
      else
        @lines[@cy], @cx = splice(Utf8.join(line[0, cx], text), line[cx..])
      end
      snap_cx_to_cluster(1) # the paste's last char can merge with the text it landed before
      content_changed
      refresh_env_complete
    end

    # Insert `ch` TWICE as one undo unit — the `§§`/`¦¦` escaped-literal pair the marker
    # guard produces when a `§`/`¦` would otherwise nest inside (or flush against) a marker.
    # Caret ends past both, so the literal sits behind it like a normal keystroke.
    # How much the splice about to run will DESTROY, for an owner that wants to say so (see
    # `last_replaced`). Measured before the cut, and set on EVERY splice that cuts — including
    # the ones that replace nothing — so an owner reading it right after a call can never see a
    # stale count from an earlier keystroke.
    private def note_replaced : Nil
      @last_replaced = 0
      return unless range = selection_range
      y0, x0, y1, x1 = range
      # The selection is LF-joined, even if the original breaks were CRLF.
      @last_replaced = x1 - x0
      (y0...y1).each { |i| @last_replaced += @lines[i].size + 1 }
    end

    def insert_pair(ch : Char) : Nil
      push_selection_undo
      note_replaced
      cut_selection # replace-on-type, one undo step — see `insert`
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      @lines[@cy] = line.insert(cx, "#{ch}#{ch}")
      @cx = cx + 2
      snap_cx_to_cluster(1) # `§`/`¦` are their own clusters, but the char after may combine
      content_changed(@cy)
      refresh_env_complete
    end

    # Swap the ENTIRE buffer for `new_text` as ONE undoable edit — unlike set_text, which
    # hard-resets and CLEARS the undo stack. Used by the marker-strip confirm so the edits
    # made before it stay undoable. Places the caret at char offset `caret`; stale conceal
    # offsets are dropped (the owner re-feeds fresh ones next render).
    def replace_all(new_text : String, caret : Int32) : Nil
      swap_document(new_text)
      @conceal_spans = [] of {Int32, Int32} unless @conceal_spans.empty?
      content_changed
      place_at_offset(caret)
    end

    # `set_text` for text that came back from OUTSIDE — the external editor (^E). The old
    # text is one undo step away and the caret stays where it was (clamped to the new
    # length), so a note edited at line 400 comes back to line 400, not to line 1 with no
    # ^Z. Everything else `set_text` resets — selection, composition, the completion
    # popup, the typing run — is reset here too, since all of it indexed the old buffer.
    def replace_from_outside(text : String) : Nil
      at = cursor_offset
      swap_document(text)
      @preedit = ""
      content_changed
      @conceal_spans = [] of {Int32, Int32} unless @conceal_spans.empty?
      place_at_offset(at) # clamps, clears the anchor, breaks the run, closes the popup
    end

    # `set_text`/`replace_all` for a transform that was COMPUTED over `#text` — the CR-free
    # LF projection — and must not be allowed to write that projection back.
    #
    # Every in-buffer transform (the §/¦ marking helpers, ^F replace-all) has to be handed
    # `#text`, because every offset it works from — `#cursor_offset`, a cached marked span, a
    # search match — indexes THAT string; handing it wire text would shift each offset by one
    # per CRLF line and edit the wrong span. But `set_text`/`replace_all` re-derive `@eols`
    # through `split_wire`, so writing the result straight back resets every terminator in the
    # buffer to `\n` and a captured body's CRLFs are gone before anything is sent — with
    # auto-Content-Length resyncing DOWN behind the loss, so nothing on screen says the
    # request changed. That is the `set_text` comment's own failure, reintroduced one layer up.
    #
    # These transforms only ever insert or delete characters WITHIN a line (^F's query and
    # replacement cannot hold a newline — `handle_search_key` drops control chars), so the
    # line count is invariant and the terminators can simply be put back. Falls back to
    # `lf_text` unchanged when the line count did move — better a buffer that lost its CRLFs
    # than one whose terminators were reattached to the wrong lines.
    def set_text_keeping_eols(lf_text : String) : Nil
      set_text(with_wire_eols(lf_text))
    end

    # A decoded request edit can change the BODY's line count while the request HEAD still needs
    # its captured terminators. Keep the exact head eols when the transform crossed that boundary;
    # new body lines use LF because their old counterparts no longer have a reliable one-to-one
    # mapping. Same-line transforms continue through `set_text_keeping_eols` above, preserving
    # the body's mixed endings too.
    def set_text_keeping_head_eols(lf_text : String) : Nil
      set_text(keeping_head_eols(lf_text))
    end

    # ditto, as ONE undoable edit (a whole-body rewrite such as GraphQL multiply).
    def replace_all_keeping_head_eols(lf_text : String, caret : Int32) : Nil
      replace_all(keeping_head_eols(lf_text), caret)
    end

    private def keeping_head_eols(lf_text : String) : String
      wire = with_wire_eols(lf_text)
      if wire == lf_text && @eols.any? { |e| e != "\n" && !e.empty? }
        wire = with_wire_head_eols(lf_text)
      end
      wire
    end

    # ditto, for the transforms that must stay ONE undoable edit (marker strip).
    def replace_all_keeping_eols(lf_text : String, caret : Int32) : Nil
      replace_all(with_wire_eols(lf_text), caret)
    end

    # The marking helpers' write-back (^K mark word, ^A auto-mark, Clear markers): the
    # `replace_all_keeping_eols` above, so the mark is ONE undoable edit, with the caret carried
    # across the `§`/`¦chain` characters the transform added or removed. `set_text` here reset
    # the undo stack and sent the caret to line 1.
    def remark_keeping_eols(lf_text : String) : Nil
      replace_all_keeping_eols(lf_text, carry_offset(text, lf_text, cursor_offset))
    end

    # `cur` in `before`, mapped into `after` — for a transform that only inserted, or only
    # removed, characters. Greedy: a char equal to its neighbour can shift the caret by one.
    # Walks both with readers up to `cur` — never `chars`, which built two full arrays of a
    # multi-MB body on every ^K/^A.
    private def carry_offset(before : String, after : String, cur : Int32) : Int32
      grew = after.size > before.size
      b = Char::Reader.new(before)
      a = Char::Reader.new(after)
      i = j = 0
      while i < cur && b.has_next? && a.has_next?
        if b.current_char == a.current_char
          b.next_char
          a.next_char
          i += 1
          j += 1
        elsif grew
          a.next_char
          j += 1
        else
          b.next_char
          i += 1
        end
      end
      j
    end

    private def with_wire_eols(lf_text : String) : String
      return lf_text if @eols.all? { |e| e == "\n" || e.empty? }
      # A changed line count invalidates the mapping. Copy the original byte
      # ranges directly, including any CR that was part of the edited text.
      bytes = lf_text.to_slice
      breaks = @eols.size - 1
      return lf_text unless bytes.count(10_u8) == breaks
      String.build(bytes.size - breaks + @eols.sum(&.bytesize)) do |io|
        start = i = 0
        while stop = lf_text.byte_index('\n', start)
          io.write(bytes[start, stop - start])
          io << @eols[i]
          start = stop + 1
          i += 1
        end
        io.write(bytes[start..])
        io << @eols.last
      end
    end

    private def with_wire_head_eols(lf_text : String) : String
      parts = lf_text.split('\n')
      old_blank = @lines.index(&.empty?) || return lf_text
      new_blank = parts.index(&.empty?) || return lf_text
      return lf_text unless old_blank == new_blank
      return lf_text unless @eols[old_blank]? && !@eols[old_blank].empty?

      String.build do |io|
        parts.each_with_index do |part, i|
          io << part
          if i <= new_blank
            io << @eols[i]
          elsif i < parts.size - 1
            io << '\n'
          end
        end
      end
    end

    def insert_newline : Nil
      push_selection_undo
      cut_selection # ↵ over a selection replaces it with the break — see `insert`
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      @lines[@cy] = line[0, cx]
      @lines.insert(@cy + 1, line[cx..])
      # The TAIL keeps whatever terminated the line we just split; the break the user typed is
      # brand new, so it gets DEFAULT_EOL. (Splitting a CRLF-terminated header line therefore
      # yields a new LF-terminated line — which expand_wire promotes back to CRLF, since it is
      # still in the head. In a body it stays LF, matching what typing Enter has always sent.)
      @eols.insert(@cy + 1, eol_at(@cy))
      @eols[@cy] = DEFAULT_EOL
      @cy += 1
      @cx = 0
      content_changed
      refresh_env_complete
    end

    # A cut can complete a codepoint across the gap. Only that case
    # needs the byte offset of the old seam to locate the new caret.
    private def cut_line(line : String, from : Int32, to : Int32) : {String, Int32}
      edited = LineEdit.cut(line, from, to)
      return {edited, from} if edited.size == line.size - (to - from)
      seam = line.char_index_to_byte_index(from) || raise IndexError.new
      {edited, Utf8.char_index_after(edited, seam)}
    end

    def backspace : Nil
      # A selection outranks the character: ⌫ with text selected removes the SELECTION, at
      # the buffer start as much as anywhere else — so the early return below (which exists
      # for "there is no character before the caret") must not fire first.
      return if delete_selection
      return if @cx == 0 && @cy == 0 # buffer start — nothing to delete, don't dirty (mirrors delete)
      inline = @cx > 0
      if inline
        push_undo
        line = @lines[@cy]
        cx = @cx.clamp(0, line.size)
        # Delete the whole grapheme CLUSTER before the caret, not one codepoint. Backspacing
        # `café` gives `caf`, never `cafe` with the acute silently dropped; backspacing a ZWJ
        # family removes the family rather than leaving `👨‍👩‍👧‍` with a trailing joiner that the
        # terminal renders as a broken sequence. The cluster is the user-perceived character,
        # so this is what one press should undo — and it keeps @cx on a boundary for free.
        # (Composing a cluster codepoint-by-codepoint is the IME's job, via preedit; once it
        # has COMMITTED a glyph, taking it apart is not something a backspace should do.)
        st = Screen.cluster_start(line, cx - 1)
        @lines[@cy], @cx = cut_line(line, st, cx)
      elsif @cy > 0
        push_undo(@cy - 1, 2)
        prev = @lines[@cy - 1]
        @lines[@cy - 1], @cx = splice(prev, @lines[@cy])
        @lines.delete_at(@cy)
        # The terminator that separated the two lines is exactly what the backspace deleted;
        # the merged line now ends with whatever ended the line pulled up.
        @eols.delete_at(@cy - 1)
        @cy -= 1
        # The JOIN re-clusters across the seam: if the next line opened with a combining
        # mark it has just fused onto `prev`'s last glyph, so `prev.size` — the seam — is
        # now cluster INTERIOR. Snap forward, past the fused glyph, which is where the seam
        # visually is ("café|x", not "caf|éx"). Without this the caret paints over the
        # following glyph, an insert splices INTO the cluster ("cafe" + "́x" then
        # typing Z gave "cafeŹx"), and the next backspace strands the mark on the wrong
        # base ("caf́x") — the exact outcome the whole-cluster delete above exists to avoid.
        snap_cx_to_cluster(1)
      end
      content_changed(inline ? @cy : nil)
      refresh_env_complete
    end

    # Home / End: jump the cursor to the start / end of the current line. Pure navigation
    # (no buffer change), so @styled/@edits are untouched — mirrors `move`.
    #
    # `selecting` is the Shift half, and it is the same anchor rule the arrows use: ⇧Home
    # extends to the line start, plain Home collapses. Without it ⇧Home/⇧End did not merely
    # fail to extend — they DROPPED a selection the operator had already built with ⇧arrows,
    # which is the one thing a shifted key must never do.
    def home(selecting : Bool = false) : Nil
      anchor_for(selecting)
      @cx = 0
      snap_cx_out_of_conceal(-1) unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    def end_of_line(selecting : Bool = false) : Nil
      anchor_for(selecting)
      @cx = @lines[@cy].size
      snap_cx_out_of_conceal(1) unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Plant (or keep) the selection anchor for a shifted motion, or drop it for a plain one.
    # The one place that decision is made, so every motion added later inherits it.
    private def anchor_for(selecting : Bool) : Nil
      selecting ? (@sel_anchor ||= {@cy, @cx}) : (@sel_anchor = nil)
    end

    # PageUp / PageDown: move the caret `rows` VISUAL rows and carry the view with it. The
    # editors ignored both keys entirely, so a long body could only be crossed one row at a
    # time (or with ^G, which needs a line number the operator has to already know).
    #
    # Visual rows, not logical lines, for the reason `move`'s ↑/↓ branch gives: under soft
    # wrap a logical-line page skips over everything the pane is showing. `rows` is the
    # caller's viewport height minus an overlap row or two — the same figure the list views
    # page by (`Runner#page_nav_delta`), so paging feels identical everywhere.
    def page(rows : Int32, selecting : Bool = false) : Nil
      return if rows == 0
      anchor_for(selecting)
      if wrapping?
        rows.abs.times { move_visual(rows > 0 ? 1 : -1) }
      else
        @cy = (@cy + rows).clamp(0, @lines.size - 1)
        @cx = @cx.clamp(0, @lines[@cy].size)
        snap_cx_to_cluster(0)
      end
      snap_cx_out_of_conceal(0) unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Buffer start / end (⌃Home / ⌃End, and what a `page` past the edge lands on).
    def to_buffer_start(selecting : Bool = false) : Nil
      anchor_for(selecting)
      @cy = 0
      @cx = 0
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    def to_buffer_end(selecting : Bool = false) : Nil
      anchor_for(selecting)
      @cy = @lines.size - 1
      @cx = @lines[@cy].size
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # --- word motion (⌥/⌃ + ←/→, ⌥⌫) ----------------------------------------
    #
    # WORD = a run of key-ish characters (letters, digits, `_`, `-`) OR a run of punctuation,
    # with whitespace skipped on the way. Deliberately NOT Vim's WORD and not "everything up
    # to the next space": the text in these editors is a URL, a header value, a JSON body, so
    # `/api/v2/users?id=7` has to break at every `/`, `?` and `=` for the motion to be worth
    # having, while `Content-Type` must not fragment at the hyphen (it is one header name).
    #
    # `-` is inside the run and `.`/`/`/`?`/`=`/`&`/`:` are not, which is the split that makes
    # `X-Request-Id: a.b.c` walk as `X-Request-Id`, `:`, `a`, `.`, `b`… — one press per token
    # an operator would actually retype.
    def word_left(selecting : Bool = false) : Nil
      anchor_for(selecting)
      if @cx == 0
        move(0, -1, selecting: selecting) # at column 0 a word step is just "up a line"
        return
      end
      @cx = LineEdit.word_left(@lines[@cy], @cx)
      snap_cx_to_cluster(-1)
      snap_cx_out_of_conceal(-1) unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    def word_right(selecting : Bool = false) : Nil
      anchor_for(selecting)
      line = @lines[@cy]
      if @cx >= line.size
        move(0, 1, selecting: selecting) # at EOL a word step is "down a line"
        return
      end
      @cx = LineEdit.word_right(line, @cx)
      snap_cx_to_cluster(1)
      snap_cx_out_of_conceal(1) unless @conceal_spans.empty?
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # ⌥⌫ — delete back to the previous word boundary, as ONE undo step. A no-op (false, and
    # not even a dirty flag) at the buffer start, so callers can gate on the return like they
    # do for `backspace`.
    def delete_word_left : Bool
      return true if delete_selection # a selection outranks the word, as it does for ⌫
      return false if @cx == 0 && @cy == 0
      if @cx == 0
        backspace # at column 0 there is no word behind the caret, only the line break
        return true
      end
      from = @cx
      push_undo
      word_left
      line = @lines[@cy]
      @lines[@cy], @cx = cut_line(line, @cx, from.clamp(0, line.size))
      content_changed(@cy)
      refresh_env_complete
      true
    end

    # Forward delete: remove the char under the cursor, or join the next line when at EOL.
    # A buffer mutation, so it invalidates the highlight cache and bumps @edits (like backspace).
    def delete : Nil
      return if delete_selection # a selection outranks the char under the caret — see `backspace`
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      inline = cx < line.size
      if inline
        push_undo
        # Whole-cluster forward delete, mirroring backspace — see the note there.
        @lines[@cy], cx = cut_line(line, cx, Screen.cluster_end(line, cx + 1))
      elsif @cy < @lines.size - 1
        push_undo(@cy, 2)
        @lines[@cy], cx = splice(line, @lines[@cy + 1])
        @lines.delete_at(@cy + 1)
        @eols.delete_at(@cy) # the separator is what forward-delete removed (mirrors backspace)
      else
        return # end of buffer — nothing to delete, don't dirty
      end
      @cx = cx
      # The line-join branch re-clusters across the seam exactly as backspace's does (see
      # the note there), so the caret has to be re-snapped. Forward rather than back:
      # snapping back would leave the caret before a glyph the join FUSED, so the next
      # Delete would take the pre-existing base char with it ("cafe" → "cafx"). A no-op on
      # the common in-line branch, where `cx` was already a boundary.
      snap_cx_to_cluster(1)
      content_changed(inline ? @cy : nil)
      refresh_env_complete
    end

    # `selecting` (shift held) pins the far end of a selection at wherever the caret is
    # standing and then moves the caret; without it the arrow COLLAPSES any selection, which
    # is what every editor does and what makes ⇧→→ a reliable way to lose a selection.
    #
    # The motion itself is this method's own, deliberately NOT `ReadCursor#move`: that one
    # steps LOGICAL lines and snaps ⇧↑/⇧↓ to end-of-line (whole-line selection, right for a
    # read-only pane), while an INS caret steps one VISUAL row under soft wrap and keeps its
    # display column. Selecting has to move the caret exactly where an unmodified arrow would
    # — over wrapped rows, grapheme clusters and concealed `¦chain` runs alike — or the
    # selection covers text the user never crossed. So the ANCHOR is shared with the read
    # model's shape and the MOTION is not.
    def move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      if selecting
        @sel_anchor ||= {@cy, @cx}
      else
        @sel_anchor = nil
      end
      if dr != 0
        if wrapping?
          # ↑/↓ step one VISUAL row, not one logical line. On an unwrapped line the two are
          # the same thing; on a wrapped one, stepping by logical line would jump the caret
          # over everything the pane is showing between here and the next line number,
          # which is exactly the confusion soft wrap exists to remove.
          move_visual(dr)
        else
          @cy = (@cy + dr).clamp(0, @lines.size - 1)
          @cx = @cx.clamp(0, @lines[@cy].size)
          snap_cx_to_cluster(0) # the column carried across rows can land mid-cluster
        end
      end
      if dc != 0
        @cx += dc
        if @cx < 0
          if @cy > 0
            @cy -= 1
            @cx = @lines[@cy].size
          else
            @cx = 0
          end
        elsif @cx > @lines[@cy].size
          if @cy < @lines.size - 1
            @cy += 1
            @cx = 0
          else
            @cx = @lines[@cy].size
          end
        end
        # `@cx += dc` steps CODEPOINTS; the caret column and the draw step CLUSTERS. Snap
        # in the direction of travel so → clears a whole cluster and ← lands on its start,
        # rather than resting between the `e` and the combining acute of `é` (where the
        # caret would be column-ambiguous and a delete would strand the mark).
        snap_cx_to_cluster(dc)
      end
      snap_cx_out_of_conceal(dc) unless @conceal_spans.empty? # never rest on a hidden ¦chain char
      refresh_env_complete
    end

    # --- INSERT-mode selection (opt-in: nothing here fires until `move(…, selecting: true)`) ---

    # Whether a NON-EMPTY selection is held. Emptiness matters and is not pedantry: ⇧→ then
    # ⇧← puts the caret back on the anchor, and if that still counted as a selection the next
    # ⌫ would delete zero characters instead of one — a dead key the operator cannot explain.
    def selection? : Bool
      !selection_range.nil?
    end

    def clear_selection : Nil
      @sel_anchor = nil
    end

    # The selected text, or nil when nothing is selected.
    #
    # The multi-line slice is `ReadCursor`'s rather than a second copy of it: that method
    # already assigns the boundary columns to the lines they belong to in DOCUMENT order and
    # clamps each to its own line's length — the fix for an upward selection copying the
    # wrong text and raising `IndexError` on a short top line. Duplicating it here is exactly
    # how that bug would come back on the INS side only.
    def selection_text : String?
      return nil unless range = selection_range
      rc = ReadCursor.new
      rc.select_range(*range)
      rc.selection_text(@lines)
    end

    # Remove the selection as one undoable edit, leaving the caret where it started.
    # Returns false (and touches nothing, not even @edits) when there is no selection, so a
    # caller can use it as the first line of ⌫/Del without a second predicate call.
    def delete_selection : Bool
      return false unless selection_range
      push_selection_undo
      cut_selection
      refresh_env_complete
      true
    end

    # The selection as a DOCUMENT-ORDERED {y0, x0, y1, x1}, or nil when there is none (or it
    # is empty). Both ends are clamped to the buffer as it stands now: the anchor was planted
    # against an earlier revision and an external `replace_line` / `resync Content-Length`
    # can have shortened its line since.
    # The INSERT-mode selection as an ORDERED span, for an owner handing it to the read-mode
    # cursor when leaving INS (`TextReadState#adopt_editor_selection`). Public because the
    # handover crosses files; nil when nothing is selected, exactly like `selection?`.
    def selection_span : {Int32, Int32, Int32, Int32}?
      selection_range
    end

    private def selection_range : {Int32, Int32, Int32, Int32}?
      anc = @sel_anchor
      return nil unless anc
      ay = anc[0].clamp(0, @lines.size - 1)
      ax = anc[1].clamp(0, @lines[ay].size)
      cy = @cy.clamp(0, @lines.size - 1)
      cx = @cx.clamp(0, @lines[cy].size)
      return nil if ay == cy && ax == cx # collapsed — see `selection?`
      (ay < cy || (ay == cy && ax < cx)) ? {ay, ax, cy, cx} : {cy, cx, ay, ax}
    end

    # Splice the selection out of the buffer WITHOUT pushing undo — the caller owns the undo
    # unit, which is what lets replace-on-type be one ⌃Z instead of two. No-op (false) when
    # nothing is selected, so every insert path can call it unconditionally.
    #
    # The line ENDINGS follow `backspace`'s join rule exactly: joining lines y0…y1 into one
    # drops the terminators that separated them and keeps `@eols[y1]`, the ending of the last
    # line consumed. A cut that kept `@eols[y0]` instead would put the FIRST line's CRLF on a
    # body line that was LF-terminated (or the reverse), changing bytes on the wire that the
    # operator never touched.
    private def cut_selection : Bool
      r = selection_range
      @sel_anchor = nil
      return false unless r
      y0, x0, y1, x1 = r
      if y0 == y1
        @lines[y0], @cx = cut_line(@lines[y0], x0, x1)
      else
        joined, @cx = splice(@lines[y0][0, x0], @lines[y1][x1..])
        count = y1 - y0 + 1
        old_size = @lines.size
        @lines[y0, count] = joined
        @eols[y0, count] = eol_at(y1)
        trim_line_storage(old_size)
      end
      @cy = y0
      # The splice re-clusters across the seam the same way a backspace-join does: if the
      # kept tail opens with a combining mark it has just fused onto the head's last glyph,
      # so the seam is now cluster interior. Snap forward, past the fused glyph — see the
      # long note in `backspace`.
      snap_cx_to_cluster(1)
      content_changed
      true
    end

    # Cursor is on the first line — the Runner pops focus to the tab bar when ↑
    # is pressed here (natural upward flow, matching the body lists).
    #
    # Under wrap it is the first VISUAL row that pops focus, not the first logical line:
    # the caret on row 3 of a wrapped line 1 still has three rows above it inside this
    # pane, and stealing that ↑ would make those rows unreachable from the keyboard.
    def at_top? : Bool
      return @cy == 0 unless wrapping?
      @cy == 0 && layout_of(0, @last_cw).row_of(@cx) == 0
    end

    # Cursor is on the last line — used to cross out of the editor on ↓ (e.g. the
    # Decoder INPUT editor descends to the CHAIN field) without swallowing normal
    # downward cursor movement. Last VISUAL row under wrap — see `at_top?`.
    def at_bottom? : Bool
      last = @lines.size - 1
      return @cy == last unless wrapping?
      lay = layout_of(last, @last_cw)
      @cy == last && lay.row_of(@cx) == lay.rows - 1
    end

    # Cursor at the very start (first line, first column) — used to pop focus out of
    # the editor on ← without swallowing normal cursor movement.
    def at_start? : Bool
      @cy == 0 && @cx == 0
    end

    @word_press = nil.as({Int32, Int32, Int32, Int32, Int32?}?)

    # Place the cursor at the click (mx,my), inverting render's layout: the visible
    # row maps to @scroll + offset; the display-x (after the optional gutter) maps to
    # a character index (at a cluster start) via Screen.column_for. `rect` is the SAME
    # rect render gets.
    # Coords are 0-based; a click below the text lands on the last line, left of the
    # text on column 0. render's ensure_visible reconciles @scroll next frame.
    # `selecting` is the DRAG half (and what a future shift-click would pass): the anchor is
    # kept (or planted where the caret stands) and the caret moves to the pointer, so the
    # selection grows to wherever the pointer went — the same anchor rule ⇧arrows use, driven
    # from the mouse instead of the keyboard.
    def click_to_cursor(rect : Rect, mx : Int32, my : Int32, selecting : Bool = false, *, gauge : Bool = !selecting) : Nil
      @word_press = nil
      return if rect.empty? || @lines.empty?
      # The scroll gauge rides `rect.right` — render draws it there — so a click on that one
      # column is a scroll request, not a caret placement. Answering it HERE covers every
      # editor in the app at once, because every caller hands `click_to_cursor` the same rect
      # it handed `render`. Routed through `scroll_view` rather than assigning `@scroll`, so
      # the caret is dragged along (else render's `ensure_visible` snaps the view straight
      # back) and wrap's `@scroll_sub` stays consistent. Under wrap the gauge is a proportion
      # indicator rather than a coordinate — see the note on the draw — so this lands close
      # rather than exactly, which is what the thumb was already saying.
      # Not on a DRAG: a selection that has run past the right edge must keep extending.
      if gauge && mx == rect.right && (top = Frame.scroll_gauge_top(rect, @lines.size, mx, my))
        seek_scrollbar(top)
        return
      end
      row = my - rect.y
      # A drag ABOVE the pane still means something — the pointer left the top edge while the
      # button was held — so it pins to the first visible row instead of being dropped. A
      # plain click there is not this editor's (the chrome above it owns that cell).
      if row < 0
        return unless selecting
        row = 0
      end
      gw = @gutter ? {Gutter.width(@lines.size), rect.w}.min : 0
      cw = {rect.w - gw, 0}.max
      # Rebuild the SAME row list render lays down (same rect, same anchor, same wrap
      # function) rather than reading @last_rows: the mapping then holds for a click that
      # arrives before the first frame, and there is exactly one definition of where a row
      # begins. Without wrap this is one row per line and `@scroll + row` falls straight out.
      rows = visible_rows(cw, rect.h)
      return if rows.empty?
      # Planted BEFORE the caret moves, so the anchor is where the press left it.
      anchor_for(selecting)
      vr = rows[row]? || rows[rows.size - 1]
      @cy = vr.li
      # + @xscroll: the click lands at display column (mx - content_x) WITHIN the
      # visible window, which is @xscroll columns into the full line (always 0 under wrap).
      target = mx - (rect.x + gw) + @xscroll
      # `Wrap.row_index` is the exact inverse of `Wrap.row_col`, which is what the caret,
      # the selection tint and the search overdraw all measure with — so a click lands on
      # the cell the caret would paint, on a continuation row as much as on a first row. It
      # steps by CLUSTER and hops whole concealed runs, so the result is always a cluster
      # start and never an unseen `¦chain` char; it clamps to the row's own end, so a click
      # past the text of a wrapped row stops at the break instead of running into the next
      # row's characters.
      hit = pointer_hit_on_row(vr, target, cw)
      @cx = hit.caret
      @word_press = {mx, my, @cy, @edits, rows[row]?.try { hit.character }} unless selecting
      snap_cx_out_of_conceal(0) # a click on the closing-§ column resolves to it; nudge to a legal rest
      break_run                 # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    private def pointer_hit_on_row(row : Wrap::Row, column : Int32, width : Int32) : Screen::PointerHit
      line = @lines[row.li]
      conceal = @reveal || @conceal_spans.empty? ? nil : line_conceal(line_start_offset(row.li), line.size)
      Wrap.row_pointer(line, conceal, row.a, row.b, column, reveal: @reveal, left: @xscroll, width: width)
    end

    # Select the WORD under (mx, my) — the double-click gesture. Places the caret at the
    # pointer first (so the pane scrolls and focuses exactly as a click does), then spreads
    # to the word boundaries `word_left`/`word_right` would stop at, which is what keeps
    # double-click and ⌥←/→ agreeing about where a word ends.
    #
    # A double-click on whitespace or past the end of a line selects nothing rather than
    # grabbing the run of spaces: the gesture means "give me this token", and there is none.
    def select_word_at(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless character = word_character_at(rect, mx, my)
      select_word_at_cursor(character)
    end

    def word_character_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      press = @word_press
      click_to_cursor(rect, mx, my) unless press && press[0] == mx && press[1] == my
      take_word_character
    end

    # A press can scroll the editor or resize a split pane before the second press.
    # Keep the character found in the original geometry and consume it once.
    def take_word_character : Int32?
      press = @word_press
      @word_press = nil
      press[4] if press && press[2] == @cy && press[3] == @edits
    end

    def select_word_at_cursor(character : Int32 = @cx) : Bool
      return false if @lines.empty?
      @cy = @cy.clamp(0, @lines.size - 1)
      line = @lines[@cy]
      return false unless span = LineEdit.word_span(line, character)
      a, b = span
      @sel_anchor = {@cy, a}
      @cx = b
      snap_cx_to_cluster(1)
      env_complete_close
      true
    end

    # Viewport scroll by `step` lines (the mouse wheel), INDEPENDENT of the cursor:
    # shift the visible window, then pull the cursor into it so render's ensure_visible
    # won't snap the view back to the old cursor line. Unlike move(), the window jumps
    # immediately (no "wheel until the cursor reaches the edge" lag). No-op before the
    # first render (height unknown) or when the buffer already fits.
    def scroll_view(step : Int32) : Nil
      return if @last_h <= 0
      before = {@cy, @cx}
      if wrapping?
        scroll_view_wrapped(step)
      elsif @lines.size > @last_h
        max = @lines.size - @last_h
        @scroll = (@scroll + step).clamp(0, max)
        @cy = @cy.clamp(@scroll, {@scroll + @last_h - 1, @lines.size - 1}.min)
        @cx = @cx.clamp(0, @lines[@cy].size)
        snap_cx_to_cluster(0) # the row changed under the caret; its column may re-cluster
        break_run             # a caret move ends the typing run — see push_undo
        env_complete_close
      end
      # The caret is DRAGGED (not steered) when the window would otherwise leave it behind.
      # A drag is not a selecting move, so it must not silently grow a selection: the wheel
      # would then extend it to wherever the operator scrolled, and the next keystroke — a
      # replace-on-type — would eat everything in between. Dropped only when the drag really
      # happened; scrolling with the caret still on screen leaves the selection alone.
      @sel_anchor = nil if @sel_anchor && {@cy, @cx} != before
    end

    # The gauge measures logical lines. Jump directly to the anchor, then
    # let the usual viewport clamp and caret reconciliation handle wrapping.
    private def seek_scrollbar(top : Int32) : Nil
      @scroll, @scroll_sub = wrapping? ? Wrap.scroll_anchor(top, @lines.size, @last_h, layout_fn(@last_cw)) : {top, 0}
      before = {@cy, @cx}
      scroll_view(0)
      @scrollbar_revision &+= 1 if before != {@cy, @cx}
    end

    # Wheel under soft wrap: `step` is VISUAL rows, so one notch moves one drawn row even
    # when that row is the middle of a wrapped line. The anchor walks; nothing counts the
    # buffer's total rows (see @scroll_sub), and the bottom stop is found by walking BACK
    # one viewport from the last row — O(viewport), not O(document).
    private def scroll_view_wrapped(step : Int32) : Nil
      cw = @last_cw
      return if cw <= 0
      advance_anchor(step, cw)
      mli, msub = Wrap.max_anchor(@lines.size, @last_h, layout_fn(cw))
      if @scroll > mli || (@scroll == mli && @scroll_sub > msub)
        @scroll = mli
        @scroll_sub = msub
      end
      # Pull the caret into the window so render's ensure_visible doesn't snap the view
      # straight back to where it was (mirrors the unwrapped branch). The comparison has to
      # be in VISUAL rows: a caret on line 0 is "inside" a window that starts at row 3 of
      # line 0 only by logical-line arithmetic, and that arithmetic is exactly what made
      # the wheel fight ensure_visible to a standstill.
      rows = visible_rows(cw, @last_h)
      return if rows.empty?
      first = rows[0]
      last = rows[rows.size - 1]
      if @cy < first.li || (@cy == first.li && @cx < first.a)
        @cy = first.li
        @cx = first.a
      elsif @cy > last.li || (@cy == last.li && layout_of(last.li, cw).row_of(@cx) > last.sub)
        @cy = last.li
        @cx = last.a
      end
      @cx = @cx.clamp(0, @lines[@cy].size)
      snap_cx_to_cluster(0) # the row changed under the caret; its column may re-cluster
      break_run             # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Jump the cursor to 1-based line `n`, char index `cx` (a ^F match; ^G passes 0;
    # out-of-range clamps). render's ensure_visible scrolls its visual row into view next frame.
    def goto_line(n : Int32, cx : Int32 = 0) : Nil
      @cy = (n - 1).clamp(0, @lines.size - 1)
      # Too long to pan to: the line start. Otherwise the next frame's pan seats the match
      # mid-pane (`ensure_visible_x`).
      cx = Wrap.find_jump_cx(@lines[@cy], cx) if follow_x? && !wrap_on?
      @find_x = cx > 0
      @cx = cx.clamp(0, @lines[@cy].size)
      snap_cx_to_cluster(0) if cx > 0
      snap_cx_out_of_conceal(0) # a match inside a hidden ¦chain: INS must not type into it
      @sel_anchor = nil
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Step the caret off a hidden `¦chain` byte toward `dir`, as every INSERT motion does. READ
    # stepping walks raw codepoints, so an entry into INSERT from READ calls this first: an
    # edit there would land in text the operator cannot see.
    def snap_out_of_conceal(dir : Int32) : Nil
      snap_cx_out_of_conceal(dir)
    end

    # Place the caret without pushing undo (read-mode navigation / click-to-cursor).
    def place_cursor(cy : Int32, cx : Int32) : Nil
      @cy = cy.clamp(0, @lines.size - 1)
      @cx = cx.clamp(0, @lines[@cy].size)
      snap_cx_to_cluster(0) # caller-supplied index — unconstrained, may land mid-cluster
      # This is how the READ-mode cursor writes itself back (TextReadState#apply), so it is
      # also where an INS selection left behind by `esc` is retired: navigating in NOR must
      # not leave a stale INS selection waiting to reappear the next time `i` is pressed.
      @sel_anchor = nil
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # Select {y0, x0}…{y1, x1} as an INSERT-mode selection, caret at the far end. The way a
    # READ-mode edit hands its span to the editor's own ⌫ (`ReadEdit.delete_selection`), so the
    # cut runs through the same path a typed ⌫ over a ⇧arrow selection takes. Pure navigation:
    # no undo, no `edits` bump.
    def select_span(y0 : Int32, x0 : Int32, y1 : Int32, x1 : Int32) : Nil
      place_cursor(y1, x1)
      ay = y0.clamp(0, @lines.size - 1)
      @sel_anchor = {ay, x0.clamp(0, @lines[ay].size)}
    end

    def line_count : Int32
      @lines.size
    end

    # THE motion keymap every text editor shares — ⇧arrows to select, PageUp/PageDown,
    # ⇧Home/⇧End, ⌃/⌥+←→ by word, ⌃/⌥+Home/End to the buffer ends, ⌥⌫ to delete a word.
    # Returns true when it consumed the key.
    #
    # Here, and not copied into each controller, because "what do the arrow keys do in a text
    # box" is one answer and gori had eight: the Repeater grew ⇧arrows while the Fuzzer did
    # not, Notes had them in READ mode and not in INSERT, the Intercept editor had none at
    # all, and nothing anywhere paged or stepped by word. An owner with pane-crossing rules
    # (the Repeater's ↑-at-top pop, a marker-delimiter confirm) still handles those keys
    # itself and calls this for the rest; an owner without them can route everything here.
    #
    # `word_delete` is the one MUTATION in the set. It is included because ⌥⌫ is a motion in
    # the user's head — the mirror of ⌥← — and splitting it out would put half the chord pair
    # in a different file. Owners that must mark themselves dirty check `edits` around the
    # call, exactly as they already do for `backspace`.
    def handle_motion_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      shift = ev.shift?
      mod = ev.ctrl? || ev.alt? # ⌥ is the macOS spelling, ⌃ everywhere else — accept both
      case
      when mod && key.left?     then word_left(shift)
      when mod && key.right?    then word_right(shift)
      when mod && key.home?     then to_buffer_start(shift)
      when mod && key.end?      then to_buffer_end(shift)
      when word_delete_key?(ev) then delete_word_left
      when key.left?            then move(0, -1, selecting: shift)
      when key.right?           then move(0, 1, selecting: shift)
      when key.up?              then move(-1, 0, selecting: shift)
      when key.down?            then move(1, 0, selecting: shift)
      when key.home?            then home(shift)
      when key.end?             then end_of_line(shift)
      when key.page_up?         then page(-page_rows, selecting: shift)
      when key.page_down?       then page(page_rows, selecting: shift)
      else                           return false
      end
      true
    end

    # A modified ⌫ — `LineEdit.word_delete_key?`, which says why the `char` half matters.
    def word_delete_key?(ev : Termisu::Event::Key) : Bool
      LineEdit.word_delete_key?(ev)
    end

    # The whole keymap of an editor that IS its card's surface (the Rewriter stub, the Discover
    # headers, …): ↵ a newline (an owner that gives ↵ another meaning answers it first), ^Z
    # undo, then `handle_motion_key`, ⌫/Del and a printable. ↑/↓ have no pane to cross into,
    # so they are the motion keymap's too. `TextField#handle_edit_key`'s multi-line
    # counterpart; true when consumed.
    # True when a card may draw its placeholder instead of the editor: empty single-line buffer
    # with no active IME preedit (showing a placeholder during IME composition hides Hangul/CJK).
    def empty_for_placeholder? : Bool
      line_count == 1 && text.empty? && @preedit.empty?
    end

    def handle_edit_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      step = LineEdit.history_action(ev)
      case
      when key.enter?    then insert_newline
      when step == :undo then undo # the chords every body editor binds
      when step == :redo then redo
        # Before plain ⌫, which would swallow the modified form as a one-character delete.
      when word_delete_key?(ev)  then handle_motion_key(ev)
      when key.backspace?        then backspace
      when key.delete?           then delete
      when handle_motion_key(ev) then nil
      else
        ch = insertable_char(ev)
        return false unless ch
        insert(ch)
      end
      true
    end

    private def insertable_char(ev : Termisu::Event::Key) : Char?
      return nil if ev.ctrl? || ev.alt?
      ch = ev.char || ev.key.to_char
      return nil unless ch
      ch if ch == '\t' || (ch.ord >= 0x20 && ch.ord != 0x7F)
    end

    # One screenful for `page`, taken from the LAST RENDERED viewport height so the step
    # always matches the pane on screen (a split pane pages by its half). Two rows of overlap,
    # the same courtesy `Runner#page_nav_delta` gives the list views, so the operator keeps a
    # line of context across the jump. Floors at 1 so a page still moves before the first frame.
    def page_rows : Int32
      {@last_h - 2, 1}.max
    end

    # Replace one line in-place (cursor clamped when on that row). Used by Repeater to
    # resync a lone Content-Length header without resetting the whole buffer.
    #
    # `fold: true` takes no undo snapshot: the rewrite joins the step of the edit that caused
    # it. Only for a line DERIVED from the rest of the buffer (the auto Content-Length), which
    # the owner re-derives after an undo too. As a step of its own it left a snapshot taken
    # between a keystroke and its reflection, so ⌃Z landed on a Content-Length that matched
    # neither body (#1417), and the forced push ended every typing run. A line the operator
    # could want back on its own must not fold: nothing else would ever restore it.
    def replace_line(idx : Int32, content : String, fold : Bool = false) : Nil
      return if idx < 0 || idx >= @lines.size
      return if @lines[idx] == content
      if fold
        @undo_stack.last?.try &.fold(idx, @lines)
        UndoHistory.trim(@undo_stack)
      else
        push_undo(idx)
      end
      @lines[idx] = content
      if @cy == idx
        @cx = @cx.clamp(0, content.size)
        snap_cx_to_cluster(0) # the replacement line re-clusters under the old index
        break_run             # the run's {cy, cx} named a line that is now different
      end
      content_changed(idx)
    end

    # Flat char offset of the cursor into `text` (LF-joined) — for marking helpers
    # that operate on the whole buffer text (e.g. the Fuzzer's §-position toggle).
    def cursor_offset : Int32
      prefix_size(@cy) + @cx.clamp(0, @lines[@cy].size)
    end

    # The flat offsets of a `selection_span`, for a transform that works on `#text`.
    def span_offsets(span : {Int32, Int32, Int32, Int32}) : {Int32, Int32}
      y0, x0, y1, x1 = span
      {prefix_size(y0) + x0, prefix_size(y1) + x1}
    end

    # The buffer's wire text cut at a `selection_span`: before, selected, after. With `request`
    # a bare LF selected in the head reads as the CRLF it is sent as (`Env.expand_wire`).
    def wire_cut(span : {Int32, Int32, Int32, Int32}, request : Bool = false) : {String, String, String}
      y0, x0, y1, x1 = span
      blank = request ? (@lines.index(&.empty?) || @lines.size) : -1
      before = String.build do |io|
        y0.times { |i| io << @lines[i] << eol_at(i) }
        io << @lines[y0][0, x0]
      end
      selected = String.build do |io|
        (y0..y1).each do |i|
          from = i == y0 ? x0 : 0
          io << (i == y1 ? @lines[i][from...x1] : @lines[i][from..])
          next if i == y1
          io << (i <= blank && eol_at(i) == "\n" ? "\r\n" : eol_at(i))
        end
      end
      after = String.build do |io|
        io << @lines[y1][x1..] << eol_at(y1)
        (y1 + 1...@lines.size).each { |i| io << @lines[i] << eol_at(i) }
      end
      {before, selected, after}
    end

    # Reuse an existing offset table, without building one for a single lookup.
    private def prefix_size(line : Int32) : Int32
      if offsets = @line_offs
        return offsets[line]
      end
      off = 0
      line.times { |i| off += @lines[i].size + 1 }
      off
    end

    # Inverse of cursor_offset: place the caret at a flat char offset into the LF-joined
    # buffer. Used to restore the caret to a §…§ marker after a set_text that rebuilt the
    # buffer (e.g. committing the ^Q chain edit) so the marker tooltip keeps showing.
    def place_at_offset(offset : Int32) : Nil
      off = {offset, 0}.max
      cy = 0
      while cy < @lines.size - 1 && off > @lines[cy].size
        off -= @lines[cy].size + 1
        cy += 1
      end
      @cy = cy
      @cx = off.clamp(0, @lines[cy].size)
      snap_cx_to_cluster(0) # a flat buffer offset carries no cluster guarantee
      @sel_anchor = nil
      break_run # a caret move ends the typing run — see push_undo
      env_complete_close
    end

    # ^F search: 0-based indices of lines containing `query` (case-insensitive). The
    # downcased lines are cached until an edit or search close, so each keystroke (and
    # the re-scans on drain/poll while the prompt is open) reuses them instead of allocating a
    # fresh `.downcase` per line every time — the buffer doesn't change while you type a query.
    def search_lines(query : String) : Array(Int32)
      Wrap.search_lines(@lines.size, query) { |i| lowercased_lines[i] }
    end

    # ^F hits per occurrence as `{line, char index}` (see `Wrap.search_hits`).
    def search_hits(query : String) : Array({Int32, Int32})
      Wrap.search_hits(@lines.size, query) { |i| lowercased_lines[i] }
    end

    private def lowercased_lines : Array(Wrap::SearchLine)
      @lc_lines ||= @lines.map { |line| Wrap::SearchLine.new(line) }
    end

    # ^F find&replace: how many times `query` occurs — same matching as search_lines
    # but counted per OCCURRENCE, not per line (a line with three hits counts three).
    # The confirm prompt quotes this before the edit commits.
    # -1 when the buffer cannot be searched at all — see `searchable?`. The caller reports
    # that; it must not be folded into 0, which reads as "no matches" and would make
    # find-and-replace a silent no-op on exactly the buffers where it looks like it worked.
    #
    # QUERY_TOO_LONG when the query itself cannot be compiled — see `search_regex`. Also not
    # "no matches": the text may well be in the buffer.
    def match_count(query : String) : Int32
      return 0 if query.empty?
      return -1 unless searchable?
      rx = search_regex(query) || return QUERY_TOO_LONG
      # A dense match can otherwise keep one MatchData per character alive.
      count = 0
      text.scan(rx) { count += 1 }
      count
    end

    QUERY_TOO_LONG = -2

    # Whether a PCRE may be run over this buffer. Crystal's Regex RAISES
    # `ArgumentError: UTF-8 error: illegal byte` on a subject that is not valid UTF-8, and
    # this buffer is routinely loaded from RAW CAPTURED BYTES — a Repeater tab seeded from a
    # POST with a multipart/protobuf/gzip body, a held request in the intercept editor. That
    # raise had no `rescue` between here and `Runner#run`, so ^F + replace on such a buffer
    # took the whole TUI down mid-triage, losing every unsaved buffer and force-forwarding the
    # intercept queue on the way out.
    #
    # NOT solved by scrubbing at load: these bytes are the request the operator is about to
    # send, and replacing an invalid sequence with U+FFFD would change what goes on the wire
    # (P7). NOT solved by scrubbing here either, because `replace_matches` writes its result
    # BACK into the buffer. So the operation is refused and named. The codebase already takes
    # this shape elsewhere — `fuzz/template.cr` rescues the identical raise "rather than crash
    # the TUI auto-mark", and `fuzz/matcher.cr` scrubs before its regexes because there the
    # result is only read.
    def searchable? : Bool
      # The LF between lines cannot complete a split UTF-8 character.
      @lines.all? do |line|
        # Skip full ASCII blocks only when a line is long enough and
        # starts with ASCII. Keep early rejection of malformed sequences.
        if line.bytesize >= 64 && line.byte_at(0) < 0x80
          Utf8.valid?(line.to_slice)
        else
          line.valid_encoding?
        end
      end
    end

    # Swap every occurrence of `query` for `replacement` as ONE undoable edit (so a
    # surprise result is one ^Z away), returning how many landed. `replacement` is
    # inserted literally — the block form of gsub skips \1 backreference expansion,
    # which the user did not ask for by typing a `\1`. The caret keeps its old offset
    # (clamped): a bulk edit has no single site to land on.
    def replace_matches(query : String, replacement : String) : Int32
      return 0 if query.empty?
      return 0 unless searchable?          # see `searchable?`; the confirm never opens for these
      rx = search_regex(query) || return 0 # see `match_count`; the confirm never opens for these
      n = 0
      swapped = text.gsub(rx) { n += 1; replacement }
      return 0 if n == 0
      # `swapped` is the LF projection: writing it back would flatten every CRLF the capture
      # carried in its BODY, and this editor is the one the Repeater and the Intercept hold
      # a real request in. `cursor_offset` indexes that same projection, so the gsub has to
      # run over `text` — the terminators go back on afterwards. See `set_text_keeping_eols`.
      replace_all_keeping_eols(swapped, cursor_offset)
      n
    end

    # Literal `query`, matched case-insensitively to mirror what ^F highlights. Regex
    # rather than a downcase scan because downcasing can change a string's LENGTH for
    # some Unicode (e.g. 'İ'), which would skew the offsets a manual scan splices on.
    #
    # nil when PCRE2 refuses to compile it, which a literal does only past its pattern-size
    # limit ("regular expression is too large", from about 35k characters of pasted find
    # text). That raise used to escape the input loop.
    private def search_regex(query : String) : Regex?
      Regex.new(Regex.escape(query), Regex::Options::IGNORE_CASE)
    rescue ArgumentError
      nil
    end

    # `highlight` overlays request/response syntax colours on the buffer while
    # keeping it fully editable: pass `:request` or `:response` for the held
    # HTTP message editors (Repeater, Intercept), nil for plain prose (Notes,
    # Issue notes). The styled lines are 1:1 with `@lines`, so the cursor —
    # drawn last, on top — still lands on the right column.
    # `gauge` rides a right-border scroll gauge on the frame the CALLER drew (pass it
    # only when this editor fills a card's `rect.inset(1, 1)`, so `rect.right` lands on
    # the hairline); `gauge_focused` brightens the thumb when this pane holds focus.
    def render(screen : Screen, rect : Rect, cursor : Bool, highlight : Symbol? = nil, peek : Bool = false,
               gauge : Bool = false, gauge_focused : Bool = false) : Nil
      # Nothing drawn means no drawn rows: kept, the last frame's rows let READ chrome paint a
      # caret from a taller layout onto the borders after the pane shrank to nothing (#1433).
      if rect.empty?
        @last_rows = [] of VRow
        return
      end
      @last_h = rect.h                                           # remembered for scroll_view (wheel) clamping
      gw = @gutter ? {Gutter.width(@lines.size), rect.w}.min : 0 # never exceed the pane
      cx0 = rect.x + gw                                          # content start x (after the optional gutter)
      cw = {rect.w - gw, 0}.max                                  # content width
      # The gutter is sized from the LOGICAL line count and must stay that way: wrapping
      # multiplies the drawn rows, and letting the numbers widen to match would shift the
      # text column every time a line spilled — the gutter names logical lines, and there
      # are exactly as many of those as there ever were.
      @last_cw = cw # the wrap mappings that run outside render (move / click / at_top?) need it
      # Each branch zeroes the OTHER's state. They were mutually exclusive by construction
      # while `wrap=` was the only way in; the Display preference can now flip the answer
      # under a live editor, and a leftover offset would shift every wrapped row left by it
      # (or leave the caret anchored to a continuation row that no longer exists).
      if wrapping?
        # Layout, caret and all continuation rows share this preview for
        # one frame. Composition and cursor moves do not bump @edits.
        @frame_preview = with_preedit(@lines[@cy]) unless @preedit.empty?
        @xscroll = 0
        @find_x = false # nothing to pan under wrap
        ensure_visible_wrapped(cw, rect.h)
      else
        @scroll_sub = 0
        ensure_visible(rect.h)
        ensure_visible_x(cw) # slide @xscroll so the caret stays on screen (no-op unless follow_x?)
      end
      styled = highlight ? highlighted(highlight) : nil
      @search_memo.clear if @search_hl.empty?
      rows = visible_rows(cw, rect.h)
      @last_rows = rows
      # The visual row the caret lives on, decided ONCE by Wrap::Layout#row_of — the same
      # function the click inverse and the goal-column move consult, so the three cannot
      # disagree about which row owns a caret sitting exactly on a wrap break.
      caret_sub = wrapping? ? layout_of(@cy, cw).row_of(caret_index(@cy)) : 0
      # Buffer char-offset of the first visible line — advanced per row so each line
      # knows its start for the bg-region overlay without an O(n²) rescan. Only the
      # opt-in bg_regions consumer (the Fuzzer template) pays the O(@scroll) prefix sum;
      # Repeater/Notes (no regions) skip it so their hot path is unchanged.
      line_off = @bg_regions.empty? && @conceal_spans.empty? ? 0 : prefix_size(@scroll)
      cur_li = @scroll
      # Visible rows of one line arrive in order. Share a byte cursor
      # only for this frame, including when the IME preview changes.
      row_offsets = nil.as(Wrap::Offsets?)
      caret_cell = nil.as({Int32, Int32}?) # the drawn caret's screen cell — anchors the env-complete popup
      # Plain lines go through `screen.text` and never reach Highlight.draw.
      # Keep those literal too, so the buffer being edited is not rewritten.
      screen.verbatim do
        rows.each_with_index do |vr, i|
          li = vr.li
          # Walk `line_off` up to this row's logical line. Rows arrive in document order, so
          # the whole loop is still one pass over the visible lines (continuation rows of the
          # same line don't advance it — they share their line's start offset).
          while cur_li < li
            line_off += @lines[cur_li].size + 1
            cur_li += 1
            row_offsets = nil
          end
          # The line number rides the FIRST visual row of a logical line and nothing else
          # (Burp style). A continuation row gets a blank of the same width rather than no
          # write at all, so the text column stays put and no stale digits survive there.
          if @gutter
            if vr.sub == 0
              Gutter.draw(screen, rect.x, rect.y + i, li, gw, current: li == @cy)
            else
              screen.text(rect.x, rect.y + i, " " * {gw - 1, 0}.max, Theme.muted, width: gw)
            end
          end
          composing = li == @cy && !@preedit.empty?
          # `drawn_line` folds the IME preedit into the caret line: under wrap the composing
          # text is what shifts the break, so layout, draw, caret and click must all measure
          # the SAME string or the row the caret sits on isn't the row it was laid out on.
          line = drawn_line(li)
          a, b = vr.a, vr.b
          whole = a == 0 && b == line.size
          # Concealed lines (a §…§ marker with a hidden ¦chain) go through a dedicated draw:
          # delete the concealed chars from the styled line, then slice + draw. The
          # IME-preedit caret line is left raw (its columns shift with the composing text).
          cr = (@reveal || @conceal_spans.empty? || composing) ? nil : line_conceal(line_off, line.size)
          if cr && !cr.empty?
            draw_concealed_line(screen, cx0, rect.y + i, li, line, styled, cr, cw, a, b)
          elsif @xscroll > 0 # unwrapped editors only — `wrap=` pins @xscroll at 0
            draw_scrolled(screen, cx0, rect.y + i, li, line, styled, cw)
          elsif @reveal
            shown = composing && !wrapping? ? with_preedit(line) : row_text(line, a, b) { row_offsets ||= Wrap::Offsets.at(line, a) }
            Highlight.draw(screen, cx0, rect.y + i, Reveal.styled(shown, false, cw), width: cw)
          elsif composing && wrapping?
            # Buffer highlighting cannot describe composing text. Draw the preview itself,
            # including in the unwrapped branch below.
            Highlight.draw(screen, cx0, rect.y + i, preedit_spans(line, a, b), width: cw)
          elsif !composing && styled && (sl = styled_line(styled, li))
            Highlight.draw(screen, cx0, rect.y + i, Highlight.slice_chars(sl, a, b), width: cw)
          else
            if composing
              prefix = line[0, @cx]
              suffix = line[@cx..]
              px = cx0
              if !prefix.empty?
                screen.text(px, rect.y + i, prefix, Theme.text, width: cw)
                px += Screen.draw_width(prefix) # ≥1/cluster, matching the drawn cells + caret math
              end
              if !@preedit.empty?
                screen.text(px, rect.y + i, @preedit, Theme.text, attr: Attribute::Underline, width: cw - (px - cx0))
                # draw_width, not display_width (#289): `screen.text` just drew the preedit by
                # CLUSTER with a ≥1 floor, so the advance has to be measured the same way or
                # the suffix is laid down on top of the composing text. The two differ when a
                # preedit carries a control or zero-width codepoint — see ensure_visible_x for
                # what the IME actually sends.
                px += Screen.draw_width(@preedit)
              end
              if !suffix.empty?
                screen.text(px, rect.y + i, suffix, Theme.text, width: cw - (px - cx0))
              end
            else
              screen.text(cx0, rect.y + i, row_text(line, a, b) { row_offsets ||= Wrap::Offsets.at(line, a) }, Theme.text, width: cw)
            end
          end
          # Marker tint UNDER search/cursor — skip the IME-preedit line (its columns are
          # shifted by the composing text, which isn't in the buffer line). paint_bg_regions
          # itself no-ops when there are no regions or in reveal mode.
          paint_bg_regions(screen, cx0, rect.y + i, line_off, @lines[li], cw, cr, a, b) unless composing
          unless @search_hl.empty?
            # ONE scan for both modes: over the WHOLE logical line, each hit clipped to this
            # row (so a match straddling a wrap break lights up on both rows instead of on
            # neither) and shifted by @xscroll, which is 0 whenever the editor wraps.
            #
            # The h-scrolled branch this replaces marked the RAW line and ignored `cr`, while
            # `draw_concealed_line` had DELETED the concealed ¦chain run from what it drew — so
            # on a marker line every hit past a marker painted a second, highlighted copy of the
            # query to the right of the real one. Unreachable while wrap was a per-editor
            # constant (the two editors with conceal both wrapped); the Display preference can
            # now send them down this path.
            # Wrapped rows already include the IME preview. In an unwrapped
            # row a match after the caret must move past that preview too.
            search_line = composing && !wrapping? ? with_preedit(line) : line
            search_end = whole ? search_line.size : b
            Wrap.mark_search(screen, cx0, rect.y + i, search_line, a, search_end, @search_hl, cx0 + cw, cr,
              xoff: @xscroll, memo: @search_memo, reveal: @reveal)
          end
          # The INS selection tint, over the text and the search marks, under the caret —
          # the same stacking (and the same `Theme.accent_bg`) the READ-mode over-painter
          # uses, so the band does not change appearance when `i` is pressed. `cursor` is the
          # gate: it is on only in INSERT, which is exactly when the owner's read-mode painter
          # stands down, so the two selections can never be drawn at once.
          paint_selection(screen, cx0, rect.y + i, li, line, cr, a, b, cw) if cursor
          # The caret cell is captured for the caret line whether or not the block cursor
          # is drawn (cursor=false in NORMAL) — the value peek anchors to it in read mode too.
          # The block-cursor GLYPH itself still paints only when `cursor` (insert mode).
          next unless li == @cy && vr.sub == caret_sub
          ci = caret_index(li)
          # draw_width (not display_width): a raw control char in the prefix occupies a cell
          # and click-to-cursor counts it, so the caret must too — else it sits one column
          # left of the real position and paints over a glyph. Per CLUSTER, matching the draw
          # exactly: `@cx` rests only on cluster boundaries (snap_cx_to_cluster), so this is
          # single-valued and Wrap.row_index inverts it. Measured from the ROW's first char,
          # which is char 0 of the line whenever nothing wrapped.
          prefix_w = Wrap.row_col(line, cr, a, ci, reveal: @reveal)
          # Unwrapped editors draw the preedit AFTER the buffer text without it being part of
          # `line`, so its width is added here; under wrap `drawn_line` already spliced it in.
          preedit_w = wrapping? ? 0 : Wrap.draw_width(@preedit, @reveal)
          cxs = cx0 + prefix_w + preedit_w - @xscroll
          if cxs >= cx0 && cxs < cx0 + cw
            caret_cell = {cxs, rect.y + i}
            if cursor
              screen.cursor(cxs, rect.y + i)
              ch = caret_display(line, ci, cr)
              # ONE write, never two. The accent still spans both columns of a width-2 glyph,
              # though NOT because the continuation carries the lead's colors — it doesn't;
              # Cell.continuation is a default-colored singleton. It works because termisu's
              # render_row_batch SKIPS continuation cells without breaking the SGR batch and
              # advances by the lead's width, so the lead's accent is still in effect across
              # the pair (verified against the real backend for both CJK and a ZWJ family).
              # The second write was not merely redundant but destructive: it landed ON the
              # continuation, and a write there orphans the lead, which the backend blanks
              # (mirroring termisu's clear_continuation_owner). The caret therefore ERASED
              # the very glyph it was highlighting — the long-standing "caret blanks a
              # Hangul/CJK glyph" bug. MemoryBackend models continuation cells now, so this
              # is covered rather than invisible to every spec in the suite.
              #
              # A wide glyph or visible badge can claim neighboring cells in a single write.
              cch = cxs + Screen.grapheme_cols(ch.to_s) > cx0 + cw ? ' ' : ch
              screen.cell(cxs, rect.y + i, cch, Theme.bg, Theme.accent)
            end
          end
        end
      end
      # The gauge stays in LOGICAL lines under wrap — a deliberate approximation, not an
      # oversight. Sizing it in visual rows means knowing how many the whole buffer has,
      # which is the one O(document) question this design exists to never ask (see
      # @scroll_sub). The thumb therefore tracks the anchor LINE and can step unevenly on a
      # heavily wrapped buffer; it is a proportion indicator, not a coordinate.
      Frame.scroll_gauge(screen, rect, @lines.size, @scroll, gauge_focused) { |pos| seek_scrollbar(pos.top) } if gauge
      # The env-complete dropdown + value peek paint LAST (over the text, anchored at the
      # caret) so they never render when the caret is off-screen.
      render_env_popups(screen, caret_cell, rect, cursor, peek)
    ensure
      @frame_preview = nil
      @frame_layout = nil
    end

    @frame_preview : String?
    @frame_layout : Wrap::Layout?

    # Styled rows already slice their spans. Only plain and revealed rows
    # need a separate substring of the original text.
    private def row_text(line : String, a : Int32, b : Int32, & : -> Wrap::Offsets) : String
      return line if a == 0 && b == line.size
      return line.byte_slice(a, b - a) if line.single_byte_optimizable?
      yield.slice(line, a, b)
    end

    # Does the buffer go on below the last row the frame drew? What `Frame.more_below` marks.
    def more_below? : Bool
      last = @last_rows.last? || return false
      last.li < @lines.size - 1 || (wrapping? && last.sub + 1 < layout_of(last.li, @last_cw).rows)
    end

    # --- soft-wrap layout ------------------------------------------------------
    # Everything below is inert (or trivially one-row-per-line) while @wrap is off.

    # Wrap is only meaningful once a render has told us how wide the content column is —
    # every mapping outside render (move / click / at_top? / wheel) needs that width, and
    # guessing one would put the caret on a different row than the draw did.
    private def wrapping? : Bool
      wrap_on? && @last_cw > 0
    end

    # This editor's opt-in AND the app-wide preference (Preferences ▸ Appearance ▸ Display).
    # Read live, not latched into `@wrap`, so the toggle reaches editors built at startup;
    # every mapping here goes through `wrapping?` per call, so a flip lands on the next frame.
    # No memo is dropped on the flip — a `Wrap::Layout` is a pure function of (line, width,
    # conceal), so one built while wrapping is still correct when wrap comes back.
    private def wrap_on? : Bool
      @wrap && Settings.wrap_lines?
    end

    # Logical line `li` AS DRAWN: the buffer line, with any IME preedit spliced in at the
    # caret. One string for layout, draw, caret and click, so the composing text cannot
    # move the wrap break out from under the caret that produced it.
    private def drawn_line(li : Int32) : String
      line = @lines[li]
      return line unless wrapping? && li == @cy && !@preedit.empty?
      @frame_preview || with_preedit(line)
    end

    private def with_preedit(line : String) : String
      cx = @cx.clamp(0, line.size)
      line.insert(cx, @preedit)
    end

    # The caret's index into `drawn_line(li)` — past the composing text, which is where an
    # insertion point belongs.
    private def caret_index(li : Int32) : Int32
      return @cx unless wrapping? && li == @cy && !@preedit.empty?
      @cx.clamp(0, @lines[li].size) + @preedit.size
    end

    # The wrap of line `li` at content width `cw`, memoized until the width or content changes.
    #
    # The memo is what keeps a keystroke cheap: without it every frame re-wraps every
    # visible line, and with a multi-MB minified body that is a grapheme walk over
    # megabytes per frame. The memo alone would not be enough either — which is why
    # `Wrap::Layout` stores no per-row table for an ASCII line — but together they make the
    # common case (a big ASCII body, scrolled) O(1) per row with no allocation at all.
    private def layout_of(li : Int32, cw : Int32) : Wrap::Layout
      cr = @reveal || @conceal_spans.empty? ? nil : line_conceal(line_start_offset(li), @lines[li].size)
      # The caret line while an IME is composing changes with every jamo WITHOUT bumping
      # @edits, so it must never enter the memo — a stale layout there desyncs the caret
      # from the row it is drawn on.
      if li == @cy && !@preedit.empty?
        if preview = @frame_preview
          return @frame_layout ||= Wrap.layout(preview, cw, cr, reveal: @reveal, words: @word_wrap)
        end
        return Wrap.layout(drawn_line(li), cw, cr, reveal: @reveal, words: @word_wrap)
      end
      if @wrap_w != cw
        @wrap_cache.clear
        @wrap_w = cw
      end
      if hit = @wrap_cache[li]?
        return hit
      end
      @wrap_cache.clear if @wrap_cache.size >= WRAP_CACHE_CAP
      @wrap_cache[li] = Wrap.layout(@lines[li], cw, cr, reveal: @reveal, words: @word_wrap)
    end

    # A `Wrap` layout provider bound to this buffer at content width `cw`.
    private def layout_fn(cw : Int32) : Int32 -> Wrap::Layout
      ->(i : Int32) { layout_of(i, cw) }
    end

    # The rows the pane shows, top to bottom, starting at the (line, sub-row) anchor.
    # Without wrap this is the identity it always was: one row per logical line from
    # @scroll, `sub` 0, the whole line.
    private def visible_rows(cw : Int32, h : Int32) : Array(VRow)
      unless wrapping?
        rows = Array(VRow).new({h, 0}.max)
        return rows if h <= 0
        (0...h).each do |i|
          li = @scroll + i
          break if li >= @lines.size
          rows << VRow.new(li, 0, 0, @lines[li].size)
        end
        return rows
      end
      @scroll = @scroll.clamp(0, @lines.size - 1)
      Wrap.rows(@scroll, @scroll_sub, h, @lines.size, layout_fn(cw))
    end

    # Wrapped companion to `ensure_visible`: keep the caret's VISUAL row inside the pane.
    # The walk itself is `Wrap.ensure_visible` (shared with the Repeater response pane).
    private def ensure_visible_wrapped(cw : Int32, h : Int32) : Nil
      return if h <= 0 || cw <= 0
      @scroll = @scroll.clamp(0, @lines.size - 1)
      csub = layout_of(@cy, cw).row_of(caret_index(@cy))
      @scroll, @scroll_sub = Wrap.ensure_visible(@scroll, @scroll_sub, @cy, csub, h, layout_fn(cw))
    end

    # Move the anchor `step` visual rows (negative = up), stopping at the buffer's ends.
    private def advance_anchor(step : Int32, cw : Int32) : Nil
      @scroll, @scroll_sub = if step < 0
                               Wrap.step_back(@scroll, @scroll_sub, -step, layout_fn(cw))
                             else
                               Wrap.step_forward(@scroll, @scroll_sub, step, @lines.size, layout_fn(cw))
                             end
    end

    # ↑/↓ across wrapped rows: step `dr` VISUAL rows, keeping the caret's display column.
    private def move_visual(dr : Int32) : Nil
      @cy, @cx = visual_row_target(dr) || return
      snap_cx_to_cluster(0) # row_index already lands on a boundary; cheap guard for the empty-row case
    end

    # Where the caret would land `dr` VISUAL rows away, or nil when this editor has nothing
    # to wrap (soft wrap off, or no render has measured the content width yet) — in which
    # case a visual row IS a logical line and the caller's plain step is already right.
    #
    # Public because NORMAL mode's caret is driven from outside, by `TextReadState`, and it
    # has to move exactly where an INSERT-mode arrow would: this editor owns the wrap memo
    # and the conceal spans, so the alternative is a second layout somewhere that cannot
    # see either. Reports only the destination and touches no state — the read model plants
    # its own anchor and writes back through `place_cursor`.
    def visual_row_target(dr : Int32) : {Int32, Int32}?
      return nil unless wrapping?
      return nil if dr == 0
      cw = @last_cw
      conceal_at = if @conceal_spans.empty?
                     nil
                   else
                     ->(i : Int32) : Array({Int32, Int32})? { line_conceal(line_start_offset(i), @lines[i].size) }
                   end
      conceal_at = nil if @reveal
      Wrap.step_caret(@cy, @cx, dr, @lines.size,
        ->(i : Int32) { @lines[i] },
        ->(i : Int32) { layout_of(i, cw) },
        conceal_at, reveal: @reveal)
    end

    # The composing caret line as spans: buffer text, the preedit underlined, buffer text —
    # sliced to the visual row `[a, b)`. Only reached under wrap (see the draw dispatch).
    private def preedit_spans(line : String, a : Int32, b : Int32) : Highlight::Line
      cx = @cx.clamp(0, @lines[@cy].size)
      pe = cx + @preedit.size
      spans = Highlight::Line.new
      add = ->(lo : Int32, hi : Int32, attr : Attribute) do
        s = {lo, a}.max
        e = {hi, b}.min
        spans << Highlight::Span.new(line[s...e], Theme.text, attr) if s < e
      end
      add.call(0, cx, Attribute::None)
      add.call(cx, pe, Attribute::Underline)
      add.call(pe, line.size, Attribute::None)
      spans
    end

    # The caret-anchored `$ENV` overlays, drawn after the text. The autocomplete dropdown
    # shows only in INSERT (cursor) while a `$partial` is typed; the value peek shows the
    # resolved value of a COMPLETE token under the caret in NORMAL (peek) OR INSERT, but
    # never while the dropdown owns the caret. The peek is re-derived each frame from
    # @cx/@cy, so moving the cursor off the token closes it without any explicit event.
    private def render_env_popups(screen : Screen, caret_cell : {Int32, Int32}?,
                                  rect : Rect, cursor : Bool, peek : Bool) : Nil
      ec = @env_complete
      if cursor && (cc = caret_cell) && ec
        ec.render(screen, cc[0], cc[1], rect)
      end
      # Chain tooltip takes precedence over the env peek — but only when it has a chain to
      # reveal; `render_chain_peek` owns that tie-break (a `§$KEY§` marker is a real shape).
      return if render_chain_peek(screen, caret_cell, rect, cursor, peek, ec)
      ep = @env_peek
      return unless ep
      # Suppress the peek only while the autocomplete dropdown is ACTUALLY on screen (insert
      # mode + open). In NORMAL mode the dropdown never renders, so a stale-open `ec` (left by
      # a cursor move mid-token) must not hide the peek.
      dropdown_visible = cursor && ec && ec.open?
      if (cursor || peek) && (cc = caret_cell) && !dropdown_visible && (tok = env_token_at_cursor)
        ep.set(tok[0], tok[1])
        ep.render(screen, cc[0], cc[1], rect)
      else
        ep.close
      end
    end

    # The chain tooltip pass: when the caret sits in a §…§ marker (owner-fed via
    # @chain_peek_text) and the editor is focused, reveal the concealed chain at the caret
    # and suppress the env peek. Returns true when it took over (the caller then skips the
    # env peek). No-op (false) when the tooltip is disabled or the caret isn't in a marker.
    private def render_chain_peek(screen : Screen, caret_cell : {Int32, Int32}?, rect : Rect,
                                  cursor : Bool, peek : Bool, ec : EnvComplete?) : Bool
      cp = @chain_peek
      return false unless cp
      chain = @chain_peek_text
      # An EMPTY chain draws the affordance only ("no chain yet · ^Q edit"), so it YIELDS to a
      # `$KEY` peek under the same caret: `§$HOST§` is an ordinary marker, and the resolved
      # value is a datum nothing else on screen shows, where the hint is a standing reminder
      # that will be there on the next keystroke too. A non-empty chain still wins — it reveals
      # bytes concealed in the buffer, which is the one thing only this tooltip can do.
      if chain && (cursor || peek) && (cc = caret_cell) && !(cursor && ec && ec.open?) &&
         !(chain.empty? && @env_peek && env_token_at_cursor)
        cp.set(chain, @chain_peek_hint)
        cp.render(screen, cc[0], cc[1], rect)
        @env_peek.try(&.close)
        return true
      end
      cp.close
      false
    end

    # Band the INS selection over ONE visual row `[a, b)` of logical line `li`.
    #
    # The span is clipped to the row rather than to the line, which is the whole reason this
    # is per-row: a selection running off the right edge of a wrapped row must tint that row
    # to its end AND continue on the next one. Clipping to the line instead paints the band
    # once, at the columns of the first row, and leaves the rest of the selection looking
    # unselected — the exact failure the wrap layer introduced for every over-painter.
    #
    # Derived from `selection_range` in O(1) per row instead of asking `ReadCursor` for the
    # whole span list: that walk is O(the selection), and a selection here can cover a
    # multi-MB response body pasted into the request. It mirrors ReadCursor#highlight_spans'
    # rule exactly — first line from its column to EOL, last line to its column, everything
    # between whole — with the columns already put in document order by `selection_range`.
    private def paint_selection(screen : Screen, cx0 : Int32, y : Int32, li : Int32, line : String,
                                cr : Array({Int32, Int32})?, a : Int32, b : Int32, cw : Int32) : Nil
      return if @sel_anchor.nil?
      return if li == @cy && !@preedit.empty? # composing: `line` holds text the buffer offsets don't index
      return unless r = selection_range
      y0, x0, y1, x1 = r
      return if li < y0 || li > y1
      lo = {li == y0 ? x0 : 0, a}.max
      hi = {li == y1 ? x1 : line.size, b}.min
      paint_band(screen, cx0, y, line, cr, a, lo, hi, cw)
    end

    # --- READ-mode over-paint seam --------------------------------------------------------
    # The NORMAL-mode selection band and block caret are drawn by the OWNER (the Repeater's
    # request pane, the Fuzzer template, Notes, …): that selection lives in a `ReadCursor` this
    # widget deliberately does not model. The COLUMN MATH, though, is this widget's — and both
    # owners of a CONCEALING editor had re-derived it without the concealed runs, which is two
    # separate wrongs at once:
    #
    #   * measured on the raw line, the caret and the band land N columns right of the text they
    #     address, N being the width of the `¦chain` runs hidden to their left; and
    #   * each band chunk RE-DRAWS its own text, so painting from the raw line put the hidden
    #     chain back on screen — selecting a line UNCONCEALED it and shifted the rest of the row.
    #
    # Both were live in the Repeater's request pane and the Fuzzer template, the two places an
    # operator actually writes `§value¦chain§`. The copy was correct throughout (it reads buffer
    # coordinates), so the band highlighted different bytes than `y` put on the clipboard.
    #
    # These two methods are the same measure and the same conceal walk `render` uses for the
    # INSERT band, exposed so an owner cannot derive a second, conceal-blind one.

    # This line's concealed runs in LINE-local char coords, or nil when nothing is hidden there
    # (which is every editor that never sets `conceal_spans`, and every line of one that does).
    def conceal_of(li : Int32) : Array({Int32, Int32})?
      return nil if @conceal_spans.empty? || @reveal
      line = @lines[li]? || return nil
      cr = line_conceal(line_start_offset(li), line.size)
      cr.empty? ? nil : cr
    end

    # Invert the same visible glyph in READ and INSERT. A concealed range
    # advances to the first visible cluster, and the synthetic end-of-line
    # insertion cell must stay blank even with whitespace markers enabled.
    private def caret_display(line : String, pos : Int32, cr : Array({Int32, Int32})?) : Char | String
      cr.each { |(a, b)| pos = b if a <= pos < b } if cr
      glyph = Screen.caret_glyph(line, pos)
      return glyph unless @reveal && pos < line.size
      # Pass named badges through as source glyphs. Screen#cell expands
      # them into individual cells, while a tab or space has a single marker.
      marker = Reveal.visible_grapheme(glyph.to_s)
      marker && marker.size == 1 ? marker[0] : glyph
    end

    # Where a READ block caret for buffer index `cx` on line `li` belongs: its drawn column
    # (relative to the visible row, after horizontal scrolling) and the first
    # VISIBLE glyph at or after it — a caret parked on a hidden `¦chain` byte has to invert the
    # glyph the operator can actually see, which is the closing `§`. Keep the caret glyph
    # within `width`, just as `render` does for INSERT.
    def read_caret_cell(li : Int32, cx : Int32, row_start : Int32, width : Int32) : {Int32, Char | String}
      line = @lines[li]? || ""
      cr = conceal_of(li)
      col = Wrap.row_col(line, cr, row_start, cx, reveal: @reveal) - @xscroll
      shown = caret_display(line, cx, cr)
      shown = ' ' if col + Screen.grapheme_cols(shown.to_s) > width
      {col, shown}
    end

    # Paint `[x0, x1)` of line `li` on the selection background, clipped to the drawn row
    # `[row_start, row_end)` and split around this editor's concealed runs. `cx0` is the row's
    # first content cell (past the gutter); `cw` its width.
    def paint_read_band(screen : Screen, cx0 : Int32, y : Int32, li : Int32,
                        x0 : Int32, x1 : Int32, row_start : Int32, row_end : Int32, cw : Int32) : Nil
      line = @lines[li]? || return
      lo = {x0, row_start}.max
      hi = {x1, row_end < 0 ? line.size : row_end}.min
      paint_band(screen, cx0, y, line, conceal_of(li), row_start, lo, hi, cw)
    end

    # `[lo, hi)` of `line` on the selection background, split around the concealed runs in `cr`.
    #
    # A concealed `¦chain` occupies no cells, so the band is laid down as the VISIBLE runs between
    # the hidden ones; painting straight through would tint cells the chain's neighbours are
    # standing in, shift the rest of the row's tint right by its length, and — because each chunk
    # RE-DRAWS its own text — put the hidden chain back on screen.
    private def paint_band(screen : Screen, cx0 : Int32, y : Int32, line : String,
                           cr : Array({Int32, Int32})?, row_start : Int32,
                           lo : Int32, hi : Int32, cw : Int32) : Nil
      return if lo >= hi
      if cr.nil? || cr.empty?
        paint_sel_chunk(screen, cx0, y, line, cr, row_start, lo, hi, cw)
        return
      end
      chunk = lo
      i = lo
      while i < hi
        if run = cr.find { |(ra, rb)| i >= ra && i < rb }
          paint_sel_chunk(screen, cx0, y, line, cr, row_start, chunk, i, cw)
          i = {run[1], hi}.min
          chunk = i
        else
          i += 1
        end
      end
      paint_sel_chunk(screen, cx0, y, line, cr, row_start, chunk, hi, cw)
    end

    # One contiguous, fully-visible `[s, e)` of the row that starts at `row_start`, re-drawn
    # on the selection background. Columns come from `Wrap.row_col` — the measure the base
    # draw, the caret and the click all use — so the band covers exactly the cells the text
    # was put in, wide glyphs and tabs included.
    private def paint_sel_chunk(screen : Screen, cx0 : Int32, y : Int32, line : String,
                                cr : Array({Int32, Int32})?, row_start : Int32,
                                s : Int32, e : Int32, cw : Int32) : Nil
      return if s >= e
      from = Wrap.row_col(line, cr, row_start, s, reveal: @reveal) - @xscroll
      to = {Wrap.row_col(line, cr, row_start, e, reveal: @reveal) - @xscroll, cw}.min
      return if {from, 0}.max >= to
      seg = line[s...e]
      shown = @reveal ? Reveal.slice_left_text(seg, -from) : Highlight.slice_left_text(seg, -from)
      from = {from, 0}.max
      screen.text(cx0 + from, y, shown, Theme.text, Theme.accent_bg, width: to - from)
    end

    # Overlay the bg_regions intersecting THIS line. `off0` is the line's start offset
    # in the full LF-joined buffer. Column math mirrors the base draw + caret
    # (Screen.draw_width / grapheme_cols ≥1 per cluster, so a tab in a marker band can't
    # drift the tint left of the cells). Multi-line regions clamp to [0, line.size): first
    # line tints col→EOL, fully-covered lines 0→size, last line BOL→col; the '\n' offset
    # has no cell. Region columns are computed against the FULL (unscrolled) line, then
    # shifted left by @xscroll and clipped to the visible window — always a no-op today, since
    # the only editors that set bg_regions (the Fuzzer template, the Repeater request pane)
    # soft-wrap, and `wrap=` pins @xscroll at 0 for good.
    #
    # `rs`/`re` bound the VISUAL ROW being painted: the whole line without wrap, one wrapped
    # slice of it with. A region is clipped to the row, so a marker that spans a wrap break
    # is banded on every row it covers rather than once, in the wrong cells.
    private def paint_bg_regions(screen : Screen, cx0 : Int32, y : Int32, off0 : Int32,
                                 line : String, cw : Int32, cr : Array({Int32, Int32})? = nil,
                                 rs : Int32 = 0, re : Int32 = -1) : Nil
      return if @bg_regions.empty? || @reveal # opt-in; reveal rewrites the glyphs
      re = line.size if re < 0
      return paint_bg_regions_concealed(screen, cx0, y, off0, line, cw, cr, rs, re) if cr && !cr.empty?
      line_end = off0 + line.size
      @bg_regions.each do |(a, b, color)|
        next if b <= off0 || a >= line_end # region doesn't touch this line
        la = (a - off0).clamp(rs, re)
        lb = (b - off0).clamp(rs, re)
        next if la >= lb
        start_col = Wrap.row_col(line, nil, rs, la, reveal: @reveal) - @xscroll
        end_col = Wrap.row_col(line, nil, rs, lb, reveal: @reveal) - @xscroll
        draw_from = {start_col, 0}.max
        draw_to = {end_col, cw}.min
        next if draw_from >= draw_to
        seg = @reveal ? Reveal.slice_left_text(line[la, lb - la], draw_from - start_col) : Highlight.slice_left_text(line[la, lb - la], draw_from - start_col)
        screen.text(cx0 + draw_from, y, seg, Theme.marker_fg, color, width: draw_to - draw_from)
      end
    end

    # Band over-paint for a line whose §…§ markers hide a ¦chain: re-draw only the VISIBLE
    # marker glyphs (concealed chars occupy no cell) at their concealed display columns,
    # matching what the base Highlight.draw already put on screen. The glyph right after
    # each concealed run — the closing § — is accented so a chained marker reads distinctly
    # from a plain one; the rest keep Theme.marker_fg.
    private def paint_bg_regions_concealed(screen : Screen, cx0 : Int32, y : Int32, off0 : Int32,
                                           line : String, cw : Int32, cr : Array({Int32, Int32}),
                                           rs : Int32 = 0, re : Int32 = -1) : Nil
      re = line.size if re < 0
      line_end = off0 + line.size
      @bg_regions.each do |(a, b, color)|
        next if b <= off0 || a >= line_end
        la = (a - off0).clamp(rs, re)
        lb = (b - off0).clamp(rs, re)
        next if la >= lb
        col = Wrap.row_col(line, cr, rs, la, reveal: @reveal) # display columns before the first drawn char, within this row
        i = la
        while i < lb
          hit = cr.find { |(ra, rb)| i >= ra && i < rb }
          if hit
            i = hit[1] # skip the hidden run in one hop
            next
          end
          w = @reveal ? Reveal.grapheme_cols(line[i].to_s) : Screen.grapheme_cols(line[i].to_s)
          sx = cx0 + col - @xscroll
          if sx >= cx0 && sx < cx0 + cw
            accent = cr.any? { |(_, rb)| rb == i } # char immediately after a concealed run = closing §
            screen.text(sx, y, line[i].to_s, accent ? Theme.marker_accent : Theme.marker_fg, color, width: {cx0 + cw - sx, 1}.max)
          end
          col += w
          i += 1
        end
      end
    end

    # --- display concealment (opt-in @conceal_spans) -------------------------
    # Everything below no-ops (or isn't reached) when @conceal_spans is empty, so every
    # editor but the Repeater/Fuzzer request editors keeps its exact column math.

    # Line-LOCAL conceal ranges for the line spanning full-buffer offsets [off0, off0+size),
    # sorted, clamped to [0, size). Empty when no span touches this line.
    private def line_conceal(off0 : Int32, size : Int32) : Array({Int32, Int32})
      out = [] of {Int32, Int32}
      line_end = off0 + size
      @conceal_spans.each do |(a, b)|
        next if b <= off0 || a >= line_end
        la = (a - off0).clamp(0, size)
        lb = (b - off0).clamp(0, size)
        out << {la, lb} if la < lb
      end
      out.sort_by!(&.[0]) if out.size > 1
      out
    end

    # Full-buffer char offset of line `cy`'s first char (only reached when concealing),
    # memoized until the next edit.
    #
    # It used to walk the buffer per call, which was tolerable when `snap_cx_out_of_conceal`
    # was the only caller — once per caret move. Soft wrap needs the conceal ranges of every
    # VISIBLE line to lay it out, so a linear walk per line turns one frame into
    # O(lines × rows). The table is built once per edit and read h times instead.
    private def line_start_offset(cy : Int32) : Int32
      offsets = @line_offs ||= begin
        offs = Array(Int32).new(@lines.size + 1)
        acc = 0
        @lines.each do |l|
          offs << acc
          acc += l.size + 1 # +1 for the joining '\n'
        end
        offs << acc
      end
      offsets[cy.clamp(0, @lines.size)]
    end

    # NOTE: the three concealed-column helpers that used to live here — `concealed_col`,
    # `concealed_display_prefix` (a verbatim duplicate of it) and `concealed_col_to_raw` —
    # are gone. `Wrap.row_col` / `Wrap.row_index` are the same measure and the same inverse,
    # generalised over a row's starting offset (which is 0 for an unwrapped line, so the
    # behaviour is identical), and folding them together is the point: this file's standing
    # hazard is a second nearly-identical width measure drifting from the one the draw uses.

    # Pull @cx onto a grapheme-CLUSTER boundary. `@cx` stays a CHARACTER index — conceal
    # ranges, bg_regions, marker spans and the search / find-replace offsets are all char-
    # or byte-indexed and come from string operations rather than caret motion, so
    # renumbering it would break every one of them — but it may only ever REST on a
    # boundary. That is what makes `Screen.draw_width(line[0, @cx])` single-valued (it
    # returns the same column for all 7 char indices inside a ZWJ family) and therefore
    # exactly invertible by `Screen.column_for`, so caret and click agree by construction.
    #
    # `dir` is the travel sign: > 0 rounds up to the cluster's far edge (→ crosses the
    # whole glyph), < 0 rounds down to its start, 0 rounds down (vertical move, click,
    # clamp after an external edit). Called at EVERY @cx mutation point, not just `move` —
    # an insert can merge the caret's char into the preceding cluster, and a caller-
    # supplied index (place_cursor / place_at_offset / undo) is unconstrained.
    # Both helpers no-op cheaply when @cx is already on a boundary (Screen.boundary?), so
    # ordinary typing never pays for the grapheme walk.
    # `head + tail` for an edit that brought two runs of the buffer together, and the caret
    # for the seam between them. Through `Utf8.join`, never `+`: these lines hold captured
    # bytes, and a head ending in a lone lead byte fused with a tail opening on continuation
    # bytes left a line whose cached `size` overcounted, so the next caret move indexed past
    # its end and raised. The caret is `head.size` unless the seam fused, in which case it goes
    # after the character that absorbed it (the forward snap a combining-mark join gets).
    private def splice(head : String, tail : String) : {String, Int32}
      return {tail, 0} if head.empty?
      return {head, head.size} if tail.empty?
      joined = Utf8.join(head, tail)
      return {joined, head.size} if joined.size == head.size + tail.size
      {joined, Utf8.char_index_after(joined, head.bytesize)}
    end

    private def snap_cx_to_cluster(dir : Int32) : Nil
      line = @lines[@cy]
      @cx = dir > 0 ? Screen.cluster_end(line, @cx) : Screen.cluster_start(line, @cx)
    end

    # Pull @cx out of the "no-rest zone" `(a, b]` of a concealed run so the caret can't
    # land where an edit would touch UNSEEN bytes: the interior chars AND the boundary
    # `@cx == b` (just before the visible closing glyph, where backspace would delete the
    # last hidden char and typing would insert into the hidden run). Only `a` (the run's
    # left edge, on visible bytes) and `b + 1` (past the closing glyph) are legal rests —
    # and they sit at the same column / the next column, so crossing the whole run is one
    # keypress in each direction (no dead press). `dir` is the travel sign.
    #
    # Runs LAST, after snap_cx_to_cluster, because resting on a hidden byte corrupts the
    # buffer while resting mid-cluster only mispaints — so this one gets the final word.
    # Both landing sites stay cluster-legal, but not for the reason one might guess: the
    # delimiters are `¦` U+00A6 and `§` U+00A7, which are NOT ASCII. What matters is that
    # both are Grapheme_Cluster_Break=Other, so each always BEGINS a cluster no matter what
    # precedes it — hence `a` (the `¦`) is provably a boundary and needs no snap. `b + 1`
    # is not: it is the index AFTER the closing `§`, and a combining mark typed right there
    # binds to that `§`, making b + 1 cluster interior. So round it up. Forward is the only
    # safe direction — it can only increase, staying clear of the `(a, b]` no-rest zone,
    # whereas rounding down would land on `b` itself, the one index this exists to avoid.
    private def snap_cx_out_of_conceal(dir : Int32) : Nil
      return if @reveal || @conceal_spans.empty?
      line = @lines[@cy]
      line_conceal(line_start_offset(@cy), line.size).each do |(a, b)|
        next unless @cx > a && @cx <= b
        right = {Screen.cluster_end(line, b + 1), line.size}.min
        @cx = if dir > 0
                right
              elsif dir < 0
                a
              else
                (@cx - a <= right - @cx) ? a : right # vertical move / click: nearer legal edge
              end
        return
      end
    end

    # The highlight overlay for `kind` (:request/:response), cached until the
    # buffer content changes — so a held editor isn't re-tokenised 20×/sec.
    # The styled line at `li`, memoised for the run of visual rows that share it (see
    # @styled_line_li). Returns nil past the end so callers fall back to plain text.
    private def styled_line(w : Highlight::Windowed, li : Int32) : Highlight::Line?
      return nil unless 0 <= li < w.total
      return @styled_line if @styled_line_li == li && @styled_line
      line = w.line_at(li)
      @styled_line_li = li
      @styled_line = line
      line
    end

    # WINDOWED: the head is styled eagerly, the body kept raw and styled per VISIBLE line.
    #
    # This used to hand back a fully-styled array, and every mutation nils the memo — so each
    # typed character re-tokenised the whole buffer, twice for a request (`from_lines` maps
    # the lines, then maps them again through `with_env_tokens`). Measured on
    # bench/text_area_keystroke_bench.cr, per keystroke including the frame:
    #
    #     1 KB /    31 lines   0.039 ms
    #    64 KB / 1,644 lines   1.04  ms
    #   512 KB / 13,113 lines  5.53  ms
    #
    # i.e. linear in buffer size on the path an operator holds a key down in (Repeater,
    # Fuzzer, Intercept, Rewriter, JWT). Windowed, it is linear in the ~40 rows on screen.
    #
    # Markdown's fenced blocks span lines, so its window carries the position of every fence
    # (`Highlight.markdown_windowed`): a block opened above the viewport still colours it.
    private def highlighted(kind : Symbol) : Highlight::Windowed
      # Read the literal set FIRST: it re-derives itself when the grammar moved (and drops the
      # styled cache when the answer changed), and doing that inside the assignment below would
      # have it invalidating the very buffer being built.
      literal = env_literal_names
      cached = @styled
      env_rev = Env.highlight_rev
      return cached if cached && @styled_kind == kind && @styled_rev == Theme.revision && @styled_env_rev == env_rev
      @styled_kind = kind
      @styled_rev = Theme.revision
      @styled_env_rev = env_rev
      @styled_line_li = -1
      @styled_line = nil
      @styled =
        if kind == :markdown
          Highlight.markdown_windowed(@lines)
        elsif kind == :json
          Highlight::Windowed.new([] of Highlight::Line, Highlight::BodyLines.from_array(@lines), kind)
        else
          request = kind == :request
          Highlight.from_lines_windowed(@lines, request,
            env_tokens: request, literal: literal)
        end
    end

    private def ensure_visible(h : Int32) : Nil
      return if h <= 0
      @scroll = @cy if @cy < @scroll
      @scroll = @cy - h + 1 if @cy >= @scroll + h
      @scroll = 0 if @scroll < 0
    end

    # Horizontal companion to ensure_visible: slide @xscroll so the caret (cursor +
    # any IME preedit) stays inside the visible column window. A line that fits whole
    # resets to 0 (no needless side-scroll). No-op unless @follow_x, so every other
    # editor keeps @xscroll == 0 and renders exactly as before.
    private def ensure_visible_x(cw : Int32) : Nil
      find, @find_x = @find_x, false # one frame: later ones follow the caret as usual
      return unless follow_x?
      return if cw <= 0
      line = @lines[@cy]
      # draw_width, not display_width (#289): the preedit is drawn by `screen.text` /
      # Highlight.draw, both per-cluster with a ≥1 floor, so the window has to be sized the
      # same way. What the IME actually puts here is whatever the terminal forwards in the
      # kitty keyboard protocol's text codepoints — termisu passes it through verbatim
      # (input/parser.cr emits Event::Preedit with the raw text, no normalisation), so gori
      # cannot assume a form. A Hangul IME composing 한 may send the precomposed syllable
      # U+D55C, a compatibility jamo U+314E, or conjoining jamo U+1112 U+1161 U+11AB; the
      # first two are one cluster and one codepoint, the third is one cluster of THREE. Only
      # a cluster measure is right for all of them, which is the collapse this file now
      # relies on everywhere else.
      pw = Wrap.draw_width(@preedit, @reveal)
      # On a concealed line, measure in CONCEALED columns — the hidden ¦chain doesn't take
      # cells, so the caret window must be sized/positioned against what's actually drawn.
      cr = @preedit.empty? ? conceal_of(@cy) : nil
      full = cr ? Wrap.row_col(line, cr, 0, line.size) : Wrap.draw_width(line, @reveal)
      cx = @cx.clamp(0, line.size)
      # At end of line reserve the insertion cell and expose as much
      # preceding text as fits, even after a resize.
      if cx == line.size || full + pw <= cw
        @xscroll = cx == line.size ? {full + pw + 1 - cw, 0}.max : 0
        return
      end
      curx = Wrap.row_col(line, cr, 0, cx, reveal: @reveal) + pw
      cols = Screen.grapheme_cols(caret_display(line, cx, cr).to_s)
      # The renderer substitutes one blank if even the whole pane is too narrow.
      pan_to_caret(curx, cw, cols > cw ? 1 : cols, find)
    end

    # Centre a search jump, then keep the entire caret glyph inside either edge.
    private def pan_to_caret(curx : Int32, cw : Int32, cols : Int32, find : Bool) : Nil
      @xscroll = Wrap.find_xscroll(curx, cw) if find
      @xscroll = curx if curx < @xscroll
      @xscroll = curx + cols - cw if curx + cols > @xscroll + cw
    end

    # Draw one visual row `[a, b)` of a line whose §…§ markers hide a ¦chain: cut the row
    # out of the styled line, delete the concealed chars from it (a single plain span when
    # highlighting is off), then h-scroll-slice and draw. The marker band + accented closing
    # § are over-painted afterwards by paint_bg_regions (concealment-aware). Only reached
    # when the line has conceal ranges; `[0, line.size)` — the whole line — without wrap.
    #
    # The conceal ranges are re-based onto the row before `Highlight.conceal` sees them:
    # that function indexes the LINE it is given, and the line it is given here is the row.
    private def draw_concealed_line(screen : Screen, cx0 : Int32, y : Int32, li : Int32,
                                    line : String, styled : Highlight::Windowed?,
                                    cr : Array({Int32, Int32}), cw : Int32,
                                    a : Int32 = 0, b : Int32 = -1) : Nil
      b = line.size if b < 0
      base = Highlight.slice_chars((styled ? styled_line(styled, li) : nil) || [Highlight::Span.new(line, Theme.text)], a, b)
      local = a == 0 ? cr : cr.compact_map do |(ra, rb)|
        lo = {ra, a}.max - a
        hi = {rb, b}.min - a
        lo < hi ? {lo, hi} : nil
      end
      cl = Highlight.conceal(base, local)
      cl = Highlight.slice_left(cl, @xscroll) if @xscroll > 0
      Highlight.draw(screen, cx0, y, cl, width: cw)
    end

    # The horizontally-scrolled per-line draw (only when @xscroll > 0): left-slice
    # the line by @xscroll display columns so the caret's neighbourhood is visible,
    # then reuse the normal drawers (which handle right truncation + the … ellipsis).
    private def draw_scrolled(screen : Screen, cx0 : Int32, y : Int32, li : Int32,
                              line : String, styled : Highlight::Windowed?, cw : Int32) : Nil
      if @reveal
        line = with_preedit(line) if li == @cy && !@preedit.empty?
        Highlight.draw(screen, cx0, y, Highlight.slice_left(Reveal.styled(line, false, cw + @xscroll), @xscroll), width: cw)
      elsif li == @cy && !@preedit.empty?
        cx = @cx.clamp(0, line.size)
        spans = Highlight::Line.new
        spans << Highlight::Span.new(line[0, cx], Theme.text) if cx > 0
        spans << Highlight::Span.new(@preedit, Theme.text, Attribute::Underline) unless @preedit.empty?
        suffix = line[cx..]
        spans << Highlight::Span.new(suffix, Theme.text) unless suffix.empty?
        Highlight.draw(screen, cx0, y, Highlight.slice_left(spans, @xscroll), width: cw)
      elsif styled && (sl = styled_line(styled, li))
        Highlight.draw(screen, cx0, y, Highlight.slice_left(sl, @xscroll), width: cw)
      else
        screen.text(cx0, y, Highlight.slice_left_text(line, @xscroll), Theme.text, width: cw)
      end
    end

    # A range assignment releases removed strings but keeps the array buffers.
    # After a large cut or an undone paste, copy only if more rows disappeared
    # than remain. This keeps the cost proportional to the removed span.
    private def trim_line_storage(old_size : Int32) : Nil
      return unless old_size - @lines.size > @lines.size
      @lines = @lines.dup
      @eols = @eols.dup
    end

    # Replacing the entire document transfers ownership of the old arrays to
    # the undo step. No edit can mutate them again until the step is popped.
    private def swap_document(text : String) : Nil
      lines, eols = TextArea.split_wire(text)
      remember_undo(UndoState.new(0, 0, @lines, @eols, @cy, @cx), true)
      @lines, @eols = lines, eols
    end

    private def push_selection_undo(*, force : Bool = true) : Nil
      if span = selection_range
        push_undo(span[0], span[2] - span[0] + 1)
      else
        push_undo(force: force)
      end
    end

    # Snapshot for undo, COALESCING a run of typing into one step.
    #
    # One snapshot per keystroke made ⌃Z a per-character rewind — five presses to take back
    # `HELLO` — and, worse, spent the whole 100-slot history on 100 characters: type two lines
    # and the state you actually wanted back had already been shifted off the bottom, silently
    # and with no way to reach it. Every GUI editor groups a typing run instead, and that is
    # what makes a bounded history usable rather than a rewind of the last two seconds.
    #
    # A run is consecutive `insert`s (a single printable character each) with the caret
    # advancing along ONE line: `@coalesce` names the {cy, cx} the next such insert must land
    # on. Anything else — a newline, a delete, a paste, an undo, an external edit, a caret
    # move, a run that reaches WORD_RUN characters — clears it and so opens a new step. The
    # boundary at a word break is deliberate: it keeps a long line from collapsing into one
    # all-or-nothing step, which is the other way this goes wrong.
    #
    # `force` is the caller's way of saying "this is a step of its own whatever came before"
    # — every edit path except `insert` passes it, since only typing coalesces.
    private def push_undo(first : Int32 = @cy, count : Int32 = 1, *, force : Bool = true) : Nil
      if !force && (co = @coalesce) && co == {@cy, @cx} && @coalesce_len < WORD_RUN
        @coalesce_len += 1
        return # inside the current run — the step already on the stack covers it
      end
      remember_undo(UndoState.new(first, @lines.size - count,
        @lines[first, count], @eols[first, count], @cy, @cx), force)
    end

    private def remember_undo(state : UndoState, force : Bool) : Nil
      @undo_stack << state
      UndoHistory.trim(@undo_stack)
      @redo_stack.clear
      @coalesce_len = force ? 0 : 1
      @coalesce = nil
    end

    # Longest run of typing folded into one undo step. Roughly a long word: past this a step
    # is big enough that taking it back wholesale is its own surprise.
    WORD_RUN = 40

    # Called by `insert` AFTER the character has landed: the run continues only if the very
    # next insert arrives at the caret this one left behind. A word break ends the run, so
    # `hello world` is two steps and not one.
    private def continue_run(ch : Char) : Nil
      @coalesce = ch.whitespace? ? nil : {@cy, @cx}
    end

    # Break the current typing run — the next `insert` starts a fresh undo step. Called from
    # every caret move and every non-typing edit; a no-op when no run is open.
    private def break_run : Nil
      @coalesce = nil
    end

    # Drop the undo history WITHOUT touching the text — for an owner that has decided this
    # buffer now holds a DIFFERENT document whose bytes happen to match the one it was already
    # holding (two issues with the same writeup, two empty ones most of all).
    #
    # `set_text` clears the stack as part of replacing the buffer, and for a long time that was
    # the only way a buffer changed hands, so no owner needed this. A skip-if-unchanged guard
    # in front of `set_text` (IssuesView#seed_notes) breaks that pairing on purpose — it keeps
    # the caret and the scroll — and it keeps the STACK with them. A stack left over from the
    # previous document then undoes edits that were never made to this one: undo on issue B
    # hands back issue A's text, now dirty against B and one save away from overwriting it.
    # Is there an edit to step back to? A buffer that reads empty may still hold one.
    def undoable? : Bool
      !@undo_stack.empty?
    end

    def redoable? : Bool
      !@redo_stack.empty?
    end

    def clear_undo : Nil
      @undo_stack.clear
      @redo_stack.clear
      break_run # whatever run was open belonged to the document being handed over
    end

    # False when there is no edit to take back.
    def undo : Bool
      travel(@undo_stack, @redo_stack)
    end

    # Put back the edit the last undo took. False when there is none.
    def redo : Bool
      travel(@redo_stack, @undo_stack)
    end

    # `LineEdit.history_action`'s answer, run.
    def step_history(step : Symbol) : Bool
      step == :redo ? redo : undo
    end

    private def travel(from : Array(UndoState), to : Array(UndoState)) : Bool
      return false unless state = from.pop?
      old_lines = @lines
      old_size = old_lines.size
      @lines, @eols, inverse = state.restore(@lines, @eols, @cy, @cx)
      to << inverse
      UndoHistory.trim(to)
      trim_line_storage(old_size) if @lines.same?(old_lines)
      @cy = state.cy.clamp(0, @lines.size - 1)
      @cx = state.cx.clamp(0, @lines[@cy].size)
      snap_cx_to_cluster(0) # the snapshot's line may differ from the one we clamp against
      @sel_anchor = nil     # the anchor names offsets in the buffer the undo just replaced
      # Whatever run was open belonged to the state just discarded: typing after a ⌃Z must
      # start a NEW step, or the next character would fold itself into the step it restored
      # and a second ⌃Z would take back more than the operator typed.
      break_run
      content_changed
      refresh_env_complete
      true
    end

    # --- `$ENV` autocomplete (opt-in) ----------------------------------------
    # Enable/disable the completion popup. Enabled editors get a live dropdown of
    # matching env vars while a `$partial` token is under the caret; disabled editors
    # keep @env_complete nil and every edit-path guard below short-circuits.
    def env_complete=(on : Bool) : Nil
      @env_complete = on ? (@env_complete || EnvComplete.new) : nil
      @env_peek = on ? (@env_peek || EnvPeek.new) : nil # the value peek rides the same opt-in
    end

    # Which namespaces this editor's bytes are actually RESOLVED against, defaulting to all of
    # them. Narrow it where a send path runs only one of the passes: an Authorize slot's overlay
    # headers go through `Env.expand_bindings_as` and nothing else, so an accepted `$ENV.UA`
    # there ships as seven literal bytes with no report, on every replay. The dropdown is what
    # offered it, so the dropdown is where the namespace is withheld — and the peek follows,
    # because a value shown under a token this path will not resolve is the same promise.
    #
    # Namespaced only: the bare grammar has ONE merged table (`Env.display_vars`) and no
    # namespace in its bytes, so there is nothing to filter there without moving the bare
    # contract.
    def env_complete_namespaces=(list : Array(Env::Namespace)) : Nil
      @env_complete_namespaces = list
      env_complete_close # the open list was built from the wider set
    end

    # The `$NAME`s that will NOT be substituted on send — see the ivar. Drops the styled
    # cache: the overlay it holds was built against the old answer, and nothing else in the
    # cache key (@edits, theme, Env.highlight_rev) moves when an owner re-seeds this.
    #
    # A hand-set list has no bytes behind it, so it also drops any EVIDENCE source: the set is
    # then exactly what the caller said, under whatever grammar is in force.
    def env_literal_names=(names : Set(String)) : Nil
      @env_literal_source = nil
      set_env_literal_names(names)
    end

    # The EVIDENCE BYTES the literal set is derived from (nil for a buffer with no provenance),
    # rather than a set computed once at seed time.
    #
    # `Env.literal_keys` reads the CURRENT grammar, so a set computed at seed time is only
    # correct until the operator flips `env.syntax` (Project tab `s`, Settings env card `s`).
    # After a namespaced→bare flip a captured `$id`'s literal key was the qualified `ENV.id`
    # while the painter asks about the bare `id`, so the token started painting — and
    # tooltipping — as a variable this buffer ships verbatim. Keeping the bytes and re-deriving
    # on `Env.highlight_rev` is what makes the answer follow the grammar; the bytes are the
    # SEED's, never the current buffer's, so a token the operator types afterwards is still
    # theirs.
    def env_literal_source=(wire : String?) : Nil
      @env_literal_source = wire
      @env_literal_rev = Env.highlight_rev
      set_env_literal_names(wire ? Env.literal_keys(wire) : Set(String).new)
    end

    private def set_env_literal_names(names : Set(String)) : Nil
      return if names == @env_literal_names
      @env_literal_names = names
      clear_highlight
    end

    # The literal set, re-derived from the evidence bytes when the grammar moved under it. Every
    # reader (the painter, both completers, the peek) goes through here — the staleness was one
    # `Settings.env_syntax=` away from any of them.
    #
    # Public for an owner whose SEND reads the same set (`InterceptView#edited_wire`): the tokens
    # the pane greys out as literal are then the ones the wire gets literally, by construction
    # rather than by two caches agreeing.
    def env_literal_names : Set(String)
      src = @env_literal_source
      return @env_literal_names unless src
      rev = Env.highlight_rev
      if @env_literal_rev != rev
        @env_literal_rev = rev
        set_env_literal_names(Env.literal_keys(src))
      end
      @env_literal_names
    end

    # Enable the chain tooltip (paired with @conceal_spans on the request editors).
    def chain_peek=(on : Bool) : Nil
      @chain_peek = on ? (@chain_peek || ChainPeek.new) : nil
    end

    # Per-frame feed: the chain of the §…§ marker under the caret, or nil when the caret
    # isn't in a marker at all. `""` is a marker WITHOUT a chain and still opens the tooltip
    # (as "no chain yet" + the hint) — that is the case where the operator has the least to
    # go on, so it is the one that most needs the affordance. The owner resolves it (it
    # knows the §-marker layout).
    def chain_peek_text=(chain : String?) : Nil
      @chain_peek_text = chain
    end

    # The right-aligned commands on the chain tooltip's row.
    def chain_peek_hint=(hint : HintRow) : Nil
      @chain_peek_hint = hint
    end

    def env_completing? : Bool
      (ec = @env_complete) ? ec.open? : false
    end

    def env_complete_close : Nil
      @env_complete.try(&.close)
    end

    # While the popup owns the keyboard: Tab/↵ accept, ↑/↓ (+ Shift-Tab) move the
    # selection, Esc closes. Returns true when consumed (the caller stops routing the key).
    def handle_env_complete_key(ev : Termisu::Event::Key) : Bool
      ec = @env_complete
      return false unless ec && ec.open?
      key = ev.key
      case
      when key.tab?, key.enter?   then env_accept(ec)
      when key.up?, key.back_tab? then ec.move(-1)
      when key.down?              then ec.move(1)
      when key.escape?            then ec.close
      else
        # Every other key falls through to the editor, which re-derives the rows from the text
        # after the edit — except the `.` that finishes a namespace row.
        return false unless env_dot_accepts?(ec, ev)
        env_accept(ec)
      end
      true
    end

    # Does a typed `.` mean "take the selected row"? Only over a NAMESPACE row — it is the
    # character that row's own label ends with, so typing it says "that one" exactly as ↹ does,
    # while over a token row a dot is literal text the editor must receive.
    #
    # And only once the operator has typed part of the namespace. On a bare `$` the popup opens
    # on the first opener, so `$.` — a dollar and a full stop in ordinary text (a price, a shell
    # `$.`) — came out as `$ENV.`: a token nobody asked for, in bytes about to be sent, from two
    # characters that mean nothing together. `$E.` still completes.
    private def env_dot_accepts?(ec : EnvComplete, ev : Termisu::Event::Key) : Bool
      return false unless ec.selected_kind == :ns
      return false if ev.ctrl? || ev.alt?
      return false unless (ev.char || ev.key.to_char) == '.'
      env_ns_partial_typed?
    end

    # Has the operator typed any of the namespace themselves (`$E|`), or is the caret still on a
    # bare sigil (`$|`) with the popup merely showing what could follow? Re-derives the token
    # through the SAME walk the rows came from, so the two cannot disagree about the partial.
    private def env_ns_partial_typed? : Bool
      prefix = Settings.env_prefix
      return false if prefix.empty?
      line = @lines[@cy]? || return false
      tok = env_caret_token(line, @cx.clamp(0, line.size), Settings.env_syntax, prefix)
      return false unless tok
      !tok.partial.empty?
    end

    private def env_accept(ec : EnvComplete) : Nil
      push_undo
      line = @lines[@cy]
      newline, ncx, reopen = ec.accept(line, @cx.clamp(0, line.size))
      @lines[@cy] = newline
      @cx = ncx.clamp(0, newline.size)
      snap_cx_to_cluster(1) # the expansion's tail can merge with the text it was spliced into
      content_changed
      # A NAMESPACE row is half a reference: refresh onto its names rather than closing, so
      # `$E` ↹ ↹ reaches `$ENV.HOST` without the operator having to reopen the popup by hand.
      # `refresh` closes it itself when the namespace has nothing left to offer.
      reopen ? refresh_env_complete : ec.close
    end

    # One token under the caret, as the dropdown AND the peek both read it — there used to be
    # two near-identical walks here and they disagreed the moment the grammar grew a second
    # stage.
    #
    #   * `sigil`      — char offset of the prefix sigil (the left edge a completion replaces)
    #   * `ns`         — the namespace ALREADY in the bytes (`$ENV.HO|ST`), else nil
    #   * `partial`    — what is typed left of the caret in the current segment
    #   * `full_name`  — that whole segment, caret to either edge (what a peek resolves)
    #   * `run_end`    — end of the identifier run the caret is in
    #   * `token_end`  — end of the whole reference, `.NAME` tail included
    #   * `dot_follows` — a structural `.` sits at `run_end` (a namespace row must eat it)
    record EnvCaret, sigil : Int32, ns : Env::Namespace?, partial : String, full_name : String,
      run_end : Int32, token_end : Int32, dot_follows : Bool

    # The env token the caret sits in, or nil when it sits in none.
    #
    # `.` is deliberately NOT a key character (`env_key_tail?` is untouched): it is STRUCTURE
    # in `$ENV.HOST`, not part of either half, so it is crossed here explicitly. Folding it
    # into the key run would make `a.b` and a dotted URL path look like token material and
    # would let a name swallow the namespace in front of it.
    private def env_caret_token(line : String, cx : Int32, syntax : Env::Syntax,
                                prefix : String) : EnvCaret?
      return nil if prefix.empty?
      plen = prefix.size
      ks = cx
      while ks > 0 && env_key_tail?(line[ks - 1])
        ks -= 1
      end
      # STAGE B — the caret is in the NAME half of a `$NS.NAME`: the char before the run is
      # the dot, the uppercase run before THAT parses as a namespace, and the sigil sits in
      # front of it. Only then; `$X.TO` and `$BIND.A.B`'s `.B` fall through and complete
      # nothing, which is what an operator typing an ordinary dotted value expects.
      if syntax.namespaced? && ks > 0 && line[ks - 1] == '.'
        ns_end = ks - 1
        ns_start = ns_end
        while ns_start > 0 && env_ns_char?(line[ns_start - 1])
          ns_start -= 1
        end
        if ns_start < ns_end && (ns = Env::Namespace.parse?(line[ns_start...ns_end])) &&
           ns_start - plen >= 0 && line[(ns_start - plen)...ns_start] == prefix &&
           live_sigil?(line, ns_start - plen, plen, prefix, syntax)
          ke = cx
          while ke < line.size && env_key_tail?(line[ke])
            ke += 1
          end
          return EnvCaret.new(ns_start - plen, ns, line[ks...cx], line[ks...ke], ke, ke,
            ke < line.size && line[ke] == '.')
        end
      end
      # STAGE A — a bare run behind the sigil: `$TO`, `$E`, a fully-typed `$SESSION`, or the
      # NAMESPACE run of a `$ENV.HOST` whose name the caret has not reached yet.
      return nil unless ks - plen >= 0 && line[(ks - plen)...ks] == prefix &&
                        live_sigil?(line, ks - plen, plen, prefix, syntax)
      run_end = cx
      while run_end < line.size && env_key_tail?(line[run_end])
        run_end += 1
      end
      dot = run_end < line.size && line[run_end] == '.'
      # A token row offered from inside the namespace run replaces the `.NAME` tail too —
      # otherwise accepting `$ENV.HOST` over `$EN|V.TOKEN` would leave `.TOKEN` behind it.
      token_end = run_end
      if syntax.namespaced? && dot && Env::Namespace.parse?(line[ks...run_end])
        token_end = run_end + 1
        while token_end < line.size && env_key_tail?(line[token_end])
          token_end += 1
        end
      end
      EnvCaret.new(ks - plen, nil, line[ks...cx], line[ks...run_end], run_end, token_end, dot)
    end

    # Is the sigil at `sigil` the one a PASS would read as opening a reference — or is it half
    # of an escape?
    #
    # Both stages above find a sigil by looking ONE character back, and `$` is a character that
    # can precede itself: for `Host: $$ENV.HOST` the second sigil satisfied that test, so the
    # peek printed the value and the dropdown opened while `Env.regions` painted the whole span
    # as a non-token and the wire carried the literal `$ENV.HOST`. Display promising a
    # substitution the send path does not make is the one thing this editor must never do.
    #
    # A single "is the previous character a sigil?" test is not enough, because the answer is
    # decided by the RUN of sigils in front of the candidate and the two grammars consume that
    # run differently (`Env.read_token_at`'s decision table, cross-checked against `Env.regions`
    # in the spec):
    #
    #   * NAMESPACED — the escape is the whole `$$ENV.NAME`, so the sigil directly in front of a
    #     namespace run always swallows it: `$$ENV.X` and `$$$ENV.X` both reach the wire as
    #     literal text and neither carries a reference. Any preceding sigil ⇒ not live.
    #   * BARE — the escape is the PAIR `$$`, consumed as a unit with nothing behind it read, so
    #     an EVEN run leaves the candidate live (`$$$HOST` really does expand, and the painter
    #     paints it) and an odd one makes it the escape's second half (`$$HOST` — the
    #     pre-existing hole this closes).
    private def live_sigil?(line : String, sigil : Int32, plen : Int32, prefix : String,
                            syntax : Env::Syntax) : Bool
      run = 0
      at = sigil - plen
      while at >= 0 && line[at...(at + plen)] == prefix
        run += 1
        at -= plen
      end
      syntax.namespaced? ? run.zero? : run.even?
    end

    # Recompute the row set for the token the caret sits in. Closes when there's no token, no
    # rows to offer, or the sole row is already fully typed. Called after every insert-mode
    # edit; a cheap no-op when disabled.
    private def refresh_env_complete : Nil
      ec = @env_complete
      return unless ec
      prefix = Settings.env_prefix
      return ec.close if prefix.empty?
      syntax = Settings.env_syntax
      line = @lines[@cy]
      cx = @cx.clamp(0, line.size)
      tok = env_caret_token(line, cx, syntax, prefix)
      return ec.close unless tok
      # A non-empty partial must start with a valid key head — `$1` etc. never expand.
      return ec.close if !tok.partial.empty? && !env_key_head?(tok.partial[0])
      matches = syntax.bare? ? bare_env_matches(tok, prefix) : namespaced_env_matches(tok, prefix)
      # Auto-close on the SOLE row that is already written out in full. Compared against the
      # typed token text rather than the partial, because a row's `insert` is a whole spelling
      # (`$BIND.SESSION`) and a partial is only the tail of one: comparing the two would keep
      # the popup up forever on a token that is finished, and in bare mode would never match.
      if matches.empty? || (matches.size == 1 && matches[0].label == line[tok.sigil...cx])
        ec.close
      else
        ec.set(matches, tok.sigil)
      end
    end

    # BARE mode: one flat list of names out of the single display table — what shipped.
    private def bare_env_matches(tok : EnvCaret, prefix : String) : Array(EnvComplete::Match)
      rows_out = [] of EnvComplete::Match
      # `declared` is read ONCE here, not per candidate row: it takes the binding table's mutex.
      declared = Env.declared_bindings
      vars = bare_env_candidates(declared)
      return rows_out if vars.empty?
      bind_only = !@env_complete_namespaces.includes?(Env::Namespace::Env)
      pl = tok.partial.downcase
      vars.keys
        .select { |k| !env_literal_names.includes?(k) } # offering one would promise a substitution this buffer won't make
        .select { |k| pl.empty? || k.downcase.starts_with?(pl) }
        .sort!
        .first(40)
        .each do |k|
          spelled = Env.spell(k, Env::Namespace::Env, Env::Syntax::Bare, prefix)
          rows_out << EnvComplete::Match.new(:token, spelled,
            env_value_preview(vars[k], bind_only || declared.includes?(k)), tok.token_end)
        end
      rows_out
    end

    # What a BARE-mode `$NAME` may complete to, and what a bare-mode peek may answer for.
    #
    # `display_vars` normally — a bound `$SESSION` completes beside the env vars, one syntax and
    # one dropdown. But an editor whose send path runs only ONE of the passes
    # (`env_complete_namespaces=`) must not be offered the other's names in either grammar: an
    # Authorize identity's overlay headers are resolved by `Env.expand_bindings_as` and by
    # nothing else, so a `$UA` taken from the env layer goes out as four literal bytes on every
    # replay, silently. Namespaced mode withholds the namespace; bare mode has no namespace in
    # the bytes to withhold, so it withholds the NAMES.
    #
    # Bind-only is the binding names: bound, plus DECLARED-but-not-yet-bound — an identity is
    # usually written before the first replay has filled the table, and `$SESSION` has to be
    # typeable there (a declared name carries no value, so it gets no preview, which is the same
    # answer the painter gives).
    private def bare_env_candidates(declared : Array(String)) : Hash(String, String)
      ns = @env_complete_namespaces
      # The default (every namespace) keeps the merged table it always had, byte for byte.
      return Env.display_vars if ns.size == Env::Namespace.values.size
      out = {} of String => String
      Env.vars_for(Env::Namespace::Env).each { |name, value| out[name] = value } if ns.includes?(Env::Namespace::Env)
      if ns.includes?(Env::Namespace::Bind)
        declared.each { |name| out[name] = out[name]? || "" }
        Env.vars_for(Env::Namespace::Bind).each { |name, value| out[name] = value }
      end
      out
    end

    # NAMESPACED mode, two stages in one refresh.
    #
    # With the namespace already in the bytes (`$ENV.TO`) only that namespace's names are
    # offered — the operator has said which table they mean. Otherwise the namespace OPENERS
    # come first (in enum order, so the list does not reshuffle as vars are added) and then
    # every name flattened, so `$TO` stays exactly the keystrokes bare mode needed: no
    # namespace label starts with `TO`, so the two token rows are the whole list.
    private def namespaced_env_matches(tok : EnvCaret, prefix : String) : Array(EnvComplete::Match)
      rows_out = [] of EnvComplete::Match
      syntax = Env::Syntax::Namespaced
      pl = tok.partial.downcase
      # Each namespace's table read ONCE per refresh: `vars_for(Bind)` takes the binding
      # layer's mutex, and reading it per candidate row put the dropdown in contention with
      # the send path on every keystroke.
      #
      # A namespace this editor's send path does NOT resolve is absent from the map entirely, so
      # neither stage can offer it: no opener, no flattened name, and nothing for an already
      # typed `$ENV.` to filter (see `env_complete_namespaces=`).
      tables = {} of Env::Namespace => Hash(String, String)
      Env::Namespace.each do |ns|
        next unless @env_complete_namespaces.includes?(ns)
        # GEN has no stable value table: these strings are send-time format hints, which makes
        # the popup useful without minting a nonce merely because the operator typed `$G`.
        tables[ns] = ns.gen? ? Env::GENERATOR_HINTS : Env.vars_for(ns)
      end
      if fixed = tok.ns
        if table = tables[fixed]?
          append_env_token_rows(rows_out, {fixed => table}, pl, tok.token_end, prefix, syntax)
        end
        return rows_out
      end
      # A namespace opener. An EMPTY namespace gets no row: it would insert a prefix the
      # second stage then has nothing to offer for, which reads as a broken dropdown rather
      # than as "nothing is bound yet".
      Env::Namespace.each do |ns|
        table = tables[ns]?
        next if table.nil? || table.empty?
        next unless pl.empty? || ns.label.downcase.starts_with?(pl)
        spelled = Env.input_hint(ns, syntax, prefix)
        rows_out << EnvComplete::Match.new(:ns, spelled,
          "#{ns.description} · #{table.size}", tok.run_end + (tok.dot_follows ? 1 : 0))
      end
      # The fixed generators would otherwise fill the eight-row viewport on a bare `$` and
      # push the operator's own ENV/BIND names below the fold. Their `$GEN.` opener is enough
      # at that stage; typing any name prefix (`$U`) still searches them directly.
      append_env_token_rows(rows_out, tables, pl, tok.token_end, prefix, syntax,
        include_generators: !pl.empty?)
      rows_out
    end

    # The token rows for `tables`, filtered by `pl`, sorted by {name, namespace} so the same
    # name in two namespaces lands adjacent, and capped — the cap is on TOKEN rows only, so a
    # long var list can never push the namespace openers off the list.
    private def append_env_token_rows(rows_out : Array(EnvComplete::Match),
                                      tables : Hash(Env::Namespace, Hash(String, String)),
                                      pl : String, replace_end : Int32, prefix : String,
                                      syntax : Env::Syntax,
                                      include_generators : Bool = true) : Nil
      rows = [] of {String, Env::Namespace}
      tables.each do |ns, table|
        next if ns.gen? && !include_generators
        table.each_key do |name|
          # The QUALIFIED key: a `$id` the capture arrived with is literal in THIS buffer, and
          # a set keyed by bare name alone would also withhold the other namespace's `id`.
          next if env_literal_names.includes?(Env.qualify(ns, name))
          next unless pl.empty? || name.downcase.starts_with?(pl)
          rows << {name, ns}
        end
      end
      rows.sort_by! { |row| {row[0], row[1].label} }
      rows.first(40).each do |row|
        name, ns = row
        spelled = Env.spell(name, ns, syntax, prefix)
        hint = ns.gen? ? tables[ns][name] : env_value_preview(tables[ns][name]? || "", ns.secret?)
        rows_out << EnvComplete::Match.new(:token, spelled,
          hint, replace_end)
      end
    end

    private def env_key_head?(c : Char) : Bool
      c.ascii_letter? || c == '_'
    end

    private def env_key_tail?(c : Char) : Bool
      c.ascii_alphanumeric? || c == '_'
    end

    # The namespace run's alphabet. UPPERCASE only, so `$env.x` is not a token and the
    # spelling an operator reads is the spelling gori resolves (see `Env::Namespace`).
    private def env_ns_char?(c : Char) : Bool
      'A' <= c <= 'Z'
    end

    # A one-line, whitespace-collapsed, length-capped value hint for the dropdown row.
    #
    # A BINDING is masked and an env var is not, and the difference is deliberate. An env
    # var is what the operator typed, and the Project tab's ENV pane shows it in plaintext
    # two tabs over — hiding it here would be theatre. A binding value came off the wire, is
    # never printed anywhere else in gori, and is usually a credential; the length-capped
    # form showed its first 19 characters, which is right for `$HOST` and wrong for a
    # session cookie. `mask_preview` shows enough to tell two tokens apart and no more.
    private def env_value_preview(v : String, masked : Bool = false) : String
      return Bindings.mask_preview(v) if masked
      # This string is NOT guaranteed valid UTF-8: a binding value came off the wire, and an
      # env var can be set from argv (`gori run project env set`). PCRE2 RAISES on such a
      # subject rather than failing to match, and this runs on the render path, where there
      # is no rescue between here and `Runner#run` — so one bound response byte took the TUI
      # down while the operator was typing a `$KEY`.
      #
      # SCRUBBED, not refused, because unlike `searchable?` above the result is display-only
      # and never written back into the buffer — the same split `fuzz/matcher.cr` takes. The
      # `valid_encoding?` guard keeps the common path allocation-free (scrub always rebuilds).
      s = (v.valid_encoding? ? v : v.scrub).gsub(/\s+/, " ").strip
      s.size > 20 ? "#{s[0, 19]}…" : s
    end

    # The COMPLETE, REGISTERED env token the caret currently sits inside (or immediately
    # after), as {spelled label, value-preview} — for the value peek. Shares `env_caret_token`
    # with the dropdown, so the two can never disagree about where a token starts. nil when
    # the caret isn't on a token OR the name isn't registered — an unknown `$word` (e.g. a
    # literal `$` typed during testing) is just text, no peek.
    private def env_token_at_cursor : {String, String}?
      prefix = Settings.env_prefix
      return nil if prefix.empty?
      line = @lines[@cy]?
      return nil unless line
      syntax = Settings.env_syntax
      cx = @cx.clamp(0, line.size)
      tok = env_caret_token(line, cx, syntax, prefix) || return nil
      name = tok.full_name
      # A valid identifier: non-empty and starting with a key head (`$1` never expands).
      return nil if name.empty? || !env_key_head?(name[0])
      if syntax.bare?
        # A name the OWNER will ship literally gets no peek, for the same reason an
        # unregistered one doesn't: on this buffer it is not a variable reference. An evidence
        # tab used to tooltip the resolved secret under a `$TOKEN` the send path then wrote to
        # the socket as six literal bytes.
        return nil if env_literal_names.includes?(name)
        # `display_vars`: the peek is the operator's answer to "is my `$SESSION` bound, and to
        # what?" in the editor where they are writing the token — Repeater, Fuzzer, Intercept —
        # with no new surface at all. A declared-but-UNBOUND name has no value and so gets no
        # peek, which is the same answer the painter gives (it stays `env_unknown`).
        #
        # The table is the one the DROPDOWN offers from (`bare_env_candidates`), narrowed for an
        # editor whose send path runs only one pass: a value shown under a token this path will
        # not resolve is the same false promise the offer was.
        declared = Env.declared_bindings
        val = bare_env_candidates(declared)[name]?
        return nil unless val # unregistered → just a literal string, not an env reference
        # A DECLARED-but-unbound name is padded into that table with no value, so the dropdown
        # can offer it before the first replay; "no value" is what the painter says about it too.
        return nil if val.empty? && declared.includes?(name)
        return {Env.spell(name, Env::Namespace::Env, syntax, prefix),
                env_value_preview(val, declared.includes?(name))}
      end
      # NAMESPACED: the namespace has to be in the BYTES. A caret in the `ENV` run of
      # `$ENV.HOST` is not on a reference yet, and answering from one table or the other there
      # would be guessing at which of two secrets the operator is pointing at.
      ns = tok.ns || return nil
      # A namespace this editor's send path does not run is not a reference HERE, whatever the
      # table holds — the same answer the dropdown gives (`env_complete_namespaces=`).
      return nil unless @env_complete_namespaces.includes?(ns)
      return nil if env_literal_names.includes?(Env.qualify(ns, name))
      if ns.gen?
        hint = Env.generator_hint?(name) || return nil
        # A generator that cannot mint says why instead (`$GEN.TOTP` with no secret). Never a
        # minted value: a peek is not a send.
        return {Env.spell(name, ns, syntax, prefix), Env.generator_refusal(name) || hint}
      end
      val = Env.vars_for(ns)[name]?
      return nil unless val
      # Masked per NAMESPACE rather than per name: a BIND value came off the wire, whatever
      # its rule's current state (see `Env::Namespace#secret?`).
      {Env.spell(name, ns, syntax, prefix), env_value_preview(val, ns.secret?)}
    end
  end
end
