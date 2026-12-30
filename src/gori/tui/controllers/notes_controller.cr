require "../tab_controller"
require "../notes_view"
require "../clipboard"
require "../../store"
require "../../links"
require "../../hotkeys"
require "../theme"

module Gori::Tui
  # The Notes tab: a multi-note scratchpad (sub-tabs, like Repeater). Owns the
  # NotesView; the sub-tab STRIP itself is shared runner-owned chrome (Notes +
  # Repeater), so the shell still drives the strip and reaches the view's count /
  # labels / switch via `view`. The note reload is lock-guarded by the shell (a
  # dirty/focused note must not be clobbered by a peer's commit), so this controller
  # does NOT override on_external_change.
  class NotesController < TabController
    @created_notice : String?

    # Session-only undo keeps plain text, never an editor, deleted identity
    # or outgoing links. Both the count and aggregate retained bytes are bounded.
    CLOSED_LIMIT = 12
    CLOSED_MIB   =  8
    CLOSED_BYTES = CLOSED_MIB * 1024 * 1024
    @closed = [] of String

    def initialize(host : Host)
      super(host)
      @notes = NotesView.new
      @autosave = Autosave.new
    end

    def view : NotesView
      @notes
    end

    def tab : Symbol
      :notes
    end

    def command_scope : Verb::Scope
      Verb::Scope::Notes
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      body_focused = focus == :body
      labels = subtab_strip_shown? ? @notes.subtab_labels : nil
      shell = BodyChrome.shell_focused(focus, multi_pane: false)
      subtabs_focused = focus == :subtabs
      @subtab_start = BodyChrome.framed_body(screen, rect, shell, subtabs_focused, labels, @notes.current_index, @subtab_start, subtab_hidden, strip_divider: subtab_strip_divider?, tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set) do |content|
        render_with_filter(screen, content, subtabs_focused) do |body|
          editor_rect = body
          # `link_preview` is ONE string for the view, not one per note. Every path that changes
          # the current note had to remember to refresh it, and two did not (the two New note
          # paths), so an empty new note showed the previous note's links. Asking here, keyed on
          # the note the row is about to be drawn under, covers them all.
          refresh_link_preview if @notes.link_preview_stale?
          if links_row_shown?(body)
            links_rect, editor_rect = carve_links_row(body)
            screen.text(links_rect.x + 1, links_rect.y, "links", Theme.accent, width: 6)
            screen.text(links_rect.x + 8, links_rect.y, @notes.link_preview, Theme.muted,
              width: {links_rect.w - 9, 0}.max)
          end
          @notes.render(screen, editor_rect, focused: body_focused)
        end
      end
    end

    def refresh_link_preview : Nil
      id = @notes.current_note_id
      links = @host.session.store.list_links(Store::LinkOwnerKind::Note, id)
      if links.empty?
        @notes.set_link_preview("", id)
      else
        line = Links.resolve(@host.session.store, links.first).line
        @notes.set_link_preview(links.size > 1 ? "#{line} (+#{links.size - 1})" : line, id)
      end
    rescue ex : DB::Error | SQLite3::Exception
      # Drawing asks for this row, and a frame that raises shows none of the tab: the note
      # being typed goes with it, over a line that only names a link.
      ::Log.warn(exception: ex) { "tui: could not read the links of note #{id}" }
      @notes.set_link_preview("", id) if id
    end

    # Whether the link preview gets its own row. It is carved off the BOTTOM of the editor, so
    # a body with only one row to give would place it at `rect.y - 1` — over the filter bar
    # above, which then read `/linkser[repeater] XSS PoC (+2)` — and hand the editor a negative
    # height. Asked by both the render path and the click hit-test so they carve the same rect.
    private def links_row_shown?(rect : Rect) : Bool
      !@notes.link_preview.empty? && rect.h > 1
    end

    private def carve_links_row(rect : Rect) : {Rect, Rect}
      h = 1
      strip = Rect.new(rect.x, rect.bottom - h, rect.w, h)
      body = Rect.new(rect.x, rect.y, rect.w, rect.h - h)
      {strip, body}
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      c = ev.char || key.to_char
      if ev.ctrl? && key.lower_p?
        save_notes
        @host.open_palette
      elsif ev.ctrl? && key.lower_w?
        notes_close
      elsif ev.ctrl? && c && '1' <= c <= '9'
        # Switch note sub-tab (the ctrl check keeps digits literal while editing), through
        # `jump_subtab` so a chip the strip filter hides is revealed, as on the strip.
        jump_subtab(c.to_i - 1)
      elsif key.escape?
        if @notes.insert_mode?
          leave_insert
        else
          save_notes
          @host.request_focus(:subtabs)
        end
      elsif (ev.ctrl? || ev.alt?) && !ev.ctrl_z? && !editing_motion?(ev)
        # Any OTHER modified chord defers to the central keymap so it stays rebindable —
        # `^Y` Copy above all, which is the only way to copy an INS selection (bare `y` is
        # a literal character here, and typing it would REPLACE the selection instead).
        # ^Z and ⌥/⌃ motion belong to this editor and are handled below/above.
        # Editors never insert ctrl/alt chars, so the defer is safe mid-edit.
        return false
      elsif @notes.insert_mode?
        edit_insert(ev, c)
      else
        return handle_read(ev, c)
      end
      true
    end

    # READ: structure local; every command letter defers to the keymap. `i`/`↵` (INSERT) used
    # to be arms here and are now `editor.insert` / `editor.insert-enter` in `Scope::Editor`;
    # `x`/`y` were already `notes.select-line` / `notes.copy`.
    private def handle_read(ev : Termisu::Event::Key, c : Char?) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      selecting = ev.shift?
      growing = selecting || editor_line_held? # vertical arms only: see RepeaterController
      case
      when key.enter?, ev.ctrl_z? then return false # editor.insert-enter / editor.undo
      when nav_up?(ev)
        if @notes.at_top? && !growing # ⇧↑ / a held `⇧V` grows in place, never leaves
          save_notes
          @host.request_focus(:subtabs)
        else
          @notes.read_move(-1, 0, selecting: selecting)
        end
      when nav_down?(ev)              then @notes.read_move(1, 0, selecting: selecting)
      when editor_read_sideways(ev)   then nil # ←/→ h/l, ⌥ by word
      when @notes.read_motion_key(ev) then nil # Page keys + ⇧Home/⇧End — the shared editor set
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false
      end
      true
    end

    # --- Verb::Scope::Editor — the whole Notes body is one text editor ---
    def editor_pane? : Bool
      true
    end

    def editor_text_buffer : {TextArea, TextReadState}?
      @notes.read_edit_buffer
    end

    def editor_enter_insert : Bool
      @notes.enter_insert!
      true
    end

    def editor_exit_insert : Bool
      leave_insert
      true
    end

    # Out of INS every way there is: `esc`, the menu's row for it, the mode chip and the end of
    # a READ-mode edit. READ is where a note looks finished, so that is where it is stored.
    private def leave_insert : Nil
      @notes.exit_insert!
      save_notes
    end

    def editor_undo(redo : Bool = false) : Bool
      @notes.undo(redo)
    end

    private def edit_insert(ev : Termisu::Event::Key, c : Char?) : Nil
      key = ev.key
      case
      when key.enter? then @notes.newline
      when ev.ctrl_z? then @notes.undo
        # Tested BEFORE plain ⌫, which would otherwise swallow the modified form as a
        # one-character delete on a terminal that reports ⌥⌫ as Backspace+Alt.
      when @notes.word_delete_key?(ev) then @notes.motion_key(ev)
      when key.backspace?              then @notes.backspace
      when key.up?
        # ⇧↑ stays inside the pane: leaving it mid-extend would abandon a selection the
        # operator is still building (the Repeater's request editor draws the same line).
        if @notes.at_top? && !ev.shift?
          save_notes
          @host.request_focus(:subtabs)
        else
          @notes.motion_key(ev)
        end
      when key.delete? then @notes.delete
        # ⇧arrows select, Page keys, ⌥←/→ by word — the same set every other editor has
        # (TextArea#handle_motion_key).
      when @notes.motion_key(ev) then nil
      else
        if c && !ev.ctrl? && !ev.alt?
          @notes.insert(c)
          report_replaced(@notes.last_replaced) # a printable over a selection REPLACES it
          @notes.set_preedit("")
        end
      end
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      body = notes_body_rect(rect)
      @press_on_editor = false
      # READ/INS chip on the editor top border toggles insert (same as ↵ / esc).
      if Frame.mode_badge_hit(mx, my, body.y, body.right - 1, body.x + 1, @notes.insert_mode?)
        if @notes.insert_mode?
          leave_insert
        else
          @notes.enter_insert!
        end
        return true
      end
      # `notes_body_rect` is what the EDITOR was drawn into: the filter bar above it and the
      # link-preview row carved off its last line are not it. `TextArea#click_to_cursor` clamps
      # rather than refusing, so a press on the preview row used to jump the caret to the last
      # visible line and arm a drag from a row that carries no text at all.
      return true unless body.contains?(mx, my)
      @press_on_editor = true # the motion that continues this press belongs to the editor
      @notes.click_to_cursor(body, mx, my)
      true
    end

    # Whether the last press landed on the EDITOR rather than on the chip its border carries.
    # `supports_drag?` is asked with no coordinates — `drag_press_target?` runs it right after
    # the click — and the whole tab body is the editor, so "true" was the honest answer while
    # `drag_to_cursor` refused every gesture the pane was not already in INSERT for.
    #
    # That refusal is gone (#1124), so the flag has to say it instead: pressing the READ/INS
    # chip and twitching the mouse would otherwise toggle the mode and then drag a band open
    # from a cell of the border — and, under `settings:mouse` drag-copy, put it on the
    # clipboard. `IssuesController#@detail_press` is the same guard for the same reason.
    @press_on_editor = false

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # No focus/save side effects here: the press that started the gesture already did those,
    # and re-running them per motion event would churn while the pointer moves.
    def supports_drag? : Bool
      @press_on_editor
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      @notes.drag_to_cursor(notes_body_rect(rect), mx, my)
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      body = notes_body_rect(rect)
      # The READ/INS chip is a button, not text — a double-click there is two toggles.
      return false if Frame.mode_badge_hit(mx, my, body.y, body.right - 1, body.x + 1, @notes.insert_mode?)
      # …and `select_word_at` clamps like the press does, so the rows the editor was NOT drawn
      # into would otherwise take a word from the last visible line — a band `y` then copies,
      # off a row the pointer was never on. Same test as the press above.
      return false unless body.contains?(mx, my)
      @notes.select_word_at(body, mx, my)
    end

    # The editor's rect inside the tab body — the derivation `handle_click` walks, factored
    # out so click, drag and double-click cannot land on three slightly different rects.
    private def notes_body_rect(rect : Rect) : Rect
      body = body_rect_below_filter(rect)
      links_row_shown?(body) ? carve_links_row(body)[1] : body
    end

    def handle_wheel(step : Int32) : Bool
      @notes.scroll_view(step)
      true
    end

    # --- bracketed paste, in bulk (see TabController#accepts_bulk_paste?) ---
    # The note editor in INSERT mode — the one state with a caret to paste at. Notes was the
    # one multi-line editor still taking a paste as N keystrokes (Repeater and Fuzzer opted in
    # when the bulk path landed), and it is the tab a whole response body or writeup gets
    # pasted INTO, so a 200-line paste cost 200 undo snapshots, 200 highlight rebuilds and
    # 200 frames, and `⌃Z` then took it back one character at a time. No content-level
    # refusal here, unlike those two: a note has no `§` marker to guard, so whatever the
    # clipboard holds is legal text.
    def accepts_bulk_paste? : Bool
      @notes.insert_mode?
    end

    def paste_text(text : String) : Bool
      return false unless @notes.paste(text)
      report_replaced(@notes.last_replaced) unless text.empty?
      true
    end

    def set_preedit(text : String) : Bool
      return false unless @notes.insert_mode?
      @notes.set_preedit(text)
      true
    end

    # Editor-style Tab: while typing a note, forward Tab types a tab, not a focus jump to
    # the sub-tab strip / tab bar (esc or ↑-at-top still leave; Shift-Tab steps focus back).
    def editor_captures_tab? : Bool
      @notes.insert_mode?
    end

    def handle_editor_tab(ev : Termisu::Event::Key) : Bool
      return false unless @notes.insert_mode?
      @notes.insert('\t')
      @notes.set_preedit("")
      true
    end

    def notes_read_mode? : Bool
      !@notes.insert_mode?
    end

    def on_enter : Nil
      # NEVER reload over UNSAVED edits: reload replaces the buffer from disk and resets
      # @dirty, so re-entering Notes after leaving via Tab/mouse (gestures that don't flush
      # the editor) would silently discard the in-memory edits. Only refresh a clean buffer.
      reload unless @notes.dirty?
      refresh_link_preview
    end

    def commit : Bool
      save_notes
    end

    # --- sub-tab strip (shared chrome with Repeater) ---
    def subtab_labels : Array(String)
      @notes.subtab_labels
    end

    # Navigation, marks and hit tests only need the count.
    def subtab_count : Int32
      @notes.count
    end

    def subtab_index : Int32
      @notes.current_index
    end

    # The object that IS sub-tab `idx`, for the strip's mark set (#683). Notes has no
    # `view_at` — one NotesView holds every note — so the `Note` itself is the handle;
    # `soft_merge_from` keeps the same object across a peer reconcile, which is what a
    # mark needs.
    def subtab_ref(idx : Int32) : SubtabRef?
      @notes.note_at(idx)
    end

    # Show the strip from the FIRST note (not ≥2), like Repeater/Fuzzer: a lone note
    # still labels its chip and exposes the strip's space-menu. NotesView never goes
    # empty (always ≥1 note to type into), so this is unconditional.
    def subtab_strip_shown? : Bool
      true
    end

    # --- sub-tab filter (issue #121) ---
    def subtab_filter_enabled? : Bool
      true
    end

    def filter_subjects : Array(Repeater::SubtabFilter::Subject)
      @notes.filter_rows.map do |(title, body)|
        Repeater::SubtabFilter::Subject.new(title, body, "", "", [] of String)
      end
    end

    # A subject here is a whole note, so each answer is kept until its note is edited.
    protected def subtab_filter_hits : Array(Bool)
      @notes.filter_hits(@subtab_filter)
    end

    # The ⌕ picker searches the WHOLE note body (capped), not just the 200-column detail
    # the drawn projection stops at: a note exists to be found by any word it holds, and
    # the words worth remembering are as often in paragraph three as the first line.
    def subtab_search_extras : Array(String)
      @notes.map_texts { |body| search_extra(body) }
    end

    # Note subjects carry just the body in their summary. Squeeze
    # spaces and trim like TabController, but keep only the drawn prefix.
    protected def search_detail(subject : Repeater::SubtabFilter::Subject) : String
      count = 0
      space = false
      more = false
      detail = String.build do |io|
        subject.summary.each_char do |ch|
          next if count.zero? && ch.whitespace?
          next if space && ch == ' '
          if count == SEARCH_DETAIL_MAX
            # Spaces at the cut are significant only before more text.
            next if ch.whitespace?
            more = true
            break
          end
          io << ch
          space = ch == ' '
          count += 1
          break if count == SEARCH_DETAIL_MAX && !ch.whitespace?
        end
      end
      more ? detail : detail.rstrip
    end

    def body_badge : Symbol
      @notes.insert_mode? ? :editor : :body
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      editor_hints(menu)
    end

    def feedback_hints(message : String) : HintRow?
      return unless @notes.insert_mode? && @created_notice.try(&.same?(message))
      editor_hints(nil, message)
    end

    private def editor_hints(menu : HintRow::Menu?, notice : String? = nil) : HintRow
      insert = @notes.insert_mode?
      row = HintRow.new(@host.session.registry, menu: insert ? nil : menu)
      # The creation count and first Escape belong together even on a narrow screen.
      row.note(notice, :exit) if notice
      if insert
        row.add("Ctrl+Y", "Copy", :secondary, compact: "^Y")
      else
        row.binding("editor.insert-enter", "Edit")
        if selection_active?
          row.binding("notes.copy", "Copy") unless row.binding("editor.yank-line", "Copy")
        else
          row.binding("editor.yank-line", "Copy line", repeat: true)
          row.binding("editor.delete-line", "Delete line", repeat: true)
        end
      end
      row.editor_navigation(insert)
      row.verb("notes.new", "New", :secondary)
      row.verb("notes.close", "Close", :secondary)
      row.add("Space", "Menu", :essential) unless insert
      row.add("Esc", insert ? "Read" : selection_active? ? "Unmark" : "Strip", :exit)
      row
    end

    def goto_symbol : Symbol?
      :notes
    end

    # Filter-aware: ←/→ skip hidden chips; ^1-9 to a hidden chip escapes the filter.
    def move_subtab(dir : Int32) : Nil
      if t = step_visible(@notes.current_index, dir)
        jump_subtab(t)
      end
    end

    def jump_subtab(idx : Int32) : Nil
      return unless target = @notes.note_at(idx)
      clear_subtab_filter if (h = subtab_hidden) && h.includes?(idx)
      save_notes
      # A conflict save can insert another version and change the strip order.
      @notes.switch_note_by_id(target.id)
      refresh_link_preview
    end

    # --- sub-tab lifecycle (also invoked by the shell's shared strip machinery) ---
    def reload : Nil
      @notes.reload(@host.session.store)
    end

    # Persist the buffer (a no-op when clean) and SAY SO when the write was rolled back.
    # `NotesView#save` leaves the notes dirty and the TextAreas untouched on that path, so the
    # text is still on screen and the next save — esc, a sub-tab switch, leaving the tab —
    # retries for real. Reporting nothing is what made a busy project look like it had saved;
    # the operator would have learned otherwise by finding the note gone. Same shape as
    # `IssuesController#save_notes_or_report`.
    #
    # Returns whether the notes are persisted, so a caller that posts its own status right
    # after does not paint over the refusal.
    #
    # NOT reported anywhere else: `Runner#commit_pending_edits` runs this from the QUIT
    # teardown, where a status line is never rendered (`IssuesController` says the same of its
    # own quit path, and puts that conflict in the leave modal instead). Escalating there
    # needs the quit confirm, which lives in `runner.cr`.
    def save_notes(refused : String = "notes NOT saved — project busy; your text is still here, esc to retry") : Bool
      unless @notes.save(@host.session.store)
        @host.status(refused, :error)
        return false
      end
      count = @notes.saved_copy_count
      kept = @notes.kept_count
      if count > 0 || kept > 0
        refresh_link_preview
        actions = [] of String
        actions << "saved your edits as #{Gori.plural(count, "new note")}" if count > 0
        actions << "kept #{Gori.plural(kept, "changed note")} open" if kept > 0
        notice = "notes changed in another session — #{actions.join(", ")}"
        @host.notifications.push(:warn, notice, goto: Jobs::Goto.new(:notes))
        @host.status(notice)
      end
      true
    end

    # Every tick, whichever tab is up: a refused save left behind on another tab is retried too.
    # Returns whether to redraw.
    def autosave(now : Time::Instant) : Bool
      @autosave.tick(now, @notes.unsaved_revision) do
        result = @notes.autosave(@host.session.store)
        @host.status(HELD_NOTICE) if result.conflict? && @host.active_tab == :notes
        result
      end
    end

    HELD_NOTICE = "notes changed elsewhere — esc saves and keeps both"

    protected def unsaved_mark? : Bool
      @autosave.blocked?
    end

    # A close's own save: the note is already gone from the strip, so "your text is still
    # here" would be false. The close stays pending (`@deleted_ids`) and the next save retries.
    CLOSE_REFUSED = "closed here, but NOT yet removed from the project — project busy; the next save retries"

    # Open a fresh note and drop into it (^N from the tab bar / strip / editor).
    # The Notes tab is always already active when this fires, so only the body focus
    # changes (mirrors Repeater's ^N).
    def notes_new : Nil
      @notes.new_note
      reveal_active_subtab
      @notes.enter_insert!
      @host.focus_body
      @created_notice = notice = "new note (#{@notes.count})"
      @host.status(notice)
    end

    # Create a blank note without focusing the Notes tab (link-picker "create +
    # link" path). Persists immediately and returns the new note's stable id.
    def create_blank_note_id : Int64
      save_notes
      @notes.new_note
      save_notes
      @notes.current_note_id
    end

    # A note created WITHOUT focusing the Notes tab — the retest Diff's one-keystroke exit,
    # and the sibling of `create_blank_note_id` above.
    #
    # The note is minted BLANK and its id handed to the block, whose return becomes the body.
    # That order is the point: a caller that attaches evidence needs the id first, and unlike
    # `insert_issue` — one transaction for the issue AND its flow link — the note path has two
    # writes that can disagree. Building the body before the link let it say "linked to this
    # record" over a link the store had refused, which is a false evidence claim in something
    # an operator pastes into a deliverable.
    #
    # Returns {stable id, whether it reached disk}. The id is minted locally and is stable
    # either way, so a link filed against it resolves as soon as the buffer does save; the
    # flag exists so the caller's toast can say "not saved yet" rather than claim a write the
    # store refused — which is the whole reason `save_notes` reports at all.
    def create_note(& : Int64 -> String) : {Int64, Bool}
      save_notes
      @notes.new_note
      id = @notes.current_note_id
      @notes.set_current_text(yield id)
      # `link_preview` is ONE view-level string, not per note, so a new current note inherits
      # whatever the last one showed until this runs. `notes_duplicate` calls it right after
      # `duplicate_current` for exactly this reason, and a block that linked nothing would
      # otherwise leave the previous note's evidence line under this one.
      refresh_link_preview
      {id, save_notes}
    end

    # Content-only clone of the active note (new id; entity_links not copied).
    # Duplicates the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule).
    def notes_duplicate : Nil
      # The clone happens either way — it is in-memory, and the source note keeps its text and
      # its dirty flag — but a "duplicated note" line would paint over the refusal `save_notes`
      # just posted, which is the one thing the operator needs to see.
      saved = save_notes
      msg = "duplicated note"
      if refs = batch_subtab_refs
        batch = duplicate_marked_subtabs(refs, "note") { |i| @notes.duplicate_at(i) }
        return unless batch
        msg = batch
      else
        @notes.duplicate_current
      end
      reveal_active_subtab
      refresh_link_preview
      @host.focus_body
      @host.status("#{msg} (#{@notes.count} open)") if saved
    end

    # Close the current note (^W) — after a confirm, since it leaves the project. A
    # blank note has nothing to lose, so it closes immediately. NotesView keeps ≥1.
    # ^W closes the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule). A lone blank note still closes without
    # asking; a batch always asks, because it can discard notes that are not on screen.
    def notes_close : Nil
      if refs = batch_subtab_refs
        confirm_notes(refs, "CLOSE NOTES", "Close #{marked_subtab_phrase(refs.size)}?\nRemoves notes and links from the project.\nText recovery in this window only (#{CLOSED_LIMIT} notes, #{CLOSED_MIB} MiB total).",
          "close") { close_marked_notes(refs) }
        return
      end
      links = begin
        @host.session.store.list_links(Store::LinkOwnerKind::Note, @notes.current_note_id)
      rescue DB::Error | SQLite3::Exception
        return @host.status("note NOT removed — could not check its links", :error)
      end
      if @notes.current_blank? && links.empty?
        do_notes_close
        return
      end
      # By identity at answer time: a peer reload under the modal can move the selection.
      return unless ref = @notes.note_at(@notes.current_index)
      loss = links.empty? ? "Removes this note from the project." : "Removes this note and #{Gori.plural(links.size, "link")}."
      unless @notes.current_blank?
        loss += ref.fits?(CLOSED_BYTES) ? "\nReopen text only in this window." : "\nOver #{CLOSED_MIB} MiB. Cannot reopen."
      end
      confirm_notes([ref] of SubtabRef, "CLOSE NOTE", "Close “#{@notes.current_label}”?\n#{loss}", "close") do
        (idx = subtab_index_of(ref)) ? do_notes_close(idx) : @host.status("already closed")
      end
    end

    # A reload may reuse the exact same Note object for new text while
    # the prompt is open. The old confirmation only covers the old text.
    private def confirm_notes(refs : Array(SubtabRef), title : String, message : String,
                              label : String, &action : -> Nil) : Nil
      versions = refs.map { |ref| ref.as(NotesView::Note).edits }
      @host.confirm(title, message, confirm_label: label, danger: true) do
        if refs.each_with_index.any? { |ref, i| ref.as(NotesView::Note).edits != versions[i] }
          @host.status("Notes changed while confirming. Review them and try again.")
        else
          action.call
        end
      end
    end

    private def close_marked_notes(refs : Array(SubtabRef)) : Nil
      msg = close_marked_subtabs(refs)
      refresh_link_preview
      @host.status(msg)
      save_notes(CLOSE_REFUSED)
      @host.resolve_subtab_focus
    end

    # Notes rows are persisted through the notes doc, not a per-row DELETE, so a close here
    # can never leave a saved session behind the way a repeater/fuzz row can.
    protected def close_subtab_at(idx : Int32) : Bool
      close_note_at(idx)
      false
    end

    private def do_notes_close(idx : Int32 = @notes.current_index) : Nil
      close_note_at(idx)
      refresh_link_preview
      @host.status("closed note (#{@notes.count} open)")
      # A close deletes the persisted note now so peers see the change immediately.
      save_notes(CLOSE_REFUSED)
    end

    # Close note `idx`. Notes keeps ≥1 — closing the last one leaves a fresh blank note behind
    # (NotesView#close_note_at).
    #
    # A note that IS on disk keeps its `entity_links` until `Notes.save` drops them, once the
    # write has committed. Dropping them on the keypress destroyed the operator's evidence
    # against a document that had not been written yet, so a save the project's writer then
    # refused left the note on disk with its links already gone.
    #
    # A note this session minted and never saved is the other half: nothing on disk can bring
    # it back, so no later commit will ever reach its links and they would sit in
    # `entity_links` for the life of the project. That one is dropped here, where the only
    # copy of it is being discarded (`NotesView#unpersisted?`).
    private def close_note_at(idx : Int32) : Nil
      return unless note = @notes.note_at(idx)
      local_only = @notes.unpersisted?(note.id)
      return unless closed_id = @notes.close_note_at(idx)
      if text = @notes.recovery_text(note, CLOSED_BYTES)
        remember_closed(text)
      end
      return unless local_only
      @host.session.store.delete_links_for_owner(Store::LinkOwnerKind::Note, closed_id)
    end

    private def remember_closed(text : String) : Nil
      @closed << text
      while @closed.size > CLOSED_LIMIT || @closed.sum(&.bytesize) > CLOSED_BYTES
        @closed.shift
      end
    end

    def reopen_note : Nil
      text = @closed.pop?
      return @host.status("No closed note in this project window") unless text
      @notes.new_note
      @notes.set_current_text(text)
      @notes.exit_insert!
      reveal_active_subtab
      refresh_link_preview
      @host.focus_body
      # Keep a write refusal or a concurrent-edit warning visible.
      return unless save_notes && @notes.saved_copy_count.zero? && @notes.kept_count.zero?
      @host.status("Recovered note text as a new note without links")
    end

    # Copy selection (or current line) in READ mode.
    def notes_copy : Nil
      text = @notes.copy_text
      copy_text(text)
    end

    # The selection (or current line) text without the clipboard write — for the
    # "Send selection to" flow. Gated upstream by read_selection_active?.
    def selection_text : String
      @notes.copy_text
    end

    def selection_active? : Bool
      @notes.selection?
    end

    def select_line : Nil
      @notes.select_line
    end

    def clear_selection : Nil
      @notes.clear_selection
    end

    # Copy the entire current note (space menu).
    def notes_copy_all : Nil
      text = @notes.current_text
      if text.empty?
        @host.status("nothing to copy")
        return
      end
      written = Clipboard.copy(text)
      @host.status("copied note to clipboard (#{written}b)#{Clipboard.note(written, text)}")
    end

    # Wipe the current note's text (the sub-tab stays open). Confirm-gated like every
    # other destructive action — clear_current resets the TextArea, which drops the
    # undo stack, so a stray `c` would otherwise wipe authored text with no recovery.
    # Skip the prompt when the note is already blank (nothing to lose).
    def notes_clear : Nil
      return if @notes.current_blank?
      # By identity at answer time, as notes_close: a peer reload under the modal can move the
      # selection, and the note named here is the one to clear.
      return unless note = @notes.note_at(@notes.current_index)
      confirm_notes([note] of SubtabRef, "CLEAR NOTE", "Clear this note's text?\nThis can't be undone.", "clear") do
        if subtab_index_of(note)
          @notes.clear_current(note)
          @host.status("note cleared")
        else
          @host.status("already closed")
        end
      end
    end

    # Write the note selected when the export overlay opened to `path`. Returns
    # true when the shell should close the popup; false keeps it up so a correctable failure
    # (a read-only directory, a path that lost its parent) doesn't cost the typed path.
    #
    # Deliberately NO save_notes first, unlike notes_duplicate / notes_links: `current_text`
    # reads the live in-memory TextArea, so the export already carries unsaved edits — the
    # bytes on screen, which is what the user means by "this note". Exporting mutates no gori
    # state and so should have no persistence side effect.
    #
    # The bytes go out VERBATIM — no scrub_controls. That helper exists for text headed to a
    # live terminal (see the split in `gori run issues`: the --export branch writes raw, the
    # STDOUT branch scrubs). A .md file is not a TTY, and scrubbing would corrupt whatever the
    # operator captured into the note.
    def notes_export_to(destination : ProjectArchive::ExportDestination, text : String) : Bool
      path = destination.path
      ProjectArchive.write_export_file(destination, text.ends_with?('\n') ? text : "#{text}\n", @host.session.project)
      @host.status("exported note → #{path}")
      true
    rescue ex
      @host.status("export failed: #{ex.message}", :error)
      false
    end
  end
end
