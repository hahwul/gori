require "../verb"
require "./links"
require "./read_edit"
require "./editor"
require "./evidence"
require "./families"

module Gori
  module Verbs
    # On History, and the project is (`awaiting`) or is not still empty. A method, not two
    # `&&` lambdas: each one counts against `register_history`'s complexity ceiling.
    def self.history_awaiting?(ctx : Verb::ExecContext, awaiting : Bool) : Bool
      ctx.current_tab == :history && ctx.history_awaiting_traffic? == awaiting
    end

    # On the Repeater with a sub-tab open: what a verb that acts on the request in front needs.
    # Without one it is a dead row on the empty tab's menu and a dead hit in the palette; New
    # and Paste cURL are what work there. A constant, so the Sequencer's and Comparer's sends
    # share it and its `&&` stays out of `register_history`'s complexity count.
    REPEATER_SESSION = ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.subtab_search_count >= 1 }

    # One preference, two response panes.
    REFLECTED_DESC = "Mark where the response repeats a value its request sent, and which quotes and angle brackets came back unescaped (saved)"

    def self.register_history(r : Verb::Registry) : Nil
      in_history = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history }
      history_selected = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_id.nil? }
      # The BATCH gate (#442): "is there anything to act on", where anything = the marks if
      # any are set, else the cursor row. Equivalent to history_selected when nothing is
      # marked, so swapping it in changes no existing behaviour — it only lets a verb stay
      # available when every mark has scrolled out from under the cursor. Batch verbs use
      # this; genuinely single-target ones keep history_selected.
      history_targets = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? }
      # The project holds no flow: nothing to mark or wipe, one thing to do (get traffic in).
      history_has_flows = ->(ctx : Verb::ExecContext) { Verbs.history_awaiting?(ctx, false) }
      history_awaiting = ->(ctx : Verb::ExecContext) { Verbs.history_awaiting?(ctx, true) }

      # `space` on an empty project answered "what can I do here" with Mark all and Clear
      # history. This is the Global `browser.open` as a row of its own, listed only while the
      # project is empty; the other two stand down for the same stretch. A tab row sharing a
      # Global verb's title is the shape `scope.lens-toggle` and `detail.toggle-ws` have.
      r.register Verb::Definition.new(
        "history.proxied-browser", "Open browser", "Launch a browser pre-trusting gori's CA, routed via the proxy",
        Verb::Scope::Body, available: history_awaiting, mnemonic: 'b', group: :start) { |ctx| ctx.open_browser_picker; nil }

      # --- content pane (Body) navigation: arrow keys / hjkl ---
      r.register Verb::Definition.new(
        "body.down", "Select next flow", "Move selection down", Verb::Scope::Body,
        # `available: in_history`, like every Body verb: Body once doubled as the Help and
        # Project settings scope, and these two were the last without the gate.
        [Verb::Chord.new("down"), Verb::Chord.new("j")], available: in_history, hidden: true) { |ctx| ctx.move_selection(1); nil }

      r.register Verb::Definition.new(
        "body.up", "Select previous flow", "Move selection up", Verb::Scope::Body,
        [Verb::Chord.new("up"), Verb::Chord.new("k")], available: in_history, hidden: true) { |ctx| ctx.move_selection(-1); nil }

      # (No left/h → tab bar here: ← was an easy overshoot when walking back out of
      #  the detail's REQ/RES panes. esc (body.to-menu) / ↑-at-top go up instead.)

      r.register Verb::Definition.new(
        "body.open", "Open flow detail", "View the selected request/response", Verb::Scope::Body,
        # `o` too: Sitemap, Probe, Issues, Discover and the Activity feed all open a row's flow
        # on `o`, and History was the one list where the same key was silent.
        [Verb::Chord.new("enter"), Verb::Chord.new("right"), Verb::Chord.new("l"), Verb::Chord.new("o")],
        available: history_selected, intent: :open, group: :view) { |ctx| ctx.open_detail; nil }

      r.register Verb::Definition.new(
        "history.query", "Filter (QL)", "Filter the list with a query (host: status:>=500 size:>10000 body~regex …)",
        Verb::Scope::Body, [Verb::Chord.new("/")], available: in_history, group: :view, intent: :filter, keywords: %w[search find httpql]) { |ctx| ctx.history_query; nil }

      # MENU-ONLY since the key audit's F3. `f` carried six unrelated meanings across the tabs
      # and settles into two TIERS: **freeze** in every evidence context (the Issues detail and
      # the evidence card already agreed), and **find** on the sub-tab strip, which is a
      # different tier and cannot collide. Follow is a session-rare toggle — flipped once and
      # left — which is the L3 price the key budget names, so it gives up the bare key and is a
      # Display… row (`Z f`, #1274).
      r.register Verb::Definition.new(
        "history.toggle-follow", "Toggle follow", "Follow newest flows (tail) on/off",
        Verb::Scope::Body, available: in_history, intent: :follow, group: :view) { |ctx| ctx.toggle_follow; nil }

      # Back to live (#2170): jump to the newest flow in either sort order and turn Follow on.
      # Unlike "Toggle follow", a second press keeps Follow on.
      r.register Verb::Definition.new(
        "history.back-to-live", "Back to live",
        "Jump to the newest flow and turn Follow on",
        Verb::Scope::Body, [Verb::Chord.new("b", shift: true)],
        available: in_history, mnemonic: 'B', group: :view) { |ctx| ctx.back_to_live; nil }

      # `v` is a bare-key (L1) claim, argued the same way `t` is below. A view is the answer to
      # "what am I looking at", asked every time the operator returns to the tab and every time
      # a list is unexpectedly empty — and unlike the query bar it is a MODE, so the gesture is
      # pick-and-forget rather than type. It sits beside `f` on the filter row because both are
      # list-shape toggles rather than actions on a flow.
      #
      # Free as both a chord and a menu key across Scope::Body (see the note on `t`). Gated by
      # `in_history` because Body is shared with the Project and Comparer tabs.
      r.register Verb::Definition.new(
        "history.view", "View…", "Pick a History view — a saved filter the list narrows to, on top of the filter bar",
        Verb::Scope::Body, [Verb::Chord.new("v")],
        available: in_history, mnemonic: 'v', group: :view, keywords: ["filter presets"]) { |ctx| ctx.history_view_pick; nil }

      # The hide-static lens (#1239) — images, fonts and media folded out of the list, over
      # whichever view is on. Menu-only, NO chord: it is flipped once per engagement and left,
      # the L3 shape `f` (follow) settled into, and its first door is the `v` picker's top row.
      # A Display… row (`Z s`), the same letter as the Sitemap's twin.
      r.register Verb::Definition.new(
        "history.toggle-static", "Toggle static assets", "Hide images, fonts and media from the list on/off (shared with the Sitemap)",
        Verb::Scope::Body, available: in_history, intent: :static_assets, group: :view) { |ctx| ctx.toggle_static_assets; nil }

      # Menu-only, no chord. A column set is arranged ONCE and then read for the rest of the
      # engagement — the opposite shape from `v`, which is flipped many times an hour and earns
      # its bare key on that traffic. A Display… row (`Z c`); it opens an editor, so the sticky
      # card closes behind it.
      # Menu-only, no chord, and deliberately so: this is the one History verb that puts a
      # request on the wire. A bare key next to the navigation cluster would make an outbound
      # call one mistyped keystroke away, which is the shape P4 exists to prevent. Palette-only
      # (#1282): the palette's search finds it by name from the History list.
      #
      # The TITLE is short on purpose: as a space-menu row it held the History menu to two
      # columns at 31 cells (the menu sizes every column to its longest title), and the palette
      # row is narrower still. The description carries the rest.
      r.register Verb::Definition.new(
        "history.grpc-reflect", "gRPC: reflect schema",
        "Ask the selected flow's target for its .proto descriptors over gRPC server reflection, and cache them in this project — ACTIVE: sends a real request to that host",
        Verb::Scope::Body, [] of Verb::Chord,
        available: history_selected, group: :view, menu: :palette) { |ctx| ctx.history_grpc_reflect; nil }

      r.register Verb::Definition.new(
        "history.columns", "Columns…", "Add, reorder or remove the values the list draws beside each flow (a header, a JSON field, a regex capture)",
        Verb::Scope::Body,
        available: in_history, intent: :columns, group: :view) { |ctx| ctx.history_columns_edit; nil }

      r.register Verb::Definition.new(
        "history.show-duration", "Toggle duration column", "Show or hide total response time in the History list",
        Verb::Scope::Body, available: in_history, group: :view, menu: :palette) { |ctx| ctx.history_toggle_timing_column(:duration); nil }
      r.register Verb::Definition.new(
        "history.show-ttfb", "Toggle TTFB column", "Show or hide time to first byte in the History list",
        Verb::Scope::Body, available: in_history, group: :view, menu: :palette) { |ctx| ctx.history_toggle_timing_column(:ttfb); nil }
      r.register Verb::Definition.new(
        "history.sort-time", "Sort by time", "Show History in capture order",
        Verb::Scope::Body, available: in_history, group: :view, menu: :palette) { |ctx| ctx.history_sort(nil); nil }
      r.register Verb::Definition.new(
        "history.sort-duration", "Sort by duration", "Rank History by total response time, longest first",
        Verb::Scope::Body, available: in_history, group: :view, menu: :palette) { |ctx| ctx.history_sort(Store::Rank::Slowest); nil }
      r.register Verb::Definition.new(
        "history.sort-ttfb", "Sort by TTFB", "Rank History by time to first byte, longest first",
        Verb::Scope::Body, available: in_history, group: :view, menu: :palette) { |ctx| ctx.history_sort(Store::Rank::Ttfb); nil }

      # --- multi-select marks (#442) ---
      # Marks make the EXISTING space menu act on N flows — every batch verb below reads
      # ctx.selected_flow_ids ("marks if any, else the cursor row"), so there are no
      # `history.batch-*` twins and no second menu: one declaration, one call path (P1).
      #
      # `t` is a bare-key (L1) claim against the L3-by-default budget in docs/guide/hotkeys:
      # marking is a many-times-per-minute gesture during triage, the same argument that
      # earns `y` (copy) and `f` (follow) theirs. It is also mutt's tag key. NOT `x`: it is
      # already a Scope::Body chord (project.select-line) — gated to another tab at runtime, but
      # validate_menu_keys!/keymap_spec don't know that (see the project.copy note in
      # verbs/core.cr:124). (`v` was listed here too, back when project.clear-selection was a
      # Body menu key; it moved to Scope::ProjectDesc, and `v` is now history.view below.)
      r.register Verb::Definition.new(
        "history.mark-toggle", "Mark flow", "Mark/unmark this flow and step to the next older one — the space menu then acts on every marked flow",
        Verb::Scope::Body, [Verb::Chord.new("t")],
        available: history_selected, intent: :mark, group: :triage) { |ctx| ctx.history_mark_toggle; nil }

      # ⇧T, the list's Ctrl+A: mark the LOADED rows the current filter shows. A capped
      # result has more matches than the marks can cover. The chord is Chord.new("t", shift: true), NOT
      # Chord.new("T") — Keybind.from_event normalises a typed capital to shift+lowercase, so
      # a "T" chord would never fire; menu_key skips shift chords, hence the intent's lexicon letter.
      r.register Verb::Definition.new(
        "history.mark-all", "Mark all (filtered)", "Mark the loaded flows matching the current filter",
        Verb::Scope::Body, [Verb::Chord.new("t", shift: true)],
        available: history_has_flows, intent: :mark_all, group: :triage) { |ctx| ctx.history_mark_all; nil }

      # esc clears too (HistoryController#handle_body_key shadows body.to-menu only while
      # marks are set) — that's the reflex; this is the discoverable form. Menu-only: 'N' is
      # free across Body COMMON, and clearing is not worth a chord of its own.
      r.register Verb::Definition.new(
        "history.mark-clear", "Clear marks", "Drop every mark (esc does the same)",
        Verb::Scope::Body,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && ctx.marked_flow_count > 0 },
        intent: :mark_clear) { |ctx| ctx.history_mark_clear; nil }

      # ⇧↑/⇧↓ extend a contiguous range from the anchor — the keyboard form of a GUI
      # shift+click, and free in the list scope: HistoryController binds ⇧arrows only in the
      # detail drill-in (text selection), and Keymap#lookup matches a Chord record EXACTLY,
      # so Chord("up", shift: true) never collided with body.up's Chord("up") — it simply
      # fell through to a no-op. Hidden like the other nav primitives (body.up/body.down),
      # but hidden does NOT gate the tab and Scope::Body is shared with Project/Comparer, so
      # they still need in_history.
      r.register Verb::Definition.new(
        "history.mark-extend-down", "Extend marks down", "Extend the marked range one row down",
        Verb::Scope::Body, [Verb::Chord.new("down", shift: true)],
        hidden: true, available: in_history) { |ctx| ctx.history_mark_extend(1); nil }

      r.register Verb::Definition.new(
        "history.mark-extend-up", "Extend marks up", "Extend the marked range one row up",
        Verb::Scope::Body, [Verb::Chord.new("up", shift: true)],
        hidden: true, available: in_history) { |ctx| ctx.history_mark_extend(-1); nil }

      # One flow → its raw request. N marked → the URL list (concatenating N request dumps
      # is never the ask); the other multi-flow formats live behind history.copy-as.
      r.register Verb::Definition.new(
        "history.copy", "Copy flow", "Copy the selected flow — or every marked flow's URL — to the clipboard",
        Verb::Scope::Body, [Verb::Chord.new("y")],
        available: history_targets, group: :copy, intent: :copy) { |ctx| ctx.copy_selection; nil }

      # "Copy as X" for the list, mirroring repeater.copy-as / detail.copy-as: a picker over
      # urls / host list / curl / raw requests / raw responses / req+res pairs, spanning the
      # whole marked set. Menu key 'Y' pairs with copy's 'y', the same way it does in the
      # Repeater and the detail drill-in. (It was 'F' while project.copy squatted Body's 'Y'
      # from the Project tab — that verb now lives in Verb::Scope::ProjectDesc.)
      r.register Verb::Definition.new(
        "history.copy-as", "Copy as…", "Pick a copy format for the selected/marked flows (urls/hosts/curl/raw)",
        Verb::Scope::Body, available: history_targets, intent: :copy_as, group: :copy, keywords: ["curl", "copy as curl command", "csrf poc"]) { |ctx| ctx.copy_as_open; nil }

      r.register Verb::Definition.new(
        "history.repeater", "Send to Repeater", "Open the selected flow in the Repeater tab",
        Verb::Scope::Body, [Verb::Chord.new("r", ctrl: true)],
        available: history_targets, mnemonic: 'r', intent: :to_repeater, pinned: true, group: :send, keywords: ["replay", "send to replay"]) { |ctx| ctx.repeater_selected; nil }

      # Spider + brute-force the selected flow's host (opens the Discover config popup; the
      # run streams into the Target → Discover sub-tab). Menu-only (no chord).
      r.register Verb::Definition.new(
        "history.discover", "Discover from flow", "Spider + brute-force the selected flow's host",
        Verb::Scope::Body, [] of Verb::Chord,
        available: history_targets, intent: :to_discover, group: :send) { |ctx| ctx.history_discover; nil }

      # Send the selected flow to the Comparer's next slot (A → B → A), then open the
      # Comparer tab to view the diff.
      r.register Verb::Definition.new(
        "history.compare", "Send to Comparer", "Send the selected flow to the Comparer (next slot A/B)",
        Verb::Scope::Body, available: history_targets, intent: :to_comparer, group: :send) { |ctx| ctx.comparer_add_selected; nil }

      # Write the selected flow's decoded response body out and hand it to the desktop's
      # opener — the terminal's one way to actually SEE a page, an image or a PDF.
      #
      # `history_selected`, not `history_targets`: this is deliberately single-target even
      # with marks set, because N marked flows would mean N windows opening at once.
      #
      # Menu-only, on ⇧B. Lowercase `b` was the obvious key and is free HERE, but it is
      # `detail.toggle-ws` in the drill-in — and one action answering to two different keys
      # depending on which pane you invoked it from is worse than one key that is slightly
      # less obvious. The capital also sits with the scope's other loud verbs (⇧T mark-all,
      # ⇧F add issue, ⇧A active scan): this one leaves the process and runs the target's
      # scripts, so it should not be a bare letter.
      r.register Verb::Definition.new(
        "history.open-browser", "Open response in browser", "Write this flow's decoded response body to a file and open it in the desktop viewer",
        Verb::Scope::Body, [] of Verb::Chord,
        available: history_selected, intent: :to_browser, group: :view) { |ctx| ctx.open_response_external; nil }

      # "Mock this response" (#1237). Menu-only, single-target, and it saves nothing by itself:
      # it opens the Rewriter rule form prefilled with a short-circuit rule, which the operator
      # edits (P4) and saves — or does not. `M` for mock; free across Scope::Body.
      r.register Verb::Definition.new(
        "history.mock-response", "Mock this response",
        "Draft a short-circuit rule that answers this request with this captured response, then edit it before saving",
        Verb::Scope::Body, available: history_selected, intent: :mock, group: :send) { |ctx| ctx.mock_response_from_flow; nil }

      # Manually run the Probe ACTIVE checks (reflected params, CORS) against the selected flow,
      # regardless of the Probe mode — opens a confirm dialog with the expected request count.
      # Menu-only ('A'); mirrors detail.probe-active in the drill-in.
      r.register Verb::Definition.new(
        "history.probe-active", "Run active scan", "Run the Probe active checks against the selected flow (shows the request count first)",
        Verb::Scope::Body, available: history_targets, mnemonic: 'A', group: :send) { |ctx| ctx.probe_active_selected; nil }

      # Unpack the selected JS flow's source map (#1932): fetch the referenced `.map` (or parse an
      # inline `data:` one), recover the endpoints its original sources hide, and store them as JS
      # references. ACTIVE (a fetch unless inline), so it is the passive `sourcemap` detector's
      # opt-in follow-up — a once-per-bundle action, so `menu: :palette` (Ctrl-P), chords clear.
      r.register Verb::Definition.new(
        "history.unpack-sourcemap", "Unpack source map", "Fetch the selected flow's source map and recover the endpoints hidden in its original sources",
        Verb::Scope::Body, available: history_selected, menu: :palette, group: :send,
        keywords: %w[sourcemap javascript endpoints]) { |ctx| ctx.history_unpack_sourcemap; nil }

      # Delete the selected/marked flows after confirmation. Bare `d` is the direct shortcut and
      # the menu letter too (the lexicon's `:delete`), now that Discover sits in Send flow to….
      r.register Verb::Definition.new(
        "history.delete", "Delete flow", "Delete the selected or marked flows from History (asks first)",
        Verb::Scope::Body, [Verb::Chord.new("d")],
        available: history_targets, intent: :delete, group: :danger) { |ctx| ctx.history_delete; nil }

      # ⇧X clears the whole project History after confirmation, and `X` remains the space-menu
      # key. One chord and one letter for every "wipe this tab" verb in the app: `probe.clear`,
      # `authorize.clear`, `activity.clear` and `issues.clear` spell both the same way in their
      # own scopes. `X` over `C` because Comparer holds `C` (Send to Comparer) and this tab's `C`
      # is the column editor; ⇧X over ⇧C because bare `x` is bound in none of those scopes while
      # bare `c` is live in all of them (`capture.toggle`), and a project wipe does not belong
      # one shift from the most-pressed triage key.
      r.register Verb::Definition.new(
        "history.clear", "Clear history", "Delete ALL History flows for this project (asks first)",
        Verb::Scope::Body, [Verb::Chord.new("x", shift: true)],
        available: history_has_flows, intent: :wipe, group: :wipe) { |ctx| ctx.history_clear; nil }

      # --- repeater workbench (request editing is inline; these power the palette
      # and show their key hints — actual keys are handled directly by the TUI) ---
      in_repeater = ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater }
      in_repeater_read = ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.repeater_read_mode? }
      # Transport-only Protocol… members: a plain HTTP tab's card listed seven rows, four of
      # which only toasted "applies to a WebSocket/gRPC tab". The handlers keep that refusal.
      ws_tab = ->(ctx : Verb::ExecContext) { ctx.repeater_ws_tab? }
      grpc_tab = ->(ctx : Verb::ExecContext) { ctx.repeater_grpc_tab? }
      # Copy is the one READ verb that must also work while TYPING: INS can build a
      # ⇧arrow selection but had no way to copy it, so the next printable replaced it
      # (TextArea#insert cuts the selection). READ keeps bare `y`; INS reaches the same
      # verb through the `^Y` chord, which the editor ladders defer to the keymap.
      in_repeater_copy = ->(ctx : Verb::ExecContext) do
        ctx.current_tab == :repeater && (ctx.repeater_read_mode? || ctx.editor_focused?)
      end

      r.register Verb::Definition.new(
        "repeater.send", "Send request",
        "Resend the request byte-exact and diff the response. With two or more sub-tabs marked (t on the strip) a card asks how they go out: separately, on one connection, at once as a race, or as a timing comparison of two",
        Verb::Scope::Repeater, [Verb::Chord.new("r", ctrl: true)],
        available: REPEATER_SESSION, intent: :run,
        keywords: ["race", "group", "timing", "one connection", "parallel", "single packet"]) { |ctx| ctx.repeater_send; nil }
      # Send's other half (#1631): an event stream reads until the origin ends it, so the TUI
      # sends one unbounded and this is the bound. No chord: every other tool's Stop is `^X`,
      # which the Repeater spends on the hex lenses.
      r.register Verb::Definition.new(
        "repeater.stop", "Stop send", "End the send in flight; an event stream keeps the events received so far",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ctx.repeater_stoppable? },
        intent: :stop) { |ctx| ctx.repeater_stop; nil }
      # `↵` on the RESPONSE sends too. That arm moved to `register_editor` (verbs/editor.cr)
      # as `repeater.send-enter` — it is a Scope::Repeater verb, but it exists BECAUSE of the
      # Editor/tab scope split and reads with the rest of that story.

      # The single smart Copy: selection if one is active, else the whole focused
      # pane (ctx.read_copy — routes per-tab, added in Round 1). copy-all is gone.
      # Ordered right after Send (Round 5 — COMMON is curated most-used-first: Send,
      # Copy, New, Fuzz, Mine, Link-issue, Link-note; registered here rather than
      # farther down so the physical registration order matches).
      r.register Verb::Definition.new(
        "repeater.copy", "Copy", "Copy the selected text, or the whole focused pane if nothing is selected, to the clipboard",
        Verb::Scope::Repeater, [Verb::Chord.new("y"), Verb::Chord.new("y", ctrl: true)],
        available: in_repeater_copy, intent: :copy) { |ctx| ctx.read_copy; nil }

      # "Copy as X": a picker of focus-aware copy formats (REQUEST → url/headers/body/
      # cookies/curl/wscat-for-WS/raw · RESPONSE → status+headers/body/raw). Sits beside Copy in
      # COMMON so it's reachable from any Repeater pane; the picker's contents adapt to
      # the pane focused when it opens. Menu key 'Y' pairs with Copy's 'y' and is free
      # across COMMON ∪ every Repeater section (all-lowercase keys there).
      r.register Verb::Definition.new(
        "repeater.copy-as", "Copy as…", "Pick a copy format for the focused pane (url/headers/body/cookies/curl/wscat/raw)",
        Verb::Scope::Repeater, available: in_repeater_read, intent: :copy_as, keywords: ["curl", "copy as curl command", "csrf poc"]) { |ctx| ctx.copy_as_open; nil }

      # History's open-in-browser for the response IN HAND. Gated on a sub-tab, not on a
      # response: the refusal names what is missing ("send the request first"),
      # which teaches more than a verb that quietly is not there.
      r.register Verb::Definition.new(
        "repeater.open-browser", "Open response in browser", "Write this tab's decoded response body to a file and open it in the desktop viewer",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :to_browser) { |ctx| ctx.repeater_open_response_external; nil }

      # Pinned, like Paste cURL below: on an empty tab New is the action that works, and folded
      # behind Sub-tabs… it sat under Send and the other rows that only answer "no repeater open".
      # Those rows are NOT gated on a request being open: their chords' refusals are the only
      # thing an empty tab says back to `^R` or `^T`, and a gated verb is a silent key.
      r.register Verb::Definition.new(
        "repeater.new", "New repeater request", "Open a blank request in Repeater to author and send",
        Verb::Scope::Repeater, [Verb::Chord.new("n", ctrl: true)],
        available: in_repeater, intent: :new, section: :subtab, pinned: true) { |ctx| ctx.repeater_new; nil }

      # Burp's "Paste cURL to Repeater" (#1244): a paste box whose request(s) open as new
      # sub-tabs. Menu/palette only — no chord to collide with the editor's keys. `u` is
      # reserved for Unicode decoding in the response menu, so the mnemonic is `U`. Pinned: the
      # pane views fold the SUB-TABS bucket into Sub-tabs… (#1274), and pasting a request is
      # the one strip action frequent enough to stay one key away there as well.
      r.register Verb::Definition.new(
        "repeater.paste-curl", "Paste cURL", "Paste a curl command and open its request as a new Repeater sub-tab",
        Verb::Scope::Repeater, available: in_repeater, mnemonic: 'U', section: :subtab, pinned: true) { |ctx| ctx.repeater_paste_curl; nil }

      # "Minimize request" (Caido-"squash"-style): strip cosmetic headers, tracking-cookie
      # crumbs and unused query/body params, re-sending to verify the response is unchanged.
      # Runs in the BACKGROUND (bottom-bar spinner + notification) and writes the trimmed
      # request back when done. No chord, and palette-only (#1282): an occasional action that
      # the palette's search finds by name.
      r.register Verb::Definition.new(
        "repeater.minimize", "Minimize request", "Strip cosmetic headers, cookies and unused params while keeping the response unchanged (runs in the background)",
        Verb::Scope::Repeater, available: REPEATER_SESSION, menu: :palette) { |ctx| ctx.repeater_minimize; nil }

      # Search the open repeater sub-tabs and jump to the chosen one — menu-only
      # (no chord), shown from the FIRST session: the strip's ⌕ affordance opens this same
      # picker and is drawn from the first session, so the two entrances must not disagree
      # about whether it exists. Tagged :tab (session-level) rather than :common: it's the
      # one verb that seeds
      # has_section?(Repeater, :tab), so the tab-bar space menu shows a deliberate
      # TAB group (COMMON + this) instead of falling back to whatever body focus
      # section (request/response/target) happened to be active last.
      r.register Verb::Definition.new(
        "repeater.find-subtab", "Search sub-tabs", "Filter the open repeater sessions and jump to one",
        Verb::Scope::Repeater,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.repeater_subtab_count >= 1 },
        # 'f', the letter the STRIP itself binds for this picker, and one of the nine the
        # SUB-TABS bucket spells the same way on all nine strips. It read 's' until the key
        # audit, so an operator who found the action in the menu learned a letter the strip
        # does not answer to. `repeater.fuzz` gave the letter up, and now sits in Send flow
        # to… (#1274).
        intent: :find_subtab, section: :tab) { |ctx| ctx.repeater_find_subtab; nil }

      # This tab's past sends (#1808): a picker that puts the request and its response back,
      # so chasing an earlier attempt no longer means a trip to History (whose rows hold the
      # expanded wire bytes, not the `$KEY` text the editor sent). Menu-only, no chord.
      r.register Verb::Definition.new(
        "repeater.past-sends", "Past sends…", "Pick one of this tab's past sends and restore its request and response",
        Verb::Scope::Repeater, available: REPEATER_SESSION, mnemonic: 'H') { |ctx| ctx.repeater_past_sends; nil }

      # Sub-tab rename/close — today's raw key-dispatch on the strip (`e` rename, ^W
      # close) promoted to verbs so the :subtab space-menu group (reachable from the
      # strip) isn't empty. Reuse the SAME shell rename prompt + confirm-gated close
      # (no new logic).
      #
      # 'e' and NOT 'r': COMMON's 'r' here is `repeater.send`, the menu echo of `^R`, and
      # COMMON renders inside the :subtab view. A rename does not take the Send letter.
      # Same trade in Fuzzer, Miner and Sequencer (`*.run`), so rename is 'e' on all nine
      # strips, and the strip's own raw key followed it from `r` to `e` (#1295).
      r.register Verb::Definition.new(
        "repeater.rename-subtab", "Rename sub-tab", "Rename the active repeater sub-tab's chip",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :rename, section: :subtab) { |ctx| ctx.repeater_rename_subtab; nil }
      # Tag / filter the sub-tab strip (issue #121). '/' opens the tag-filter bar. Tag is 'g':
      # the strip's LIVE `t` marks a chip, and the menu's `t` is now that same mark (#1274
      # Decision 3), so tag takes a letter no strip key answers. Repeater is the only strip
      # with a tag verb.
      r.register Verb::Definition.new(
        "repeater.tag-subtab", "Tag sub-tab", "Add/edit flat tags on the active repeater sub-tab",
        Verb::Scope::Repeater, available: REPEATER_SESSION, mnemonic: 'g', section: :subtab) { |ctx| ctx.repeater_tag_subtab; nil }
      # The Repeater is where a login request is authored and tested, so this is where it joins
      # a session slot's refresh steps (#1233): a slot picker, then the sub-tab is appended to
      # that slot's list. A once-a-session configuration action, so palette-only (#1282); the
      # slot toast and the identities card name it with `{space:…}`, which reads its route.
      r.register Verb::Definition.new(
        "repeater.use-as-refresh", "Use as refresh for slot…",
        "Append this sub-tab to a session slot's refresh steps — the Repeater sessions that re-authenticate the slot",
        Verb::Scope::Repeater, available: REPEATER_SESSION, section: :subtab, menu: :palette) { |ctx| ctx.repeater_use_as_refresh; nil }
      r.register Verb::Definition.new(
        "repeater.filter-subtabs", "Filter sub-tabs", "Filter the sub-tab strip by tag / name / host / method",
        Verb::Scope::Repeater,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.repeater_subtab_count >= 2 },
        intent: :filter, section: :tab) { |ctx| ctx.repeater_filter_subtabs; nil }

      # Sub-tab multi-select (#683). `t` marks a chip and `⇧T` marks the strip; ^W then
      # closes every marked one, ^R sends them, `space ▸ d` duplicates them — the existing
      # verbs widen what they TARGET rather than growing batch twins. Menu-only, NO chords:
      # `@focus == :subtabs` returns before the keymap, so a chord could never fire on the
      # strip, and it WOULD fire in the body, marking sub-tabs while the operator types.
      r.register Verb::Definition.new(
        "repeater.subtab-mark", "Mark sub-tab", "Mark or unmark the active sub-tab (the strip's `t`) — the actions above then act on every marked one",
        Verb::Scope::Repeater, available: subtab_mark_ready(:repeater), intent: :mark, section: :subtab) { |ctx| ctx.subtab_mark_toggle; nil }
      r.register Verb::Definition.new(
        "repeater.subtab-mark-all", "Mark all sub-tabs", "Mark every repeater session the sub-tab filter shows — the actions above then act on all of them",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.subtab_search_count >= 2 }, intent: :mark_all, section: :subtab) { |ctx| ctx.subtab_mark_all; nil }
      r.register Verb::Definition.new(
        "repeater.subtab-mark-clear", "Clear marks", "Drop every sub-tab mark (esc on the strip does the same)",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.subtab_marked_count > 0 }, intent: :mark_clear, section: :subtab) { |ctx| ctx.subtab_mark_clear; nil }
      r.register Verb::Definition.new(
        "repeater.close-subtab", "Close sub-tab", "Close the active repeater sub-tab",
        Verb::Scope::Repeater, [Verb::Chord.new("w", ctrl: true)],
        available: REPEATER_SESSION, intent: :close, section: :subtab) { |ctx| ctx.repeater_close_subtab; nil }
      r.register Verb::Definition.new(
        "repeater.reopen", "Reopen closed tab", "Bring back a request and its response closed in this window as a new tab, without its links",
        Verb::Scope::Repeater, available: in_repeater, menu: :palette, keywords: %w[undo restore recover]) { |ctx| ctx.reopen_closed_subtab; nil }
      # Duplicate the active session into a new sibling (content only — no flow/links).
      # 'd' is free in COMMON ∪ :subtab (COMMON: r/y/n/f/m/k/u; :subtab already has e/w).
      r.register Verb::Definition.new(
        "repeater.duplicate-subtab", "Duplicate sub-tab", "Open a new sub-tab with the same request content",
        Verb::Scope::Repeater,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :repeater && ctx.repeater_subtab_count >= 1 },
        intent: :duplicate, section: :subtab) { |ctx| ctx.repeater_duplicate_subtab; nil }

      # --- REQUEST pane, §…§ markers (mark request values, attach Decoder chains applied
      # on send — always active, no mode). The marker actions the user reaches for most
      # (insert/mark/auto/clear/attach), THEN the view toggles (hex/decoded/pretty) below.
      r.register Verb::Definition.new(
        "repeater.insert-marker", "Insert marker", "Wrap the selection in §…§, or drop a single § at the cursor to bracket a region by hand",
        # `I`, not `i`: in this editor pane `i` enters INSERT before the menu is ever asked.
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :insert_marker, section: :request) { |ctx| ctx.repeater_insert_marker; nil }
      # ^K, matching the Fuzzer's. The two panes are the same editor over the same template
      # grammar, and this was the one marker action reachable in one and not the other —
      # the Repeater had it on the space menu alone while the Fuzzer had it on a chord.
      r.register Verb::Definition.new(
        "repeater.mark-word", "Mark word", "Toggle a §…§ marker around the token at the cursor",
        Verb::Scope::Repeater, [Verb::Chord.new("k", ctrl: true)],
        available: REPEATER_SESSION, intent: :mark_word, section: :request, menu: :palette) { |ctx| ctx.repeater_mark_word; nil }
      # Palette-only, like the Decoder's own converters: not a loop key. `Scope::Editor` would
      # cover every pane at once, but the palette lists the tab's verbs and not that scope's.
      r.register Verb::Definition.new(
        "repeater.encode-selection", "Encode selection…", "Replace the selected text with its URL, Base64 or HTML encoding",
        Verb::Scope::Repeater, available: REPEATER_SESSION, section: :request, menu: :palette,
        keywords: ["url encode", "base64", "html encode", "url decode"]) { |ctx| ctx.editor_encode_selection; nil }
      r.register Verb::Definition.new(
        "repeater.auto-mark", "Auto-mark params", "Wrap every request parameter value in a §…§ marker",
        Verb::Scope::Repeater, [Verb::Chord.new("a", ctrl: true)],
        available: REPEATER_SESSION, mnemonic: 'a', section: :request) { |ctx| ctx.repeater_auto_mark; nil }
      r.register Verb::Definition.new(
        "repeater.clear-marks", "Clear markers", "Strip every §…§ marker (and its attached chain)",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :clear_marks, section: :request) { |ctx| ctx.repeater_clear_marks; nil }
      # ^Q, not ^Y: `^Y` is now Copy in every text box (see `in_repeater_copy`), and Copy is
      # the far more frequent action of the two, so it takes the chord whose letter means
      # something. attach-chain keeps a CTRL chord rather than falling back to its space-menu
      # mnemonic because the space menu is unreachable from INS (`Runner#handle_key`: "text
      # editors swallow keys upstream, so space stays a literal char there") — and attaching a
      # chain to a `§` marker you have just typed is an INS-mode action. Both are rebindable.
      r.register Verb::Definition.new(
        "repeater.attach-chain", "Edit decoder chain", "Focus the CHAIN pane to edit the encode/decode chain of the marker at the cursor (applied on send)",
        Verb::Scope::Repeater, [Verb::Chord.new("q", ctrl: true)],
        available: REPEATER_SESSION, intent: :decoder_chain, section: :request, menu: :palette) { |ctx| ctx.repeater_attach_chain; nil }

      # Request-pane VIEW toggles — keymap-driven (Repeater scope) so they're rebindable.
      # The Runner delegators carry the pane-gating + status messages. Hex-edit the
      # request bytes, switch its envelope/decoded split, pretty-print its body. Hex is a
      # Display… row and the transport switches Protocol… rows (#1274): at level 1 hex could
      # not be `x` in the response pane or the History detail, where `x` is select-line, so it
      # read three letters in three panes; one level down it is `Z x` in all of them.
      r.register Verb::Definition.new(
        "repeater.toggle-hex", "Toggle hex edit", "Edit the request as raw bytes — sends exactly what you type",
        Verb::Scope::Repeater, [Verb::Chord.new("x", ctrl: true)],
        available: REPEATER_SESSION, intent: :hex, section: :request) { |ctx| ctx.repeater_toggle_hex; nil }
      # ^T only: on a tab with no envelope/decoded split it drops a § marker, a WRITE, so it is
      # no Display… row. `repeater.toggle-envelope` below is that row, and exists only where
      # there is a split to flip (#1274).
      r.register Verb::Definition.new(
        "repeater.toggle-decoded", "Switch envelope/decoded", "SAML/GraphQL/WS flow: switch envelope/decoded · otherwise: insert a § marker at the cursor",
        Verb::Scope::Repeater, [Verb::Chord.new("t", ctrl: true)],
        available: REPEATER_SESSION, section: :request) { |ctx| ctx.repeater_toggle_decoded; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-envelope", "Envelope / decoded", "SAML/GraphQL/WS flow: switch the request pane between the envelope and the decoded payload",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: ->(ctx : Verb::ExecContext) { ctx.repeater_split_request? },
        intent: :envelope, section: :request) { |ctx| ctx.repeater_toggle_decoded; nil }
      r.register Verb::Definition.new(
        "repeater.pretty-request", "Pretty-print request", "Format the request body in-place (JSON/XML/form-urlencoded)",
        Verb::Scope::Repeater, [Verb::Chord.new("u", ctrl: true)],
        available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_pretty_request; nil }
      # Once-a-target actions with no chord: the palette finds them by typing "graphql".
      r.register Verb::Definition.new(
        "repeater.graphql-introspection", "GraphQL: insert introspection query", "Rewrite the request as a POST of the standard introspection query to the same endpoint, keeping the other headers",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_graphql_introspection(legacy: false); nil }
      r.register Verb::Definition.new(
        "repeater.graphql-introspection-legacy", "GraphQL: insert legacy introspection query", "The introspection query without subscriptionType and directives, for a server that rejects the standard one",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_graphql_introspection(legacy: true); nil }
      r.register Verb::Definition.new(
        "repeater.graphql-multiply-batch", "GraphQL: multiply operation (batched array)", "Pack copies of this operation into one batched JSON array request, to test per-request rate-limit bypass",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_graphql_multiply(alias_form: false); nil }
      r.register Verb::Definition.new(
        "repeater.graphql-multiply-alias", "GraphQL: multiply operation (aliased)", "Repeat this operation's top-level field under N aliases in one document, to test per-request rate-limit bypass",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_graphql_multiply(alias_form: true); nil }
      # COMMON, not a request-pane row: the next variant is picked after reading the response.
      r.register Verb::Definition.new(
        "repeater.saml-attacks", "SAML: signature-bypass variants", "Pick a variant of this tab's SAML response that names a user nobody signed (signature removal, wrapping, NameID comment) and put it in DECODED",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: ->(ctx : Verb::ExecContext) { ctx.repeater_saml_tab? }, menu: :palette,
        keywords: ["xsw", "signature wrapping", "saml raider", "saml attacks"]) { |ctx| ctx.repeater_saml_attacks; nil }
      # Request transforms (`Repeater::Transform`, DESIGN.md §7, 2026-11-29): ONE undoable edit of
      # the draft each, and a refusal toast that changes nothing. Palette-only like the GraphQL
      # rewrites above, found by the words a Burp or Caido user types for them.
      r.register Verb::Definition.new(
        "repeater.change-method", "Change request method (GET ↔ POST)", "GET/HEAD becomes a POST with the query as a form body; any other method becomes a GET with a form body moved into the query",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette,
        keywords: ["change request method", "convert", "toggle method"]) { |ctx| ctx.repeater_change_method; nil }
      {
        {"json", "JSON", Repeater::Transform::Encoding::Json},
        {"form", "form-urlencoded", Repeater::Transform::Encoding::Form},
        {"multipart", "multipart", Repeater::Transform::Encoding::Multipart},
        {"xml", "XML", Repeater::Transform::Encoding::Xml},
      }.each do |(slug, label, encoding)|
        r.register Verb::Definition.new(
          "repeater.body-to-#{slug}", "Convert body to #{label}", "Re-encode the request body as #{label}, replacing Content-Type (and Content-Length under auto-CL); refuses what it cannot convert faithfully",
          Verb::Scope::Repeater, [] of Verb::Chord,
          available: REPEATER_SESSION, section: :request, menu: :palette,
          keywords: ["change body encoding", "content type converter", "convert"]) { |ctx| ctx.repeater_convert_body(encoding); nil }
      end

      # The TUI form of `gori run repeater h2` / MCP `h2_fields`. It opens a tab instead of
      # flipping this one, so it is not a Protocol… member (DESIGN.md §7, 2026-12-22).
      r.register Verb::Definition.new(
        "repeater.field-list", "Edit request as an HTTP/2 field list", "Open this request in a new sub-tab as the exact HTTP/2 or HTTP/3 field list: duplicate or reordered pseudo-headers, another :scheme, CR/LF/NUL inside a name or value, all sent as written",
        Verb::Scope::Repeater, [] of Verb::Chord,
        available: REPEATER_SESSION, section: :request, menu: :palette,
        keywords: ["h2 fields", "hpack", "qpack", "pseudo-header", "smuggling", "desync", "crlf", "raw http/2"]) { |ctx| ctx.repeater_open_field_list; nil }

      # Target-pane toggle (SNI override) — tagged :target so it fronts the space menu
      # when the TARGET field has focus (previously ctrl-only ⇒ invisible there).
      r.register Verb::Definition.new(
        "repeater.toggle-sni", "Toggle SNI override", "Override the TLS SNI on the target pane (dialed host unchanged)",
        Verb::Scope::Repeater, [Verb::Chord.new("s", ctrl: true)],
        available: REPEATER_SESSION, intent: :sni, section: :target) { |ctx| ctx.repeater_toggle_sni; nil }
      # Target-pane cycle, no chord. Same reasoning `␣Pw` and `␣Pr` give: the ctrl- space in
      # Repeater is dense, a fingerprint is a per-tab decision an operator makes once rather
      # than a key they reach for mid-edit, and the TARGET band carries a `␣Pt:…` chip either
      # way — so the state is on screen (and clickable) without opening the menu.
      r.register Verb::Definition.new(
        "repeater.cycle-tls-preset", "Cycle TLS fingerprint",
        "Shape THIS TAB's ClientHello like a named browser (chrome / firefox / safari / curl) instead of gori's own, for this tab only — the way to ask whether an origin answers differently by handshake, with a second tab on the same host set to a different preset. The destination's outbound_tls client certificate, protocol range and permissive flag still apply, and settings.json is not touched. An APPROXIMATION of that client's hello, not a byte-exact JA3 match: `gori settings tls-fingerprint HOST --preset NAME` prints what actually goes out. https targets only",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :tls_fingerprint, section: :target) { |ctx| ctx.repeater_cycle_tls_preset; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-auto-content-length", "Toggle auto Content-Length", "Recompute Content-Length from the body on send",
        Verb::Scope::Repeater, [Verb::Chord.new("l", ctrl: true)],
        available: REPEATER_SESSION, intent: :auto_content_length, section: :request) { |ctx| ctx.repeater_toggle_auto_content_length; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-http2", "Toggle HTTP/2 (h2)", "Send this request over HTTP/2 or HTTP/1.1, overriding the captured protocol",
        Verb::Scope::Repeater, [Verb::Chord.new("v", ctrl: true)],
        available: REPEATER_SESSION, intent: :http2, section: :request) { |ctx| ctx.repeater_toggle_http2; nil }
      # HTTP/3 (#825): a Protocol… member with no chord. `^V` keeps its two-state h1 ⇄ h2 meaning
      # (and its WebSocket cycle), and the TARGET band's transport chip names HTTP/3 when it is on.
      r.register Verb::Definition.new(
        "repeater.toggle-http3", "Toggle HTTP/3 (h3)",
        "Send this request over HTTP/3 (QUIC) or back over HTTP/1.1, overriding the captured protocol. https targets only; turning it on turns HTTP/2 off",
        Verb::Scope::Repeater,
        available: REPEATER_SESSION, intent: :http3, section: :request) { |ctx| ctx.repeater_toggle_http3; nil }
      # WebSocket handshake only. No chord: `Sec-WebSocket-Key` regeneration is a per-session
      # decision an operator makes once and then forgets, not a key they reach for mid-edit,
      # and the ctrl- space in Repeater is already dense. The HANDSHAKE REQUEST pane carries a
      # KEY badge either way, so the state is visible without opening the menu.
      r.register Verb::Definition.new(
        "repeater.toggle-ws-deflate", "Toggle WebSocket compression",
        "Offer permessage-deflate without context takeover for scripted sends in this tab. Plain messages are compressed, explicit frame shapes remain verbatim; decoded replies retain their wire RSV1 marker. Does not change an open persistent session or save a default",
        Verb::Scope::Repeater, available: ws_tab, intent: :ws_deflate, section: :request) { |ctx| ctx.repeater_toggle_ws_deflate; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-ws-key", "Toggle Sec-WebSocket-Key reuse",
        "WebSocket: send the handshake's OWN Sec-WebSocket-Key instead of a fresh one — the only way to test an absent, short, duplicated or non-base64 key (off by default: a fresh key avoids a server's replay guard)",
        Verb::Scope::Repeater, available: ws_tab, intent: :ws_key, section: :request) { |ctx| ctx.repeater_toggle_ws_key; nil }
      # A persistent WebSocket session (#1630): connect once (dial off the UI fiber), then `^R`
      # sends the MESSAGES cursor line on the open socket and this toggle disconnects. A
      # Protocol… member, so its letter comes from the family table and the card shows ●/○. No
      # chord: it is a per-session decision, and connect blocks the dial behind a status line.
      r.register Verb::Definition.new(
        "repeater.toggle-ws-session", "Live session (keep open)",
        "WebSocket: keep one socket open instead of the scripted one-shot send — ^R connects once and holds it, then ↵ sends the MESSAGES cursor line and ^R sends every line in order on the SAME socket, and the server's frames stream into the TRANSCRIPT pane; toggle off to disconnect. Nothing is written to History",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ws_session_row?(ctx) }, intent: :ws_session, section: :request) { |ctx| ctx.repeater_toggle_ws_session; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-ws-heartbeat", "Engine.IO heartbeat",
        "WebSocket live session: answer the server's Engine.IO ping (`2`) with a pong (`3`) for the operator, so a long session is not timed out by a missed app-level heartbeat. Off by default (it writes into the socket unasked); takes effect at the next connect",
        Verb::Scope::Repeater, available: ws_tab, intent: :ws_heartbeat, section: :request) { |ctx| ctx.repeater_toggle_ws_heartbeat; nil }
      # Binary (hex) send on the open socket — the other half of `^R`'s text send (#1630).
      # Palette-only: binary WS testing is the rarer case, and a letter-free palette verb keeps
      # the dense Repeater space menu clear. The TRANSCRIPT footer names the live keys.
      r.register Verb::Definition.new(
        "repeater.ws-send-binary", "Send WS message as binary (hex)",
        "WebSocket live session: send the MESSAGES cursor line as a BINARY frame, the line read as hex bytes (e.g. 48656c6c6f). ^R sends the same line as TEXT. Connect a live session first",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ctx.repeater_ws_session_connected? },
        section: :request, menu: :palette) { |ctx| ctx.repeater_ws_send_binary; nil }
      # gRPC tab only, and no chord for the same reason `␣Pw` has none: the ctrl- space in
      # Repeater is dense, this is a per-tab decision rather than a mid-edit key, and the
      # GRPC REQUEST pane carries a `␣Pr:FRAME` badge either way — so the state is on screen
      # (and clickable) without opening the menu.
      r.register Verb::Definition.new(
        "repeater.toggle-grpc-reframe", "Toggle gRPC reframe",
        "gRPC: recompute the 5-byte length prefix over the payload actually being sent (ON by default in this tab, so a ^X hex edit produces a well-formed unary message; turn it OFF to send the captured prefix, which is the `gori run repeater send` default and a standard parser test). Unary only — a 0-/multi-message body is sent verbatim either way",
        Verb::Scope::Repeater, available: grpc_tab, intent: :grpc_reframe, section: :request) { |ctx| ctx.repeater_toggle_grpc_reframe; nil }
      # gRPC tab only, and no chord for the same reason `␣Pr` and `␣Pw` have none: the ctrl-
      # space in Repeater is dense, this is a per-payload decision rather than a mid-edit key,
      # and the GRPC REQUEST pane carries a `␣Pf:FIELDS` badge wherever the form is available —
      # so the state is on screen (and clickable) without opening the menu.
      r.register Verb::Definition.new(
        "repeater.toggle-grpc-fields", "Toggle gRPC field editor",
        "gRPC: edit the request message BY FIELD through the loaded .proto — pick a schema-known field, type a value, and the message is re-encoded with every other byte copied from the capture. Needs a descriptor set that declares this rpc (Project → Proto schema) and a unary call; a field the schema does not declare, or one whose wire type it contradicts, stays read-only and is edited with ^X",
        Verb::Scope::Repeater, available: grpc_tab, intent: :grpc_fields, section: :request) { |ctx| ctx.repeater_toggle_grpc_fields; nil }
      # The whole message as proto3 JSON in `$EDITOR`, and one `path=value` field (#1632) — the
      # routes to a field the capture never carried. Palette-only: the lexicon's `:edit` letter
      # is the strip's reserved rename here, and both are reached for once per finding rather
      # than every session. The FIELDS footer names them (`{space:…}` prints `^P → title`).
      r.register Verb::Definition.new(
        "repeater.grpc-json-edit", "Edit gRPC message as JSON",
        "gRPC: open the request message as proto3 JSON in $EDITOR and re-encode it through the loaded .proto. A key the capture lacks ADDS that field (a proto3 field at its default, like is_admin, is never on the wire otherwise), a deleted key removes it, and every field left as it was keeps its captured bytes. An unknown key or a value its type cannot hold is refused, never dropped. A compressed message is re-compressed. Unary calls with a descriptor set",
        Verb::Scope::Repeater, available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_grpc_json_edit; nil }
      r.register Verb::Definition.new(
        "repeater.grpc-add-field", "Add gRPC field",
        "gRPC: set or ADD one field on the request message from path=value — declared names with a loaded .proto (is_admin=true, profile.role=ADMIN), field numbers with or without one (7:varint=1; types varint, i32, i64, string, bytes, or a .proto scalar). The spec `gori run repeater send --grpc-field` and MCP grpc_fields take. Unary calls",
        Verb::Scope::Repeater, available: REPEATER_SESSION, section: :request, menu: :palette) { |ctx| ctx.repeater_grpc_add_field; nil }

      # --- RESPONSE pane (diff / pretty via keymap so rebind works; hex stays
      # controller-owned on the response pane because plain `x` is also select-line
      # on request/target READ — same letter, pane-local meaning). `p` and ⇧D are
      # `chord_sections: [:response]`: the lenses they flip draw only in the response pane,
      # so the bare key answers only there and is nothing in the request pane (#1274).
      #
      # Diff is ⇧D and not bare `d`: `d` deletes or dismisses the selected row in the
      # sixteen other scopes that bind it, and the Repeater was the one place where the
      # reflex hit a display toggle instead. The chord is Chord.new("d", shift: true),
      # NOT Chord.new("D") — Keybind.from_event normalises a typed capital to
      # shift+lowercase.
      #
      # In the menu it is Display… → `d` (`Z d`, #1274): the level-1 `d` is the SUB-TABS
      # bucket's Duplicate, which renders inside the :response view, but one level down
      # nothing competes for it.
      r.register Verb::Definition.new(
        "repeater.toggle-diff", "Toggle diff", "Switch the response pane between the raw response and a diff against the previous one",
        Verb::Scope::Repeater, [Verb::Chord.new("d", shift: true)],
        available: REPEATER_SESSION, intent: :diff, section: :response,
        chord_sections: [:response]) { |ctx| ctx.repeater_toggle_resp_diff; nil }
      # No chord of its own: `^X` is `repeater.toggle-hex`'s, which toggles the hex of the pane
      # that has focus, so it reaches this one in the response pane — and the row says so
      # (`chord_of:`, #1295). A scope binds a chord to one verb, so the pair shares it this way.
      r.register Verb::Definition.new(
        "repeater.toggle-resp-hex", "Hex dump", "Toggle a raw hex dump of the response bytes",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :hex, section: :response,
        chord_of: "repeater.toggle-hex") { |ctx| ctx.repeater_toggle_resp_hex; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-pretty", "Pretty bodies", "Pretty-print JSON/XML/form/… response bodies (display only)",
        Verb::Scope::Repeater, [Verb::Chord.new("p")],
        available: REPEATER_SESSION, intent: :pretty, section: :response,
        chord_sections: [:response]) { |ctx| ctx.toggle_pretty; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-unicode", "Decode Unicode escapes", "Display JSON \\u escapes as characters (display only)",
        Verb::Scope::Repeater, [Verb::Chord.new("u")],
        available: in_repeater_read, intent: :unicode, section: :response) { |ctx| ctx.repeater_toggle_unicode_escapes; nil }
      r.register Verb::Definition.new(
        "repeater.toggle-reflected", "Reflected values", REFLECTED_DESC,
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :reflected, section: :response) { |ctx| ctx.toggle_reflected; nil }

      # Follow redirect (DESIGN.md §7, 2026-11-29): ONE hop off the response's 3xx, put into the
      # tab and sent like `^R`. A one-off letter and no chord; offered only while the answer in
      # the pane is a redirect with a `Location`, so the gate is the verb's own availability
      # rather than a refusal toast on every other response. No `section:`, like Send: the focus
      # is in the REQUEST pane when a 3xx lands, and a row tagged for the response pane was
      # absent from both the menu and the palette exactly there.
      r.register Verb::Definition.new(
        "repeater.follow-redirect", "Follow redirect",
        "Take one hop off the response's 3xx: the same request re-targeted at its Location (303, and a POST on 301/302, become a bodyless GET; another site gets no Cookie/Authorization), sent like ^R",
        Verb::Scope::Repeater, available: ->(ctx : Verb::ExecContext) { ctx.repeater_redirect_followable? },
        mnemonic: 'F', keywords: %w[redirect location 302 3xx]) { |ctx| ctx.repeater_follow_redirect; nil }

      # --- detail view ---
      # esc/q always leave. → walks forward through the panes (REQ→RES→FRAMES) and clamps at
      # the end; ← walks back and, at the FIRST pane, leaves for the list — which is what
      # Issues and Probe have always done with ←, and what the border crumb has always
      # implied. It used to clamp there instead, so one arrow meant three things across the
      # three tabs that have a drill-in, and the only one that pointed at a way out was dead.
      r.register Verb::Definition.new(
        "detail.close", "Close detail", "Return to where the flow was opened: the History list, or the tab it came from",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("escape"), Verb::Chord.new("q")],
        hidden: true) { |ctx| ctx.leave_detail; nil }

      r.register Verb::Definition.new(
        "detail.next-pane", "Next pane →", "Move to the next detail pane (REQ → RES → FRAMES)",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("right"), Verb::Chord.new("l")],
        hidden: true) { |ctx| ctx.move_detail_pane(1); nil }

      r.register Verb::Definition.new(
        "detail.prev-pane", "Previous pane ←", "Previous detail pane (FRAMES → RES → REQ); at REQ, back to the list",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("left"), Verb::Chord.new("h")],
        hidden: true) { |ctx| ctx.move_detail_pane(-1); nil }

      r.register Verb::Definition.new(
        "detail.down", "Move detail down", "Move the detail caret down (scroll in hex mode)", Verb::Scope::HistoryDetail,
        [Verb::Chord.new("j"), Verb::Chord.new("down")], hidden: true) { |ctx| ctx.scroll_detail(1); nil }

      r.register Verb::Definition.new(
        "detail.up", "Move detail up", "Move the detail caret up (scroll in hex mode)", Verb::Scope::HistoryDetail,
        [Verb::Chord.new("k"), Verb::Chord.new("up")], hidden: true) { |ctx| ctx.scroll_detail(-1); nil }

      # Shift+←/→ extends a horizontal selection (handled inline in
      # HistoryController#handle_detail_body_key), and there is no h-scroll to bind
      # anywhere: the detail's req/res panes soft-wrap, so a long line is already on the
      # next drawn row rather than off the right edge.

      r.register Verb::Definition.new(
        "detail.toggle-pane", "Switch pane (cycle)", "Cycle REQ → RES → FRAMES",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("tab")], hidden: true) { |ctx| ctx.toggle_detail_pane; nil }

      # `⇧N` / `⇧P`: the next/previous FLOW, without leaving the drill-in. Hidden like the
      # other nav verbs here (←/→/⇥) — the rail's gutter names them beside the row each one
      # lands on, and the status hint names them too.
      #
      # ⇧N/⇧P is ONE pair across all four steppers — the three drill-ins and the Comparer's
      # next/prev-change (verbs/comparer.cr), which is the only other place in gori where a
      # key walks a cursor through a sequence in place. It shipped first as `n` forward /
      # `⇧N` back, on the vim/less reading of a bare `n`: that made ⇧N mean FORWARD here and
      # BACKWARD in the Comparer, a collision `validate_chords!` cannot see (its seen-set is
      # per Scope) and the operator meets only by pressing it.
      #
      # ONE chord each, and deliberately no bare-letter alias beside them. Keeping `n` on
      # NEXT was tried and is worse on three counts, each of which bites a different surface:
      #   • vim spells `n`/`N` as OPPOSITES, and `Keybind.from_event` normalises a typed
      #     capital to shift + lowercase — so `n` + `⇧N` on one verb makes `N` step FORWARD.
      #     The alias would invert the very reflex it was kept for.
      #   • a second chord flips `Hotkeys.rebindable?` to false, and that predicate does not
      #     just hide the editor row: `build_keymap` and `HotkeysOverlay#load_overrides` both
      #     filter persisted overrides through it, and `Hotkeys.apply` then rewrites
      #     settings from the working copy — so an alias on a NON-hidden verb (the Comparer's)
      #     drops a user's existing rebind out of dispatch and erases it on the next save.
      #   • `n` one scope up is `issues.new` (verbs/issues.cr), which CREATES a blank issue —
      #     one `esc` away from a key that meant "next" a frame earlier.
      # A key that is bound nowhere at least says so: `Runner.unbound_key_hint` answers a
      # bare printable with "nothing bound here · space menu · ? help".
      #
      # There is no bare `p` either: it is `detail.toggle-pretty` in this scope.
      #
      # NOT ⇧J/⇧K, which is claimed a level below: the detail body's
      # `handle_detail_body_select` takes every ⇧ + h/j/k/l for its text selection, and a
      # controller claim runs BEFORE this keymap, so those two would be dead in the body and
      # live on the chip strip — the position-dependent trap the ← fix exists to remove.
      #
      # Spelled `Chord.new("n", shift: true)`, never `Chord.new("N")`: `Keybind.from_event`
      # normalises a capital to shift + lowercase, so the latter never fires. Same for ⇧P.
      r.register Verb::Definition.new(
        "detail.next-item", "Next flow", "Open the next flow in the list without leaving the detail",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("n", shift: true)],
        hidden: true) { |ctx| ctx.detail_step_item(1); nil }

      r.register Verb::Definition.new(
        "detail.prev-item", "Previous flow", "Open the previous flow in the list without leaving the detail",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("p", shift: true)],
        hidden: true) { |ctx| ctx.detail_step_item(-1); nil }

      # The view-toggles are NON-hidden so they front the detail's "space" action menu
      # (and the palette's typed search from the detail, #1282). They are Display… rows
      # (#1274) on the letters of their keys — `Z b`, `Z p`, `Z u` — and hex is `Z x`, the
      # letter its ^X spells, which level 1 could not give it beside select-line's `x`.
      r.register Verb::Definition.new(
        "detail.toggle-hex", "Hex view", "Toggle a raw hex dump of the request/response bytes",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("x", ctrl: true)], intent: :hex, group: :view) { |ctx| ctx.toggle_detail_hex; nil }

      r.register Verb::Definition.new(
        "detail.toggle-ws", "Reveal whitespace", "Show whitespace/CR/LF as glyphs (·→␍␊)",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("b")], intent: :whitespace, group: :view) { |ctx| ctx.toggle_reveal; nil }

      r.register Verb::Definition.new(
        "detail.toggle-pretty", "Pretty bodies", "Pretty-print JSON/XML/form/… bodies, fold h2 cookies (display only)",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("p")], intent: :pretty, group: :view) { |ctx| ctx.toggle_pretty; nil }

      # Side by side: the request beside the response on a wide pane. Menu-only (Display…), and a
      # setting rather than a per-open peek like hex: it is how the operator likes to read.
      r.register Verb::Definition.new(
        "detail.toggle-split", "Request beside response", "On a wide pane, draw the request next to the response (saved)",
        Verb::Scope::HistoryDetail, intent: :split_detail, group: :view) { |ctx| ctx.toggle_detail_split; nil }

      r.register Verb::Definition.new(
        "detail.toggle-unicode", "Decode Unicode escapes", "Display JSON \\u escapes as characters (display only)",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("u")], intent: :unicode, group: :view) { |ctx| ctx.toggle_unicode_escapes; nil }
      r.register Verb::Definition.new(
        "detail.toggle-reflected", "Reflected values", REFLECTED_DESC,
        Verb::Scope::HistoryDetail, intent: :reflected, group: :view) { |ctx| ctx.toggle_reflected; nil }

      # Narrow the MESSAGES pane to the ^F query (#1588) — the pane's own find, reused rather
      # than a second input. ^F jumps within the loaded window; this asks the store, so it
      # reaches messages older than the window. Again to restore the whole window.
      r.register Verb::Definition.new(
        "detail.narrow-messages", "Narrow messages to ^F query",
        "Show only the WebSocket messages matching the last ^F query, including ones older than the loaded window; again to show all",
        Verb::Scope::HistoryDetail, available: ->(ctx : Verb::ExecContext) { ctx.detail_messages_pane? },
        intent: :filter, group: :view) { |ctx| ctx.toggle_ws_narrow; nil }

      # One frame into the socket the running proxy still relays for this flow (#1630). Offered
      # only while `Proxy::WS::Live` holds it: an h2 socket and a closed one are never there.
      r.register Verb::Definition.new(
        "detail.inject-frame", "Inject frame…",
        "Write one text, binary or ping frame into this open WebSocket, client→server or server→client (no Match & Replace)",
        Verb::Scope::HistoryDetail, available: ->(ctx : Verb::ExecContext) { ctx.detail_ws_injectable? },
        mnemonic: 'W', group: :send) { |ctx| ctx.detail_inject_frame; nil }

      # The flow actions mirror the History list's "space" menu so the muscle memory
      # carries into the drill-in (the user's goal). Each keeps the list's exact chord
      # + mnemonic; repeater/issue/fuzz close the detail first so it doesn't float over
      # the destination tab.
      r.register Verb::Definition.new(
        "detail.repeater", "Send to Repeater", "Open this flow in the Repeater tab",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("r", ctrl: true)],
        mnemonic: 'r', intent: :to_repeater, pinned: true, group: :send, keywords: ["replay", "send to replay"]) { |ctx| ctx.close_detail; ctx.repeater_selected; nil }

      # Create an issue while reading the flow — the natural moment to file one.
      # Without this, ⇧F silently dead-ends in the detail (it's a Body-scope verb). The form
      # opens OVER the drill-in (it stays on History), so esc lands back on the flow and the
      # filed issue's esc returns to it (`Runner#open_filed_issue`); only the verbs that jump
      # to another tab close the detail first.
      r.register Verb::Definition.new(
        "detail.issue", "Add issue", "Create an issue from this flow",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("f", shift: true)],
        intent: :file_issue, group: :triage) { |ctx| ctx.issue_create; nil }

      # Send the open flow to the Comparer (mirrors history.compare from the list).
      r.register Verb::Definition.new(
        "detail.compare", "Send to Comparer", "Send this flow to the Comparer (next slot A/B)",
        Verb::Scope::HistoryDetail, intent: :to_comparer, group: :send) { |ctx| ctx.comparer_add_selected; nil }

      # The drill-in's twin of history.open-browser, and the place it is reached from most:
      # the moment you want a page rendered is the moment you are reading its bytes.
      r.register Verb::Definition.new(
        "detail.open-browser", "Open response in browser", "Write this flow's decoded response body to a file and open it in the desktop viewer",
        Verb::Scope::HistoryDetail, intent: :to_browser, group: :view) { |ctx| ctx.open_response_external; nil }

      # The drill-in's twin of history.mock-response: the moment you decide to fake a response is
      # the moment you are reading it. The rule form opens over the drill-in, like detail.issue.
      r.register Verb::Definition.new(
        "detail.mock-response", "Mock this response",
        "Draft a short-circuit rule that answers this request with this captured response, then edit it before saving",
        Verb::Scope::HistoryDetail, intent: :mock, group: :send) { |ctx| ctx.mock_response_from_flow; nil }

      # The single smart Copy over the navigable detail text: the selection when one is held,
      # else the whole pane (the rule every other tab's Copy already follows — see
      # repeater.copy above). The flow's raw request is Copy as… → Raw request here, and
      # `y` on the list (history.copy); the detail's own "Copy flow" row folded into the
      # former (#1274).
      r.register Verb::Definition.new(
        "detail.copy", "Copy", "Copy the selected text, or the whole pane if nothing is selected, to the clipboard",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("y")],
        intent: :copy, group: :copy) { |ctx| ctx.detail_copy; nil }

      # "Copy as X" for the drill-in: same focus-aware format picker as Repeater, over the
      # REQUEST/RESPONSE pane bytes. Menu key 'Y' pairs with copy's 'y'.
      r.register Verb::Definition.new(
        "detail.copy-as", "Copy as…", "Pick a copy format for this pane (url/headers/body/cookies/curl/raw)",
        Verb::Scope::HistoryDetail, intent: :copy_as, group: :copy, keywords: ["curl", "copy as curl command", "csrf poc"]) { |ctx| ctx.copy_as_open; nil }

      # Send the open flow to the Fuzzer (mirrors history.fuzz ⇧I / Send flow to… from the list) —
      # close the detail first so it doesn't float over the Fuzzer tab.
      r.register Verb::Definition.new(
        "detail.fuzz", "Send to Fuzzer", "Open this flow in the Fuzzer tab",
        Verb::Scope::HistoryDetail, [Verb::Chord.new("i", shift: true)],
        intent: :to_fuzzer, group: :send, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.close_detail; ctx.fuzz_selected; nil }

      # Add the open flow's host to the scope lens (mirrors scope.add-host from the list,
      # menu-only there too). The lexicon's `H`: `h` is the ← pane-nav chord in the detail,
      # and no menu letter is h/j/k/l (#1274).
      r.register Verb::Definition.new(
        "detail.add-host", "Add host to scope", "Add this flow's host to the scope lens",
        Verb::Scope::HistoryDetail, intent: :scope_add, group: :scope) { |ctx| ctx.scope_add_host; nil }

      # Run the Probe active checks against the open flow (mirrors history.probe-active 'A' from
      # the list). The confirm opens over the drill-in, like detail.issue.
      r.register Verb::Definition.new(
        "detail.probe-active", "Run active scan", "Run the Probe active checks against this flow (shows the request count first)",
        Verb::Scope::HistoryDetail, mnemonic: 'A', group: :send) { |ctx| ctx.probe_active_selected; nil }

      # Delete the open flow (mirrors history.delete, and its letter): menu-only `d`, so the
      # drill-in does not read `X` as "this one" while the list one keystroke away reads it as
      # "all of them". Confirm runs after the menu closes; the controller captures the id so a
      # live reload can't retarget the delete.
      r.register Verb::Definition.new(
        "detail.delete", "Delete flow", "Delete this flow from History (asks first)",
        Verb::Scope::HistoryDetail, intent: :delete, group: :danger) { |ctx| ctx.history_delete; nil }
    end

    # Fuzzer/Intruder verbs: the cross-tab "send to Fuzzer" (⇧I from History, palette
    # from Repeater) + the Fuzzer-scope actions. run/stop/automark are keymap-driven
    # (rebindable); markword/point/clear/config stay inline in the controller for now.
    def self.register_fuzz(r : Verb::Registry) : Nil
      # The batch gate (#442) — see register_history above. history.fuzz is the only History
      # verb registered here, and it is batch-capable, so this local copy is the plural one.
      history_targets = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? }
      in_fuzzer = ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer }
      # A verb that acts on the session in front (`subtab_search_count` is the active tab's
      # open sub-tabs). Without one it is a dead row on the empty tab's menu and a dead hit in
      # the palette; only `fuzz.new` works there (#1840).
      fuzz_session = ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.subtab_search_count >= 1 }

      r.register Verb::Definition.new(
        "history.fuzz", "Send to Fuzzer", "Open the selected flow in the Fuzzer tab",
        Verb::Scope::Body, [Verb::Chord.new("i", shift: true)],
        available: history_targets, intent: :to_fuzzer, group: :send, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.fuzz_selected; nil }
      r.register Verb::Definition.new(
        # Send flow to… → `f`, the letter it has on every tab (#1274). At level 1 it held 'f'
        # until the key audit gave that to `repeater.find-subtab`, then 'F' — while History
        # spelled the same act 'z'; the family table is what ended that drift.
        "repeater.fuzz", "Send to Fuzzer", "Turn this repeater request into a fuzz template",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :to_fuzzer, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.fuzz_from_repeater; nil }

      r.register Verb::Definition.new(
        "fuzz.run", "Run fuzz", "Start the fuzz/intruder run", Verb::Scope::Fuzzer,
        [Verb::Chord.new("r", ctrl: true)], available: fuzz_session, intent: :run) { |ctx| ctx.fuzz_run; nil }
      r.register Verb::Definition.new(
        "fuzz.stop", "Stop fuzz", "Stop the running fuzz", Verb::Scope::Fuzzer,
        [Verb::Chord.new("x", ctrl: true)], available: fuzz_session, intent: :stop) { |ctx| ctx.fuzz_stop; nil }
      # The RESULTS pane's three lenses. They were raw `key.lower_o?` arms in the controller —
      # no palette row, no space-menu row, and the hotkey editor offered the letters as free.
      # MENU-ONLY since the key audit's F2. `o` is the `↵` alias — "open this row's own
      # detail" — in Body, Discover, Sitemap and the Project feed, and cycling a sort column is
      # not that in any reading. A sort order is set once and read for the rest of the run,
      # which is the L3 price tier the key budget names.
      r.register Verb::Definition.new(
        "fuzz.sort", "Cycle sort", "RESULTS: cycle the sort column (index → status → length → …)",
        Verb::Scope::Fuzzer, available: fuzz_session, mnemonic: 'o', section: :results) { |ctx| ctx.fuzz_cycle_sort; nil }
      # Bare `m` and `v` only in RESULTS (`chord_sections`), the pane both lenses draw over: in
      # the template pane `v` is the menu's clear-selection, as in every other read pane, and a
      # results lens should not flip from a pane that cannot show it (#1274, #1295).
      r.register Verb::Definition.new(
        "fuzz.matched", "Matched only", "RESULTS: show only the rows the matchers hit",
        Verb::Scope::Fuzzer, [Verb::Chord.new("m")], available: fuzz_session, intent: :matched_only, section: :results,
        chord_sections: [:results]) { |ctx| ctx.fuzz_toggle_matched; nil }
      r.register Verb::Definition.new(
        "fuzz.dist", "Distribution sidebar", "RESULTS: show/hide the status and length distribution",
        Verb::Scope::Fuzzer, [Verb::Chord.new("v")], available: fuzz_session, intent: :distribution, section: :results,
        chord_sections: [:results]) { |ctx| ctx.fuzz_toggle_dist; nil }
      # Response-shape clusters (#1351): one representative row per distinct answer, rare
      # first, folded with ←/→. A Display… member with no bare chord of its own.
      r.register Verb::Definition.new(
        "fuzz.group", "Group by shape", "RESULTS: one row per distinct response shape (←/→ fold; Cycle sort orders the clusters)",
        Verb::Scope::Fuzzer, available: fuzz_session, intent: :shape_groups, section: :results) { |ctx| ctx.fuzz_toggle_group; nil }
      # Named extractors (#1592): History's Columns… list and form over this tab's own list,
      # and the same Display… member, so one intent has one letter on both tabs.
      r.register Verb::Definition.new(
        "fuzz.extractors", "Extractors…", "RESULTS: add, reorder or remove the values pulled out of each response, one column each (a header, a JSON field, a regex capture)",
        Verb::Scope::Fuzzer, available: fuzz_session, intent: :columns, section: :results) { |ctx| ctx.fuzz_extractors_edit; nil }
      # Palette-only (#1282), on `⇧E`, the Export chord of Issues, Sitemap, Evidence and the
      # Sequencer; its menu letter was the export `E`, which freed `P` for Protocol… (#1274).
      # It was `⇧S`, which a typed menu `S` (Send selection to…, on every Fuzzer view) also
      # is (#1295). READ-mode-only: in a template editor it remains a literal uppercase E.
      # Ctrl-S already edits the target's SNI and cannot be repurposed.
      r.register Verb::Definition.new(
        "fuzz.save-results", "Save results", "Permanently save every result and its full request/response in this project",
        Verb::Scope::Fuzzer, [Verb::Chord.new("e", shift: true)],
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.fuzzer_results_saveable? },
        intent: :export, menu: :palette) { |ctx| ctx.fuzz_save_results; nil }
      r.register Verb::Definition.new(
        "fuzz.run-history", "Run history", "Open a saved result set: this session's, or one an agent or gori run saved",
        Verb::Scope::Fuzzer, available: in_fuzzer, menu: :palette) { |ctx| ctx.fuzz_run_history; nil }
      # Send the selected result row (the request that produced it) to Repeater — the
      # Miner's mine.repeater for a fuzz result; gated on a selected row so it hides
      # before the first run. COMMON like the Miner's, so it survives the detail
      # overlay (FuzzerView#focus goes to :detail, which a section :results entry
      # would not reach). 'p' is the sibling's key but is taken here by
      # fuzz.pretty-template (:template, and every section view includes COMMON), so
      # 'R' — the letter the other tabs use for Repeater, free in Fuzzer.
      r.register Verb::Definition.new(
        "fuzz.repeater", "Send to Repeater", "Open the selected result's request in Repeater (payload spliced in)",
        Verb::Scope::Fuzzer,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.fuzzer_result_selected? },
        mnemonic: 'R', intent: :to_repeater, pinned: true) { |ctx| ctx.fuzz_repeater_selected; nil }
      # A strip verb, pinned: New session is reached for from anywhere in the Fuzzer tab, and
      # on the empty tab it is the one action that works. Folded behind Sub-tabs… it left that
      # tab's menu leading with Run and Stop (#1840).
      r.register Verb::Definition.new(
        "fuzz.new", "New fuzz session", "Open a blank fuzz template", Verb::Scope::Fuzzer,
        [Verb::Chord.new("n", ctrl: true)],
        available: in_fuzzer, intent: :new, section: :subtab, pinned: true) { |ctx| ctx.fuzz_new; nil }

      # Search-and-jump across open fuzz sessions — the Repeater find-subtab picker,
      # generalised (section :tab so it shows in the tab-bar space menu, like repeater).
      # Gives Fuzzer a sub-tab jump that doesn't depend on Ctrl+digit. 'f' (find) since
      # 's' is taken by fuzz.stop in Fuzzer COMMON.
      r.register Verb::Definition.new(
        "fuzz.find-subtab", "Search sub-tabs", "Filter the open fuzz sessions and jump to one",
        Verb::Scope::Fuzzer,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.subtab_search_count >= 1 },
        intent: :find_subtab, section: :tab) { |ctx| ctx.subtab_search_open; nil }

      # Inline `/` filter bar over the fuzz sub-tab strip (issue #121) — narrows chips by
      # name / host / method + free text. '/' is the shared filter idiom (unique in :tab).
      r.register Verb::Definition.new(
        "fuzz.filter-subtabs", "Filter sub-tabs", "Filter the fuzz sub-tab strip by name / host / method",
        Verb::Scope::Fuzzer,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.subtab_search_count >= 2 },
        intent: :filter, section: :tab) { |ctx| ctx.subtab_filter_open; nil }

      # Sub-tab multi-select (#683). `t` marks a chip and `⇧T` marks the strip; ^W then
      # closes every marked one, ^R sends them, `space ▸ d` duplicates them — the existing
      # verbs widen what they TARGET rather than growing batch twins. Menu-only, NO chords:
      # `@focus == :subtabs` returns before the keymap, so a chord could never fire on the
      # strip, and it WOULD fire in the body, marking sub-tabs while the operator types.
      r.register Verb::Definition.new(
        "fuzz.subtab-mark", "Mark sub-tab", "Mark or unmark the active sub-tab (the strip's `t`) — the actions above then act on every marked one",
        Verb::Scope::Fuzzer, available: subtab_mark_ready(:fuzzer), intent: :mark, section: :subtab) { |ctx| ctx.subtab_mark_toggle; nil }
      r.register Verb::Definition.new(
        "fuzz.subtab-mark-all", "Mark all sub-tabs", "Mark every fuzz session the sub-tab filter shows — the actions above then act on all of them",
        Verb::Scope::Fuzzer, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.subtab_search_count >= 2 }, intent: :mark_all, section: :subtab) { |ctx| ctx.subtab_mark_all; nil }
      r.register Verb::Definition.new(
        "fuzz.subtab-mark-clear", "Clear marks", "Drop every sub-tab mark (esc on the strip does the same)",
        Verb::Scope::Fuzzer, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.subtab_marked_count > 0 }, intent: :mark_clear, section: :subtab) { |ctx| ctx.subtab_mark_clear; nil }

      # Sub-tab rename/close — mirrors repeater.rename-subtab/repeater.close-subtab above:
      # the strip's raw `e` rename / ^W close, promoted to verbs so :subtab isn't
      # empty. 'e'/'w' are free in COMMON ∪ :subtab (Fuzzer COMMON keys: r/s/y/k/u/S/v).
      #
      # 'e' and NOT 'r': COMMON's 'r' here is `fuzz.run`, the menu echo of
      # `^R`, and COMMON renders inside the :subtab view. A rename does not take the Run
      # letter — see `repeater.rename-subtab` for the full note.
      r.register Verb::Definition.new(
        "fuzz.rename-subtab", "Rename sub-tab", "Rename the active fuzz session's sub-tab chip",
        Verb::Scope::Fuzzer, available: fuzz_session, intent: :rename, section: :subtab) { |ctx| ctx.fuzzer_rename_subtab; nil }
      r.register Verb::Definition.new(
        "fuzz.close-subtab", "Delete session + runs", "Close the active fuzz sub-tab by permanently deleting its session and saved runs",
        Verb::Scope::Fuzzer, [Verb::Chord.new("w", ctrl: true)],
        available: fuzz_session, intent: :close, section: :subtab) { |ctx| ctx.fuzzer_close_subtab; nil }
      r.register Verb::Definition.new(
        "fuzz.reopen", "Reopen closed tab", "Bring back a template and config closed in this window as a new tab, without its links",
        Verb::Scope::Fuzzer, available: in_fuzzer, menu: :palette, keywords: %w[undo restore recover]) { |ctx| ctx.reopen_closed_subtab; nil }
      # Content-only clone of the active fuzz session (no run results / flow / links).
      # 'd' is free in COMMON ∪ :subtab.
      r.register Verb::Definition.new(
        "fuzz.duplicate-subtab", "Duplicate sub-tab", "Open a new fuzz session with the same template and config",
        Verb::Scope::Fuzzer, available: fuzz_session, intent: :duplicate, section: :subtab) { |ctx| ctx.fuzzer_duplicate_subtab; nil }
      # Space-menu letters follow the REPEATER's, which is where the muscle memory lives: this
      # section and `repeater.*`'s `:request` are the same five marker actions, and three of
      # them disagreed — auto-mark was 'a' there and 'm' here, and attach-chain / clear-marks
      # were 'c'/'e' there and 'e'/'c' here, i.e. SWAPPED, which is worse than merely different.
      r.register Verb::Definition.new(
        "fuzz.automark", "Auto-mark params", "Mark every request parameter value", Verb::Scope::Fuzzer,
        [Verb::Chord.new("a", ctrl: true)], available: fuzz_session, mnemonic: 'a', section: :template) { |ctx| ctx.fuzz_automark; nil }
      # ^K / ^T, the Repeater's twins by name and by mnemonic. They used to live in
      # `FuzzerController#chord_action`, dispatched before the keymap ever saw them — which is
      # why the two marker actions an operator reaches for MOST were the two missing from the
      # Fuzzer's space menu, and the only ones in the family that could not be rebound.
      r.register Verb::Definition.new(
        "fuzz.mark-word", "Mark word", "Toggle a §…§ marker around the token at the cursor",
        Verb::Scope::Fuzzer, [Verb::Chord.new("k", ctrl: true)],
        available: fuzz_session, intent: :mark_word, section: :template, menu: :palette) { |ctx| ctx.fuzz_mark_word; nil }
      r.register Verb::Definition.new(
        "fuzz.insert-marker", "Insert marker", "Wrap the selection in §…§, or drop a single § at the cursor to bracket a region by hand",
        Verb::Scope::Fuzzer, [Verb::Chord.new("t", ctrl: true)],
        available: fuzz_session, intent: :insert_marker, section: :template) { |ctx| ctx.fuzz_insert_marker; nil }
      r.register Verb::Definition.new(
        "fuzz.encode-selection", "Encode selection…", "Replace the selected text with its URL, Base64 or HTML encoding",
        Verb::Scope::Fuzzer, available: fuzz_session, section: :template, menu: :palette,
        keywords: ["url encode", "base64", "html encode", "url decode"]) { |ctx| ctx.editor_encode_selection; nil }
      r.register Verb::Definition.new(
        "fuzz.attach-chain", "Edit decoder chain", "Focus the CHAIN pane to edit the encode/decode chain of the marker at the cursor (applied to each payload on send)",
        Verb::Scope::Fuzzer, [Verb::Chord.new("q", ctrl: true)], # ^Y → Copy; see repeater.attach-chain
        available: fuzz_session, intent: :decoder_chain, section: :template, menu: :palette) { |ctx| ctx.fuzz_attach_chain; nil }
      r.register Verb::Definition.new(
        "fuzz.list-paste", "Add List payload set", "Open the payload-set editor pre-seeded to a List — a multi-line editor, one value per line (paste splits automatically)",
        Verb::Scope::Fuzzer, [Verb::Chord.new("l", ctrl: true)],
        available: fuzz_session, section: :template, menu: :palette, keywords: ["quick list"]) { |ctx| ctx.fuzz_list_paste; nil }
      # CONFIG's set rows: the reorder keys of the Rewriter and Colormarker rules.
      payload_set = ->(ctx : Verb::ExecContext) { ctx.current_tab == :fuzzer && ctx.fuzzer_set_selected? }
      r.register Verb::Definition.new(
        "fuzz.set-up", "Move payload set up", "Swap the selected payload set with the one above; set N feeds the §N position",
        Verb::Scope::Fuzzer, [Verb::Chord.new("k", shift: true)], available: payload_set, intent: :move_up,
        section: :config, menu: :palette, chord_sections: [:config]) { |ctx| ctx.fuzz_move_set(-1); nil }
      r.register Verb::Definition.new(
        "fuzz.set-down", "Move payload set down", "Swap the selected payload set with the one below; set N feeds the §N position",
        Verb::Scope::Fuzzer, [Verb::Chord.new("j", shift: true)], available: payload_set, intent: :move_down,
        section: :config, menu: :palette, chord_sections: [:config]) { |ctx| ctx.fuzz_move_set(1); nil }
      r.register Verb::Definition.new(
        "fuzz.pretty-template", "Pretty-print template", "Format the request template body in-place (JSON/XML/form-urlencoded)",
        Verb::Scope::Fuzzer, [Verb::Chord.new("u", ctrl: true)],
        available: fuzz_session, section: :template, menu: :palette) { |ctx| ctx.fuzz_pretty_template; nil }
      r.register Verb::Definition.new(
        "fuzz.toggle-http2", "Toggle HTTP/2 (h2)", "Run the fuzz over HTTP/2 or HTTP/1.1, overriding the seed flow's protocol",
        Verb::Scope::Fuzzer, [Verb::Chord.new("v", ctrl: true)],
        available: fuzz_session, intent: :http2, section: :template) { |ctx| ctx.fuzz_toggle_http2; nil }
      r.register Verb::Definition.new(
        "fuzz.toggle-http3", "Toggle HTTP/3 (h3)",
        "Run the fuzz over HTTP/3 (QUIC) or back over HTTP/1.1, overriding the seed flow's protocol. https targets only; turning it on turns HTTP/2 off",
        Verb::Scope::Fuzzer,
        available: fuzz_session, intent: :http3, section: :template) { |ctx| ctx.fuzz_toggle_http3; nil }
      r.register Verb::Definition.new(
        "fuzz.clear-marks", "Clear markers", "Strip every §…§ marker (and its attached chain) from the template",
        Verb::Scope::Fuzzer, available: fuzz_session, intent: :clear_marks, section: :template) { |ctx| ctx.fuzz_clear_marks; nil }
      # Target-pane toggle (SNI override), the twin of repeater.toggle-sni: same ^S, same
      # two-line editor, same focus rule. `FuzzerView` already carried @sni, persisted it
      # with the session and handed it to build_engine — a session seeded from History had
      # no way to REACH it, so an https vhost sweep always presented the dialed IP.
      # A Protocol… row, `P s` as on the Repeater (#1274): at level 1 `s` is fuzz.stop.
      r.register Verb::Definition.new(
        "fuzz.toggle-sni", "Toggle SNI override", "Override the TLS SNI the whole sweep presents (dialed host unchanged)",
        Verb::Scope::Fuzzer, [Verb::Chord.new("s", ctrl: true)],
        available: fuzz_session, intent: :sni, section: :target) { |ctx| ctx.fuzz_toggle_sni; nil }
      in_fuzzer_copy = ->(ctx : Verb::ExecContext) do
        ctx.current_tab == :fuzzer && (ctx.fuzzer_read_mode? || ctx.editor_focused?)
      end
      # The single smart Copy (see repeater.copy above) — copy-all is gone. `y` in READ,
      # `^Y` in INS, same verb.
      r.register Verb::Definition.new(
        "fuzzer.copy", "Copy", "Copy the selected text, or the whole focused pane if nothing is selected, to the clipboard",
        Verb::Scope::Fuzzer, [Verb::Chord.new("y"), Verb::Chord.new("y", ctrl: true)],
        available: in_fuzzer_copy, intent: :copy) { |ctx| ctx.read_copy; nil }
    end

    # Param-miner verbs: the cross-tab "Mine parameters" entry (space menu in History,
    # History detail, and Repeater) opens a small config popup, then mining runs in the
    # BACKGROUND (the UI stays put). run/stop act on the focused Miner session.
    def self.register_miner(r : Verb::Registry) : Nil
      # The batch gate (#442) — see register_history above. history.mine is batch-capable.
      history_targets = ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? }
      in_miner = ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner }

      r.register Verb::Definition.new(
        "history.mine", "Mine parameters", "Discover hidden parameters for the selected flow",
        Verb::Scope::Body, available: history_targets, intent: :to_miner, group: :send) { |ctx| ctx.mine_selected; nil }
      r.register Verb::Definition.new(
        "detail.mine", "Mine parameters", "Discover hidden parameters for this flow",
        Verb::Scope::HistoryDetail, intent: :to_miner, group: :send) { |ctx| ctx.mine_selected; nil }
      r.register Verb::Definition.new(
        "repeater.mine", "Mine parameters", "Discover hidden parameters for this repeater request",
        Verb::Scope::Repeater, available: REPEATER_SESSION, intent: :to_miner) { |ctx| ctx.mine_from_repeater; nil }

      # Run the Probe active checks against the current Repeater request's last send (COMMON, so
      # it's reachable from any Repeater pane) — opens a confirm with the expected request count.
      r.register Verb::Definition.new(
        "repeater.probe-active", "Run active scan", "Run the Probe active checks against this Repeater request (needs a prior send)",
        Verb::Scope::Repeater, available: REPEATER_SESSION, mnemonic: 'A') { |ctx| ctx.probe_active_from_repeater; nil }

      r.register Verb::Definition.new(
        "mine.run", "Run mining", "Re-run parameter mining for this session", Verb::Scope::Miner,
        [Verb::Chord.new("r", ctrl: true)], available: in_miner, intent: :run) { |ctx| ctx.mine_run; nil }
      r.register Verb::Definition.new(
        "mine.stop", "Stop mining", "Stop the running mine", Verb::Scope::Miner,
        [Verb::Chord.new("x", ctrl: true)], available: in_miner, intent: :stop) { |ctx| ctx.mine_stop; nil }
      # `section: :results` is load-bearing: `mine.find-subtab` holds 'f' in the :tab section,
      # and validate_menu_keys! checks COMMON ∪ each section — a COMMON 'f' would raise at boot.
      r.register Verb::Definition.new(
        "mine.filter", "Filter findings", "Filter the FINDINGS table by parameter / location / evidence",
        Verb::Scope::Miner, [Verb::Chord.new("/")], available: in_miner, mnemonic: 'F', section: :results) { |ctx| ctx.mine_filter; nil }
      # Send the selected finding (injected into the session request) to Repeater. COMMON so
      # it's reachable from summary/results/detail; gated on a selected finding. 'R', not 'p':
      # `fuzz.repeater` had to move off `r` too and its comment names 'R' as "the letter the
      # other tabs use for Repeater" — the two tabs with the same problem picked different
      # answers. 'R' is free in COMMON ∪ :subtab here (COMMON: r/s/k/u; :subtab: d).
      r.register Verb::Definition.new(
        "mine.repeater", "Send to Repeater", "Open the selected finding as a request in Repeater (param injected)",
        Verb::Scope::Miner,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.miner_finding_selected? },
        mnemonic: 'R', intent: :to_repeater, pinned: true) { |ctx| ctx.mine_repeater_selected; nil }
      # Reopen the config popup on the focused session (refused while it mines). A menu row, not
      # palette-only: change-and-rerun is the tab's loop, and single Duplicate opens the same
      # popup. No lexicon intent is "configure", so a one-off letter: 'C', as Sequencer's
      # "Configure token" is 'c' — but capital, since Miner binds no bare `c` and a level-1 'c'
      # would reach Global (stop capture) on a dropped space.
      r.register Verb::Definition.new(
        "mine.reconfigure", "Reconfigure…", "Change the focused session's mining config (applies to the next run)",
        Verb::Scope::Miner, available: in_miner, mnemonic: 'C') { |ctx| ctx.mine_reconfigure; nil }
      # Content-only clone of the active miner session (request + config; no findings).
      # 'd' is free in COMMON ∪ :subtab (COMMON: r/s/k/u/p).
      r.register Verb::Definition.new(
        "mine.duplicate-subtab", "Duplicate sub-tab", "Open a new miner session with the same request and config",
        Verb::Scope::Miner, available: in_miner, intent: :duplicate, section: :subtab) { |ctx| ctx.miner_duplicate_subtab; nil }
      # The strip's `e` rename / ^W close, which `Runner#renameable_subtabs?` and
      # `#subtab_close` have supported for :miner all along with no verbs to show for it —
      # so this `:subtab` group held Duplicate alone while six other multi-session tabs
      # (Repeater, Fuzzer, Comparer, Decoder, JWT, Notes) list all three. 'e'/'w' are free
      # in COMMON ∪ :subtab here (COMMON: r/s/k/y/v/x/S/R; :subtab: d).
      #
      # 'e' and NOT the 'r' the strip binds: COMMON's 'r' here is `mine.run`, the menu echo of
      # `^R`, and COMMON renders inside the :subtab view. A rename does not take the Run
      # letter — see `repeater.rename-subtab` for the full note.
      r.register Verb::Definition.new(
        "mine.rename-subtab", "Rename sub-tab", "Rename the active miner session's sub-tab chip",
        Verb::Scope::Miner, available: in_miner, intent: :rename, section: :subtab) { |ctx| ctx.miner_rename_subtab; nil }
      # `:subtab`, with the rest of the chip family. Until #1055 this had to be `:common` —
      # the menu rendered COMMON ∪ the FOCUSED PANE's section, so a `:subtab` close was
      # invisible from the body and reachable only after moving focus to the strip. The
      # SUB-TABS bucket now rides along with every view, so the honest section is free.
      #
      # Repeater and Fuzzer deliberately do NOT follow: `repeater.mark-word` / `fuzz.mark-word`
      # own 'w' in their `:request` / `:template` sections, so a COMMON 'w' would collide there
      # and `Registry#validate_menu_keys!` would raise at boot. Their close stays in :subtab.
      r.register Verb::Definition.new(
        "mine.close-subtab", "Close sub-tab", "Close the active miner session",
        Verb::Scope::Miner, [Verb::Chord.new("w", ctrl: true)],
        available: in_miner, intent: :close, section: :subtab) { |ctx| ctx.miner_close_subtab; nil }
      r.register Verb::Definition.new(
        "mine.reopen", "Reopen closed tab", "Bring back a request and config closed in this window as a new tab, without its links",
        Verb::Scope::Miner, available: in_miner, menu: :palette, keywords: %w[undo restore recover]) { |ctx| ctx.reopen_closed_subtab; nil }

      # Sub-tab search + inline filter (issue #121), section :tab — brings Miner to full
      # sub-tab parity (it had neither). Both gate on ≥2 sessions. 'f'/'/' are free here.
      r.register Verb::Definition.new(
        "mine.find-subtab", "Search sub-tabs", "Filter the open mining sessions and jump to one",
        Verb::Scope::Miner,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.subtab_search_count >= 1 },
        intent: :find_subtab, section: :tab) { |ctx| ctx.subtab_search_open; nil }

      r.register Verb::Definition.new(
        "mine.filter-subtabs", "Filter sub-tabs", "Filter the mining sub-tab strip by name / host / method",
        Verb::Scope::Miner,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.subtab_search_count >= 2 },
        intent: :filter, section: :tab) { |ctx| ctx.subtab_filter_open; nil }

      # Sub-tab multi-select (#683). `t` marks a chip and `⇧T` marks the strip; ^W then
      # closes every marked one, ^R sends them, `space ▸ d` duplicates them — the existing
      # verbs widen what they TARGET rather than growing batch twins. Menu-only, NO chords:
      # `@focus == :subtabs` returns before the keymap, so a chord could never fire on the
      # strip, and it WOULD fire in the body, marking sub-tabs while the operator types.
      r.register Verb::Definition.new(
        "mine.subtab-mark", "Mark sub-tab", "Mark or unmark the active sub-tab (the strip's `t`) — the actions above then act on every marked one",
        Verb::Scope::Miner, available: subtab_mark_ready(:miner), intent: :mark, section: :subtab) { |ctx| ctx.subtab_mark_toggle; nil }
      r.register Verb::Definition.new(
        "mine.subtab-mark-all", "Mark all sub-tabs", "Mark every mining session the sub-tab filter shows — the actions above then act on all of them",
        Verb::Scope::Miner, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.subtab_search_count >= 2 }, intent: :mark_all, section: :subtab) { |ctx| ctx.subtab_mark_all; nil }
      r.register Verb::Definition.new(
        "mine.subtab-mark-clear", "Clear marks", "Drop every sub-tab mark (esc on the strip does the same)",
        Verb::Scope::Miner, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.subtab_marked_count > 0 }, intent: :mark_clear, section: :subtab) { |ctx| ctx.subtab_mark_clear; nil }

      # Repeater's/Fuzzer's "Link…" (Round 5 — relocated OUT of register_links, which
      # registers before register_fuzz/register_miner in Verbs.registry: leaving it
      # there put Link AHEAD of Fuzz/Mine in the Repeater/Fuzzer COMMON group, when
      # the curated order wants it LAST (COMMON = most-used-first: Send/Copy/New/
      # Fuzz/Mine/Link for Repeater; Run/Stop/New/Copy/Link for Fuzzer).
      # Registering it here — after repeater.mine above, and after register_fuzz
      # already ran — achieves that order for free (menu order == registration
      # order, per Registry#for_scope with an empty query). History's own
      # link.history.*/link.history-detail.* and Miner's link.miner.* stay in
      # register_links (their relative order wasn't in scope for this round), and
      # the same one-verb-per-scope shape applies to all five — see the comment there.
      repeater_linkable = ->(ctx : Verb::ExecContext) {
        ctx.current_tab == :repeater && !ctx.link_repeater_id.nil?
      }
      fuzz_linkable = ->(ctx : Verb::ExecContext) {
        ctx.current_tab == :fuzzer && !ctx.link_fuzz_id.nil?
      }
      # Linking to an issue also freezes the tab's request + its last response (#1038 — see
      # register_links for why that is one verb and not two). The tab stays editable and
      # sendable; what freezes is a COPY. A never-sent tab has no exchange, so it links and
      # the toast says the bytes were not kept.
      r.register Verb::Definition.new(
        "link.repeater.attach", "Link…",
        "Attach this repeater session to an issue (freezing its request + last response as evidence) or a note — or create one",
        Verb::Scope::Repeater, available: repeater_linkable, intent: :link,
        keywords: LINK_KEYWORDS) { |ctx| ctx.link_attach; nil }
      r.register Verb::Definition.new(
        "link.fuzzer.attach", "Link…",
        "Attach the selected result (from another pane, the session) to an issue or note — or create one",
        Verb::Scope::Fuzzer, available: fuzz_linkable, intent: :link,
        keywords: LINK_KEYWORDS) { |ctx| ctx.link_attach; nil }
    end

    # The live-session row: a WebSocket tab, or a socket still open after `^V` left WS mode
    # (disconnect stays reachable). Out of `register_history` for its complexity budget.
    def self.ws_session_row?(ctx : Verb::ExecContext) : Bool
      ctx.repeater_ws_tab? || ctx.repeater_ws_session_connected?
    end

    # The cache checks (#2276): ACTIVE, once per finding, so palette-only with no chord. Each takes
    # its target from the selection, as `gori run` and MCP take a flow id. The History one never
    # spells "dec" (not in its title, id or a keyword's start): a History row that says it
    # outranks the Decoder tab, so `^P dec ↵` would send requests instead of opening Decoder.
    def self.register_cache_checks(r : Verb::Registry) : Nil
      r.register Verb::Definition.new(
        "history.cache-leak", "Check cache for a session leak",
        "Web cache deception: replay the selected flow with its session, then without, and report whether a cache served the private response anonymously (up to 3 requests)",
        Verb::Scope::Body, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_id.nil? },
        menu: :palette, group: :send, keywords: ["web cache deception"]) { |ctx| ctx.history_cache_deception; nil }
      r.register Verb::Definition.new(
        "mine.cache-poisoning", "Check cache poisoning",
        "Send the selected header or query finding with a canary, then without, and report whether the cache served the poisoned response",
        Verb::Scope::Miner, available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :miner && ctx.miner_finding_selected? },
        menu: :palette, keywords: ["web cache poisoning", "unkeyed"]) { |ctx| ctx.miner_cache_poisoning; nil }
    end

    # Builds a registry with every built-in verb registered.
    def self.registry : Verb::Registry
      r = Verb::Registry.new
      register_families(r) # first, so each member is tagged as it registers
      register_core(r)
      register_import(r)
      register_history(r)
      register_sitemap(r)
      register_discover(r)
      register_oast(r)
      register_dom(r)
      register_links(r)
      register_issues(r)
      register_evidence(r)
      register_probe(r)
      register_fuzz(r)
      register_steps(r)
      register_miner(r)
      register_cache_checks(r)
      register_sequencer(r)
      register_comparer(r)
      register_diff(r)
      register_params(r)
      register_authorize(r)
      register_decoder(r)
      register_jwt(r)
      register_cookie(r)
      register_rewriter(r)
      register_colormarker(r)
      register_notes(r)
      register_host_overrides(r)
      register_env(r)
      register_activity(r)
      register_read_edit(r)
      register_editor(r)
      r.register_family_openers # last: a family's bare key, in every scope that has a member
      r.validate_menu_keys!     # fail fast if any scope has a colliding space-menu key
      r.validate_chords!        # …and on a same-scope chord collision or dead capital, on every OS profile
      r.validate_intents!       # …and on a menu letter that breaks the intent lexicon (Verb::Lexicon)
      r
    end
  end
end
