require "../verb"

module Gori
  module Verbs
    def self.register_issues(r : Verb::Registry) : Nil
      # create from History (selected flow, or ONE issue LINKING every marked flow — #442).
      # Gates on the effective target set, which also aligns the gate with what the handler
      # already acted on (history_target_flow_id: the open detail's flow).
      r.register Verb::Definition.new(
        "issue.create", "Add issue", "Create an issue from the selected flow (every marked flow is attached as a link)", Verb::Scope::Body,
        [Verb::Chord.new("f", shift: true)],
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? }, intent: :file_issue, group: :triage, keywords: ["new issue"]) { |ctx| ctx.issue_create; nil }

      # issues list
      r.register Verb::Definition.new(
        "issues.down", "Select next issue", "Move down", Verb::Scope::Issues,
        [Verb::Chord.new("down"), Verb::Chord.new("j")], hidden: true) { |ctx| ctx.issues_move(1); nil }

      r.register Verb::Definition.new(
        "issues.up", "Select previous issue", "Move up", Verb::Scope::Issues,
        [Verb::Chord.new("up"), Verb::Chord.new("k")], hidden: true) { |ctx| ctx.issues_move(-1); nil }

      # open/delete are NON-hidden so they join New in the Issues list's "space" menu
      # (and the palette's typed search from this tab, #1282). open carries the
      # :open intent ('o') — its primary chord is enter/l, which would otherwise
      # front the menu with the unintuitive 'l'.
      # Gated on a row like the other row verbs below (copy, delete, mark): on an empty list
      # it was the menu's first row and did nothing. The list-level rows (mark all, export,
      # clear) stay ungated, because each answers an empty list by saying so.
      r.register Verb::Definition.new(
        "issues.open", "Open issue", "View/edit the selected issue", Verb::Scope::Issues,
        [Verb::Chord.new("enter"), Verb::Chord.new("l"), Verb::Chord.new("right")],
        available: ->(ctx : Verb::ExecContext) { !ctx.selected_issue_id.nil? }, intent: :open) { |ctx| ctx.issues_open; nil }

      r.register Verb::Definition.new(
        "issues.filter", "Filter issues", "Filter the list (severity:/status:/host:/free text)",
        Verb::Scope::Issues, [Verb::Chord.new("/")], intent: :filter) { |ctx| ctx.issues_query; nil }

      r.register Verb::Definition.new(
        "issues.new", "New issue", "Create a blank issue", Verb::Scope::Issues,
        [Verb::Chord.new("n")], intent: :new) { |ctx| ctx.issues_new; nil }

      # The BATCH gate: "is there anything to act on", where anything = the marks if any are
      # set, else the cursor row. Equivalent to "a row is selected" when nothing is marked, so
      # it only adds the case where every mark has scrolled out from under the cursor.
      issues_targets = ->(ctx : Verb::ExecContext) { !ctx.selected_issue_ids.empty? }

      # `y` on the LIST (the detail's `issue.copy` copies the notes): the cursor row, or every
      # marked row, as `[severity] title (host)` lines.
      r.register Verb::Definition.new(
        "issues.copy-row", "Copy", "Copy the cursor row — or every marked row — as `[severity] title (host)` lines",
        Verb::Scope::Issues, [Verb::Chord.new("y")], available: issues_targets, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "issues.delete", "Delete issue", "Delete the selected issue (or every marked one)",
        Verb::Scope::Issues, [Verb::Chord.new("d")],
        available: issues_targets, group: :danger, intent: :delete) { |ctx| ctx.issues_delete; nil }

      # ⇧X — the whole-tab wipe, in the fifth scope that has one. `history.clear`,
      # `probe.clear`, `authorize.clear` and `activity.clear` are the siblings (#899), `X` is
      # the space-menu letter in all five, and `:wipe` is the band that makes the family
      # readable straight off the registry — a selection-delete like `issues.delete` above is
      # `:danger` and may ride a bare letter; a store-emptier may not.
      #
      # This tab was left out of that rollout, which is the whole reason the chord is here.
      # The gesture shipped as "one chord clears a tab", and the one tab holding hand-written
      # writeups answered nothing at all — a key that silently does nothing on one member of
      # an advertised family teaches that it might do nothing on any of them, which is the
      # opposite of what a wipe key has to be trusted for.
      #
      # Bare `x` is free in this scope, as the convention requires: it means "Select line" in
      # Scope::IssuesDetail one ↵ away (read_edit.cr), never in the LIST, so the two can no
      # more resolve on one keystroke than Probe's ⇧X and its Rules-sub-tab `x` can. ⇧E
      # (export) and ⇧T (mark all) are this scope's other shifted letters; neither is
      # destructive, so neither is a slip away from one that is.
      #
      # NOT mark-aware, deliberately: `d` is the verb that acts on a marked set, and a wipe
      # that quietly meant "the marks" on some presses and "everything" on others would be a
      # second meaning on the app's one destructive chord. The confirm names the total.
      #
      # `Chord.new("x", shift: true)`, NOT `Chord.new("X")`: `Keybind.from_event` normalises a
      # typed capital to shift+lowercase, so the capital spelling never fires (`validate_chords!`
      # raises on one at boot since #902). `menu_key` skips shift chords, hence the intent.
      r.register Verb::Definition.new(
        "issues.clear", "Clear issues", "Delete ALL issues for this project (asks first)",
        Verb::Scope::Issues, [Verb::Chord.new("x", shift: true)],
        intent: :wipe, group: :wipe) { |ctx| ctx.issues_clear; nil }

      # Severity/status from the LIST, so re-triaging a set is one pass: mark five, pick
      # "False positive" once. Same ExecContext methods as the detail-scope pair below —
      # they resolve through selected_issue_ids, so there is one implementation and no
      # `issues.batch-*` twin. Menu keys match the detail's ('s'/'c'); a different scope, so
      # validate_menu_keys! sees no collision.
      r.register Verb::Definition.new(
        "issues.set-severity", "Set severity", "Pick the severity for the selected/marked issues",
        Verb::Scope::Issues, [] of Verb::Chord,
        available: issues_targets, intent: :set_severity) { |ctx| ctx.issue_set_severity; nil }

      r.register Verb::Definition.new(
        "issues.set-status", "Set status", "Pick the triage status for the selected/marked issues",
        Verb::Scope::Issues, [] of Verb::Chord,
        available: issues_targets, intent: :set_status) { |ctx| ctx.issue_set_status; nil }

      # Scoring belongs on the SAME menu as severity, not three keys down inside the title
      # form: severity is what a cvss decides, so an operator reaching for one is reaching
      # for the other. `V` in BOTH scopes, like the pair above — lowercase `v` is the notes
      # pane's clear-selection in IssuesDetail (verbs/read_edit.cr), and a key that means one
      # thing in the list and another in the detail is worse than a shifted one.
      r.register Verb::Definition.new(
        "issues.set-cvss", "Set CVSS", "Score the selected/marked issues (severity follows)",
        Verb::Scope::Issues, [] of Verb::Chord,
        available: issues_targets, intent: :set_cvss) { |ctx| ctx.issue_set_cvss; nil }

      # --- multi-select marks (the History list's gestures, #442) ---
      # Marks make the EXISTING space menu act on N issues — every batch verb above reads
      # ctx.selected_issue_ids ("marks if any, else the cursor row"). Scope::Issues belongs to
      # this tab alone (as Scope::Body belongs to History), so no per-verb tab gate is needed.
      #
      # `t` is the same mark key History uses, deliberately: it is the one gesture that has to
      # feel identical across every list, and marking is a many-times-per-minute triage
      # action (the L1 claim in docs/guide/hotkeys). It DOES pair with `t` = Edit title one
      # ↵ away in Scope::IssuesDetail — the two never resolve together (Keymap#lookup is
      # per-scope) and the detail is a modal drill-in, so the cross-tab consistency wins.
      r.register Verb::Definition.new(
        "issues.mark-toggle", "Mark issue", "Mark/unmark this issue and step down — the space menu then acts on every marked issue",
        Verb::Scope::Issues, [Verb::Chord.new("t")],
        available: ->(ctx : Verb::ExecContext) { !ctx.selected_issue_id.nil? },
        intent: :mark) { |ctx| ctx.issues_mark_toggle; nil }

      # ⇧T, the list's Ctrl+A: mark everything the CURRENT filter shows, so `/ severity:high`
      # then ⇧T marks exactly those. The chord is Chord.new("t", shift: true), NOT
      # Chord.new("T") — Keybind.from_event normalises a typed capital to shift+lowercase, so
      # a "T" chord would never fire; menu_key skips shift chords, hence the intent's lexicon letter.
      r.register Verb::Definition.new(
        "issues.mark-all", "Mark all (filtered)", "Mark every issue the current filter shows",
        Verb::Scope::Issues, [Verb::Chord.new("t", shift: true)],
        intent: :mark_all) { |ctx| ctx.issues_mark_all; nil }

      # esc clears too (IssuesController#handle_body_key shadows issues.leave only while marks
      # are set) — that's the reflex; this is the discoverable form. Menu-only: 'N' is free in
      # this scope, and clearing is not worth a chord of its own.
      r.register Verb::Definition.new(
        "issues.mark-clear", "Clear marks", "Drop every mark (esc does the same)",
        Verb::Scope::Issues,
        available: ->(ctx : Verb::ExecContext) { ctx.marked_issue_count > 0 },
        intent: :mark_clear) { |ctx| ctx.issues_mark_clear; nil }

      # ⇧↑/⇧↓ extend a contiguous range from the anchor — the keyboard form of a GUI
      # shift+click, and free here: Keymap#lookup matches a Chord record EXACTLY, so
      # Chord("up", shift: true) never collided with issues.up's Chord("up"); it simply fell
      # through to a no-op. Hidden, like the other nav primitives.
      r.register Verb::Definition.new(
        "issues.mark-extend-down", "Extend marks down", "Extend the marked range one row down",
        Verb::Scope::Issues, [Verb::Chord.new("down", shift: true)],
        hidden: true) { |ctx| ctx.issues_mark_extend(1); nil }

      r.register Verb::Definition.new(
        "issues.mark-extend-up", "Extend marks up", "Extend the marked range one row up",
        Verb::Scope::Issues, [Verb::Chord.new("up", shift: true)],
        hidden: true) { |ctx| ctx.issues_mark_extend(-1); nil }

      r.register Verb::Definition.new(
        "issues.leave", "Back to menu", "Return focus to the tab menu", Verb::Scope::Issues,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.focus_pane(:menu); nil } # esc only; ← was a tab-bar overshoot

      # issue detail
      r.register Verb::Definition.new(
        "issue.close", "Back to list", "Return to the issues list", Verb::Scope::IssuesDetail,
        [Verb::Chord.new("escape"), Verb::Chord.new("left"), Verb::Chord.new("h")], hidden: true) { |ctx| ctx.issue_close; nil }

      # ⇧N/⇧P: the next/previous ISSUE, without leaving the drill-in. Same spelling as
      # History's, Probe's and the Comparer's pair — one control, four steppers (see
      # verbs/history.cr for the spelling and for why it is neither ⇧J/⇧K nor a bare `n`).
      #
      # The bare-`n` half of that reasoning lands hardest HERE: `issues.new` above is `n` in
      # Scope::Issues, one `esc` from this scope, and it creates a blank issue. Two scopes,
      # one letter, one of them a state change — and `validate_chords!` cannot see the pair
      # because its seen-set is per Scope.
      r.register Verb::Definition.new(
        "issue.next-item", "Next issue", "Open the next issue in the list without leaving the detail",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("n", shift: true)],
        hidden: true) { |ctx| ctx.issue_step_item(1); nil }

      r.register Verb::Definition.new(
        "issue.prev-item", "Previous issue", "Open the previous issue in the list without leaving the detail",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("p", shift: true)],
        hidden: true) { |ctx| ctx.issue_step_item(-1); nil }

      # Severity/status edits live on the Space menu (a colour picker) so arrows
      # never change them by accident. The bracket/brace chords stay as hidden
      # power-shortcuts (one-step cycling); the pickers are the discoverable path.
      r.register Verb::Definition.new(
        "issue.set-severity", "Set severity", "Pick this issue's severity",
        Verb::Scope::IssuesDetail, [] of Verb::Chord, intent: :set_severity) { |ctx| ctx.issue_set_severity; nil }

      r.register Verb::Definition.new(
        "issue.set-status", "Set status", "Pick this issue's triage status",
        Verb::Scope::IssuesDetail, [] of Verb::Chord, intent: :set_status) { |ctx| ctx.issue_set_status; nil }

      r.register Verb::Definition.new(
        "issue.set-cvss", "Set CVSS", "Score this issue with the CVSS calculator (severity follows)",
        Verb::Scope::IssuesDetail, [] of Verb::Chord, intent: :set_cvss) { |ctx| ctx.issue_set_cvss; nil }

      # No chord. They sat on `]` / `[` — the Global prev/next-tab chords — hidden and unhinted,
      # so `]` inside an issue raised its severity where everywhere else it moved a tab. Both
      # are palette-only (#1282): Set severity (`s`) is the menu's way to change it.
      r.register Verb::Definition.new(
        "issue.severity-up", "Raise severity", "Increase severity", Verb::Scope::IssuesDetail,
        [] of Verb::Chord, menu: :palette) { |ctx| ctx.issue_severity(1); nil }

      r.register Verb::Definition.new(
        "issue.severity-down", "Lower severity", "Decrease severity", Verb::Scope::IssuesDetail,
        [] of Verb::Chord, menu: :palette) { |ctx| ctx.issue_severity(-1); nil }

      # edit-notes/edit-title/open-flow/repeater-flow/delete are NON-hidden so they front
      # the issue-detail "space" action menu (parity with the History detail; the
      # palette's typed search finds them from here too, #1282). Each menu key derives
      # from its plain chord — the key you'd press directly. severity/status keep their
      # bracket chords ([ ] { }) hidden (awkward as menu mnemonics; discoverable in Help).
      # The single smart Copy (see repeater.copy in verbs/history.cr) — copy-all is gone.
      # `y` in READ, `^Y` in INS — see repeater.copy in verbs/history.cr.
      in_issues_notes_copy = ->(ctx : Verb::ExecContext) do
        ctx.issues_notes_read_mode? || (ctx.current_tab == :issues && ctx.editor_focused?)
      end

      r.register Verb::Definition.new(
        "issue.copy", "Copy", "Copy the selected notes text, or the whole notes if nothing is selected, to the clipboard",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("y"), Verb::Chord.new("y", ctrl: true)],
        available: in_issues_notes_copy, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "issue.edit-notes", "Edit notes", "Edit the issue notes inline (i/↵/e)", Verb::Scope::IssuesDetail,
        [Verb::Chord.new("e")], intent: :edit) { |ctx| ctx.issue_edit_notes; nil }

      # There is no ⇧←/→ h-scroll pair here any more: the notes pane soft-wraps, so nothing
      # sits off to the side to scroll to, and `IssuesController#handle_notes_read_key` had
      # already taken the chord back for the character selection every other text pane gives it.

      r.register Verb::Definition.new(
        "issue.delete", "Delete issue", "Delete this issue", Verb::Scope::IssuesDetail,
        [Verb::Chord.new("d")], group: :danger, intent: :delete) { |ctx| ctx.issues_delete; nil }

      r.register Verb::Definition.new(
        "issue.status-up", "Advance status", "Cycle triage status forward (open→confirmed→fp→resolved)",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("}")], hidden: true) { |ctx| ctx.issue_status(1); nil }

      r.register Verb::Definition.new(
        "issue.status-down", "Revert status", "Cycle triage status backward", Verb::Scope::IssuesDetail,
        [Verb::Chord.new("{")], hidden: true) { |ctx| ctx.issue_status(-1); nil }

      r.register Verb::Definition.new(
        "issue.edit-title", "Edit title/severity", "Rename the issue, score it, and set its severity",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("t")], menu: :palette) { |ctx| ctx.issue_edit_title; nil }

      # There is no `issue.open-flow` here any more. `o` opened "the linked flow" in History,
      # which is the act `s` already performs on the FIRST RELATED row — the row that primary
      # flow now IS (see `IssuesView#reload_detail_links`). Two keys for one jump, one of them
      # reaching a fact the card no longer shows separately, is the duplication this scope was
      # carrying; `s` is the one that generalises to every row. A user keybinding naming the
      # dropped id is discarded rather than raising (`Hotkeys.rebindable_overrides` filters
      # through `registry[id]?`), the same way the old per-format export ids were.
      #
      # `r` stays, and acts on the ROW under the cursor: a live flow re-opens in a Repeater
      # tab, a FROZEN row duplicates its frozen request the way the Evidence tab's `r` does
      # (nothing is sent either way), and a cursor on a row that is neither — a fuzz session,
      # a live repeater tab that `s` already reaches — falls back to the issue's first flow
      # row, which is what `r` has always meant here. `:send` and the "Send to Repeater"
      # title match `sitemap.repeater`, the sibling gesture on the same letter.
      r.register Verb::Definition.new(
        "issue.repeater-flow", "Send to Repeater", "Send the selected related exchange to Repeater (the first flow row when the cursor is on neither a flow nor a frozen copy)",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("r")], group: :send, intent: :to_repeater, pinned: true) { |ctx| ctx.issue_repeater_flow; nil }

      r.register Verb::Definition.new(
        "issue.fuzz-flow", "Send to Fuzzer", "Open the selected related flow as a Fuzzer tab (the first flow row when the cursor is on none)",
        Verb::Scope::IssuesDetail, group: :send, intent: :to_fuzzer, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.issue_fuzz_flow; nil }

      r.register Verb::Definition.new(
        "issue.links", "Manage links", "View/add/remove related History/Repeater/Fuzzer/Miner URLs",
        Verb::Scope::IssuesDetail, intent: :link) { |ctx| ctx.issue_links; nil }

      r.register Verb::Definition.new(
        "issue.open-link", "Show related exchange", "Show the selected related row's request/response in place",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("enter")], hidden: true) { |ctx| ctx.issue_open_link; nil }

      # The other half of ↵ (#1038 follow-up): ↵ SHOWS the row's exchange, `s` GOES to where
      # it lives. Two keys, one action each — the grammar the Evidence tab already has
      # (`↵ open · s source`), where a RELATED row used to answer ↵ two different ways
      # depending on a badge two columns to its left.
      #
      # Offered on every row a cursor can sit on: each kind HAS a source tab, and one that is
      # pruned, closed or (a Repeater id) reused is answered with the reason. `s` is free as a
      # bare chord in this scope — the `'s'` here is `issue.set-severity`'s SPACE-MENU
      # mnemonic, a different thing — and it shadows the Global scope-lens `s` the way
      # Comparer's swap and the Evidence tab's own source key already do (verb/conflicts.cr).
      # Its menu key is spelled `g` (go) for that same reason: `s` in the menu is taken.
      r.register Verb::Definition.new(
        "issue.goto-link", "Go to source", "Open the selected related item in its own tab",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("s")],
        available: ->(ctx : Verb::ExecContext) { ctx.issue_related_goto? }, mnemonic: 'g') { |ctx| ctx.issue_goto_link; nil }

      # Frozen evidence (#1038). `f` on a LIVE History/Repeater row of RELATED copies its
      # current exchange into an immutable `issue_evidence` row — the answer to "what exact
      # bytes proved this", which a link (a pointer the next send or the retention sweep can
      # hollow out) cannot give. Gated on the row under the cursor being freezable: a fuzz or
      # miner session has no single exchange, and a stale row has no bytes left to copy.
      r.register Verb::Definition.new(
        "issue.freeze-link", "Freeze as evidence", "Copy the selected related flow/repeater exchange into immutable issue evidence",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("f")],
        available: ->(ctx : Verb::ExecContext) { ctx.issue_related_freezable? }, mnemonic: 'f') { |ctx| ctx.issue_freeze_link; nil }

      # The frozen copy's ONLY way out — a confirm, then the row goes. Danger band like the
      # issue delete beside it: the bytes are not recoverable from the source, which is the
      # whole point of having frozen them.
      r.register Verb::Definition.new(
        "issue.evidence-delete", "Delete frozen evidence", "Delete the selected frozen evidence copy (asks first)",
        Verb::Scope::IssuesDetail, [] of Verb::Chord,
        available: ->(ctx : Verb::ExecContext) { ctx.issue_related_frozen? }, mnemonic: 'D', group: :danger) { |ctx| ctx.issue_evidence_delete; nil }

      # An Issue's RETEST (#1036) — the ordered Repeater steps that reproduce the finding and
      # the last run's result table, in one card.
      #
      # A shifted chord and no bare letter, deliberately. Every bare
      # letter this scope has left means something else one keystroke away (`r` is Repeater
      # evidence right here, `t` edits the title, `e` edits the notes), and a retest RUN
      # sends real requests — so it may not ride a letter a slip can reach. `⇧R` is spelled
      # `Chord.new("r", shift: true)`, never `Chord.new("R")`: `Keybind.from_event`
      # normalises a typed capital to shift + lowercase, so an "R" chord could never fire and
      # `validate_chords!` raises on one at boot (#902). Its menu row (`R`) duplicated that
      # chord, so it is palette-only (#1282).
      r.register Verb::Definition.new(
        "issue.retest", "Retest…", "Open this issue's retest: ordered Repeater steps, their assertions, and the last run",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("r", shift: true)],
        available: ->(ctx : Verb::ExecContext) { ctx.issue_retest_available? },
        group: :triage, menu: :palette) { |ctx| ctx.issue_retest; nil }

      r.register Verb::Definition.new(
        "issue.link-down", "Next related link", "Select the next related item",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("down"), Verb::Chord.new("j")], hidden: true) { |ctx| ctx.issue_link_move(1); nil }

      r.register Verb::Definition.new(
        "issue.link-up", "Previous related link", "Select the previous related item",
        Verb::Scope::IssuesDetail, [Verb::Chord.new("up"), Verb::Chord.new("k")], hidden: true) { |ctx| ctx.issue_link_move(-1); nil }

      # Export (the issues' way out): ask WHICH format, then WHERE to write it. Both entries
      # below open the same two-step — a ChoicePicker (Markdown / JSON / SARIF) handing off to
      # the destination-path popup, prefilled with <cwd>/issues.{md,json,sarif}.
      #
      # ONE verb per surface rather than one per format. The pair this replaced
      # ("issues.export-md" / "issues.export-json", plus a Markdown-only key) put the format in
      # the verb NAME, so every format added a palette entry and the tab key could only ever
      # reach one of them. The format is a per-export choice — the same finding goes to a
      # teammate as Markdown and to CI as SARIF — so it belongs in a prompt, not the registry.
      # Dropping the old ids is safe for user keybindings: `Hotkeys.rebindable_overrides`
      # filters overrides through `registry[id]?`, so one naming a removed verb is discarded
      # rather than raising.
      r.register Verb::Definition.new(
        "issues.export", "Export issues…", "Write issues to a file: on the Issues tab the marked or filtered ones, else all (asks for the format, then the path)",
        Verb::Scope::Global, [] of Verb::Chord, keywords: %w[save report]) { |ctx| ctx.issues_export_pick; nil }

      # The discoverable export key on the Issues tab (the verb above is the palette entry).
      # NON-hidden so it joins the Issues list's "space" menu.
      #
      # ⇧E, not 'x', and it MATCHES notes.export's mnemonic on purpose. 'x' means "Select
      # line" everywhere else in the app — all nine read-mode scopes in read_edit.cr, the
      # Issues DETAIL one ↵ away included. So the list's 'x' was the odd one out, and it
      # collided with its own tab's detail view. Sharing 'E' with Notes makes export one key
      # across tabs and leaves x = Select line exception-free.
      #
      # The chord is Chord.new("e", shift: true), NOT Chord.new("E"): Keybind.from_event
      # normalises a typed capital to shift + lowercase, so an "E" chord would never fire.
      # menu_key skips shift chords, hence the intent's lexicon letter — the same pairing
      # notes.send-to uses for 'S'.
      r.register Verb::Definition.new(
        "issues.export-key", "Export issues…", "Write issues to a file: on the Issues tab the marked or filtered ones, else all (asks for the format, then the path)",
        Verb::Scope::Issues, [Verb::Chord.new("e", shift: true)],
        intent: :export) { |ctx| ctx.issues_export_pick; nil }
    end
  end
end
