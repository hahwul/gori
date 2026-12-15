require "../verb"

module Gori
  module Verbs
    # The Notes tab's space-menu / palette actions. The body captures every
    # printable key (literal text), so these single-letter mnemonics never collide —
    # they fire only from the bottom-right space menu (reachable from the sub-tab
    # strip) and the command palette. Mnemonics are unique within the Notes scope.
    def self.register_notes(r : Verb::Registry) : Nil
      in_notes = ->(ctx : Verb::ExecContext) { ctx.current_tab == :notes }

      r.register Verb::Definition.new(
        "notes.new", "New note", "Open a fresh blank note sub-tab",
        Verb::Scope::Notes, [Verb::Chord.new("n", ctrl: true)],
        available: in_notes, intent: :new, section: :subtab) { |ctx| ctx.notes_new; nil }

      r.register Verb::Definition.new(
        "notes.close", "Close note", "Close the active note sub-tab (keeps at least one)",
        Verb::Scope::Notes, [Verb::Chord.new("w", ctrl: true)],
        available: in_notes, intent: :close, section: :subtab) { |ctx| ctx.notes_close; nil }

      r.register Verb::Definition.new(
        "notes.reopen", "Reopen closed note", "Recover text from this window as a new note without links",
        Verb::Scope::Notes, available: in_notes, menu: :palette, keywords: %w[undo restore recover]) { |ctx| ctx.reopen_note; nil }

      # Content-only clone (new note id; entity_links are not copied). Tagged :subtab so
      # it fronts the strip's Space menu; 'd' is free in COMMON ∪ :subtab.
      r.register Verb::Definition.new(
        "notes.duplicate-subtab", "Duplicate sub-tab", "Open a new note sub-tab with the same text",
        Verb::Scope::Notes, available: in_notes, intent: :duplicate, section: :subtab) { |ctx| ctx.notes_duplicate_subtab; nil }

      # Search-and-jump across note sub-tabs (section :tab, tab-bar space menu — like
      # repeater.find-subtab). A jump path that doesn't need Ctrl+digit.
      #
      # 'f', the letter the STRIP binds for this picker in every tab that has one. It read
      # 's' until the key audit, which is a letter the strip does not answer to; `notes.find`
      # (find INSIDE the note, a body action) took the shifted 'F' beside it.
      r.register Verb::Definition.new(
        "notes.find-subtab", "Search sub-tabs", "Filter the open notes and jump to one",
        Verb::Scope::Notes,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :notes && ctx.subtab_search_count >= 1 },
        intent: :find_subtab, section: :tab) { |ctx| ctx.subtab_search_open; nil }

      # Inline `/` filter bar over the note sub-tab strip (issue #121) — narrows chips by
      # name / free-text over the body. '/' is the shared filter idiom (unique in :tab).
      r.register Verb::Definition.new(
        "notes.filter-subtabs", "Filter sub-tabs", "Filter the note sub-tab strip by name / text",
        Verb::Scope::Notes,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :notes && ctx.subtab_search_count >= 2 },
        intent: :filter, section: :tab) { |ctx| ctx.subtab_filter_open; nil }

      # Sub-tab multi-select (#683). `t` marks a chip and `⇧T` marks the strip; ^W then
      # closes every marked one, `space ▸ r` sends them, and so on — the existing verbs
      # widen what they TARGET rather than growing batch twins. Menu-only, NO chords:
      # `@focus == :subtabs` returns before the keymap, so a chord could never fire on the
      # strip, and it WOULD fire in the body, marking sub-tabs while the operator types.
      r.register Verb::Definition.new(
        "notes.subtab-mark", "Mark sub-tab", "Mark or unmark the active sub-tab (the strip's `t`) — the actions above then act on every marked one",
        Verb::Scope::Notes, available: subtab_mark_ready(:notes), intent: :mark, section: :subtab) { |ctx| ctx.subtab_mark_toggle; nil }
      r.register Verb::Definition.new(
        "notes.subtab-mark-all", "Mark all sub-tabs", "Mark every note the sub-tab filter shows — the actions above then act on all of them",
        Verb::Scope::Notes, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :notes && ctx.subtab_search_count >= 2 }, intent: :mark_all, section: :subtab) { |ctx| ctx.subtab_mark_all; nil }
      r.register Verb::Definition.new(
        "notes.subtab-mark-clear", "Clear marks", "Drop every sub-tab mark (esc on the strip does the same)",
        Verb::Scope::Notes, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :notes && ctx.subtab_marked_count > 0 }, intent: :mark_clear, section: :subtab) { |ctx| ctx.subtab_mark_clear; nil }

      # The single smart Copy (see repeater.copy in verbs/history.cr) — copy-all is gone.
      # `y` in READ, `^Y` in INS — one verb. See repeater.copy in verbs/history.cr for why
      # Copy is available while typing at all (an INS selection had no way to be copied).
      in_notes_copy = ->(ctx : Verb::ExecContext) do
        ctx.current_tab == :notes && (ctx.notes_read_mode? || ctx.editor_focused?)
      end
      r.register Verb::Definition.new(
        "notes.copy", "Copy", "Copy the selected text, or the whole current note if nothing is selected, to the clipboard",
        Verb::Scope::Notes, [Verb::Chord.new("y"), Verb::Chord.new("y", ctrl: true)],
        available: in_notes_copy, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "notes.clear", "Clear note", "Clear the current note's text",
        Verb::Scope::Notes, available: in_notes, intent: :clear_input, group: :danger) { |ctx| ctx.notes_clear; nil }

      # Export the note as Markdown. Mnemonic 'E', not 'e' or 'x': 'e' is Edit-in-$EDITOR
      # and 'x' is read_edit.cr's Select line, both already in this scope. A capital follows
      # the precedent 'S' (Send selection to) sets right next to it. No chord either — the
      # NO chord, unlike `issues.export-key` / `sequence.export` which both bind ⇧E — and that
      # is not drift. Those two surfaces are LISTS; this one is a full-text editor, so ⇧E is
      # the printable character `E` and would be typed into the note rather than exporting it.
      # The space menu and the palette are the only ways in, by construction.
      r.register Verb::Definition.new(
        "notes.export", "Export note…", "Write the current note's text to a Markdown file",
        Verb::Scope::Notes, available: in_notes, intent: :export) { |ctx| ctx.notes_export; nil }

      # `o` (open it elsewhere), not `e`: `e` renames a sub-tab on the other eight strips, and a
      # pane letter on a tab with a strip stays off the strip's nine (`Verb::Lexicon`).
      r.register Verb::Definition.new(
        "notes.edit", "Edit in $EDITOR", "Open the current note in the external editor",
        Verb::Scope::Notes, available: in_notes, mnemonic: 'o') { |ctx| ctx.notes_edit; nil }

      r.register Verb::Definition.new(
        "notes.goto", "Go to line", "Jump the cursor to a line number",
        Verb::Scope::Notes, available: in_notes, menu: :palette) { |ctx| ctx.notes_goto; nil }

      # 's' and not 'f': the strip's `f` finds a SUB-TAB, and `notes.find-subtab` carries that
      # letter now — one of the nine the SUB-TABS bucket reserves in every Notes view. It
      # takes the 's' that `notes.find-subtab` vacated, so the pair is a straight swap and
      # "Search in note" keeps a letter of its own rather than living one shift above a
      # different find. `^F` is the real key either way and is unaffected.
      r.register Verb::Definition.new(
        "notes.find", "Find in note", "Search for text in the current note",
        Verb::Scope::Notes, available: in_notes, mnemonic: 's') { |ctx| ctx.notes_find; nil }

      r.register Verb::Definition.new(
        "notes.links", "Manage links", "View/add/remove related History/Repeater/Fuzzer/Miner URLs",
        Verb::Scope::Notes, available: in_notes, intent: :link) { |ctx| ctx.notes_links; nil }
    end
  end
end
