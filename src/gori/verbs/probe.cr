require "../verb"

module Gori
  module Verbs
    # Probe tab verbs. The list scope (Probe) and the open-issue scope (ProbeDetail) mirror
    # Issues/IssuesDetail. Navigation/open/filter dispatch through the central keymap;
    # the `/` filter editing is a controller-claimed text sub-mode. Menu keys are unique
    # within each scope (the space menu takes the first match).
    def self.register_probe(r : Verb::Registry) : Nil
      # --- list (Verb::Scope::Probe) ---
      r.register Verb::Definition.new(
        "probe.down", "Select next finding", "Move down", Verb::Scope::Probe,
        [Verb::Chord.new("down"), Verb::Chord.new("j")], hidden: true) { |ctx| ctx.probe_move(1); nil }

      r.register Verb::Definition.new(
        "probe.up", "Select previous finding", "Move up", Verb::Scope::Probe,
        [Verb::Chord.new("up"), Verb::Chord.new("k")], hidden: true) { |ctx| ctx.probe_move(-1); nil }

      # open carries an explicit 'v' mnemonic — its primary chord is enter/l, which would
      # otherwise front the space menu with the unintuitive 'l'. 'o' is the MENU letter of
      # open-evidence (parity with the detail scope); its chord is `s`, see below.
      r.register Verb::Definition.new(
        "probe.open", "Open finding", "View the selected finding's detail", Verb::Scope::Probe,
        [Verb::Chord.new("enter"), Verb::Chord.new("l"), Verb::Chord.new("right")], mnemonic: 'v', group: :view) { |ctx| ctx.probe_open; nil }

      r.register Verb::Definition.new(
        "probe.filter", "Filter findings", "Filter the list (severity:/status:/category:/host:/code:/free text)",
        Verb::Scope::Probe, [Verb::Chord.new("/")], group: :view, intent: :filter) { |ctx| ctx.probe_query; nil }

      # `y` on the LIST (#964's shape): the issue as a report line with its affected URLs
      # under it. The detail scope's own `y` copies the selected affected URLs.
      r.register Verb::Definition.new(
        "probe.copy-issue", "Copy finding", "Copy the selected finding (severity, title, host) and its affected URLs",
        Verb::Scope::Probe, [Verb::Chord.new("y")],
        available: ->(ctx : Verb::ExecContext) { ctx.probe_issue_selected? }, intent: :copy) { |ctx| ctx.read_copy; nil }

      # Probe-local `m` (mode cycle). Global Match & Replace is palette-only by default,
      # so this no longer needs to shadow a Global bare letter.
      r.register Verb::Definition.new(
        "probe.mode", "Set mode", "Choose the scan mode (off / passive / passive+active)",
        Verb::Scope::Probe, [Verb::Chord.new("m")], group: :view) { |ctx| ctx.probe_set_mode; nil }

      # `c`: one-key dismiss for the selected row (open ⇄ false-positive). The high-value
      # triage action; mutes recurring noise so it drops out of the default open-only lens.
      r.register Verb::Definition.new(
        "probe.dismiss-selected", "Dismiss finding", "Toggle dismiss (false-positive ⇄ open) on the selected finding",
        Verb::Scope::Probe, [Verb::Chord.new("c")], group: :triage) { |ctx| ctx.probe_dismiss; nil }

      r.register Verb::Definition.new(
        "probe.toggle-closed", "Show closed", "Toggle between open-only and all findings (incl. dismissed)",
        Verb::Scope::Probe, [Verb::Chord.new("a")], group: :view, intent: :show_all) { |ctx| ctx.probe_toggle_closed; nil }

      # Display… → what the list folds on: a check that fired on several hosts, a site, or
      # nothing. One row that cycles, drawing its value (`TabController#menu_state`); ↵/→ expands
      # a fold and ←/h closes it again. Menu-only: a view lens, like the scope toggle below.
      r.register Verb::Definition.new(
        "probe.toggle-group", "Group by", "Fold the findings by check, by site, or not at all (cycles)",
        Verb::Scope::Probe, [] of Verb::Chord, group: :view, intent: :group_by,
        keywords: ["group by check", "group by site", "group by host", "ungroup"]) { |ctx| ctx.probe_toggle_group; nil }

      r.register Verb::Definition.new(
        "probe.collapse", "Collapse group", "Fold the group the cursor is on", Verb::Scope::Probe,
        [Verb::Chord.new("left"), Verb::Chord.new("h")], hidden: true) { |ctx| ctx.probe_collapse; nil }

      # Toggle the scope lens from Probe too. Menu-only here: Probe's own `s` goes to the
      # finding's source flow (DESIGN.md §7, "one question per letter"), so the Global `s`
      # never reaches the lens from this list, and the bar's chip spells the menu path
      # (`␣s scope:off`) instead of History's bare `s`.
      r.register Verb::Definition.new(
        "probe.scope-toggle", "Toggle scope lens", "Filter findings to in-scope hosts on/off",
        Verb::Scope::Probe, [] of Verb::Chord, intent: :scope_lens, group: :scope) { |ctx| ctx.scope_toggle_lens; nil } # menu-only: Probe's `s` is go-to-source

      # Bulk dismiss — space-menu only (mnemonic, no stray hotkey): mute a whole check
      # code, or a whole host, in one confirmed action. 'r' is reserved for repeater-evidence
      # (parity with the detail scope). Capitals: the bulk forms of `c`'s one-issue dismiss,
      # and `h` is a navigation letter inside the menu (#1274).
      r.register Verb::Definition.new(
        "probe.dismiss-code", "Dismiss all with this code", "Mute every open finding sharing the selected finding's check code",
        Verb::Scope::Probe, mnemonic: 'G', group: :triage) { |ctx| ctx.probe_dismiss_code; nil }

      r.register Verb::Definition.new(
        "probe.dismiss-host", "Dismiss all on this host", "Mute every open finding on the selected finding's host",
        Verb::Scope::Probe, mnemonic: 'H', group: :triage) { |ctx| ctx.probe_dismiss_host; nil }

      # Detail-parity actions on the selected row (no need to drill in first).
      #
      # `s` — GO TO SOURCE, the grammar #1051 settled and the Evidence tab has always had:
      # `↵` shows the row in place, `s` goes to the tab it lives in. `o` used to carry it,
      # which made `o` mean "open the row's own detail" on four tabs and "open something else
      # on a different tab" on three. It is `↵`'s alias now and nothing more, so it is unbound
      # here — `↵`/`l`/`→` already open the issue.
      #
      # The chord shadows the Global `s` (scope lens) on this tab, which is why
      # `probe.scope-toggle` below is a menu entry: the lens stays reachable where its effect
      # is visible. The MENU letter stays 'o' — a space-menu letter is its own keyspace, it is
      # reached after `space`, and these letters are stable action identities.
      r.register Verb::Definition.new(
        "probe.open-evidence", "Go to source", "Open the selected finding's sample flow in History",
        Verb::Scope::Probe, [Verb::Chord.new("s")], mnemonic: 'o', group: :view) { |ctx| ctx.probe_open_flow; nil }

      r.register Verb::Definition.new(
        "probe.repeater-evidence", "Send to Repeater", "Send the selected finding's sample flow to Repeater",
        Verb::Scope::Probe, [Verb::Chord.new("r")], group: :send, intent: :to_repeater, pinned: true) { |ctx| ctx.probe_repeater_flow; nil }

      r.register Verb::Definition.new(
        "probe.fuzz-evidence", "Send to Fuzzer", "Open the selected finding's sample flow as a Fuzzer tab",
        Verb::Scope::Probe, group: :send, intent: :to_fuzzer, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.probe_fuzz_flow; nil }

      # Re-run the ACTIVE checks against the selected issue's sample flow (menu-only 'A') — opens
      # a confirm with the expected request count. 'a' is toggle-closed; capital 'A' is free.
      r.register Verb::Definition.new(
        "probe.active-rescan", "Run active scan", "Re-run the Probe active checks against the selected finding's sample flow",
        Verb::Scope::Probe, mnemonic: 'A', group: :send) { |ctx| ctx.probe_active_rescan; nil }

      # Whom a request smuggling finding reaches. Asks before it sends (`SmugglingChecks`).
      smuggling = ->(ctx : Verb::ExecContext) { ctx.probe_smuggling_finding? }
      r.register Verb::Definition.new(
        "probe.confirm-smuggling-selected", "Confirm smuggling…", "Test whether the selected request smuggling finding reaches other users",
        Verb::Scope::Probe, mnemonic: 'C', group: :send, available: smuggling, keywords: ["desync"]) { |ctx| ctx.probe_confirm_smuggling; nil }

      r.register Verb::Definition.new(
        "probe.promote-selected", "Promote to issue", "Create an Issue from the selected finding",
        Verb::Scope::Probe, [Verb::Chord.new("p")], group: :triage) { |ctx| ctx.probe_promote; nil }

      r.register Verb::Definition.new(
        "probe.delete-selected", "Delete finding", "Delete the selected finding",
        Verb::Scope::Probe, [Verb::Chord.new("d")], group: :danger, intent: :delete) { |ctx| ctx.probe_delete; nil }

      # ⇧X — the one chord every "wipe this tab" verb answers, each in its own scope:
      # `history.clear`, `authorize.clear` and `activity.clear` are the siblings, and `X` is
      # the space-menu key in all four.
      #
      # This is NOT the bare `x` coming back. 0edc3c5b took the wipe off an UNMODIFIED letter,
      # and both halves of its objection were about that: one chip to the right, on the Rules
      # sub-tab, `x` is a harmless enable toggle, and no Probe hint ever named the destructive
      # reading — so of the two meanings the unadvertised one was the dangerous one. A shifted
      # chord answers both. It shares no key with that toggle, which has since moved out of
      # reach structurally as well (the Rules sub-tab reports `Verb::Scope::ProbeRules` from
      # `ProbeController#command_scope`, so its `x` and this scope's ⇧X can never resolve on
      # the same keystroke), and it is advertised in the two places the bare key never was:
      # the Help sheet's Probe row and this list's body hint. The space-menu entry therefore
      # stays exactly where 0edc3c5b put it, the palette still reaches the verb, and the
      # confirm still gates it — the chord is added to that shape, not traded against it.
      #
      # ⇧X and not ⇧C: bare `x` is bound in none of the clear-all scopes, while bare `c`
      # is live in all of them — here it is `probe.dismiss-selected`, the most-pressed key on
      # this list. A project wipe does not belong one shift above it.
      #
      # `Chord.new("x", shift: true)`, NOT `Chord.new("X")`: `Keybind.from_event` normalises a
      # typed capital to shift+lowercase, so the capital spelling never fires. `menu_key` skips
      # shift chords, hence the intent's lexicon letter.
      r.register Verb::Definition.new(
        "probe.clear", "Clear findings", "Delete all Probe findings for this project", Verb::Scope::Probe,
        [Verb::Chord.new("x", shift: true)],
        intent: :wipe, group: :wipe) { |ctx| ctx.probe_clear; nil }

      r.register Verb::Definition.new(
        "probe.leave", "Back to menu", "Return focus to the tab menu", Verb::Scope::Probe,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.focus_pane(:menu); nil }

      # --- detail (Verb::Scope::ProbeDetail) ---
      r.register Verb::Definition.new(
        "probe.close", "Back to list", "Return to the finding list", Verb::Scope::ProbeDetail,
        [Verb::Chord.new("escape"), Verb::Chord.new("left"), Verb::Chord.new("h")], hidden: true) { |ctx| ctx.probe_close; nil }

      # ⇧N/⇧P: the next/previous FINDING, without leaving the drill-in. Same spelling as
      # History's, Issues' and the Comparer's pair — see verbs/history.cr, including why
      # there is no bare `n` beside them. ⇧P is free here; bare `p` in this scope is
      # `probe.promote`, which is the same neighbourly hazard one modifier away.
      r.register Verb::Definition.new(
        "probe.next-item", "Next finding", "Open the next finding in the list without leaving the detail",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("n", shift: true)],
        hidden: true) { |ctx| ctx.probe_step_item(1); nil }

      r.register Verb::Definition.new(
        "probe.prev-item", "Previous finding", "Open the previous finding in the list without leaving the detail",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("p", shift: true)],
        hidden: true) { |ctx| ctx.probe_step_item(-1); nil }

      # ↵ over the AFFECTED URLS list: the caret's OWN url, which is not what `o` opens — that
      # is the group's one sample flow, so before this every other row of a group of up to 50
      # was a dead line in the pane listing it. The Issues detail's related-links list has
      # answered ↵ since it was built (`issue.open-link`), and this is that gesture.
      #
      # ↵/l/→ — the same trio `probe.open` uses one scope up, and the mirror of `probe.close`'s
      # esc/h/← here: in the detail, ← goes back to the list and → goes deeper, into the flow
      # the highlighted URL was captured on. The aliases also keep this off the REBINDABLE
      # surface (Hotkeys.rebindable? is single-chord only), which a lone `enter` — a structurally
      # reserved key — must stay off; see spec/verb/keymap_spec.cr.
      #
      # `u` as the menu key: the chord-derived one would be the unintuitive `l` (probe.open's
      # reason for 'v'), and `o` is taken one line down by the sample flow — the two have to
      # stay tellable apart in the one place both are listed.
      r.register Verb::Definition.new(
        "probe.open-affected", "Open affected URL", "Open the flow the highlighted affected URL was captured on",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("enter"), Verb::Chord.new("l"), Verb::Chord.new("right")],
        available: ->(ctx : Verb::ExecContext) { ctx.probe_affected_selected? },
        mnemonic: 'u') { |ctx| ctx.probe_open_affected; nil }

      r.register Verb::Definition.new(
        # `s` = go to source here too, for the reason `probe.open-evidence` gives one scope up.
        "probe.open-flow", "Go to source", "Open the sample flow's request/response in History",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("s")], mnemonic: 'o') { |ctx| ctx.probe_open_flow; nil }

      r.register Verb::Definition.new(
        "probe.repeater-flow", "Send to Repeater", "Send the sample flow to the Repeater tab",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("r")], intent: :to_repeater, pinned: true, keywords: ["evidence"]) { |ctx| ctx.probe_repeater_flow; nil }

      r.register Verb::Definition.new(
        "probe.fuzz-flow", "Send to Fuzzer", "Open the sample flow as a Fuzzer tab",
        Verb::Scope::ProbeDetail, intent: :to_fuzzer, keywords: ["evidence", "send to intruder", "send to automate"]) { |ctx| ctx.probe_fuzz_flow; nil }

      r.register Verb::Definition.new(
        "probe.confirm-smuggling", "Confirm smuggling…", "Test whether this request smuggling finding reaches other users",
        Verb::Scope::ProbeDetail, mnemonic: 'C', available: smuggling, keywords: ["desync"]) { |ctx| ctx.probe_confirm_smuggling; nil }

      r.register Verb::Definition.new(
        "probe.promote", "Promote to issue", "Create an Issue from this finding", Verb::Scope::ProbeDetail,
        [Verb::Chord.new("p")]) { |ctx| ctx.probe_promote; nil }

      r.register Verb::Definition.new(
        "probe.dismiss", "Dismiss finding", "Toggle dismiss (false-positive ⇄ open) on this finding",
        Verb::Scope::ProbeDetail, [Verb::Chord.new("c")]) { |ctx| ctx.probe_dismiss; nil }

      r.register Verb::Definition.new(
        "probe.delete", "Delete finding", "Delete this finding", Verb::Scope::ProbeDetail,
        [Verb::Chord.new("d")], group: :danger, intent: :delete) { |ctx| ctx.probe_delete; nil }

      # --- Rules sub-tab (Verb::Scope::ProbeRules) ---
      # Nav (↑/↓, j/k) + Esc→strip are controller-claimed; these are the actions. edit/delete are
      # gated to a selected CUSTOM rule (built-ins can't be edited/removed, only toggled).
      probe_custom = ->(ctx : Verb::ExecContext) { ctx.probe_custom_rule_selected? }
      # `t` — "flip this row's flag", the meaning `t` already carries as MARK in History,
      # Issues, the Sitemap and the Intercept queue, and the letter the Rewriter, Colormarker
      # and OAST provider lists spell this action with since the key audit's F4. It was `x`,
      # which is "select this line" in fourteen scopes; a rule list has no marks, so `t`
      # collides with nothing.
      #
      # ↵ is deliberately NOT bound: it toggles in no other rule list. Eight of them (rewrite,
      # colour, extract, scope, host, env, and the two global editors) open the editor on ↵,
      # so a reflex carried from any of them silently disabled a scanning rule here.
      r.register Verb::Definition.new(
        "probe-rules.toggle", "Toggle rule", "Enable or disable the selected rule",
        Verb::Scope::ProbeRules, [Verb::Chord.new("t")], intent: :toggle_enabled) { |ctx| ctx.probe_rule_toggle; nil }
      r.register Verb::Definition.new(
        "probe-rules.add", "Add custom rule", "Open the popup to add a custom match rule",
        Verb::Scope::ProbeRules, [Verb::Chord.new("a")], intent: :add) { |ctx| ctx.probe_rule_add; nil }
      r.register Verb::Definition.new(
        "probe-rules.edit", "Edit custom rule", "Edit the selected custom rule",
        Verb::Scope::ProbeRules, [Verb::Chord.new("enter"), Verb::Chord.new("e")],
        intent: :edit, available: probe_custom) { |ctx| ctx.probe_rule_edit; nil }
      r.register Verb::Definition.new(
        "probe-rules.delete", "Delete custom rule", "Delete the selected custom rule",
        Verb::Scope::ProbeRules, [Verb::Chord.new("d")], available: probe_custom,
        group: :danger, intent: :delete) { |ctx| ctx.probe_rule_delete; nil }
      # `/`, the app's filter key in eleven other list scopes and the one this list needed
      # most: ~40 built-in rules across three sections, where reaching one meant scrolling
      # past the other two. A LENS only — a hidden rule is still enabled.
      r.register Verb::Definition.new(
        "probe-rules.filter", "Filter rules", "Filter the rule list by name, category or description",
        Verb::Scope::ProbeRules, [Verb::Chord.new("/")],
        intent: :filter) { |ctx| ctx.probe_rule_filter; nil }
    end
  end
end
