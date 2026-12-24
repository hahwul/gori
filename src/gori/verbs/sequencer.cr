require "../verb"
require "./history"

module Gori
  module Verbs
    # Sequencer verbs: the cross-tab "Send to Sequencer" entry (space menu in History,
    # History detail, Repeater, and Sitemap) opens a small config popup, then the token
    # collection runs in the BACKGROUND. run/stop/configure act on the focused Sequencer
    # session. The "Send selection to → Sequencer" destination is wired separately
    # (send_menu.cr + the SendPicker commit closure in Runner#send_to_open), so it isn't a
    # verb here.
    def self.register_sequencer(r : Verb::Registry) : Nil
      history_selected = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_id.nil? }
      in_sequencer = ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer }

      r.register Verb::Definition.new(
        "history.sequence", "Send to Sequencer", "Collect this flow's token and analyze its randomness",
        Verb::Scope::Body, available: history_selected, intent: :to_sequencer, group: :send) { |ctx| ctx.sequence_selected; nil }
      r.register Verb::Definition.new(
        "detail.sequence", "Send to Sequencer", "Collect this flow's token and analyze its randomness",
        Verb::Scope::HistoryDetail, intent: :to_sequencer, group: :send) { |ctx| ctx.sequence_selected; nil }
      r.register Verb::Definition.new(
        "repeater.sequence", "Send to Sequencer", "Collect this request's token repeatedly and analyze randomness",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :to_sequencer) { |ctx| ctx.sequence_from_repeater; nil }
      # Scope::Sitemap already gates this to the Target/Sitemap sub-tab (command_scope
      # returns Sitemap only then) — no current_tab predicate, which would check the
      # retired :sitemap top-level symbol and never fire (Sitemap is now a Target sub-tab).
      r.register Verb::Definition.new(
        "sitemap.sequence", "Send to Sequencer", "Collect the selected endpoint's token and analyze randomness",
        Verb::Scope::Sitemap, intent: :to_sequencer, group: :send) { |ctx| ctx.sequence_from_sitemap; nil }

      r.register Verb::Definition.new(
        "sequence.run", "Run collection", "Re-run token collection for this session", Verb::Scope::Sequencer,
        [Verb::Chord.new("r", ctrl: true)], available: in_sequencer, intent: :run) { |ctx| ctx.sequence_run; nil }
      r.register Verb::Definition.new(
        "sequence.stop", "Stop collection", "Stop the running collection", Verb::Scope::Sequencer,
        [Verb::Chord.new("x", ctrl: true)], available: in_sequencer, intent: :stop) { |ctx| ctx.sequence_stop; nil }
      # Reconfigure the token descriptor / goal — the in-body 'c' chord promoted to a verb.
      r.register Verb::Definition.new(
        "sequence.configure", "Configure token", "Set the token location (cookie/header/regex/position/jsonpath) + goal",
        Verb::Scope::Sequencer, [Verb::Chord.new("c")], available: in_sequencer, mnemonic: 'c') { |ctx| ctx.sequence_configure; nil }

      # Getting the verdict OUT. A randomness grade used to live and die inside the session —
      # collected tokens are secrets and are never persisted, so closing the tab took the
      # finding with it. Both are gated on there being a verdict at all, so neither offers
      # itself on a session that has collected nothing.
      has_report = ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer && ctx.sequence_report_ready? }
      # ⇧E, matching notes.export / issues.export-key — export is one key across the tree.
      # `Chord.new("E")` would be DEAD: a shifted letter is ("e", shift: true).
      r.register Verb::Definition.new(
        "sequence.export", "Export report…", "Write this session's randomness report to a Markdown file (asks for the path)",
        Verb::Scope::Sequencer, [Verb::Chord.new("e", shift: true)], available: has_report,
        intent: :export) { |ctx| ctx.sequence_export(:markdown); nil }
      # Palette-only (#1282): its Markdown twin four lines up carries ⇧E + 'E', and the JSON
      # form is the rarer export. It once had no mnemonic AND no chord, and was reachable from
      # NOTHING while the palette searched Global only; the palette's typed search finds a
      # tab's actions now, and `spec/verbs/registry_reach_spec.cr` pins that it lists this one.
      r.register Verb::Definition.new(
        "sequence.export-json", "Export report (JSON)…", "Write this session's randomness report to a JSON file (asks for the path)",
        Verb::Scope::Sequencer, [] of Verb::Chord, available: has_report, menu: :palette) { |ctx| ctx.sequence_export(:json); nil }
      r.register Verb::Definition.new(
        "sequence.promote", "File as issue", "Record this randomness verdict in the Issues report (no token values)",
        Verb::Scope::Sequencer, [] of Verb::Chord, available: has_report,
        intent: :file_issue) { |ctx| ctx.sequence_promote; nil }

      # The strip's `e` rename / ^W close. `Runner#renameable_subtabs?` and `#subtab_close`
      # have listed :sequencer all along, but with no verbs this tab had NO `:subtab` menu
      # group at all — the only multi-session tab without one. 'e'/'w' are free in
      # COMMON ∪ :subtab (COMMON: r/s/c/i/x/y/v/S/E/J).
      #
      # 'e' and NOT the 'r' the strip binds: COMMON's 'r' here is `sequence.run`, the menu echo of
      # `^R`, and COMMON renders inside the :subtab view. A rename does not take the Run
      # letter — see `repeater.rename-subtab` for the full note.
      in_seq = ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer }
      r.register Verb::Definition.new(
        "sequence.rename-subtab", "Rename sub-tab", "Rename the active sequencing session's sub-tab chip",
        Verb::Scope::Sequencer, available: in_seq, intent: :rename, section: :subtab) { |ctx| ctx.sequencer_rename_subtab; nil }
      # `:subtab`, with the rest of the chip family. Until #1055 this had to be `:common` —
      # the menu rendered COMMON ∪ the FOCUSED PANE's section, so a `:subtab` close was
      # invisible from the body and reachable only after moving focus to the strip. The
      # SUB-TABS bucket now rides along with every view, so the honest section is free.
      #
      # Repeater and Fuzzer deliberately do NOT follow: `repeater.mark-word` / `fuzz.mark-word`
      # own 'w' in their `:request` / `:template` sections, so a COMMON 'w' would collide there
      # and `Registry#validate_menu_keys!` would raise at boot. Their close stays in :subtab.
      r.register Verb::Definition.new(
        "sequence.close-subtab", "Close sub-tab", "Close the active sequencing session",
        Verb::Scope::Sequencer, [Verb::Chord.new("w", ctrl: true)],
        available: in_seq, intent: :close, section: :subtab) { |ctx| ctx.sequencer_close_subtab; nil }
      r.register Verb::Definition.new(
        "sequence.reopen", "Reopen closed tab", "Bring back a request and config closed in this window as a new tab, without its links",
        Verb::Scope::Sequencer, available: in_seq, menu: :palette, keywords: %w[undo restore recover]) { |ctx| ctx.reopen_closed_subtab; nil }
      r.register Verb::Definition.new(
        "sequence.find-subtab", "Search sub-tabs", "Filter the open sequencing sessions and jump to one",
        Verb::Scope::Sequencer,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer && ctx.subtab_search_count >= 1 },
        intent: :find_subtab, section: :tab) { |ctx| ctx.subtab_search_open; nil }
      r.register Verb::Definition.new(
        "sequence.filter-subtabs", "Filter sub-tabs", "Filter the sequencing sub-tab strip by name / host / method",
        Verb::Scope::Sequencer,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer && ctx.subtab_search_count >= 2 },
        intent: :filter, section: :tab) { |ctx| ctx.subtab_filter_open; nil }

      # Sub-tab multi-select (#683). `t` marks a chip and `⇧T` marks the strip; ^W then
      # closes every marked one, `space ▸ r` sends them, and so on — the existing verbs
      # widen what they TARGET rather than growing batch twins. Menu-only, NO chords:
      # `@focus == :subtabs` returns before the keymap, so a chord could never fire on the
      # strip, and it WOULD fire in the body, marking sub-tabs while the operator types.
      r.register Verb::Definition.new(
        "sequence.subtab-mark", "Mark sub-tab", "Mark or unmark the active sub-tab (the strip's `t`) — the actions above then act on every marked one",
        Verb::Scope::Sequencer, available: subtab_mark_ready(:sequencer), intent: :mark, section: :subtab) { |ctx| ctx.subtab_mark_toggle; nil }
      r.register Verb::Definition.new(
        "sequence.subtab-mark-all", "Mark all sub-tabs", "Mark every session the sub-tab filter shows — the actions above then act on all of them",
        Verb::Scope::Sequencer, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer && ctx.subtab_search_count >= 2 }, intent: :mark_all, section: :subtab) { |ctx| ctx.subtab_mark_all; nil }
      r.register Verb::Definition.new(
        "sequence.subtab-mark-clear", "Clear marks", "Drop every sub-tab mark (esc on the strip does the same)",
        Verb::Scope::Sequencer, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :sequencer && ctx.subtab_marked_count > 0 }, intent: :mark_clear, section: :subtab) { |ctx| ctx.subtab_mark_clear; nil }
    end
  end
end
