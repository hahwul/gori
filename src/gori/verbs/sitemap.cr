require "../verb"

module Gori
  module Verbs
    def self.register_sitemap(r : Verb::Registry) : Nil
      r.register Verb::Definition.new(
        "sitemap.down", "Select next node", "Move down the tree", Verb::Scope::Sitemap,
        [Verb::Chord.new("down"), Verb::Chord.new("j")], hidden: true) { |ctx| ctx.sitemap_move(1); nil }

      r.register Verb::Definition.new(
        "sitemap.up", "Select previous node", "Move up the tree", Verb::Scope::Sitemap,
        [Verb::Chord.new("up"), Verb::Chord.new("k")], hidden: true) { |ctx| ctx.sitemap_move(-1); nil }

      # `enter` toggles; `space` is intentionally free so it opens the Sitemap action
      # menu (the helix leader) — the redundant expand binding was dropped.
      r.register Verb::Definition.new(
        "sitemap.toggle", "Expand, collapse or open", "Toggle the selected folder, or open the selected endpoint's flow", Verb::Scope::Sitemap,
        [Verb::Chord.new("enter")], hidden: true) { |ctx| ctx.sitemap_toggle; nil }

      r.register Verb::Definition.new(
        "sitemap.expand", "Expand node", "Expand the selected node", Verb::Scope::Sitemap,
        [Verb::Chord.new("right"), Verb::Chord.new("l")], hidden: true) { |ctx| ctx.sitemap_expand; nil }

      r.register Verb::Definition.new(
        "sitemap.collapse", "Collapse node", "Collapse the selected node (esc goes back to the menu)", Verb::Scope::Sitemap,
        [Verb::Chord.new("left"), Verb::Chord.new("h")], hidden: true) { |ctx| ctx.sitemap_collapse; nil }

      r.register Verb::Definition.new(
        "sitemap.query", "Filter (QL)", "Filter the tree with a query (host: path: method: status: tag: …)",
        Verb::Scope::Sitemap, [Verb::Chord.new("/")], group: :view, intent: :filter, keywords: %w[search find]) { |ctx| ctx.sitemap_query; nil }

      # `y` — the cursor row's host/path, or every marked row one per line. The lists this
      # sits beside (History, Probe, Issues) all copy on `y`; the tree was the one that did not.
      r.register Verb::Definition.new(
        "sitemap.copy", "Copy", "Copy the cursor row's host/path — or every marked row, one per line",
        Verb::Scope::Sitemap, [Verb::Chord.new("y")], intent: :copy) { |ctx| ctx.read_copy; nil }

      # --- multi-select marks (mirrors History #442) ---
      # Marks make the EXISTING action menu act on N paths — the batch verbs below read the
      # view's target set ("the marks if any, else the cursor row"), so there are no
      # `sitemap.batch-*` twins and no second menu: one declaration, one call path.
      #
      # `t` marks here as it does in History (mutt's tag key, and the same many-times-per-minute
      # triage gesture that earns it an L1 bare key there).
      r.register Verb::Definition.new(
        "sitemap.mark-toggle", "Mark path", "Mark/unmark this path and step down — the action menu then acts on every marked path",
        Verb::Scope::Sitemap, [Verb::Chord.new("t")], group: :triage, intent: :mark) { |ctx| ctx.sitemap_mark_toggle; nil }

      # ⇧T, the `t`/⇧T pair History, Issues and the Intercept queue all carry. It was held back
      # on the argument that "a tree has no useful mark every row — it would sweep hosts and
      # folders into the same batch as the endpoints under them", and that argument is answered
      # rather than overruled: `mark_all_visible` marks only rows carrying a METHOD, so a host
      # and a folder cannot enter the batch at all. The set is what the tree SHOWS — the `/`
      # filter and the open folds — which is the same sentence History's ⇧T answers to.
      #
      # `Chord.new("t", shift: true)`, NOT `Chord.new("T")`: a typed capital normalises to
      # shift+lowercase, so the capital spelling can never fire. menu_key skips shift chords,
      # hence the :mark_all intent's 'T' — which `sitemap.tag` gives up below, because the menu
      # letter has to name what the chord beside it does.
      r.register Verb::Definition.new(
        "sitemap.mark-all", "Mark all (shown)", "Mark every captured path the tree currently shows — hosts and folders are skipped",
        Verb::Scope::Sitemap, [Verb::Chord.new("t", shift: true)],
        intent: :mark_all, group: :triage) { |ctx| ctx.sitemap_mark_all; nil }

      # ⇧↑/⇧↓ extend a contiguous range from the anchor — the keyboard form of a GUI
      # shift+click. Free in this scope: Keymap#lookup matches a Chord record EXACTLY, so
      # Chord("up", shift: true) never collided with sitemap.up's Chord("up") — it simply fell
      # through to a no-op. Hidden like the other nav primitives (sitemap.up/down).
      r.register Verb::Definition.new(
        "sitemap.mark-extend-down", "Extend marks down", "Extend the marked range one row down",
        Verb::Scope::Sitemap, [Verb::Chord.new("down", shift: true)],
        hidden: true) { |ctx| ctx.sitemap_mark_extend(1); nil }

      r.register Verb::Definition.new(
        "sitemap.mark-extend-up", "Extend marks up", "Extend the marked range one row up",
        Verb::Scope::Sitemap, [Verb::Chord.new("up", shift: true)],
        hidden: true) { |ctx| ctx.sitemap_mark_extend(-1); nil }

      # esc clears too (SitemapController#handle_body_key shadows sitemap.to-menu only while
      # marks are set) — that's the reflex; this is the discoverable form. Menu-only: 'N' is
      # free in this scope, and clearing is not worth a chord of its own.
      r.register Verb::Definition.new(
        "sitemap.mark-clear", "Clear marks", "Drop every mark (esc does the same)",
        Verb::Scope::Sitemap,
        available: ->(ctx : Verb::ExecContext) { ctx.sitemap_marked_count > 0 },
        intent: :mark_clear) { |ctx| ctx.sitemap_mark_clear; nil }

      # Tag the selected path (or every marked path) with a free-text memo; a group fold node
      # toasts. MENU-ONLY, on 'm' — for the memo the description names.
      #
      # It held the ⇧T CHORD once, and that was the one letter whose meaning changed between
      # sibling list tabs: History, Issues and Intercept all read `t`/⇧T as "mark / mark all",
      # so a hand that learnt the pair there opened a text prompt here. It then kept 'T' as its
      # menu letter while the chord sat unbound, which was the same lie one tier down — and
      # `sitemap.mark-all` now holds both. Tagging loses nothing by being a space-menu entry:
      # `sitemap.mark-clear` is menu-only for the same reason.
      r.register Verb::Definition.new(
        "sitemap.tag", "Tag path", "Pin a free-text memo to the selected — or every marked — path (filter with tag:)",
        Verb::Scope::Sitemap,
        mnemonic: 'm', group: :triage) { |ctx| ctx.sitemap_tag; nil }

      # `g` — fold/unfold path-param ids (/users/<uuid> → {uuid}, /users/1,2,3… → [1, 2, 3 … +N]).
      r.register Verb::Definition.new(
        "sitemap.toggle-grouping", "Fold ids", "Fold path-param ids into {uuid}/{hex}/{date} and [1, 2, 3 …] groups",
        Verb::Scope::Sitemap, [Verb::Chord.new("g")], intent: :fold_ids, group: :view) { |ctx| ctx.sitemap_toggle_grouping; nil }

      # `⇧G` — fold/unfold the query-string variants of one path (/search?q=1 + /search?q=2
      # → /search). A SEPARATE axis from `g`, and deliberately not folded into it: `g` says
      # "show me every literal id", which is not the same wish as "show me every fuzz payload
      # that was ever sent to /search". Spelled Chord.new("g", shift: true), NOT Chord.new("G")
      # — the latter never fires (see verbs/comparer.cr). Both are Display… rows (#1274):
      # `Z g` folds ids and `Z q` queries.
      r.register Verb::Definition.new(
        "sitemap.toggle-query-fold", "Fold queries", "Fold the query-string variants of a path into one node (/search?q=1, /search?q=2 → /search)",
        Verb::Scope::Sitemap, [Verb::Chord.new("g", shift: true)],
        intent: :fold_queries, group: :view) { |ctx| ctx.sitemap_toggle_query_fold; nil }

      # Endpoints captured JavaScript references (#1243). The scan reads bodies already in the
      # project and sends NOTHING, so it needs no confirm; the toggle shows or hides what a scan
      # stored. Menu-only, both: the tree's bare keys are spent, and neither is a
      # many-times-a-minute gesture. 'J' names JavaScript ('j' is `sitemap.down`'s bare key,
      # which a menu letter must not shadow); the toggle is a Display… row, `Z J` (#1274).
      r.register Verb::Definition.new(
        "sitemap.js-scan", "Scan JavaScript", "Read captured JS responses and inline scripts for endpoints nobody requested (sends nothing)",
        Verb::Scope::Sitemap, [] of Verb::Chord, mnemonic: 'J', group: :view) { |ctx| ctx.sitemap_js_scan; nil }

      r.register Verb::Definition.new(
        "sitemap.toggle-js-refs", "Toggle JS references", "Show/hide the paths captured JavaScript references and no request reached",
        Verb::Scope::Sitemap, [] of Verb::Chord, intent: :js_refs, group: :view) { |ctx| ctx.sitemap_toggle_js_refs; nil }

      r.register Verb::Definition.new(
        "sitemap.toggle-untested", "Untested only", "Keep only the endpoints with no recorded Repeater, Fuzzer or agent flow and no saved fuzz run on/off",
        Verb::Scope::Sitemap, [] of Verb::Chord, intent: :untested, group: :view, keywords: ["coverage"]) { |ctx| ctx.sitemap_toggle_untested; nil }

      # Toggle the scope lens from the Sitemap too (the lens key itself is the Global `s`).
      # scope_toggle_lens reloads the active sitemap, and the bar shows the `s scope` chip —
      # so the toggle is reachable where its effect is visible. Mnemonic 's' for the action
      # menu; the verb carries no chord of its own, so it never shadows the Global one.
      r.register Verb::Definition.new(
        "sitemap.scope-toggle", "Toggle scope lens", "Filter the tree to in-scope endpoints on/off",
        Verb::Scope::Sitemap, [] of Verb::Chord, intent: :scope_lens, group: :scope) { |ctx| ctx.scope_toggle_lens; nil } # the Global `s` is the key

      # The hide-static lens (#1239), shared with History. Menu-only for the reason History's
      # twin gives; this tab has no `v` picker, so the menu is its door (and the chip, while on):
      # Display… → `s`, the letter History's twin reads.
      r.register Verb::Definition.new(
        "sitemap.toggle-static", "Toggle static assets", "Hide images, fonts and media from the tree on/off (shared with History)",
        Verb::Scope::Sitemap, [] of Verb::Chord, intent: :static_assets, group: :view) { |ctx| ctx.toggle_static_assets; nil }

      # `a` — add the cursor row to the project scope, pre-filling the SAME popup the Project
      # tab's `a` opens (hence the same chord): a host row seeds a `host` rule, a path row a
      # "host/path" `string` rule. The tree is where you SEE what is worth scoping, so the
      # rule is authored there instead of retyping the host in the Project tab.
      r.register Verb::Definition.new(
        "sitemap.scope-add", "Add to scope", "Add the selected host — or host + path — to the scope rules",
        Verb::Scope::Sitemap, [Verb::Chord.new("a")], mnemonic: 'a', group: :scope) { |ctx| ctx.sitemap_scope_add; nil }

      # Menu-only (Send flow to… → `D`): spider + brute-force the selected host/path (opens the Discover
      # config popup). It sat on bare `d` — the key that DELETES a row on History, Issues and
      # Probe, one ⇥ away — so a hand trained on those put requests on the wire here.
      r.register Verb::Definition.new(
        "sitemap.discover", "Discover here", "Spider + brute-force the selected host or path subtree",
        Verb::Scope::Sitemap, [] of Verb::Chord, intent: :to_discover, group: :send) { |ctx| ctx.sitemap_discover; nil }

      # `o` — read the bytes behind the selected endpoint: resolve its representative captured
      # flow and open History's detail on it. Same chord and same shape as Probe's
      # `probe.open-flow` — "o opens the evidence" wherever a list row stands in for a flow.
      # (The Issues detail had the third one; it went when the primary flow became the first
      # RELATED row, where `s` opens it like every other row's source.)
      #
      # Cursor-only even with marks set (SITEMAP_CURSOR_ONLY in runner.cr): a detail overlay
      # shows one flow, so there is nothing for a batch to mean here.
      r.register Verb::Definition.new(
        "sitemap.open-flow", "Open flow", "Open the selected endpoint's captured request/response in History",
        Verb::Scope::Sitemap, [Verb::Chord.new("o")], intent: :open, group: :view) { |ctx| ctx.sitemap_open_flow; nil }

      # 'f' for flows: `o` opens one, this lists them all. ('O' is the OAST payload on every tab.)
      # Cursor-only for the same reason as `o`.
      r.register Verb::Definition.new(
        "sitemap.show-history", "Show in History", "List every captured request under the selected host or path in History",
        Verb::Scope::Sitemap, [] of Verb::Chord, mnemonic: 'f', group: :view, keywords: ["flows", "requests"]) { |ctx| ctx.sitemap_show_history; nil }

      # `r` — send the selected endpoint (or every marked one) to Repeater, resolving a
      # representative captured flow per path.
      r.register Verb::Definition.new(
        "sitemap.repeater", "Send to Repeater", "Open the selected — or every marked — endpoint's captured request in Repeater",
        Verb::Scope::Sitemap, [Verb::Chord.new("r")], mnemonic: 'r', intent: :to_repeater, pinned: true, group: :send) { |ctx| ctx.sitemap_repeater; nil }

      # A member of Send flow to… only: no key and no level-1 row of its own. Cursor-only
      # (SITEMAP_CURSOR_ONLY): a Fuzzer tab is set up by hand before it runs.
      r.register Verb::Definition.new(
        "sitemap.fuzz", "Send to Fuzzer", "Open the selected endpoint's captured request as a Fuzzer tab",
        Verb::Scope::Sitemap, intent: :to_fuzzer, group: :send, keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.sitemap_fuzz; nil }

      # `p` — the parameter inventory (#1231) for the cursor row: a host row lists every
      # endpoint on it, any other row the endpoints under it (a `{uuid}` fold included).
      r.register Verb::Definition.new(
        "sitemap.params", "Parameters here", "List the parameter names the selected host or subtree takes (Params sub-tab)",
        Verb::Scope::Sitemap, [Verb::Chord.new("p")], mnemonic: 'p', group: :view) { |ctx| ctx.sitemap_params; nil }

      # `⇧E` — the marked paths (else the cursor's host or subtree) as an OpenAPI 3.0.3 document
      # (#1241). ⇧E because it is the export key on every tab that has one (Issues, Sequencer,
      # Evidence), spelled as a shift chord for the reason issues.export-key gives.
      r.register Verb::Definition.new(
        "sitemap.export", "Export OpenAPI…", "Write the selected — or every marked — host or subtree as an OpenAPI 3.0.3 document (asks for the path)",
        Verb::Scope::Sitemap, [Verb::Chord.new("e", shift: true)], intent: :export, group: :send) { |ctx| ctx.sitemap_export; nil }

      r.register Verb::Definition.new(
        "sitemap.to-menu", "Back to sub-tabs", "Move focus up to the Sitemap/Discover strip", Verb::Scope::Sitemap,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.focus_pane(:subtabs); nil }
    end
  end
end
