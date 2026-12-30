require "./screen"
require "./theme"
require "./frame"
require "./traffic_empty_state"
require "./text_area"
require "./input_mode"
require "./autosave"
require "./text_read_state"
require "./gutter"
require "../store"
require "../notes"
require "../settings"
require "../repeater/subtab_filter"
require "./subtab_clone"
require "./subtab_marks"

module Gori::Tui
  # The Notes tab (DESIGN.md §6: notes/report — the running scratchpad/report).
  # Multiple free-form, per-project documents kept as sub-tabs (like Repeater):
  # `^N` opens a new note, `^W` closes the current one, `^1-9` switches. Each
  # note defaults to READ (navigate/select/copy); i/↵ enters INS to type. The whole set
  # is persisted in the project's settings KV as JSON (key "notes.docs") and
  # saved when typing pauses (`autosave`) and when you leave the editor.
  #
  # Backward compatibility: a project written by the single-note build stored a
  # plain-text document under the key "notes". On first load (when "notes.docs"
  # is absent) that legacy value is migrated into the first note; the new JSON
  # key is written on the next save (the legacy key is left untouched, harmless).
  class NotesView
    DOCS_KEY = Notes::DOCS_KEY # JSON {"cur":Int32, "notes":[String, ...]}

    # One note document: a title is derived from its first line with text, Markdown
    # heading marker removed (`Notes.title`), so
    # there's no separate rename mode — the tab label tracks what you type.
    class Note
      include SubtabRef # a sub-tab strip may hold a mark on this note (#683)

      property id : Int64
      # `edits` as of the last load or save: the two agree while the text is the stored one.
      property saved_edits : Int32?
      # The editor, built on first use, and until then the text it will hold. A project can
      # carry far more notes than a session opens, and an editor is a String for every line.
      @area : TextArea?
      @text : String
      @replaced = 0   # texts taken on before the editor existed
      @open_edits = 0 # the editor's own counter when it was built
      @label_edits = -1
      @label : String?
      @chip : {Int32, Int32, String}?
      @blank_edits = -1
      @blank = true

      @hit = false
      @hit_edits = -1
      @hit_filter : Repeater::SubtabFilter?

      def initialize(@id : Int64, @text : String = "")
      end

      def area : TextArea
        @area || open_editor
      end

      private def open_editor : TextArea
        ed = TextArea.new(@text)
        # Soft wrap, like every other reading surface in the tree (the Repeater's request pane,
        # the History detail, the Fuzzer template). A note is prose — a paragraph typed as one
        # logical line is the NORMAL case here, not the exception — so the `follow_x` sideways
        # pan this used to carry hid all but one screenful of nearly every note it held.
        ed.wrap = true
        ed.word_wrap = true
        @text = ""
        @open_edits = ed.edits
        @area = ed
      end

      # Moves whenever the text does, and not when the editor is built.
      def edits : Int32
        @replaced + (@area.try { |ed| ed.edits - @open_edits } || 0)
      end

      # The text as the editor holds it: LF line ends.
      def text : String
        @area.try(&.text) || TextArea.normalize_lf(@text)
      end

      def text=(text : String) : Nil
        if ed = @area
          ed.set_text(text)
        else
          @text = text
          @replaced += 1
        end
      end

      # Sub-tab label: the note's title (`Notes.title` — first line with text, trimmed,
      # with any Markdown heading marker dropped) truncated
      # to the chip width, else a positional fallback so empty notes are still
      # addressable. The title rule itself lives in `Notes.title` — the single
      # source of truth the CLI listing reads too, so labels can't drift.
      #
      # Read off the editor's lines, not `text`: the strip calls this for every chip
      # several times a frame, and `text` joins the whole note to read its first line.
      def label(idx : Int32) : String
        # Cache only the clipped title. The fallback index can change on
        # a peer reload without a corresponding editor change.
        if @label_edits != edits
          title = (ed = @area) ? Notes.title(ed.each_line) : Notes.title(@text)
          @label = title.try { |t| Notes.title_preview(t, Chrome::SUBTAB_LABEL_MAX) }
          @label_edits = edits
        end
        @label || "note #{idx + 1}"
      end

      # The strip requests numbered labels several times per frame.
      # Reordering notes changes the number even without an edit.
      def subtab_label(idx : Int32) : String
        version = edits
        if (chip = @chip) && chip[0] == idx && chip[1] == version
          return chip[2]
        end
        text = "#{idx + 1}:#{label(idx)}"
        @chip = {idx, version, text}
        text
      end

      # Whether this note passes `filter`, asked again only for another filter or after an
      # edit: the strip asks several times a frame, and the subject is the whole text.
      def passes?(filter : Repeater::SubtabFilter, & : -> Repeater::SubtabFilter::Subject) : Bool
        unless @hit_edits == edits && @hit_filter.same?(filter)
          @hit = filter.matches?(yield)
          @hit_edits = edits
          @hit_filter = filter
        end
        @hit
      end

      # Count the LF separators too, without joining an oversized editor
      # just to rule it out of the closed-note history.
      def fits?(limit : Int32) : Bool
        return TextArea.normalized_lf_fits?(@text, limit) unless ed = @area
        remaining = limit - (ed.line_count - 1)
        ed.each_line.each do |line|
          return false if line.bytesize > remaining
          remaining -= line.bytesize
        end
        true
      end

      def blank? : Bool
        if @blank_edits != edits
          @blank = (ed = @area) ? ed.first_nonblank_line.nil? : @text.blank?
          @blank_edits = edits
        end
        @blank
      end
    end

    # Unsaved local edits — the Runner consults this so a cross-session reload never
    # clobbers in-progress typing (focus alone is insufficient: Tab / tab-switch /
    # sub-tab-switch leave the buffer dirty without saving).
    getter? dirty : Bool
    getter saved_copy_count : Int32 = 0
    getter kept_count : Int32 = 0

    def initialize
      @notes = [Note.new(1_i64)] of Note # never empty — always at least one note to type into
      @current = 0
      @next_id = 2_i64
      @dirty = false
      @edit_rev = 0                 # moves with every edit (see `touch`)
      @saved_rev = 0                # `@edit_rev` as of the last committed save
      @cur_moved = false            # the active note changed since the last save (not an edit: see `switch_note`)
      @link_preview = ""            # resolved first-link line for the bottom strip (set by controller)
      @link_preview_note = 0_i64    # the note it was resolved for; 0 = none yet
      @deleted_ids = Set(Int64).new # notes closed this session — so a merge-on-save doesn't resurrect them
      # Ids this session MINTED that no committed document has carried yet. A note in here
      # exists only in memory, so closing it can drop its `entity_links` on the spot: there is
      # no write for the store to refuse and nothing on disk to bring the note back. Every
      # OTHER note's links wait for `Notes.save`'s post-commit cleanup, which is what keeps a
      # refused save from destroying the evidence of a note that is still there.
      @unpersisted = Set(Int64).new
      # Each note's text as this session last knew it to be PERSISTED (LF-normalized, as the
      # buffer is): set by a merge from the store and by a committed save, per note. A save
      # sends only the notes whose buffer differs from this, or that have none (new here).
      # Sending every loaded note let an untouched one count as "an edit that wins" in
      # `Notes.merge`, and since `reload` is skipped while dirty, that copy is stale exactly
      # when a peer wrote during an edit: the save reverted the peer's note (#1415).
      #
      # The ctor's placeholder note starts with an empty baseline. Its id is the literal 1, which
      # a real note can hold (`Notes.create` mints it), so a save made before any merge — the
      # startup reload failed, and another tab writes a note — must not send it as an edit that
      # empties that note. Typed into, it differs from "" and is sent like any other.
      @baseline = {1_i64 => ""}
      @saved_texts = {} of Int64 => String
      @mode = InputMode::Read
      @read = TextReadState.new
      # The document row and, only on fallback, the legacy row last merged — see
      # `reload`. nil until the first merge, and after a save whose document is not exactly the
      # list on screen: the next reload has to merge that one.
      @merged_raw = nil.as(MergedRows?)
      # `Store#edit_mark` as of the last look at the row.
      @merged_mark = nil.as({Int32, Int64, Int64}?)
      # The document row this session last read or committed, with what it parses to.
      @known = nil.as({String, Notes::Doc}?)
      @filter_query = ""
      @filter = Repeater::SubtabFilter.parse("")
    end

    # Allocate a cross-session-unique note id. A random 63-bit id (not a shared
    # per-doc counter) means a SECOND TUI session on the same project can't hand out
    # the same id for a DIFFERENT new note — which the merge would otherwise mistake
    # for an edit of ours and drop one note's content. Collision is astronomically
    # unlikely for any realistic note count.
    private def alloc_note_id : Int64
      id = Random::Secure.rand(1_i64..0x7fff_ffff_ffff_ffff_i64)
      @next_id = {@next_id, id &+ 1}.max
      @unpersisted << id
      id
    end

    # Was this id minted here and never carried by a committed document? Only such a note may
    # have its links dropped at close — see `@unpersisted`. The ctor's own first note is NOT in
    # the set: its id is the literal 1, which a project written by `Notes.create` really can
    # hold, so it must never authorise a delete against somebody else's note.
    def unpersisted?(id : Int64) : Bool
      @unpersisted.includes?(id)
    end

    getter link_preview : String

    def link_preview=(s : String) : Nil
      set_link_preview(s, current_note_id)
    end

    # `note_id` is the note the line was resolved for, which is not always the current one
    # (the links overlay refreshes its owner). Stamping the current note instead would mark
    # another note's line as fresh.
    def set_link_preview(s : String, note_id : Int64) : Nil
      @link_preview = s
      @link_preview_note = note_id
    end

    # Whether the preview was resolved for a note other than the one now showing. It is ONE
    # string for the view, so whoever draws it asks this first (`NotesController#render_body`).
    def link_preview_stale? : Bool
      @link_preview_note != current_note_id
    end

    # Stable id of the active note (for entity_links owner_id).
    def current_note_id : Int64
      current.id
    end

    # A view-only store has no writer edit_mark. Reuse the comparison
    # of the document on unchanged polls, still checking any legacy row.
    private struct MergedRows
      @check : Store::SettingCheck
      getter legacy : String?

      def initialize(raw : String?, @legacy : String?, @fallback : Bool)
        @check = Store::SettingCheck.new(Notes::DOCS_KEY, raw)
      end

      def raw : String?
        @check.value
      end

      def unchanged?(store : Store) : Bool
        store.setting_is?(@check) && (!@fallback || store.setting_is?(Notes::LEGACY_KEY, @legacy))
      end
    end

    # Load / soft-merge from the store. Re-entering the tab and data_version polls
    # refresh peer changes WITHOUT rebuilding every TextArea when a note's text is
    # unchanged — that preserves caret, scroll, and read-mode selection across
    # capture/ui_state writes that falsely look like "external" commits.
    # Dirty buffers are never touched (caller should also skip when dirty).
    #
    # Returns early when the stored rows are byte-for-byte the ones the list was last merged
    # from: re-merging them would change nothing — `soft_merge_from` keeps every unchanged note
    # as it is — and it is not cheap. This runs on every data_version tick while the tab is up
    # (~1.3x a second during capture, every ~3 s idle), and the merge JSON-parses the whole set.
    # The shortcut holds because the list only
    # leaves "merged from `@merged_raw`" through a local change, which sets `@dirty` (and so
    # returns above) until a save — and a save answers for `@merged_raw` itself (`apply_save`).
    #
    # The comparison runs in SQLite (`setting_is?`), so an unchanged set is not even copied
    # out of the store — and not at all while the only commits were captured traffic.
    def reload(store : Store) : Nil
      return if @dirty
      mark = store.edit_mark # before the rows it vouches for
      return if merged_already?(store, mark)
      raw = store.setting(Notes::DOCS_KEY)
      doc = raw.try { |value| (known = @known) && known[0] == value ? known[1] : Notes.parse(value) }
      @known = raw && doc ? {raw, doc} : nil
      legacy = store.setting(Notes::LEGACY_KEY) unless doc
      # The startup placeholder can share id 1 with a stored note. Preserve our selection
      # only once this view has loaded or saved that note.
      id = @notes[@current].id
      soft_merge_from(doc || Notes.doc_from(nil, legacy), @saved_texts.has_key?(id) ? id : nil)
      @merged_raw = MergedRows.new(raw, legacy, doc.nil?)
      @merged_mark = mark
    end

    # Whether the stored rows are still the ones the list was merged from.
    private def merged_already?(store : Store, mark : {Int32, Int64, Int64}?) : Bool
      return false unless merged = @merged_raw
      return true if mark && mark == @merged_mark
      return false unless merged.unchanged?(store)
      @merged_mark = mark
      true
    end

    # Apply a loaded Doc onto the live note list by stable note id.
    private def soft_merge_from(doc : Notes::Doc, cur_id : Int64?) : Nil
      by_id = Hash(Int64, Note).new(initial_capacity: @notes.size > 8 ? @notes.size : 0)
      @notes.each { |n| by_id[n.id] = n }

      merged = Array(Note).new(doc.notes.size)
      # Reuse the stored String when it is already LF. Normalizing once
      # also lets a CRLF-only change keep the editor, its caret and undo.
      baseline = Hash(Int64, String).new(initial_capacity: doc.notes.size > 8 ? doc.notes.size : 0)
      doc.notes.each do |e|
        # The saved bytes describe the baseline, even when an open
        # editor has since changed. Avoid normalizing every CRLF note
        # again when a peer edited just one of them.
        text = TextArea.normalize_lf(e.text) do
          @baseline[e.id]? if @saved_texts[e.id]? == e.text
        end
        if existing = by_id[e.id]?
          existing.text = e.text unless note_text(existing) == text
          note = existing
        else
          note = Note.new(e.id, e.text)
        end
        note.saved_edits = note.edits
        merged << note
        baseline[e.id] = text
      end
      # A clean reload replaces all local placeholders. Never retain their
      # random IDs across a sequence of empty project snapshots.
      @unpersisted.clear
      if merged.empty?
        merged << Note.new(alloc_note_id)
      end

      # Keep the active note by id when it still exists; else fall back to persisted cur.
      @notes = merged
      @current =
        if cur_id && (idx = @notes.index { |n| n.id == cur_id })
          idx
        else
          doc.cur.clamp(0, @notes.size - 1)
        end
      @next_id = {@next_id, doc.next_id}.max
      @baseline = baseline
      @saved_texts = doc.notes.to_h { |entry| {entry.id, entry.text} }
      @dirty = false
      # Leave @mode alone — soft merge must not force READ. `@read` is left alone too, and
      # that is right for BOTH branches above only because of `TextReadState#bind`: the skip
      # keeps the same buffer at the same revision, so the band survives; the `set_text`
      # moves the editor's `edits`, so the band — whose anchor indexed the text that was just
      # replaced — is dropped the next time the state is asked anything (#1123 in Issues).
    end

    def count : Int32
      @notes.size
    end

    # The active sub-tab index — read by the Runner's arrow-key sub-tab navigation.
    def current_index : Int32
      @current
    end

    # The `Note` behind chip `idx` — the sub-tab strip's mark set keys on this object
    # (TabController#subtab_ref). Identity is the right handle here: `soft_merge_from`
    # keeps the SAME Note whenever a peer's text is unchanged, so a mark survives the
    # reconcile that reorders the strip around it.
    def note_at(idx : Int32) : Note?
      (0 <= idx < @notes.size) ? @notes[idx] : nil
    end

    # The current note's sub-tab label (`Notes.title`, or "note N") — used
    # by the Runner's close-confirmation message.
    def current_label : String
      current.label(@current.clamp(0, @notes.size - 1))
    end

    # True when the current note has no content worth confirming the loss of (so
    # closing it can skip the confirmation modal).
    def current_blank? : Bool
      current.blank?
    end

    def set_preedit(text : String) : Nil
      current.area.set_preedit(text)
    end

    # A clean multi-line editor already has its joined LF text in the
    # baseline. Check the edit counter even when the view is dirty, since
    # only one of many notes may actually have changed.
    private def note_text(note : Note) : String
      if note.saved_edits == note.edits && (text = @baseline[note.id]?)
        return text
      end
      note.text
    end

    def recovery_text(note : Note, limit : Int32) : String?
      note_text(note) if note.fits?(limit) && !note.blank?
    end

    def current_text : String
      note_text(current)
    end

    # Replace the current note's text (e.g. from the external editor); marks dirty
    # so it persists + the cross-session reconcile won't clobber it.
    def replace_current(text : String) : Nil
      return if current_text == TextArea.normalize_lf(text)
      current.area.replace_from_outside(text)
      touch
    end

    # Clear a note's text — the current one by default (the sub-tab stays open).
    def clear_current(note : Note = current) : Nil
      return if note_text(note).empty?
      note.area.set_text("")
      touch
    end

    getter mode : InputMode

    def insert_mode? : Bool
      @mode == InputMode::Insert
    end

    # The note buffer READ-mode edits run against (`TabController#editor_text_buffer`).
    def read_edit_buffer : {TextArea, TextReadState}
      {current.area, @read}
    end

    def enter_insert! : Nil
      @mode = InputMode::Insert
      @read.sync_from(current.area)
    end

    def exit_insert! : Nil
      @mode = InputMode::Read
      # Carry an INS ⇧arrow selection over to READ, so `esc` then `y` copies it instead of
      # silently dropping it — see TextReadState#adopt_editor_selection.
      @read.adopt_editor_selection(current.area)
    end

    def read_move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      return if insert_mode?
      @read.move(current.area, dr, dc, selecting: selecting)
    end

    # Two selection models, one per mode, and they can never both be live: `@read` holds the
    # READ band, the TextArea its own INS one. Reporting only the READ side made a visible
    # ⇧arrow selection uncopyable in INS — see RepeaterView#pane_selection?, which this pair
    # mirrors. Both members change together: claiming a selection here while copy still read
    # `@read` would offer "Copy selection" and then copy the caret line.
    def copy_text : String
      if insert_mode?
        current.area.selection_text || @read.copy_text(current.area)
      else
        @read.copy_text(current.area)
      end
    end

    def selection? : Bool
      insert_mode? ? current.area.selection? : @read.selection?(current.area)
    end

    def select_line : Nil
      return if insert_mode?
      @read.select_line(current.area)
    end

    def clear_selection : Nil
      current.area.clear_selection if insert_mode?
      @read.clear_selection
    end

    private def touch : Nil
      @dirty = true
      @edit_rev &+= 1
    end

    # Moves with every edit and is nil when no edit is waiting to be saved. What the autosave
    # watches, so it compares no text.
    def unsaved_revision : Int32?
      @edit_rev if @dirty && @edit_rev != @saved_rev
    end

    def insert(ch : Char) : Nil
      current.area.insert(ch)
      touch
    end

    # Characters the last `insert` replaced — see TextArea#last_replaced.
    def last_replaced : Int32
      current.area.last_replaced
    end

    def newline : Nil
      current.area.insert_newline
      touch
    end

    # ⌫, ⌦ and ⌃Z dirty the note only on a REAL buffer change. Each is a no-op somewhere — ⌫
    # at the buffer start, ⌦ at its end, ⌃Z on an empty undo stack — and marking the note
    # dirty there was not harmless: `dirty?` is the lock that keeps a peer's commit from
    # reloading this note (`locked?`), and it is what makes the next esc / sub-tab switch
    # rewrite the whole document. An idle ⌃Z in a clean note held off every peer refresh until
    # something else saved. The Repeater's request pane and the Fuzzer's template already gate
    # the same three keys on `TextArea#edits`.
    def backspace : Nil
      edit_if_changed(&.backspace)
    end

    # `redo` puts back what the last undo took. False when there was nothing to step to. READ
    # paints from the read cursor, so it adopts the caret the step restored.
    def undo(redo : Bool = false) : Bool
      ed = current.area
      return false unless redo ? ed.redo : ed.undo
      touch
      @read.sync_from(ed) unless insert_mode?
      true
    end

    private def edit_if_changed(& : TextArea -> Nil) : Nil
      ed = current.area
      before = ed.edits
      yield ed
      touch if ed.edits != before
    end

    def move(dr : Int32, dc : Int32) : Nil
      current.area.move(dr, dc)
    end

    # Whether `ev` is the ⌥⌫ word delete — see `TextArea#word_delete_key?`. Exposed so the
    # controller can test it BEFORE plain ⌫, which would otherwise swallow the chord.
    def word_delete_key?(ev : Termisu::Event::Key) : Bool
      current.area.word_delete_key?(ev)
    end

    # INSERT-mode motion: the shared editor keymap (⇧arrows select, Page keys, ⌥←/→ by word,
    # ⌥⌫ deletes one) — see `TextArea#handle_motion_key`. Dirties only on a real buffer
    # change, which in this set is ⌥⌫ alone.
    def motion_key(ev : Termisu::Event::Key) : Bool
      ed = current.area
      before = ed.edits
      return false unless ed.handle_motion_key(ev)
      touch if ed.edits != before
      true
    end

    # READ-mode motion. The caret + selection live in `@read` (that is what this mode
    # paints), so the shared keymap is applied to the READ cursor rather than the editor's.
    def read_motion_key(ev : Termisu::Event::Key) : Bool
      !insert_mode? && @read.handle_motion_key(current.area, ev)
    end

    def scroll_view(step : Int32) : Nil
      current.area.scroll_view(step)
    end

    # Home/End: caret to line start/end — pure navigation, does not dirty.
    def home : Nil
      current.area.home
    end

    def end_of_line : Nil
      current.area.end_of_line
    end

    # Forward-delete the char under the caret — a content edit (see `backspace` for the gate).
    def delete : Nil
      edit_if_changed(&.delete)
    end

    # Splice a whole bracketed paste in as ONE edit — one undo step, one `edits` bump — instead
    # of the N keystrokes it used to arrive as (see `TextArea#insert_text`, and the Repeater's
    # `edit_paste`, whose measurements this shares: per-keystroke delivery is quadratic in the
    # paste). A note is where a captured response, a tool's output or a whole writeup gets
    # pasted, so this was the tab most often paying that cost. INSERT only: READ has no caret
    # to paste at, and the Runner already refuses a paste there rather than running it as
    # commands. Returns false when refused, so the Runner replays it keystroke by keystroke.
    def paste(text : String) : Bool
      return false unless insert_mode?
      edit_if_changed(&.insert_text(text))
      true
    end

    # Mouse: place the cursor at a click, IN THE MODE THE PANE IS ALREADY IN. `rect` is the
    # framed interior the runner passes to render; re-apply render's 1-col side inset so the
    # editor geometry matches.
    #
    # The `enter_insert!` that used to lead this method is gone (#1124). A click is how you
    # aim, not how you ask to type — and forcing INSERT here meant the next bare letter was
    # typed instead of run, so `y` put a `y` in the note rather than copying, over whatever
    # was selected. Every other read/insert editor in the TUI (the Repeater request pane, the
    # Fuzzer template, the Decoder / JWT / Cookie inputs) already splits the click this way;
    # this pane, the Issue notes card and the Project description were the three that did not.
    # INSERT is now entered the way the keyboard enters it — `i` / ↵ — or by clicking the
    # READ/INS chip the card's own border draws.
    def click_to_cursor(rect : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      inner = editor_rect(rect)
      if insert_mode?
        current.area.click_to_cursor(inner, mx, my, selecting: selecting)
      else
        # Through the read state, not the editor: `@read` owns the band this mode PAINTS, and
        # its `click` is also what COLLAPSES a standing ⇧arrow selection (`sync_from` leaves
        # the anchor alone on purpose — see `ReadCursor#sync`).
        @read.click(current.area, inner, mx, my, selecting: selecting)
      end
    end

    # Mouse DRAG — extend the selection to the pointer, through whichever selection model the
    # current mode owns (INS: the editor's own anchor, painted by `TextArea#render`; READ:
    # `@read`, painted by `paint_chrome`). One call, so the drag can never land on a different
    # rect — or a different model — than the press it continues.
    def drag_to_cursor(rect : Rect, mx : Int32, my : Int32) : Nil
      click_to_cursor(rect, mx, my, selecting: true)
    end

    # Mouse DOUBLE-CLICK — select the word under the pointer, in the current mode. In READ
    # that is a band `y` copies; it used to be unreachable here, because the gesture forced
    # INSERT first and a bare `y` then typed over the word it had just selected.
    def select_word_at(rect : Rect, mx : Int32, my : Int32) : Bool
      inner = editor_rect(rect)
      if insert_mode?
        current.area.select_word_at(inner, mx, my)
      else
        @read.select_word(current.area, inner, mx, my)
      end
    end

    # render's 1-col side inset, applied once so click, drag and double-click share it.
    private def editor_rect(rect : Rect) : Rect
      Rect.new(rect.x + 1, rect.y, {rect.w - 2, 0}.max, rect.h)
    end

    def goto_line(n : Int32, cx : Int32 = 0) : Nil
      current.area.goto_line(n, cx)
    end

    def search_lines(query : String) : Array(Int32)
      current.area.search_lines(query)
    end

    def search_hits(query : String) : Array({Int32, Int32})
      current.area.search_hits(query)
    end

    def match_count(query : String) : Int32
      current.area.match_count(query)
    end

    def replace_matches(query : String, replacement : String) : Int32
      n = current.area.replace_matches(query, replacement)
      touch if n > 0
      n
    end

    def search_hl=(q : String) : Nil
      current.area.search_hl = q
    end

    # Cursor on the first line → ↑ pops focus to the tab bar (after saving).
    def at_top? : Bool
      current.area.at_top?
    end

    # Open a fresh note and make it current (the new tab gets focus to type into).
    def new_note : Nil
      @notes << Note.new(alloc_note_id)
      @current = @notes.size - 1
      # Not `touch`: a blank note is stored when the operator moves on, as it always was, and
      # not because they stopped to think.
      @dirty = true
    end

    # Replace the ACTIVE note's text. For a record written from another tab (the retest
    # Diff's `n`), which arrives whole rather than being typed — and which is written AFTER
    # its evidence link, so the body cannot claim a link the store refused. Marks dirty, so
    # the caller's `save` is what persists it.
    def set_current_text(text : String) : Nil
      return if current_text == TextArea.normalize_lf(text)
      current.area.set_text(text)
      touch
    end

    # Content-only clone of the active note into a new sibling (new id; no entity_links).
    def duplicate_current : Nil
      duplicate_at(@current)
    end

    # Clone note `idx` onto the end of the strip — the index-taking form a batch duplicate
    # (#683) walks. The clone lands last and becomes current, as the single form always has.
    def duplicate_at(idx : Int32) : Nil
      return unless src = note_at(idx)
      @notes << Note.new(alloc_note_id, note_text(src))
      @current = @notes.size - 1
      touch
    end

    # Close note `idx`. Returns the closed note's id (for link cleanup), or nil when nothing
    # was removed. Index-taking, so a batch close (#683) can walk the marked chips instead of
    # switching the active note to each one first. Always keeps ≥1 note open.
    def close_note_at(idx : Int32) : Int64?
      return nil unless 0 <= idx < @notes.size
      closed_id = @notes[idx].id
      @notes.delete_at(idx)
      # A placeholder (especially the startup id 1) never authorizes a
      # deletion on disk. Only queue IDs actually loaded or committed.
      @deleted_ids << closed_id if @saved_texts.has_key?(closed_id)
      @unpersisted.delete(closed_id)
      if @notes.empty?
        @notes << Note.new(alloc_note_id)
      end
      # Closing a note to the LEFT slides the active one down; a bare clamp would read that
      # as "stay put" and land the operator on its neighbour.
      @current -= 1 if idx < @current
      @current = @current.clamp(0, @notes.size - 1)
      touch
      closed_id
    end

    # Switch to note `idx` (no-op if out of range or already current). NOT an edit: `@dirty`
    # blocks `reload`, so marking it here left a peer's creates and deletes unseen until the
    # tab was left. A reload keeps the active note by id (`soft_merge_from`) anyway.
    def switch_note(idx : Int32) : Nil
      return unless 0 <= idx < @notes.size
      @cur_moved = true unless idx == @current # …but the next save still records which note is open
      @current = idx
    end

    # Switch to the note with stable id `id` (create-and-link "open" path).
    # Returns false when that note is not in this session's list.
    def switch_note_by_id(id : Int64) : Bool
      return false unless idx = @notes.index { |n| n.id == id }
      switch_note(idx)
      true
    end

    # Note `id` in front, bringing it there when it is not. False when it is gone.
    def show_note(id : Int64) : Bool
      current_note_id == id || switch_note_by_id(id)
    end

    # Persist iff edited (no-op otherwise — cheap to call on every exit path). Merges
    # against the currently-persisted set first, so a second TUI session on the same
    # project keeps both versions of overlapping edits alongside changes to other notes.
    #
    # Returns whether the notes are persisted — TRUE for the clean no-op, false ONLY when a
    # write was attempted and rolled back. `NotesController#save_notes` says so on the status
    # line; the buffers and `@dirty` are left exactly as they were, so the text is still on
    # screen and the next save path (esc, a sub-tab switch, quit) is a real retry.
    #
    # Only the notes this session changed go into the merge — see `@baseline`. A note whose
    # buffer still matches its baseline is not ours to write: the persisted copy (a peer's
    # edit, or a peer's delete) stands.
    def save(store : Store) : Bool
      @saved_copy_count = 0
      @kept_count = 0
      return true unless @dirty || @cur_moved
      mine = edited_notes
      # `Notes.save` runs that merge INSIDE the write transaction. Merging against a set read
      # by a separate statement kept the promise only until a peer wrote between the two: the
      # document we then committed was built before their row landed, so their note was gone
      # and this session was told it had saved. The active note goes by stable ID — `@current`
      # is an index into THIS session's list, and the merged order is the persisted one plus
      # our appends. See Notes.merge.
      result = Notes.save_edits(store, mine, @deleted_ids, @notes[@current]?.try(&.id), @next_id,
        baseline: @saved_texts, known: @known)
      return false unless result
      apply_save(result, mine)
      true
    end

    # `save` without the operator asking for it. Nothing they can see moves: not the mode, the
    # caret, the undo history or a note's id. So where `save` would keep both versions by
    # adding a note, this writes nothing and says so.
    def autosave(store : Store) : Autosave::Result
      mine = edited_notes
      result = Notes.save_edits(store, mine, @deleted_ids, @notes[@current]?.try(&.id), @next_id,
        baseline: @saved_texts, known: @known, background: true)
      return Autosave::Result::Busy unless result
      apply_save(result, mine)
      Autosave::Result::Saved
    rescue Notes::RevisionConflict
      Autosave::Result::Conflict
    rescue DB::Error | SQLite3::Exception
      # It runs on the tick, where three raises end the session.
      Autosave::Result::Busy
    end

    private def edited_notes : Array(Notes::NoteEntry)
      mine = [] of Notes::NoteEntry
      @notes.each do |n|
        text = note_text(n)
        mine << Notes::NoteEntry.new(n.id, text) unless @baseline[n.id]? == text
      end
      mine
    end

    private def apply_save(result : Notes::SaveResult, mine : Array(Notes::NoteEntry)) : Nil
      merged = result.doc
      @saved_copy_count = result.copies.size
      @kept_count = result.kept
      @next_id = merged.next_id
      @unpersisted.clear
      if @saved_copy_count > 0 || @kept_count > 0
        @notes.each do |note|
          if id = result.copies[note.id]?
            note.id = id
          end
        end
        # Restore peer versions without replacing the live editor of a copy.
        soft_merge_from(merged, current.id)
      else
        # Unsent editors keep their old baseline until the next reload.
        mine.each do |n|
          @baseline[n.id] = n.text
          @saved_texts[n.id] = n.text
        end
        @deleted_ids.each do |id|
          @saved_texts.delete(id)
          @baseline.delete(id)
        end
      end
      # These closes have been resolved. Retrying them after a later reload
      # could delete a restored note with the same ID.
      @deleted_ids.clear
      @known = {result.raw, merged}
      # Saved over the very document the list was merged from, the list IS the committed one.
      # Over a peer's, their part of it is not on screen yet — see `reload`.
      on_screen = @merged_raw && !result.rebased && result.copies.empty? && result.kept == 0
      @merged_raw = on_screen ? MergedRows.new(result.raw, nil, false) : nil
      # …and `@dirty` only comes down on a write that COMMITTED. Clearing it regardless meant
      # a rolled-back write (project busy) silently dropped the operator's notes: the flag was
      # the only thing that would have made a later exit path try again. Same correction as
      # `ProjectView#save`.
      @notes.each { |note| note.saved_edits = note.edits }
      @dirty = false
      @saved_rev = @edit_rev
      @cur_moved = false
    end

    # `focused` = the editor has focus (cursor + bright). The sub-tab strip is now
    # runner-owned chrome above this frame (shared with Repeater), so the view simply
    # fills its framed interior with the current note's editor.
    def render(screen : Screen, rect : Rect, focused : Bool = true) : Nil
      return if rect.empty?
      # Keep the 1-col gap from the frame border that every render_framed body uses
      # (and that Notes used before): only the strip/band above the editor moved —
      # the editor body renders exactly where it did, now filling the freed height.
      area = Rect.new(rect.x + 1, rect.y, {rect.w - 2, 0}.max, rect.h)
      ins = focused && insert_mode?
      # Not while typing: the card's first row is how to START, and in INS that has happened
      # (the Project description card steps aside the same way).
      if !insert_mode? && current_blank?
        # Reserve the first row for the READ badge and the editor caret.
        guide = area.h > 1 ? Rect.new(area.x, area.y + 1, area.w, area.h - 1) : area
        TrafficEmptyState.render(screen, guide, variant: :notes, body_focused: focused)
      end
      # The REAL mode, and drawn unconditionally — `Frame.mode_badge`'s own contract, which
      # this call broke twice over. `notes_controller` hit-tests the bare `insert_mode?` in
      # both its click and double-click paths, so gating the DRAW on focus left a live 5-cell
      # target on a border with nothing painted on it: clicking the blank cells of an
      # unfocused Notes tab toggled insert. Nothing exits insert on a focus change, so that
      # state is ordinary rather than exotic. Focus belongs in the BORDER, below.
      Frame.mode_badge(screen, rect.right - 1, rect.y, rect.x + 1, insert_mode?)
      ed = current.area
      # `gauge: true` like every other editor in the workbench — Decoder INPUT, JWT INPUT and
      # DECODED, Issues NOTES, Repeater REQUEST, Fuzzer TEMPLATE, Intercept. `TextArea#render`
      # defaults it OFF, and Notes was the one editor that never turned it on, so a long note
      # scrolled with nothing on screen saying where in it you were.
      ed.render(screen, area, cursor: ins, gauge: true, gauge_focused: focused,
        highlight: Settings.editor_markdown ? :markdown : nil)
      paint_read_chrome(screen, area, ed, focused && !insert_mode?) if !insert_mode?
    end

    # The shared over-paint — see `TextReadState#paint_chrome`, which carries the reasoning
    # (including the `sync_from` that keeps a peer edit shrinking the note under a stale cursor
    # from taking the render down).
    private def paint_read_chrome(screen : Screen, rect : Rect, ed : TextArea, focused : Bool) : Nil
      @read.paint_chrome(screen, rect, ed, focused)
    end

    # Sub-tab chip labels (one per note), sourced by the Runner's shared strip: each
    # note's title (`Notes.title`), with a positional fallback for empty notes.
    def subtab_labels : Array(String)
      @notes.map_with_index { |note, i| note.subtab_label(i) }
    end

    # The sub-tab filter's searchable projection (one per note, in chip order): the note's
    # title (nil when blank) + its full body text, so a note is findable by title or by
    # any content it holds. See NotesController#filter_subjects.
    def filter_rows : Array({String?, String})
      map_texts { |text| {Notes.title(text), text} }
    end

    # Picker extras need the bodies alone, in the same order as the chips.
    def map_texts(& : String -> T) : Array(T) forall T
      @notes.map { |note| yield note_text(note) }
    end

    # Whether each note passes the strip filter `query`, in chip order.
    def filter_hits(query : String) : Array(Bool)
      if @filter_query != query
        @filter_query = query
        @filter = Repeater::SubtabFilter.parse(query)
      end
      filter = @filter
      @notes.map do |note|
        note.passes?(filter) do
          text = note_text(note)
          Repeater::SubtabFilter::Subject.new(Notes.title(text), text, "", "", [] of String)
        end
      end
    end

    # The note currently being edited; @current is kept in range by every mutator.
    private def current : Note
      @notes[@current.clamp(0, @notes.size - 1)]
    end
  end
end
