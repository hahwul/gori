require "../verb"
require "../tui/settings_catalog"

module Gori
  # Concrete verb definitions. Each registration is a keybinding + palette entry (P1).
  # Key budget (docs/guide/hotkeys): L0 structural · L1 loop · L2 Global breath
  # (bare c/i/s only) · L3 space mnemonic · L4 palette. New pane actions default L3.
  # Ctrl is for INS-safe or destructive work — not a general upgrade from bare.
  module Verbs
    def self.register_core(r : Verb::Registry) : Nil
      # Discoverable from anywhere via the palette (Global). The 'q' KEY, though, only
      # fires on the tab bar (Sidebar) — where "q projects" is actually hinted —
      # because as a Global chord it also dumped you to the picker from the
      # verb-driven Sitemap/Issues bodies (a surprising one-key dead-end mid-browse).
      r.register Verb::Definition.new(
        "app.back", "Back to projects", "Close this project and return to the picker", Verb::Scope::Global,
        [] of Verb::Chord, category: Verb::Category::Navigation, keywords: ["archive", "project archive", "backups"]) { |ctx| ctx.leave_project; nil }
      r.register Verb::Definition.new(
        "app.back-key", "Back to projects", "Close this project (q on the tab bar)", Verb::Scope::Sidebar,
        [Verb::Chord.new("q")], hidden: true) { |ctx| ctx.leave_project; nil }

      # Quit is palette-only here; the keyboard path is a deliberate double ^D/^C
      # handled in the Runner (single Q quitting was too easy to hit by accident).
      #
      # `quit!` is the Runner's GUARDED entry, not its teardown: it goes through
      # Runner.quit_decision, the same policy the chord uses, so this entry honours
      # settings:general "Confirm before quit". That matters here specifically —
      # Hotkeys::FIXED_IDS makes this palette row the ONLY discoverable way to quit, and
      # it used to reach the teardown directly, killing a live Discover/Fuzz run with no
      # modal and no naming of the jobs while `app.back` above it always confirms.
      r.register Verb::Definition.new(
        "app.quit", "Quit gori", "Exit gori entirely", Verb::Scope::Global,
        [] of Verb::Chord, category: Verb::Category::System) { |ctx| ctx.quit!; nil }

      r.register Verb::Definition.new(
        "app.palette", "Command palette", "Open the command palette", Verb::Scope::Global,
        [Verb::Chord.new("p", ctrl: true)], category: Verb::Category::System) { |ctx| ctx.open_palette; nil }

      r.register Verb::Definition.new(
        "privacy.toggle", "Privacy Mode: Toggle", "Protect the display while sharing your screen",
        Verb::Scope::Global, category: Verb::Category::System, keywords: %w[mask share presentation]) { |ctx| ctx.toggle_privacy; nil }
      r.register Verb::Definition.new(
        "privacy.configure", "Privacy Mode: Configure", "Choose which fields a private screen can show",
        Verb::Scope::Global, category: Verb::Category::System, keywords: %w[mask fields]) { |ctx| ctx.configure_privacy; nil }
      r.register Verb::Definition.new(
        "privacy.reset", "Privacy Mode: Reset", "Restore the default visible fields",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.reset_privacy; nil }

      # Notification center (background-job results, alerts). Palette + top-bar
      # `notify:N` badge only by default — a Global bare letter is reserved for
      # L2 session breath (c/i/s). Rebind via settings:hotkeys if you want a chord.
      r.register Verb::Definition.new(
        "app.notifications", "Notifications", "Read notifications, warnings, errors and background jobs",
        Verb::Scope::Global, category: Verb::Category::System, keywords: %w[jobs errors alerts warnings]) { |ctx| ctx.open_notifications; nil }

      # The TLS-passthrough list (#497). Palette + the `bypass:N` top-bar chip, no chord —
      # a bypassed host is rare and the chip is how you find out it happened; this entry is
      # what makes the list keyboard-reachable rather than mouse-only.
      r.register Verb::Definition.new(
        "app.passthrough", "TLS passthrough hosts", "List hosts relayed without decryption (nothing captured for them)",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.open_passthrough; nil }

      # The additional-listener inventory (#499). Palette + the `listeners:N` top-bar chip,
      # no chord — like app.passthrough, the chip is how you find out there is something to
      # look at, and this entry is what makes it keyboard-reachable rather than mouse-only.
      r.register Verb::Definition.new(
        "app.listeners", "Listeners", "List the additional sockets this session serves (the primary bind is on the listen chip)",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.open_listeners; nil }

      # The attached-agent list (#815). Palette + the `mcp:<client>` top-bar chip, no chord —
      # like app.listeners, the chip is how you find out an agent is attached, and this entry
      # makes the card keyboard-reachable rather than mouse-only.
      r.register Verb::Definition.new(
        "app.agents", "Attached agents", "List the MCP clients bound to this project (the mcp: chip)",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.open_agents; nil }

      # Say something to one of those agents (#1090). Palette-only, and deliberately without a
      # chord: every free Global letter is worth more to a verb the operator reaches mid-flow,
      # and this one opens two cards before anything happens. Sits beside app.agents because
      # the card above is where you find out who is listening.
      r.register Verb::Definition.new(
        "app.tell-agent", "Tell the agent…", "Send one line to an attached agent's session (delivery shows in the ring)",
        Verb::Scope::Global, category: Verb::Category::Action, keywords: %w[assistant]) { |ctx| ctx.tell_agent; nil }

      # …and the way back for a DECISION (#1324): the oldest `ask_operator` question waiting,
      # on its answer card. Palette-only for tell-agent's reason, with the `ask:N` chip and the
      # ring's ↵ as the other two ways in — the chip is how the operator learns one is waiting.
      r.register Verb::Definition.new(
        "app.answer-agent", "Answer the agent…", "Open the oldest question an attached agent asked (the ask: chip)",
        Verb::Scope::Global, category: Verb::Category::Action,
        keywords: %w[approve approval deny allow permission]) { |ctx| ctx.answer_agent_question; nil }

      # The ACTIVE session slot — which identity the next Repeater/Fuzzer/intercept-forward
      # send goes out as. Global and palette-only, with the `session:NAME` chip as the other
      # way in: it is a session-wide send context, not a tab's action, and it is deliberately
      # NOT the Authorize tab's `i` (that card edits the LIST — configuration — while this
      # picks the one pointer, which is memory-only and never persisted).
      r.register Verb::Definition.new(
        "session.slot", "Session slot", "Choose the identity every send goes out as (header overlay + binding table)",
        Verb::Scope::Global, category: Verb::Category::Action, keywords: ["session handling", "macros", "identity", "identities", "switch user"]) { |ctx| ctx.open_session_slots; nil }

      r.register Verb::Definition.new(
        "capture.toggle", "Toggle capture", "Start/stop capturing traffic", Verb::Scope::Global,
        [Verb::Chord.new("c")], keywords: ["stop capture", "start capture", "pause capture"]) { |ctx| ctx.toggle_capture; nil }

      r.register Verb::Definition.new(
        "view.reveal-ws", "Reveal whitespace", "Show whitespace/CR/LF as glyphs (·→␍␊) in req/res — for smuggling tests",
        Verb::Scope::Global, [Verb::Chord.new("b", ctrl: true)]) { |ctx| ctx.toggle_reveal; nil }

      # Emergency full repaint (palette-only, no chord — a rare recovery action). Redraws
      # every cell (a full sync, not a diff), wiping stray glyphs the diff-renderer can't
      # reach (e.g. after a binary response body desynced the terminal's cursor tracking).
      r.register Verb::Definition.new(
        "view.refresh", "Refresh screen", "Force a full repaint — recover from terminal corruption / stray glyphs",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.refresh_screen; nil }

      r.register Verb::Definition.new(
        "ca.export", "Copy CA certificate path", "Copy the path to gori's root CA (same as `gori ca`) for trust setup",
        Verb::Scope::Global) { |ctx| ctx.export_ca; nil }

      # Palette-only (destructive — gated behind a confirm in the Runner): mint a
      # fresh root CA, replacing the old one. Invalidates any prior trust.
      r.register Verb::Definition.new(
        "ca.regenerate", "Regenerate CA certificate", "Replace gori's root CA with a fresh one (old trust is invalidated)",
        Verb::Scope::Global) { |ctx| ctx.regenerate_ca; nil }

      # Palette-only (destructive — gated behind a confirm in the Runner): adopt an
      # externally-created root CA (cert + key PEM) instead of gori's own.
      r.register Verb::Definition.new(
        "ca.import", "Import CA certificate", "Use an externally-created root CA (cert + key) instead of gori's own",
        Verb::Scope::Global) { |ctx| ctx.import_ca; nil }

      # Palette-only (no chord — used rarely): open a system browser pre-trusting
      # gori's CA and routed through the proxy, like Burp/Caido's embedded browser.
      r.register Verb::Definition.new(
        "browser.open", "Open browser", "Launch a browser pre-trusting gori's CA, routed via the proxy",
        Verb::Scope::Global, keywords: ["proxy browser", "burp browser", "embedded browser"]) { |ctx| ctx.open_browser_picker; nil }

      # Palette-only, beside browser.open: its terminal counterpart (#1238). A shell whose tools
      # go through the proxy and trust the CA, opened in place of the TUI or copied as export
      # lines for another pane.
      r.register Verb::Definition.new(
        "shell.open", "Open shell", "Open a terminal proxied through gori and trusting its CA, or copy its env for another pane",
        Verb::Scope::Global) { |ctx| ctx.open_shell_picker; nil }

      # Palette-only, beside them: an Android emulator or rooted device routed through gori and
      # trusting its CA over adb (#1600). A picker, since the device's settings change.
      r.register Verb::Definition.new(
        "android.open", "Set up Android device", "Route an Android emulator or device through gori over adb and trust its CA, or undo it",
        Verb::Scope::Global) { |ctx| ctx.open_android_picker; nil }

      # Settings (config control). The generic entry opens the unified Preferences modal
      # at its group picker (same as Ctrl+, / the ⚙ top-bar chip); the per-section entries
      # below jump straight to one section. Both the palette list and the modal's groups
      # come from the SAME Tui::SettingsCatalog, so they can't list different sections.
      r.register Verb::Definition.new(
        "settings.open", Tui::SettingsCatalog::TITLE, "Open global settings for all projects",
        Verb::Scope::Global, category: Verb::Category::Settings, keywords: ["preferences", "options", "user options"]) { |ctx| ctx.open_preferences; nil }
      Tui::SettingsCatalog::SECTIONS.each do |s|
        r.register Verb::Definition.new(
          s.id, "#{Tui::SettingsCatalog::TITLE}: #{s.title}", s.desc,
          Verb::Scope::Global, category: Verb::Category::Settings, keywords: s.keywords) { |ctx| ctx.open_settings(s.sym); nil }
      end

      # Palette-only (no chord — a mascot doesn't earn one of the scarce single-letter
      # chords). Category::Action, NOT ::Settings: settings_catalog_spec asserts the
      # Settings category holds exactly the catalog sections plus settings.open, so a
      # Settings-category verb here would break that guard. It is an action anyway.
      r.register Verb::Definition.new(
        "companion.toggle", "Toggle companion (Miss Ring)",
        "Show/hide Miss Ring, the mascot in the body's bottom-right corner",
        Verb::Scope::Global, category: Verb::Category::Action) { |ctx| ctx.toggle_companion; nil }

      # `s` toggles the scope lens from anywhere (its original behavior — this used to jump to
      # the Project scope editor). Jumping there is now the palette-only `scope.edit` below.
      r.register Verb::Definition.new(
        "scope.toggle-lens", "Toggle scope lens", "Filter History/Sitemap to in-scope flows on/off",
        Verb::Scope::Global, [Verb::Chord.new("s")]) { |ctx| ctx.scope_toggle_lens; nil }
      r.register Verb::Definition.new(
        "scope.edit", "Edit scope rules", "Jump to the Project tab's scope rule editor",
        Verb::Scope::Global) { |ctx| ctx.scope_open; nil }

      # Palette-only, deliberately: the sandbox was reachable ONLY from the Project NETWORK
      # pane's row/click, so the one gate that BLOCKS traffic was the one policy you had to
      # change tabs to reach. No chord — the bare-Global budget is `c`/`i`/`s` (see
      # docs/guide/hotkeys), and a hard block gate has no business on a single keypress
      # anyway; the palette entry keeps the empty-allowlist danger confirm in front of it.
      r.register Verb::Definition.new(
        "scope.toggle-sandbox", "Toggle sandbox", "Block every request the scope does not allow (hard containment gate)",
        Verb::Scope::Global) { |ctx| ctx.scope_toggle_sandbox; nil }

      r.register Verb::Definition.new(
        "scope.add-host", "Add host to scope", "Add the selected/marked flows' hosts to the scope lens",
        # Batch-capable (#442): gates on the effective target set (marks if any, else the
        # cursor row) — which also aligns the gate with what the handler already acted on
        # (history_target_flow_id, i.e. the OPEN DETAIL's flow when one is up).
        Verb::Scope::Body, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? }, intent: :scope_add, group: :scope) { |ctx| ctx.scope_add_host; nil }

      r.register Verb::Definition.new(
        "scope.toggle", "Toggle scope lens", "Filter History/Sitemap to in-scope flows on/off",
        # Menu-only: the Global `s` (scope.toggle-lens) reaches this pane already, and the ⇧S
        # twin was a second key for the same flip in the same tab.
        Verb::Scope::Body, [] of Verb::Chord,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history }, intent: :scope_lens, group: :scope) { |ctx| ctx.scope_toggle_lens; nil }

      # --- Project tab SCOPE pane: the rule-list action menu (space) + its a/e/d keys.
      # Project scope is unique to that pane, so no current_tab gate is needed. The lens
      # toggle is menu-only (menu 's') — it REPLACED the old direct space=toggle, which
      # now opens this menu instead; add/edit/delete keep their a/e/d direct chords.
      scope_rule = ->(ctx : Verb::ExecContext) { ctx.scope_rule_selected? }
      r.register Verb::Definition.new(
        "scope.lens-toggle", "Toggle scope lens", "Filter History/Sitemap to in-scope flows on/off",
        Verb::Scope::Project, intent: :scope_lens) { |ctx| ctx.scope_toggle_lens; nil }
      r.register Verb::Definition.new(
        "scope.add-rule", "Add scope rule", "Open the popup to add an include/exclude rule",
        Verb::Scope::Project, [Verb::Chord.new("a")], intent: :add) { |ctx| ctx.scope_add_rule; nil }
      r.register Verb::Definition.new(
        "scope.copy-rule", "Copy", "Copy the selected scope rule as `kind match-type pattern`",
        Verb::Scope::Project, [Verb::Chord.new("y")], available: scope_rule, intent: :copy) { |ctx| ctx.read_copy; nil }
      r.register Verb::Definition.new(
        "scope.edit-rule", "Edit scope rule", "Open the popup to edit the selected scope rule",
        Verb::Scope::Project, [Verb::Chord.new("e")], available: scope_rule, intent: :edit) { |ctx| ctx.scope_edit_rule; nil }
      r.register Verb::Definition.new(
        "scope.delete-rule", "Delete scope rule", "Remove the selected scope rule",
        Verb::Scope::Project, [Verb::Chord.new("d")], available: scope_rule,
        group: :danger, intent: :delete) { |ctx| ctx.scope_delete_rule; nil }

      # The single smart Copy (see repeater.copy in verbs/history.cr) — copy-all is gone.
      # Was `hidden: true` (the menu only ever showed "Copy description"); now that
      # this IS the one Copy action, it needs to be visible.
      #
      # Lives in Verb::Scope::ProjectDesc, NOT Body: the description pane used to borrow
      # Body (the generic "content pane focus" scope) from the History list, which put both
      # tabs' verbs in one (scope, :common) space-menu view. available? was the only thing
      # separating them, and `project_desc_read_mode?` is tab-blind (ProjectView's pane
      # defaults to :desc at boot), so this entry rendered in the HISTORY menu too — where
      # read_copy's :history branch is a no-op without an open detail. A dedicated scope
      # makes the separation structural instead of a lambda's promise, and it hands Body's
      # 'Y' back to history.copy-as.
      #
      # No chord: the direct 'y' keypress in the description pane is raw-dispatched by
      # ProjectController (`when c == 'y' then project_copy`) — handle_body_key returns
      # true for :desc, so the shared Keymap is never consulted there and a chord could
      # only ever be dead weight in the rebind editor. Mnemonic 'y' matches the key that
      # actually works in the pane.
      # Bare `y` stays chordless here (ProjectController raw-dispatches it — see above), but
      # `^Y` IS registered: INS has no other way to reach Copy, and the raw dispatch only
      # covers READ. See repeater.copy in verbs/history.cr.
      in_project_desc_copy = ->(ctx : Verb::ExecContext) do
        ctx.current_tab == :project && (ctx.project_desc_read_mode? || ctx.editor_focused?)
      end
      r.register Verb::Definition.new(
        "project.copy", "Copy", "Copy the selected description text, or the whole description if nothing is selected, to the clipboard",
        # Bare `y` beside the pinned `^Y`, the shape every other Copy verb has. It was
        # ctrl-only because `ProjectController#handle_desc_read` claimed the letter itself and
        # the chord could never fire; that arm is gone (KEY_AUDIT §2e).
        Verb::Scope::ProjectDesc, [Verb::Chord.new("y"), Verb::Chord.new("y", ctrl: true)],
        available: in_project_desc_copy, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "project.recent-activity", "Recent activity", "Choose a recent project event to open in Activity",
        Verb::Scope::ProjectDesc, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :project && ctx.project_desc_read_mode? },
        menu: :palette) { |ctx| ctx.project_recent_activity; nil }

      # App-wide and chordless like `scope.edit`: the tags are the open project's, whichever
      # tab or Project pane has focus.
      r.register Verb::Definition.new(
        "project.edit-tags", "Edit project tags", "Edit the tags that classify this project (search them as #tag in the project picker)",
        Verb::Scope::Global, keywords: ["tags", "label"]) { |ctx| ctx.project_edit_tags; nil }

      # Match & Replace now lives in the Rewriter tab; this palette entry jumps there
      # (kept under the familiar "Match & Replace" name so a search still finds it).
      r.register Verb::Definition.new(
        "rules.edit", "Match & Replace", "Open the Rewriter tab (in-flight request/response rewrite rules)", Verb::Scope::Global,
        category: Verb::Category::Navigation) { |ctx| ctx.focus_tab(:rewriter); nil }

      # --- intercept (hold-and-decide; P4) ---
      r.register Verb::Definition.new(
        "intercept.toggle", "Toggle intercept", "Hold requests/responses for a human decision", Verb::Scope::Global,
        [Verb::Chord.new("i")], keywords: ["catch on/off", "catch off"]) { |ctx| ctx.intercept_toggle; nil }

      # Forward / drop / forward-all are Intercept-scope keymap verbs (rebindable).
      # The queue defers bare f/d/⇧F to the keymap; space-menu mnemonics stay f/d/a.
      # Forward and drop are BATCH-capable: they act on the marks if any are set, else the
      # cursor row. No separate gate is needed for that — the view prunes marks whose hold has
      # left the queue, so a non-empty mark set implies a non-empty queue implies a cursor row.
      intercept_selected = ->(ctx : Verb::ExecContext) { !ctx.selected_intercept_id.nil? }
      r.register Verb::Definition.new(
        "intercept.forward", "Forward held", "Forward the message being edited, else the marked held messages, else the selected one",
        Verb::Scope::Intercept, [Verb::Chord.new("f")],
        available: intercept_selected, mnemonic: 'f') { |ctx| ctx.intercept_forward; nil }
      r.register Verb::Definition.new(
        "intercept.drop", "Drop held", "Drop the message being edited, else the marked held messages, else the selected one",
        Verb::Scope::Intercept, [Verb::Chord.new("d")],
        available: intercept_selected, intent: :delete) { |ctx| ctx.intercept_drop; nil }
      # Deliberately NOT mark-aware: ⇧F stays "the whole queue, marks or not", so the pair
      # reads f = the target set / ⇧F = everything.
      r.register Verb::Definition.new(
        "intercept.forward-all", "Forward all held", "Forward every held message",
        Verb::Scope::Intercept, [Verb::Chord.new("f", shift: true)],
        available: intercept_selected, mnemonic: 'a') { |ctx| ctx.intercept_forward_all; nil }

      # --- multi-select marks over the hold queue (the History list's model, #442) ---
      # Same keys (`t` / ⇧T / esc / ⇧arrows), same rule — "the marks if any are set, else the
      # cursor row" — so triaging a burst of holds needs no second set of batch verbs. `t`/⇧T
      # are free in Scope::Intercept (f/d/c/i//,e are the queue's other claims), and the queue
      # defers them to the keymap like every other rebindable verb.
      r.register Verb::Definition.new(
        "intercept.mark-toggle", "Mark held", "Mark/unmark this held message and step down — forward/drop then act on every marked one",
        Verb::Scope::Intercept, [Verb::Chord.new("t")],
        available: intercept_selected, intent: :mark) { |ctx| ctx.intercept_mark_toggle; nil }

      # ⇧T is the queue's Ctrl+A. Chord.new("t", shift: true), NOT Chord.new("T") —
      # Keybind.from_event normalises a typed capital to shift+lowercase; menu_key skips shift
      # chords, hence the intent's lexicon letter (same reasoning as history.mark-all).
      r.register Verb::Definition.new(
        "intercept.mark-all", "Mark all held", "Mark every message currently held in the queue",
        Verb::Scope::Intercept, [Verb::Chord.new("t", shift: true)],
        available: intercept_selected, intent: :mark_all) { |ctx| ctx.intercept_mark_all; nil }

      # esc clears too (InterceptController#queue_escape shadows the pop-to-tab-bar only while
      # marks are set) — that's the reflex; this is the discoverable form.
      r.register Verb::Definition.new(
        "intercept.mark-clear", "Clear marks", "Drop every mark (esc does the same)",
        Verb::Scope::Intercept,
        available: ->(ctx : Verb::ExecContext) { ctx.marked_intercept_count > 0 },
        intent: :mark_clear) { |ctx| ctx.intercept_mark_clear; nil }

      # ⇧↑/⇧↓ extend a contiguous range from the anchor — the keyboard form of a GUI
      # shift+click. These took ⇧↑/⇧↓ over from the read-only preview's vertical scroll, which
      # moved to PgUp/PgDn/Home/End (InterceptController#body_scroll): ⇧arrow means "extend the
      # selection" everywhere else in the TUI. Hidden like History's nav primitives.
      r.register Verb::Definition.new(
        "intercept.mark-extend-down", "Extend marks down", "Extend the marked range one row down",
        Verb::Scope::Intercept, [Verb::Chord.new("down", shift: true)],
        hidden: true, available: intercept_selected) { |ctx| ctx.intercept_mark_extend(1); nil }

      r.register Verb::Definition.new(
        "intercept.mark-extend-up", "Extend marks up", "Extend the marked range one row up",
        Verb::Scope::Intercept, [Verb::Chord.new("up", shift: true)],
        hidden: true, available: intercept_selected) { |ctx| ctx.intercept_mark_extend(-1); nil }

      # Catch controls — what to hold (direction) + a condition that narrows it. Keymap-
      # driven (Intercept scope) so they're rebindable; the queue defers `c`/`/` to here,
      # while the held-bytes editor + condition bar still swallow them as literal text.
      r.register Verb::Definition.new(
        "intercept.direction", "Catch direction", "Cycle which to hold: requests only (default) / responses only / all",
        Verb::Scope::Intercept, [Verb::Chord.new("c")], keywords: ["do intercept", "response interception"]) { |ctx| ctx.intercept_cycle_direction; nil }
      r.register Verb::Definition.new(
        "intercept.filter", "Catch condition", "Only hold messages matching a query (host: method: path: status: scheme:)",
        Verb::Scope::Intercept, [Verb::Chord.new("/")], intent: :filter) { |ctx| ctx.intercept_query; nil }

      # Send flow to… → Repeater over a HOLD: a held request is not in History until it is
      # forwarded, so without this the hold-then-work-it loop meant forwarding first. Decides
      # nothing; the tab gets the held bytes with any unforwarded edit. The family's only member
      # here: the Fuzzer and Miner seed from a Repeater tab one more `> f` / `> m` away, the
      # Comparer needs a response, and Decoder is Send selection to… over the preview. Chordless
      # (`^R` is forward inside the editor, `r` is free but a bare send key next to `f`/`d` is
      # one slip from the wrong decision); pinned, so it is `r` at level 1 as on every tab.
      #
      # Untagged and registered after the catch controls, so it does NOT open a SEND band above
      # COMMON: Forward held stays the card's first row, and a reflex `space ↵` forwards exactly
      # as it did before this row existed.
      r.register Verb::Definition.new(
        "intercept.repeater", "Send to Repeater", "Open the held request — with any edit not yet forwarded — in a new Repeater tab; it stays held",
        Verb::Scope::Intercept,
        available: intercept_selected, mnemonic: 'r', intent: :to_repeater, pinned: true,
        keywords: ["replay", "send to replay", "held"]) { |ctx| ctx.intercept_repeater; nil }

      # Tab/Shift-Tab are the focus ring (handled directly in the Runner); these
      # bracket chords remain a from-anywhere shortcut to cycle tabs.
      r.register Verb::Definition.new(
        "nav.next-tab", "Next tab", "Focus the next tab", Verb::Scope::Global,
        [Verb::Chord.new("]")], category: Verb::Category::Navigation) { |ctx| ctx.cycle_tab(1); nil }

      r.register Verb::Definition.new(
        "nav.prev-tab", "Previous tab", "Focus the previous tab", Verb::Scope::Global,
        [Verb::Chord.new("[")], category: Verb::Category::Navigation) { |ctx| ctx.cycle_tab(-1); nil }

      r.register Verb::Definition.new(
        "nav.back", "Go back", "Return to the last visited tab", Verb::Scope::Global,
        category: Verb::Category::Navigation) { |ctx| ctx.navigate_tabs(-1); nil }
      r.register Verb::Definition.new(
        "nav.forward", "Go forward", "Return to the next visited tab", Verb::Scope::Global,
        category: Verb::Category::Navigation) { |ctx| ctx.navigate_tabs(1); nil }
      r.register Verb::Definition.new(
        "nav.recent", "Recent tabs…", "Choose a recently visited tab", Verb::Scope::Global,
        category: Verb::Category::Navigation) { |ctx| ctx.open_recent_tabs; nil }

      # Positional tab jump: digit N focuses the Nth SLOT on the bar (the order on the bar) —
      # so the numbers follow the user's settings:tabs order/visibility — and pressed again
      # there enters that tab's body (`Runner.digit_enters?`). Hidden, so the
      # keys exist but don't clutter the palette; the named "Go to …" verbs below are the
      # discoverable entries (and the way to reach a hidden tab by command).
      #
      # The bar is nine slots and the digits are the primary way to move between them, so the
      # Runner claims this family BEFORE the per-focus handlers that return ahead of the
      # keymap (the sub-tab strip, the drill-in details, each controller's body keys) — see
      # `Runner#tab_digit_family?`. A digit is a character only where a space is.
      (1..9).each do |n|
        r.register Verb::Definition.new(
          "nav.pos#{n}", "Go to tab #{n}", "Focus slot #{n} on the tab bar, then press again for its body", Verb::Scope::Global,
          [Verb::Chord.new(n.to_s)], hidden: true) { |ctx| ctx.focus_visible_tab(n); nil }
      end

      # `0` — the tenth key of the family, and the only one that opens something. Nine slots
      # cannot hold twenty-one tabs, so the rest live behind a type-to-filter picker over the
      # WHOLE catalog (slotted and hidden alike): with twelve tabs off the bar, typing three
      # letters beats walking a dropdown. NOT hidden — "Go to tab…" is a thing to find in the
      # palette, unlike the nine positional jumps it fronts.
      r.register Verb::Definition.new(
        "nav.goto", "Go to tab…", "Filter and jump to any of the 21 tabs — on the bar or not",
        Verb::Scope::Global, [Verb::Chord.new("0")],
        category: Verb::Category::Navigation) { |ctx| ctx.open_tab_goto; nil }

      # An id selects one stored object rather than filtering History, so this stays out of
      # QL's `/` bar. It is a precise, occasional navigation action and needs no new global
      # chord; Global actions already live in the palette rather than a tab's space menu.
      r.register Verb::Definition.new(
        "nav.goto-flow", "Go to flow…", "Open a captured flow by ID in History",
        Verb::Scope::Global, category: Verb::Category::Navigation,
        keywords: %w[history id request response]) { |ctx| ctx.open_flow_goto; nil }

      # ⇧1-⇧9 / ⇧0 are the same family one level down: the sub-tab strip. Registered ONCE
      # here rather than forked across the seven controllers that own a strip — the shell
      # already routes `subtab_jump` to whichever controller is active, exactly as
      # `subtab_search_open` has since the picker was generalised.
      #
      # The gate is "the active tab HAS a strip" (`subtab_search_count`), so on a tab without
      # one the chord falls through to Global rather than firing into nothing. Terminals
      # disagree about how a shifted digit arrives; `Tui::Keybind::SHIFTED_DIGITS` folds both
      # spellings onto this chord.
      has_subtabs = ->(ctx : Verb::ExecContext) { ctx.subtab_search_count >= 1 }
      (1..9).each do |n|
        r.register Verb::Definition.new(
          "subtab.pos#{n}", "Go to sub-tab #{n}", "Jump to the #{n}th sub-tab of the active tab",
          Verb::Scope::Global, [Verb::Chord.new(n.to_s, shift: true)],
          hidden: true, available: has_subtabs) { |ctx| ctx.subtab_jump(n); nil }
      end

      r.register Verb::Definition.new(
        "subtab.find", "Find sub-tab…", "Filter and jump to a sub-tab of the active tab",
        Verb::Scope::Global, [Verb::Chord.new("0", shift: true)],
        available: has_subtabs, category: Verb::Category::Navigation) { |ctx| ctx.subtab_search_open; nil }

      # Named tab jumps (no chord) — palette discoverability + the only by-command way to
      # reach a tab hidden in settings:tabs (focus_tab force-shows it while active). Keep
      # this list in sync with Tui::Chrome::TABS so every catalog tab — including the
      # default-hidden ones (Miner, Sequencer) — stays reachable from the command palette.
      {
        :project => "Project", :activity => "Activity", :target => "Target", :history => "History", :intercept => "Intercept",
        :repeater => "Repeater", :fuzzer => "Fuzzer", :steps => "Steps", :miner => "Miner", :oast => "OAST",
        :sequencer => "Sequencer", :decoder => "Decoder", :jwt => "JWT", :cookie => "Cookie",
        :comparer => "Comparer", :evidence => "Evidence",
        :probe => "Probe", :dom => "DOM", :authorize => "Authorize", :issues => "Issues", :notes => "Notes",
        :rewriter => "Rewriter", :colormarker => "Colormarker",
      }.each do |tab, label|
        # `keywords:` are the names OTHER tools gave this job (`Chrome::TAB_KEYWORDS`): the
        # palette is where someone arriving from one of them types "intruder" or "scanner".
        r.register Verb::Definition.new(
          "tab.#{tab}", "Go to #{label}", "Focus the #{label} tab", Verb::Scope::Global,
          category: Verb::Category::Navigation, keywords: Tui::Chrome.tab_keywords(tab)) { |ctx| ctx.focus_tab(tab); nil }
      end
      # The Help TAB has no chord of its own: bare `?` opens the same cheat-sheet as a popup
      # (`help.hotkeys` below), and `?` again inside that popup lands here.
      r.register Verb::Definition.new(
        "tab.help", "Go to Help", "Focus the Help tab (keyboard cheat-sheet)", Verb::Scope::Global,
        category: Verb::Category::Navigation) { |ctx| ctx.focus_tab(:help); nil }

      # The same two pages WITHOUT leaving the pane — a popup over whatever is on screen, so
      # looking a key up costs nothing to undo. Bare `?` (mitmproxy-style) is the Shortcuts
      # popup from any navigable context: it opens on the section for the tab the operator is
      # standing in. The Query page stays palette-only (and `?` on an empty filter bar): every
      # Ctrl+letter a–z is spoken for between the verb chords declared here, the pre-keymap
      # guards in `Hotkeys::CLAIMED_CTRL_LETTERS` and the terminal-reserved set in
      # `verb/reserved.cr`, so a chord could only be taken FROM something.
      #
      # The ids carry the search terms the titles cannot. The palette fuzzy-scores
      # "#{title} #{id}", so `help.hotkeys` is what makes a query of "hotkey" land while the
      # title says "Keyboard shortcuts" — the two words an operator might reach for are
      # covered between them.
      r.register Verb::Definition.new(
        "help.hotkeys", "Keyboard shortcuts", "Show the keyboard cheat-sheet in a popup (Help's Shortcuts page)",
        Verb::Scope::Global, [Verb::Chord.new("?")], category: Verb::Category::System) { |ctx| ctx.open_help_shortcuts; nil }
      r.register Verb::Definition.new(
        "help.query", "Query language reference", "Show the filter/query language reference in a popup (Help's Query page)",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.open_help_query(:ql); nil }
      # `help.tour` carries "tour"; the title carries "guided" and "tutorial" reaches it
      # through the description — the three words a user who saw the wizard's offer, the
      # docs, or the `gori tutorial` verb might type.
      r.register Verb::Definition.new(
        "help.tour", "Guided tour", "Run the interactive tutorial (gori tutorial) here, then return to this session",
        Verb::Scope::Global, category: Verb::Category::System) { |ctx| ctx.open_tutorial; nil }

      # Discover is a sub-tab under Target, so it gets its own "Go to" (Target's own jump
      # lands on the last-active sub-tab).
      r.register Verb::Definition.new(
        "tab.discover", "Go to Discover", "Focus the Target tab's Discover sub-tab", Verb::Scope::Global,
        category: Verb::Category::Navigation, keywords: Tui::Chrome.tab_keywords(:discover)) { |ctx| ctx.goto_discover; nil }

      # Close the command palette overlay.
      r.register Verb::Definition.new(
        "palette.close", "Close palette", "Dismiss the command palette", Verb::Scope::PaletteOpen,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.close_overlay; nil }

      # --- top menu focus navigation (horizontal) ---
      r.register Verb::Definition.new(
        "sidebar.prev", "Previous tab", "Select the tab to the left", Verb::Scope::Sidebar,
        [Verb::Chord.new("left"), Verb::Chord.new("h")], hidden: true) { |ctx| ctx.menu_left; nil }

      r.register Verb::Definition.new(
        "sidebar.next", "Next tab", "Select the tab to the right", Verb::Scope::Sidebar,
        [Verb::Chord.new("right"), Verb::Chord.new("l")], hidden: true) { |ctx| ctx.menu_right; nil }

      r.register Verb::Definition.new(
        "sidebar.enter", "Enter tab", "Move focus into the content pane", Verb::Scope::Sidebar,
        [Verb::Chord.new("down"), Verb::Chord.new("j"), Verb::Chord.new("enter")],
        hidden: true) { |ctx| ctx.enter_content; nil }

      # Return focus from the content pane up to the top menu.
      r.register Verb::Definition.new(
        "body.to-menu", "Back to menu", "Move focus up to the tab menu", Verb::Scope::Body,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.focus_pane(:menu); nil }
    end
  end
end
