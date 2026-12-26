require "../settings"
require "./hint_row"

module Gori::Tui
  # The persistent shell: top bar, left sidebar (tabs), and bottom status line.
  # Stateless renderers — they take the current state and draw it (immediate mode).
  module Chrome
    # The canonical tab catalog: identity + sidebar label, in default display order.
    # Project is the leftmost tab; a project opens on History (`Runner.landing_tab`). The
    # EFFECTIVE order/visibility is user config (settings:tabs) — see reconcile below;
    # this constant is only the catalog every config is reconciled against.
    TABS = [
      {:project, "Project"},
      {:activity, "Activity"},
      {:target, "Target"},
      {:history, "History"},
      {:intercept, "Intercept"},
      {:repeater, "Repeater"},
      {:fuzzer, "Fuzzer"},
      {:steps, "Steps"},
      {:miner, "Miner"},
      {:oast, "OAST"},
      {:sequencer, "Sequencer"},
      {:decoder, "Decoder"},
      {:jwt, "JWT"},
      {:cookie, "Cookie"},
      {:comparer, "Comparer"},
      {:rewriter, "Rewriter"},
      {:colormarker, "Colormarker"},
      {:probe, "Probe"},
      {:dom, "DOM"},
      {:authorize, "Authorize"},
      {:issues, "Issues"},
      {:evidence, "Evidence"},
      {:notes, "Notes"},
      {:help, "Help"},
    ]

    # Includes fixed pages as well as session lists. Tabs without sub-tabs
    # have no layout control in Settings.
    SUBTAB_TABS = {
      :project, :target, :repeater, :fuzzer, :steps, :miner, :oast, :sequencer,
      :decoder, :jwt, :cookie, :comparer, :rewriter, :probe, :dom, :notes, :help,
    }

    # One line per tab, for the `0` picker — the card that lists the WHOLE catalog is the one
    # place an operator meets a tab before using it, so it is where the tab gets to say what it
    # is for. Names alone are a directory you already have to know; twenty-one of them is a
    # directory nobody reads twice.
    #
    # Keyed by catalog symbol and gated by a spec (`tab_goto_picker_spec`) so a tab added
    # without a line fails the suite rather than shipping a blank column. Kept at ≤38 display
    # columns — what survives beside the label in the picker's 58-wide card.
    TAB_SUMMARY = {
      :project     => "targets, scope and project settings",
      :activity    => "project events and agent actions",
      :target      => "one host, mapped — tree and discover",
      :history     => "every request the proxy captured",
      :intercept   => "hold requests and edit them in flight",
      :repeater    => "hand-edit a request and send it again",
      :fuzzer      => "payload lists over a marked request",
      :steps       => "requests in order, with steps changed",
      :miner       => "find parameters a page never shows",
      :oast        => "out-of-band callbacks, caught live",
      :sequencer   => "token randomness, sampled and analysed",
      :decoder     => "encode, decode and hash, in a chain",
      :jwt         => "read, verify and forge JSON web tokens",
      :cookie      => "decode and forge session cookies",
      :comparer    => "two flows, diffed side by side",
      :rewriter    => "match & replace rules on live traffic",
      :colormarker => "colour History rows by your own rules",
      :probe       => "passive and active checks on captures",
      :dom         => "what pages write to dangerous sinks",
      :authorize   => "replay one request as another identity",
      :issues      => "what you found, ranked and written up",
      :evidence    => "frozen snapshots the project archived",
      :notes       => "scratch notes kept with the project",
      :help        => "the full keyboard cheat-sheet",
    }

    # What OTHER tools call this tab's job, lowercase — the words someone arriving from Burp,
    # ZAP or Caido types into `^P` or the `0` picker before they know gori's names. Read by the
    # `tab.*` verbs' `keywords:` and by TabGotoPicker; both match a query that is a PREFIX of a
    # keyword, so the FIRST word of an entry is what has to be foreign. Other tools' words
    # only, never gori's own: "proxy history" would answer `proxy` with a jump to History.
    # `:discover` is Target's sub-tab, which has its own `tab.discover` jump; its Sitemap
    # sub-tab has none, so `sitemap` is the one gori word here.
    TAB_KEYWORDS = {
      :target      => ["site map", "sitemap", "spider", "crawl"],
      :discover    => ["crawler", "spider", "dirbuster", "content discovery", "forced browsing"],
      :history     => ["logger", "websockets history", "proxy history", "http history"],
      :intercept   => ["breakpoint"],
      :repeater    => ["replay", "resend", "requester"],
      :fuzzer      => ["intruder", "turbo intruder", "automate", "bruteforce", "brute force"],
      :steps       => ["sequence repeater", "stepper", "macro", "workflow", "business logic"],
      :miner       => ["param miner", "arjun", "guess params", "guess headers"],
      :oast        => ["collaborator", "interactsh", "oob", "out-of-band"],
      :sequencer   => ["entropy", "randomness"],
      :decoder     => ["encoder", "base64", "convert"],
      :comparer    => ["diff"],
      :rewriter    => ["match and replace", "tamper"],
      :colormarker => ["highlight"],
      :probe       => ["scanner", "audit", "live scan", "passive scan", "vulnerability"],
      :dom         => ["dom invader", "dom xss", "postmessage"],
      :authorize   => ["autorize", "authz", "idor", "access control"],
      :issues      => ["vulnerabilities", "findings"],
      :notes       => ["notepad", "organizer"],
    }

    def self.tab_keywords(sym : Symbol) : Array(String)
      TAB_KEYWORDS[sym]? || [] of String
    end

    # This tab's one line, or "" for an unknown key — a future tab renders a blank column
    # rather than raising on the render path.
    def self.tab_summary(sym : Symbol) : String
      TAB_SUMMARY[sym]? || ""
    end

    # Tabs OFF THE BAR by default on a fresh install (settings:tabs trades one in). Only
    # affects reconcile's append path — once the user saves, tab_prefs is explicit and
    # this no longer applies.
    #
    # `hidden` here — the name and the `false` in tab_prefs — means "not on the bar", never
    # "disabled" or "unavailable": `0` opens every one of these, and the picker it opens is the
    # whole catalog rather than this list. The word is inherited from the tab-hiding feature
    # this replaced, and the UI no longer speaks it; do not reintroduce it to the surfaces.
    #
    # The bar is NINE SLOTS, so the default set is exactly nine and the choice of which nine is
    # the default itself rather than whatever the cap happened to truncate to. In catalog
    # order that leaves:
    #
    #   1 Project · 2 Target · 3 History · 4 Intercept · 5 Repeater · 6 Fuzzer · 7 Probe ·
    #   8 Issues · 9 Notes
    #
    # — the capture-triage-retest-record loop, end to end. OAST, Decoder, JWT, Comparer and
    # Rewriter are workbenches an operator reaches FOR, not ones they live in; they start
    # behind `0` alongside the specialised tabs that were already hidden. Help joins them
    # because `?` opens its cheat-sheet as a popup from anywhere (and `?` again goes on to the
    # tab), which is a better affordance than a slot.
    #
    # `TABS` is deliberately NOT reordered to achieve this: its order is what reconcile uses
    # to slot a NEW tab next to its catalog neighbours in an existing config, so it has to keep
    # meaning "where this tab lives relative to the others", not "the default bar".
    DEFAULT_HIDDEN = [:activity, :steps, :miner, :oast, :sequencer, :decoder, :jwt, :cookie, :comparer,
                      :rewriter, :colormarker, :dom, :authorize, :evidence, :help]

    # The default set BEFORE the nine slots. Kept so a saved layout that was never customised
    # can be RECOGNISED (`legacy_default?`) and handed the new default, rather than truncated
    # by position into a bar that is neither the old one nor the new one — see
    # `Runner.settle_tab_slots`. Delete this once no config in the wild predates the slots.
    LEGACY_DEFAULT_HIDDEN = [:activity, :steps, :miner, :sequencer, :colormarker, :dom, :authorize, :cookie, :evidence]

    # The bar is NINE NUMBERED SLOTS and nothing more. `1`-`9` is the primary way to move
    # between tabs, so a slot without a digit — or a digit without a slot — is a bar that
    # cannot teach itself. settings:tabs refuses the tenth ✓ and `reconcile` truncates a
    # prefs file written by an older build (or by hand) down to the first nine.
    #
    # ONE tab may still ride past the ninth slot: the active tab when it is hidden
    # (`visible_tabs`' `force`). It is drawn at the far right WITHOUT a number, because it
    # is where the operator happens to be standing rather than a slot they arranged — see
    # `append_forced` and `menu_layout`'s `slots`.
    MAX_SLOTS = 9

    # The human sidebar label for a tab symbol (the catalog name), used off the render
    # path too — e.g. the terminal-window title. Falls back to a capitalized symbol for
    # an unknown key so a future tab is never blank.
    def self.tab_label(sym : Symbol) : String
      TABS.find { |(s, _)| s == sym }.try(&.[1]) || sym.to_s.capitalize
    end

    WORDMARK = "𝓰𝓸𝓻𝓲"

    # How far the unfocused active sub-tab's receded gold sits between the canvas (0.0)
    # and the bright focus_gold pill (1.0). 0.7 keeps it a definite gold — a step below
    # the focus pill — in every palette (blended against the strip's surface: the theme's bg, or the card's panel).
    SUBTAB_DIM_GOLD = 0.7

    # Draw WORDMARK left-aligned at (x, y), or horizontally centred when `center_w`
    # is set. Returns the x just past the drawn wordmark. Defaults to the theme's
    # gold (focus_gold — logo body on GORIDARK/GORIDAY) so the brand mark matches
    # the real gori gold in every palette; `fg` exists for the picker's entrance
    # fade (blends toward bg).
    def self.render_wordmark(screen : Screen, x : Int32, y : Int32, *, bg : Color = Theme.bg,
                             attr : Attribute = Attribute::Bold, center_w : Int32? = nil,
                             fg : Color = Theme.focus_gold) : Int32
      start_x = if cw = center_w
                  {(cw - Screen.display_width(WORDMARK)) // 2, 0}.max
                else
                  x
                end
      screen.text(start_x, y, WORDMARK, fg, bg, attr)
    end

    # Reconcile stored prefs against the canonical catalog → full ordered
    # {symbol, label, visible?}. Removed/unknown ids are dropped, duplicates collapse to
    # first occurrence, and catalog tabs absent from prefs are INSERTED at their
    # catalog-relative position (next to their catalog neighbours, not dumped at the end)
    # with their default visibility — so a tab added in a newer build (e.g. Probe, left of
    # Issues) lands where the catalog puts it even for an existing config, and is never
    # hidden by an older one. Guarantees ≥1 visible (a hand-edited all-hidden config reveals #1).
    # `capped` is the nine-slot cap (settings:layout → "Tab bar slots", default on). Off, the
    # bar is unbounded and scrolls with `‹`/`›` as it did before the slots — the digits still
    # reach its first nine and `0` still reaches everything. Passed rather than read here on
    # principle (Chrome reads no Settings), but defaulted from Settings so the ~6 call sites
    # that simply want "the current layout" do not each have to remember to ask.
    def self.reconcile(prefs : Array({String, Bool}),
                       capped : Bool = Settings.tab_slots?) : Array({Symbol, String, Bool})
      label_of = {} of Symbol => String
      by_str = {} of String => Symbol
      cat_idx = {} of Symbol => Int32
      TABS.each_with_index { |(sym, label), i| label_of[sym] = label; by_str[sym.to_s] = sym; cat_idx[sym] = i }

      out = [] of {Symbol, String, Bool}
      seen = [] of Symbol # ≤catalog-size elems; avoids requiring "set"
      prefs.each do |(id, vis)|
        next unless sym = by_str[id]? # removed/unknown id → drop
        next if seen.includes?(sym)   # duplicate → first wins
        seen << sym
        out << {sym, label_of[sym], vis}
      end
      # forward-compat: slot each missing catalog tab after the last present tab that
      # precedes it in the catalog (walking TABS in catalog order keeps inserts stable).
      TABS.each do |(sym, label)|
        next if seen.includes?(sym)
        seen << sym
        ci = cat_idx[sym]
        pos = 0
        out.each_with_index { |(s, _, _), i| pos = i + 1 if cat_idx[s] < ci }
        out.insert(pos, {sym, label, !DEFAULT_HIDDEN.includes?(sym)})
      end
      if out.none? { |(_, _, v)| v } # all-hidden (hand-edited json) → reveal #1
        f = out.first
        out[0] = {f[0], f[1], true}
      end
      # The nine-slot cap, applied to every config on the way IN rather than only at the
      # settings:tabs ✓ that refuses the tenth. A prefs file written by an older build (the
      # bar was unbounded) or edited by hand can ask for twelve visible tabs, and a bar with
      # an unreachable tenth tab is exactly what the numbers exist to rule out. Truncation is
      # by POSITION in the user's OWN order: their first nine are the ones their fingers
      # learned. The rest go to the hidden list, where `0` still reaches them and settings:tabs
      # can trade one back in.
      if capped
        shown = 0
        out.each_with_index do |(sym, label, vis), i|
          next unless vis
          shown += 1
          out[i] = {sym, label, false} if shown > MAX_SLOTS
        end
      end
      out
    end

    # A layout as the TAB EDITOR reads it: every tab on the bar first, in bar order, then
    # everything off it. `reconcile` keeps the operator's stored order, in which an off-bar tab
    # can sit between two slots (the factory layout has six of them between Fuzzer and Probe);
    # that is the right shape to STORE — it is where a tab goes back to — but the wrong one to
    # edit, because it makes the slot number and the row position two different things.
    #
    # Partitioned, the position IS the state: the numbered rows are the bar, the rest are what
    # `0` reaches, and moving a row across the seam is the only thing "show this tab" can mean.
    # Stable, so neither group's internal order moves.
    def self.bar_partition(annotated : Array({Symbol, String, Bool})) : Array({Symbol, String, Bool})
      on, off = annotated.partition { |(_, _, vis)| vis }
      on + off
    end

    # What to persist for a tab-editor working copy `prefs` (`TabsOverlay#to_prefs`), against
    # the `stored` prefs it is replacing. The default arrangement is spelled as an EMPTY list,
    # never as a written-out copy of today's defaults (see `Runner#tab_prefs_of`).
    #
    # `evidence_available` false means the editor dropped the Evidence row (an empty archive),
    # so its working copy is one row short of the catalog: the default it is compared with drops
    # the row too. And the row the editor never showed is put BACK where `stored` had it — these
    # prefs are GLOBAL, so leaving it out took Evidence off every project's bar the first time
    # the layout was saved from a project without snapshots, and reconcile re-added it at its
    # catalog position with the default (hidden) visibility.
    #
    # Put back BEFORE the default comparison, so an otherwise-untouched layout still records the
    # operator's Evidence choice instead of collapsing to "defaults" without it. And put back
    # hidden when it would be a tenth tab on a capped bar: the editor let the operator fill the
    # nine slots without it, and a visible Evidence ahead of their newest tab would push that tab
    # off while `effective_bar` hides Evidence anyway.
    def self.prefs_to_save(prefs : Array({String, Bool}), evidence_available : Bool,
                           stored : Array({String, Bool}),
                           capped : Bool = Settings.tab_slots?) : Array({String, Bool})
      prefs = with_stored_evidence(prefs, stored, capped) unless evidence_available
      has_evidence = prefs.any? { |(n, _)| n == "evidence" }
      defaults = bar_partition(reconcile([] of {String, Bool}))
        .reject { |(sym, _, _)| sym == :evidence && !has_evidence }
        .map { |(sym, _, vis)| {sym.to_s, vis} }
      prefs == defaults ? [] of {String, Bool} : prefs
    end

    private def self.with_stored_evidence(prefs : Array({String, Bool}), stored : Array({String, Bool}),
                                          capped : Bool) : Array({String, Bool})
      return prefs if prefs.any? { |(n, _)| n == "evidence" }
      return prefs unless i = stored.index { |(n, _)| n == "evidence" }
      on_bar = prefs.count { |(_, vis)| vis }
      if stored[i][1] && capped && on_bar >= MAX_SLOTS
        return prefs.dup.insert(on_bar, {"evidence", false}) # the head of the off-bar rows
      end
      prefs.dup.insert({i, prefs.size}.min, stored[i])
    end

    # Is this reconciled layout exactly the pre-slots factory default — catalog order, only
    # LEGACY_DEFAULT_HIDDEN hidden? Such a config was saved by settings:tabs' ↵ without any
    # edit (or by an older build that always persisted), so its owner never chose those
    # fifteen tabs and should get the NEW default rather than its first nine. Anything else
    # is treated as customised, including a config saved before a tab existed: reconcile fills
    # the gap with today's default visibility, which is a guess, and a guess must not silently
    # rearrange a bar someone arranged.
    def self.legacy_default?(annotated : Array({Symbol, String, Bool})) : Bool
      annotated.map { |(sym, _, vis)| {sym, vis} } ==
        TABS.map { |(sym, _)| {sym, !LEGACY_DEFAULT_HIDDEN.includes?(sym)} }
    end

    # How many of a strip's leading entries wear a number. Never more than the nine digits
    # there are: with the cap OFF the bar can hold twenty tabs, and `1`-`9` still means its
    # first nine — a `12:` painted on a tab no key reaches would be the bar lying.
    def self.numbered_slots(slots : Int32) : Int32
      {slots, MAX_SLOTS}.min
    end

    # The rendered/navigation strip: visible, ordered {symbol, label}. `force` (the active
    # tab) is ALWAYS present even when hidden — so a jump to a hidden tab is never stranded
    # off-bar and menu_layout's active_idx lookup always succeeds (instead of silently
    # falling back to 0). A force-shown hidden tab is APPENDED at the far right (just left of
    # the `0:Tabs` stop), not spliced into its catalog position mid-strip — and WITHOUT a
    # number, since the nine slots are the only positions a digit reaches (see MAX_SLOTS).
    def self.visible_tabs(prefs : Array({String, Bool}), force : Symbol? = nil) : Array({Symbol, String})
      visible_slots(prefs, force)[0]
    end

    # `visible_tabs`, plus how many of the returned entries own a NUMBERED SLOT. The two
    # differ by exactly one entry: the force-shown active tab, appended past the slots
    # without a number (see MAX_SLOTS). A caller that paints or resolves a digit wants this
    # pair, never the strip length — the appended tab is not `nav.pos10`, it is nowhere.
    def self.visible_slots(prefs : Array({String, Bool}), force : Symbol? = nil) : {Array({Symbol, String}), Int32}
      ann = reconcile(prefs)
      vis = ann.select { |(_, _, v)| v }.map { |(s, l, _)| {s, l} }
      slots = vis.size
      append_forced(ann, vis, force)
      {vis, slots}
    end

    # Append the force-shown active tab (a hidden tab jumped to) to the far right of the
    # visible strip — right next to the `0:Tabs` stop — so opening a hidden tab reveals it at
    # the end of the bar rather than splicing it into the middle at its catalog position. A
    # no-op when `force` is absent or the tab is already on the bar. Shared by visible_tabs
    # and split_tabs so the render strip and the nav strip can never drift.
    private def self.append_forced(ann : Array({Symbol, String, Bool}), vis : Array({Symbol, String}), force : Symbol?) : Nil
      return unless force && vis.none? { |(s, _)| s == force }
      if idx = ann.index { |(s, _, _)| s == force }
        vis << {ann[idx][0], ann[idx][1]}
      end
    end

    # The visible strip, the hidden list AND the slot count from ONE reconcile pass —
    # {visible, hidden, slots}; `visible`/`slots` are what visible_slots returns alone. `hidden`
    # is the tabs NOT on the bar, minus the force-SHOWN active tab (it would otherwise appear
    # both on the bar and in the `0` picker's tail). The render path needs
    # both every frame (the menu strip + the off-bar count); calling visible_tabs and
    # a hidden-only pass separately rebuilt reconcile's catalog hashes twice per frame for the same
    # output. Pure function of prefs, so folding the two into one pass is byte-identical.
    #
    # Memoized on its two inputs: this runs once per FRAME (`Runner#render`), and `reconcile`
    # is three catalog Hashes, a quadratic insert walk and four array passes for an answer
    # that changes only when the operator edits the tab layout or switches tab. A tuple
    # equality over ≤25 small entries is what the hit costs; the prefs are copied into the
    # memo so a later in-place edit of the live array cannot make a stale hit look fresh.
    def self.split_tabs(prefs : Array({String, Bool}), force : Symbol? = nil) : Split
      capped = Settings.tab_slots?
      if (memo = @@split_memo) && memo[1] == force && memo[3] == capped && memo[0] == prefs
        return memo[2]
      end
      ann = reconcile(prefs, capped)
      vis = ann.select { |(_, _, v)| v }.map { |(s, l, _)| {s, l} }
      slots = vis.size
      append_forced(ann, vis, force)
      hidden = ann.reject { |(s, _, v)| v || s == force }.map { |(s, l, _)| {s, l} }
      out = {vis, hidden, slots}
      @@split_memo = {prefs.dup, force, out, capped}
      out
    end

    alias Split = {Array({Symbol, String}), Array({Symbol, String}), Int32}

    # Keyed on the cap as well as on (prefs, force): flipping settings:layout's slot switch
    # changes the answer without touching either of the other two.
    @@split_memo : {Array({String, Bool}), Symbol?, Split, Bool}? = nil

    # The `0` stop's label — the key that opens the Go-to picker. It reads as a KEY because the
    # bar's whole job is to teach its own digits: every other pill on the row wears the number
    # that reaches it, and the last one should not be the exception. The name is capitalised
    # like a tab's, because that is what it opens.
    #
    # It used to be `0:+12` — a COUNT of the tabs off the bar — and that was the old
    # tab-hiding vocabulary talking. `0` opens the whole twenty-one-tab catalog, the nine on
    # the bar included; "twelve more" names a drawer that no longer exists. The count also made
    # the pill vanish at zero, which left a working key with nothing on screen pointing at it.
    MORE_LABEL    = "0:Tabs"
    private MENU_PREFIXES = Array.new(MAX_SLOTS) { |i| "#{i + 1}:" }

    # The gap between the last tab and the `0` stop: one column wider than the gap between two
    # tabs. The stop is not a tenth slot, and on a row where everything else is spaced by one
    # column, that extra column is the whole of what says so.
    STOP_GAP = 2

    # One right-aligned bar chip. `clickable` marks the chips that act on a click; it is
    # HIT-TEST METADATA ONLY and carries no styling. A lifted band was tried here as a
    # "this is pressable" cue and dropped: it only earns its keep paired with a hover
    # highlight, and termisu can't report hover (mode 1000 = press/release, no motion — see
    # `enable_mouse`), so a permanent tint was noise rather than an affordance.
    struct Chip
      getter tag : Symbol, width : Int32, label : String, color : Color
      getter? clickable : Bool

      def initialize(@tag : Symbol, @label : String, @color : Color, @clickable : Bool = false)
        @width = Screen.display_width(@label)
      end
    end

    def self.render_top_bar(screen : Screen, rect : Rect, *, project : String,
                            listen : String, probe : String = "",
                            scope : String, rules : String = "", intercept : String = "",
                            sandbox : String = "",
                            unread : Int32 = 0, capturing : Bool = true,
                            write_failures : Int32 = 0, bypass : Int32 = 0,
                            listeners : Int32 = 0, listener_errors : Int32 = 0,
                            authorize : String = "", dom : String = "", session : String = "",
                            agents : String = "", asks : Int32 = 0) : Nil
      # Logo row sits flush on the canvas — no lifted panel band (tabs/status keep panel).
      screen.fill(rect, Theme.bg)
      x = render_wordmark(screen, rect.x + 1, rect.y, bg: Theme.bg)
      name_x = x + 1

      # right-aligned status chips: notify:N · scope:on(N) · probe:MODE · rules:N ·
      # intercept:on(N) · bypass:N · ●listen · ⌘ · ⚙ — value-emphasized, dim · separators; the
      # hot intercept state in RED. `unread` rides just left of scope so a
      # background-job ping surfaces beside the state it's most likely to affect. The
      # listen chip's address text never changes — capture on/off/failing rides as the
      # leading dot + label colour (green/muted/red), so the one address a user glances
      # at doubles as the capture indicator instead of a separate chip.
      #
      # The bar is ACTIONS ONLY — the passive clock moved down to the status bar (see
      # `status_chips`). "Top-right = things you can press" therefore holds without
      # exception. Its converse no longer does: the status row's readouts are still all
      # passive, but Miss Ring's chip sits past them and IS pressable (it opens the
      # notification ring, `status_bar_chip_at`). She is one widget wearing two placements
      # — pressable in the body, so pressable in the bar — rather than a readout that
      # learned to act, which is why the exception is hers alone and why `clickable` is a
      # per-chip flag rather than a property of the row.
      #
      # Nothing here is tinted to advertise pressability: see `Chip`.
      chips = top_bar_chips(scope: scope, probe: probe, rules: rules, intercept: intercept,
        sandbox: sandbox, listen: listen, unread: unread, capturing: capturing,
        write_failures: write_failures, bypass: bypass,
        listeners: listeners, listener_errors: listener_errors, authorize: authorize,
        dom: dom, session: session, agents: agents, asks: asks)

      chips = fit_top_chips(chips, rect, name_x, project)
      # Bound the project name and floor the chips past it, so neither overwrites the
      # other at narrow widths (previously the name was unbounded and render_chips got
      # no min_x, so the chips slid left and collided with the project name).
      chips_left = {rect.right - chips_width(chips) - 1, name_x}.max
      name_end = screen.text(name_x, rect.y, "· #{project}", Theme.muted, Theme.bg,
        width: {chips_left - name_x - TOP_NAME_GAP, 0}.max)
      # Chips flush against the name get the bar's own separator: with one space between
      # them `demo scope:off` read as a single chip.
      screen.text(name_end + 1, rect.y, "·", Theme.muted, Theme.bg) if chips_left - name_end == TOP_NAME_GAP
      render_chips(screen, rect, chips, bg: Theme.bg, min_x: name_end + 1)
    end

    # The project name's claim on a narrow bar: up to this many columns of `· name` are kept
    # before the chips may squeeze it. Which project the next request lands in is the one fact
    # on this row an operator cannot afford to lose, and the chips used to win every column.
    TOP_NAME_RESERVE = 24
    # Columns kept between the name and the first chip: room for ` · `.
    TOP_NAME_GAP = 3

    # The chips that step aside for the name, in order: two that repeat a chord (`^P`, `^,`),
    # then two readouts. Probe yields only while it is not sending — an orange `probe:active`
    # is gori putting requests on the target. Every state that warns (red, orange, yellow) stays.
    TOP_YIELDING = {:palette, :settings, :rules, :probe}

    # Secondary yield order when active chips still overflow the entire bar past `name_x`.
    # Safety-critical readouts (`:sandbox`, `:intercept`, `:ask`, error `:listeners`, and
    # `:listen` carrying Capture OFF / DB write failures) stay pinned on screen rather than
    # getting clipped off the right edge by `render_chips`.
    TOP_OVERFLOW_YIELDING = {:agents, :session, :scope, :probe, :authorize, :listeners_ok, :bypass, :dom}

    private def self.fit_top_chips(chips : Array(Chip), rect : Rect, name_x : Int32, project : String) : Array(Chip)
      want = {Screen.display_width("· #{project}"), TOP_NAME_RESERVE}.min
      room = rect.right - name_x - want - TOP_NAME_GAP - 1
      TOP_YIELDING.each do |tag|
        break if chips_width(chips) <= room
        chips.reject! { |c| c.tag == tag && !(tag == :probe && c.label.ends_with?(":active")) }
      end
      # Keep enough of the project name to identify the window before giving
      # space to an inactive scope label or an unread count. Warnings still win.
      identity_room = rect.right - name_x - 1 - TOP_NAME_GAP - {want, 8}.min
      if chips_width(chips) > identity_room
        chips.reject! { |c| c.tag == :scope && c.label.includes?(":off") }
        chips.reject! { |c| c.tag == :notify } if chips_width(chips) > identity_room
      end
      max_room = rect.right - name_x - 1
      TOP_OVERFLOW_YIELDING.each do |rule|
        break if chips_width(chips) <= max_room
        chips.reject! do |c|
          case rule
          when :listeners_ok then c.tag == :listeners && c.color != Theme.red
          else                    c.tag == rule
          end
        end
      end
      chips
    end

    # The right-aligned top-bar chips, TAGGED so render and the click hit-test share
    # one ordered source (the geometry can't drift). Mirrors `status_chips` below.
    private def self.top_bar_chips(*, scope : String, probe : String, rules : String,
                                   intercept : String, sandbox : String, listen : String,
                                   unread : Int32, capturing : Bool,
                                   write_failures : Int32, bypass : Int32 = 0,
                                   listeners : Int32 = 0, listener_errors : Int32 = 0,
                                   authorize : String = "", dom : String = "", session : String = "",
                                   agents : String = "", asks : Int32 = 0) : Array(Chip)
      chips = Array(Chip).new(8)
      chips << Chip.new(:notify, "notify:#{unread}", Theme.accent, clickable: true) if unread > 0
      unless scope.empty?
        chips << Chip.new(:scope, scope, scope.includes?(":off") ? Theme.muted : Theme.text,
          clickable: true)
      end
      # Sandbox rides right of scope (they're the same lens' policy) and in RED — a block gate
      # must read as hot, like intercept.
      chips << Chip.new(:sandbox, sandbox, Theme.red) unless sandbox.empty?
      # Probe mode mirrors scope: it's a global lens over captured traffic, so it belongs
      # beside scope on the bar rather than only inside the Probe tab's mode band. Click
      # opens the same SET PROBE MODE picker the `m` chord does. Muted when off (nothing is
      # scanning), accent while passive, orange once active probes are in flight — the same
      # colour ladder ProbeView#mode_color uses, so the two readouts can't disagree.
      chips << Chip.new(:probe, probe, probe_chip_color(probe), clickable: true) unless probe.empty?
      # Authorize's passive replay, beside Probe because they are the two subsystems that act
      # on captured traffic on their own. ORANGE, the colour Probe uses once its ACTIVE rules
      # are in flight — the shared meaning being "gori is putting requests on the target
      # without being asked each time", which is the one state on this bar you would want to
      # notice from across the room.
      #
      # ABSENT when off, rather than a muted `:off` like scope and probe carry: those two are
      # always-on lenses whose state you read, while this is a mode you switch on for a while.
      # A chip that is only ever there while it matters is its own signal.
      #
      # Not `authorize:passive`: `probe:passive` already sits two chips away meaning "scanning
      # WITHOUT sending", and this mode is the opposite — the word would name two opposite
      # behaviours on one bar. `replay` says what leaves the machine.
      chips << Chip.new(:authorize, authorize, Theme.orange) unless authorize.empty?
      # The DOM hooks, in the same orange and absent when off for the same reason: gori is
      # changing the pages the browser receives. Clickable: opens the tab that turns them off.
      chips << Chip.new(:dom, dom, Theme.orange, clickable: true) unless dom.empty?
      # The ACTIVE SESSION SLOT — the identity every send goes out as. Beside authorize
      # because they read the same list from two ends: that tab replays under ALL of them,
      # this names the ONE a Repeater/Fuzzer send wears.
      #
      # ABSENT while no slot is active, like the authorize chip and unlike scope/probe: nothing
      # is being overlaid then, which is what gori has always done, and a chip that only ever
      # appears while an overlay is in force makes its APPEARANCE the discoverability signal.
      # That matters more here than anywhere else on the bar — an overlay is invisible in the
      # Repeater's own editor, so this chip is the only place the identity is stated before
      # the bytes leave. FOCUS_GOLD is the identity vocabulary the identities card already
      # marks its baseline in, and the NAME is right there in the label, so nothing here
      # depends on the hue. Clickable: opens the same picker the `session.slot` verb does.
      chips << Chip.new(:session, session, Theme.focus_gold, clickable: true) unless session.empty?
      # An MCP client bound to THIS project (#815). Beside the session chip because the two
      # answer neighbouring questions — "who am I sending as" / "who else is working here".
      # ACCENT is the colour the notification center's `ai` tag already gives agent-originated
      # entries; the state is in the WORDS (the client's own name), never the hue alone. Absent
      # while nothing is attached, like authorize/session, so its appearance is the signal.
      # Clickable: opens the AGENTS card.
      chips << Chip.new(:agents, agents, Theme.accent, clickable: true) unless agents.empty?
      # Questions an attached agent put to the operator with `ask_operator` and nobody has
      # answered yet (#1324). Right of the agents chip because it is those agents asking.
      # ORANGE, the bar's "wants you" colour short of red: nothing is blocked, but something is
      # waiting on a person. Absent at zero, so its appearance is the signal; clickable, it
      # opens the oldest question's card — the same card the ring's ↵ and app.answer-agent open.
      chips << Chip.new(:ask, "ask:#{asks}", Theme.orange, clickable: true) if asks > 0
      chips << Chip.new(:rules, rules, Theme.text) unless rules.empty?
      chips << Chip.new(:intercept, intercept, Theme.red) unless intercept.empty?
      # TLS passthrough (#497): N hosts gori relayed WITHOUT decrypting, so nothing was
      # captured for them. Rides immediately left of the listen chip because it qualifies
      # exactly what that chip's capture dot is claiming. YELLOW, not red: nothing is
      # blocked — the meaning is "you are not seeing everything", a warning rather than the
      # hot gate sandbox/intercept use red for. Absent until a bypass actually happens, so
      # its APPEARANCE is the discoverability signal a gori.log line structurally cannot be.
      chips << Chip.new(:bypass, "bypass:#{bypass}", Theme.yellow, clickable: true) if bypass > 0
      # Additional listeners (#499). The primary bind keeps the `● host:port` chip to itself —
      # it is the address a client is CONFIGURED against, and the only one gori can move under
      # the operator, so it is the one that has to be announced. Everything counted here was
      # typed into settings.json, so it is confirmed rather than announced: a count, with the
      # per-listener facts in the drill-down. Absent when none are configured, so it costs
      # nothing on the common single-socket session.
      unless listeners <= 0
        chips << listeners_chip(listeners, listener_errors)
      end
      label, color = listen_chip(listen, capturing, write_failures)
      # Clickable: toggles capture on/off, the same action as the `bind`/capture verb — the
      # dot the user is already reading for capture state is the natural thing to press.
      chips << Chip.new(:listen, label, color, clickable: true)
      # Far-right affordances — same actions as their chords, always present so a mouse
      # user can reach them without knowing the keys: ⌘ opens the command palette
      # (Ctrl/Cmd-P), ⚙ opens the unified Preferences modal (Ctrl+,).
      chips << Chip.new(:palette, "⌘", Theme.text, clickable: true)
      chips << Chip.new(:settings, "⚙", Theme.text, clickable: true)
      chips
    end

    # The probe chip's colour ladder, keyed off the label's mode suffix so it stays in
    # lockstep with `ProbeView#mode_color` without reaching into the Probe module here.
    private def self.probe_chip_color(probe : String) : Color
      case
      when probe.ends_with?(":off")    then Theme.muted
      when probe.ends_with?(":active") then Theme.orange
      else                                  Theme.accent
      end
    end

    # Label + colour for the merged listen/capture chip. The address (`listen`)
    # itself is always shown verbatim — capture state rides on the leading dot and
    # the chip's colour: green while capturing, muted while paused, and red (with
    # the drop count appended) when writes are silently failing — that last case is
    # the one an operator can't afford to miss, so it outranks plain on/off.
    # The additional-listener chip. `listeners:2` while every socket is up; `listeners:1/2`
    # in RED when one is not — red rather than the passthrough chip's yellow because these
    # are two different claims: yellow means "you are not seeing everything", red means a
    # socket the operator configured is NOT there, which is the same class of fact as a
    # blocked gate. The healthy count stays muted: a working listener is a fact, not a state
    # to watch.
    private def self.listeners_chip(listeners : Int32, errors : Int32) : Chip
      if errors > 0
        up = {listeners - errors, 0}.max
        Chip.new(:listeners, "listeners:#{up}/#{listeners}", Theme.red, clickable: true)
      else
        Chip.new(:listeners, "listeners:#{listeners}", Theme.muted, clickable: true)
      end
    end

    # `· off` in WORDS when capture is paused, not hue alone. Both states used to render the
    # byte-identical `● 127.0.0.1:8070` and differ only by green-vs-muted — the single most
    # consequential state in gori, carried by a colour. It fails in three ways: on MATRIX the
    # two hues are both phosphor green, on HIGH_CONTRAST the palette is deliberately flat, and
    # a colour is not a thing you can read at a glance in peripheral vision anyway.
    #
    # The project picker already does this (`● off · host:port`), and the Listeners overlay
    # states the rule for itself: "the status is already stated in words on this row".
    private def self.listen_chip(listen : String, capturing : Bool, write_failures : Int32) : {String, Color}
      return {"● #{listen} (#{write_failures})", Theme.red} if write_failures > 0
      return {"● #{listen}", Theme.green} if capturing
      {"● OFF · #{listen}", Theme.yellow}
    end

    # Which clickable top-bar chip (if any) covers `mx,my` — ONE pass over the same
    # tagged list, replacing the per-tag `top_bar_chip_rect` calls the runner used to
    # make (one full rebuild per candidate tag). Non-clickable chips are skipped so a
    # click on the sandbox/rules readout falls through instead of being swallowed.
    def self.top_bar_chip_at(rect : Rect, mx : Int32, my : Int32, *, scope : String,
                             probe : String = "", rules : String = "", intercept : String = "",
                             sandbox : String = "", listen : String, unread : Int32 = 0,
                             capturing : Bool = true, write_failures : Int32 = 0,
                             bypass : Int32 = 0, listeners : Int32 = 0,
                             listener_errors : Int32 = 0, authorize : String = "",
                             dom : String = "", session : String = "", agents : String = "", asks : Int32 = 0,
                             project : String = "") : Symbol?
      return nil unless rect.contains?(mx, my)
      chips = top_bar_chips(scope: scope, probe: probe, rules: rules, intercept: intercept,
        sandbox: sandbox, listen: listen, unread: unread, capturing: capturing,
        write_failures: write_failures, bypass: bypass,
        listeners: listeners, listener_errors: listener_errors, authorize: authorize,
        dom: dom, session: session, agents: agents, asks: asks)
      name_x = rect.x + 1 + Screen.display_width(WORDMARK) + 1
      chips = fit_top_chips(chips, rect, name_x, project)
      each_chip_rect(rect, chips, name_x + 1) do |chip, box|
        return chip.tag if chip.clickable? && box.contains?(mx, my)
      end
      nil
    end

    # A horizontal tab menu (row 2) styled as a segmented control. The active tab
    # is a solid FOCUS_GOLD pill when the menu holds focus (mirroring the Repeater/
    # Notes sub-tab strip, so "gold = focus is here" reads the same one level up);
    # at rest it settles to a dim SELECTION_DIM band. Inactive tabs are muted. The
    # held-intercept count rides inline as a `(N)` badge.
    def self.render_menu(screen : Screen, rect : Rect, *, active_tab : Symbol, focused : Bool,
                         tabs : Array({Symbol, String}) = TABS,
                         intercept_count : Int32 = 0,
                         more_focused : Bool = false, numbered : Bool = false,
                         slots : Int32? = nil) : Nil
      return if rect.empty?

      segs, start, more, _ = menu_layout(rect, active_tab, tabs, intercept_count, numbered, slots)
      screen.cell(rect.x, rect.y, '‹', Theme.muted, Theme.bg) if start > 0 # earlier tabs hidden
      number_ink = menu_number_ink
      segs.each do |(sym, label, seg)|
        if sym == active_tab
          bg = focused ? Theme.focus_gold : Theme.selection_dim
          fg = focused ? Theme.ink_on(Theme.focus_gold) : Theme.text
          screen.fill(seg, bg)
          screen.text(seg.x + 1, seg.y, label, fg, bg, Attribute::Bold)
        else
          paint_menu_label(screen, seg, label, numbered, number_ink)
        end
      end

      render_right_overflow(screen, rect, segs, start, tabs.size, more, active_tab)
      render_more_button(screen, more, more_focused, number_ink) if more
    end

    private def self.paint_menu_label(screen : Screen, seg : Rect, label : String,
                                      numbered : Bool, ink : Color) : Nil
      prefix = numbered ? number_prefix(label) : 0
      x = seg.x + 1
      if prefix == 0
        screen.text(x, seg.y, label, Theme.muted, Theme.bg)
      elsif Screen.printable_ascii?(label) && x + label.bytesize <= screen.width
        # A whole ASCII label fits. Switch ink without slicing either run.
        muted = Theme.muted
        bg = Theme.bg
        label.bytesize.times do |i|
          screen.cell(x + i, seg.y, label.byte_at(i).unsafe_chr, i < prefix ? ink : muted, bg)
        end
      else
        split = Screen.cluster_end(label, prefix)
        x = screen.text(x, seg.y, label[0, split], ink, Theme.bg)
        screen.text(x, seg.y, label[split..], Theme.muted, Theme.bg)
      end
    end

    # Later tabs hidden: `›` in the gap column right after the last drawn tab, the mirror of
    # the `‹` before the first. Without it a narrow bar ended in a blank run before `0:Tabs`
    # that read as "that is all of them" (#1376). A tab packed flush against the `0` pill (or
    # the row's edge) leaves no gap column, so the marker takes that tab's own trailing pad —
    # unless it is the active pill, whose fill it would punch a hole in.
    private def self.render_right_overflow(screen : Screen, rect : Rect,
                                           segs : Array({Symbol, String, Rect}), start : Int32,
                                           total : Int32, more : Rect?, active_tab : Symbol) : Nil
      return unless (last = segs.last?) && start + segs.size < total
      sym, _, seg = last
      limit = more.try(&.x) || rect.right
      mx = seg.right
      mx -= 1 if mx >= limit && sym != active_tab
      screen.cell(mx, rect.y, '›', Theme.muted, Theme.bg) if mx < limit
    end

    # The far-right "more" pill — a gold pill when it holds focus (mirroring the active
    # tab), else a two-tone label. `more_focused` is only ever true when the menu bar has
    # focus AND the affordance (not a tab) is the current stop.
    #
    # At rest it wears the SAME two tones an inactive numbered tab does — `0:` in
    # `menu_number_ink`, the rest in `Theme.muted` — through the same prefix split.
    # It is the one chip on the row whose whole job is to teach a key, and it was the only
    # one painting that key in a flat single tone: the bar said "the number is the lesser
    # half of a label" nine times and then unsaid it in the tenth position. Focused, the
    # pill fills gold and the label is one bold ink, exactly as the active tab's is — a
    # dimmed run inside a solid fill would be reading the number as secondary on the one
    # chip the operator is standing on.
    private def self.render_more_button(screen : Screen, seg : Rect, focused : Bool, ink : Color) : Nil
      label = MORE_LABEL
      if focused
        bg = Theme.focus_gold
        screen.fill(seg, bg)
        screen.text(seg.x + 1, seg.y, label, Theme.ink_on(bg), bg, Attribute::Bold)
      else
        paint_menu_label(screen, seg, label, true, ink)
      end
    end

    # Everything drawn on the menu row, from ONE layout pass: the tab segments, the `0` stop,
    # and the free run past it. The click hit-test reads this, so it can never see a different
    # row than render_menu drew. Coords are 0-based cells.
    record MenuGeometry,
      segments : Array({Symbol, Rect}),
      more : Rect?,
      trailing : Rect

    def self.menu_geometry(rect : Rect, active_tab : Symbol, *,
                           tabs : Array({Symbol, String}) = TABS,
                           intercept_count : Int32 = 0,
                           numbered : Bool = false, slots : Int32? = nil) : MenuGeometry
      return MenuGeometry.new([] of {Symbol, Rect}, nil, rect) if rect.empty?
      segs, _, more, trailing = menu_layout(rect, active_tab, tabs, intercept_count, numbered, slots)
      MenuGeometry.new(segs.map { |(sym, _, seg)| {sym, seg} }, more, trailing)
    end

    # The single source of menu-segment geometry: each visible tab's {symbol, label,
    # rect} plus the window `start` (so render can flag the `‹` overflow marker).
    # Mirrors the old inline render_menu loop exactly — windowing via scroll_start,
    # segments laid " label " with a 1-col gap.
    # The `N:` run's ink on an inactive tab: a step below the name's `Theme.muted`, since the
    # bar's names are already muted and the number must read as the lesser half.
    MENU_NUMBER_DIM = 0.55

    def self.menu_number_ink : Color
      Theme.blend(Theme.muted, Theme.bg, MENU_NUMBER_DIM)
    end

    # `numbered` prefixes the SLOTTED labels with `N:` — the sub-tab strip's convention, and
    # the number `nav.posN` answers to: the Nth VISIBLE tab, an absolute position, so a
    # scrolled bar showing `5:History` first still sends `5` there. On by default
    # (`Settings.tab_numbers?`); Chrome reads no Settings itself, the caller passes it.
    #
    # `slots` is how many leading entries of `tabs` sit in a slot (`visible_slots`' second
    # element), defaulting to the nine the bar holds. It exists for the one strip that is
    # longer than its slots: a hidden tab jumped to rides at the far right, and painting it
    # `10:` — or worse, reusing a number a real slot already owns — would advertise a key
    # that does not reach it.
    private def self.menu_layout(rect : Rect, active_tab : Symbol, tabs : Array({Symbol, String}),
                                 intercept_count : Int32, numbered : Bool = false,
                                 slots : Int32? = nil) : {Array({Symbol, String, Rect}), Int32, Rect?, Rect}
      numbered_to = numbered_slots(slots || MAX_SLOTS)
      labels = tabs.map_with_index do |(sym, label), i|
        badge = menu_badge(sym, intercept_count)
        if numbered && i < numbered_to
          prefix = MENU_PREFIXES[i]
          badge.empty? ? prefix + label : "#{prefix}#{label}#{badge}"
        else
          badge.empty? ? label : label + badge
        end
      end
      # Columns, like strip_layout's sibling line. The catalog TABS are fixed ASCII, where
      # display_width takes its bytesize fast path and this is a no-op — but `tabs` comes from
      # the caller, and the two layout helpers share scroll_start, so they must not measure a
      # label two different ways.
      widths = labels.map { |l| Screen.display_width(l) + 2 } # one space of padding each side
      active_idx = tabs.index { |(sym, _)| sym == active_tab } || 0
      pill_w = MORE_LABEL.size + 2 # a padded pill, like a tab segment

      # THE STOP FOLLOWS THE TABS. It used to pin to the right edge, which left the row with
      # two anchors and a void between them that GREW with the terminal: 46 empty columns at
      # 160, 87 at 200, and a lone pill out at the far edge reading as a stray island. One
      # anchor instead — the stop sits just past the last tab, so the order `→` walks and the
      # order the eye reads are the same one.
      #
      # Where it lands is decided by ARITHMETIC, before anything is packed: `pack_segments`
      # lays the strip out for real, and asking it first and then re-asking it against a
      # narrower area would pack the row twice on every frame — which is the common case, not
      # the rare one, since a standard 80-column terminal cannot fit nine tabs beside the
      # stop. `full_end` is where the last segment would end with the whole row to itself
      # (each segment plus its one-column gap), so the test below is the same one the packer
      # would have answered.
      full_end = rect.x + widths.sum + tabs.size
      area = rect
      more = nil
      if full_end + STOP_GAP + pill_w <= rect.right
        more = Rect.new(full_end + STOP_GAP, rect.y, pill_w, 1)
      elsif (px = rect.right - pill_w) >= rect.x + 1
        # The strip does not fit beside it, so the stop pins to the right edge and the tabs
        # take what is left — the old geometry, and the only shape a narrow row can hold.
        # (No room even for that: no stop is drawn, and `0` still works.)
        more = Rect.new(px, rect.y, pill_w, 1)
        area = Rect.new(rect.x, rect.y, px - rect.x, 1)
      end
      segs, start, _ = pack_segments(area, tabs, labels, widths, active_idx)

      # The free run past the stop — RESERVED, not spare. Nothing draws here yet; it is where
      # a readout that is not a tab would go (or the top bar's ⌘, if the palette key ever wants
      # to sit beside the key that opens the tabs). Returned as a rect rather than left as
      # whatever is past the pill so that whoever claims it inherits the one geometry the
      # render and the hit-test already share, instead of measuring the row a second way.
      tx = more ? more.right + 1 : rect.right
      trailing = Rect.new({tx, rect.right}.min, rect.y, {rect.right - tx, 0}.max, 1)
      {segs, start, more, trailing}
    end

    # Lay the tab segments into `area`, windowed so the active one is always drawn. Returns the
    # segments, the window start (the `‹` marker's reason to exist) and the column just past
    # the last segment.
    private def self.pack_segments(area : Rect, tabs : Array({Symbol, String}),
                                   labels : Array(String), widths : Array(Int32),
                                   active_idx : Int32) : {Array({Symbol, String, Rect}), Int32, Int32}
      # Window the strip so the active segment is ALWAYS visible: on a narrow row
      # advance the start until segments [start..active] fit, so the menu scrolls
      # instead of breaking and hiding every tab from the overflow point on.
      start = scroll_start(widths, active_idx, area.w - 2)
      capacity = {tabs.size - start, {area.w, 0}.max // 3}.min
      segs = Array({Symbol, String, Rect}).new(capacity)
      x = area.x + 1
      (start...tabs.size).each do |i|
        sym = tabs[i][0]
        seg_w = widths[i]
        # Keep an oversized active tab visible, with the same clipped
        # rectangle for painting and pointer hits. Leave both pads intact.
        label = labels[i]
        if x + seg_w > area.right
          break unless i == active_idx && area.right - x >= 3
          seg_w = area.right - x
          label = Screen.fit(label, seg_w - 2)
        end
        segs << {sym, label, Rect.new(x, area.y, seg_w, 1)}
        x += seg_w + 1 # a column of breathing room between segments
      end
      {segs, start, x - 1}
    end

    # Leftmost visible segment index that keeps `active_idx` on-screen, given each
    # segment's `widths` and `avail` drawable columns (segments separated by `gap`).
    # Shared by the top tab menu + the Repeater/Notes sub-tab strips so the active tab
    # is never scrolled off into the hidden overflow.
    def self.scroll_start(widths : Array(Int32), active_idx : Int32, avail : Int32, prev_start : Int32 = 0, gap : Int32 = 1) : Int32
      window_start(widths.size, active_idx, avail, prev_start, gap) { |i| widths[i] }
    end

    private def self.window_start(count : Int32, active_idx : Int32, avail : Int32,
                                  prev_start : Int32, gap : Int32, & : Int32 -> Int32) : Int32
      return 0 if active_idx <= 0
      # Walk back from the active tab only as far as the current window.
      # A distant jump used to sum a shrinking prefix at every step.
      floor = prev_start.clamp(0, active_idx)
      start = active_idx
      used = (yield start).to_i64
      while start > floor
        extra = (yield start - 1).to_i64 + gap
        return start if used + extra > avail
        used += extra
        start -= 1
      end
      return 0 if start == 0
      # Reclaim space to the left only once the entire tail fits.
      (active_idx + 1...count).each do |i|
        used += (yield i).to_i64 + gap
        return start if used > avail
      end
      while start > 0
        used += (yield start - 1).to_i64 + gap
        break if used > avail
        start -= 1
      end
      start
    end

    # A windowed horizontal sub-tab strip (Repeater / Notes / Fuzzer / …). The active chip
    # fills a gold pill (mirroring the main tab bar): a bright FOCUS_GOLD pill with auto-
    # contrast ink when the strip holds focus, else a calmer receded gold (FOCUS_GOLD blended
    # 70% over the canvas) with TEXT_BRIGHT ink — a definite gold both ways, a step below the
    # focus pill, so the active session reads clearly while the strip is unfocused (the common
    # case, editing the body) rather than fading into a faint grey band. Inactive chips are
    # unfilled with a leading "N:" index dimmed (MUTED), a plain TEXT label, and a trailing
    # " #tag" run tinted (SYN_HEADER) so the eye lands on the label. `‹` / `›` flag overflow.
    # `hidden` (Repeater's tag filter) drops those absolute chip indices from the strip —
    # they keep their absolute number, so the visible chips read with gaps (2, 5, 7).
    # `marked` chips wear the `▌` bar below (and, when inactive, a SELECTION_DIM band).
    # `▌` on a marked chip (#683) — the same glyph History, Issues, Intercept, the Sitemap
    # and the project picker paint in their own left gutter, against the thinner `▎` those
    # lists use for the cursor. It goes in the chip's LEADING PAD COLUMN, which every chip
    # already has and no ink ever reaches (widths are `display_width + 2` and the label
    # starts at `seg.x + 1`), so a mark costs no columns and `strip_layout` — and with it
    # every click hit-test — is untouched. That it changes the chip's SHAPE rather than only
    # its colour is what makes a mark catchable at the edge of vision on a wide strip.
    #
    # `bg` is the surface the strip sits on: the canvas for a tab body, `Theme.panel` inside a
    # card (the Preferences modal). Every cell the strip paints that is not a pill takes it —
    # inactive labels, the `‹` / `›` markers, and the base the receded gold is blended over. A
    # hardcoded canvas colour there drew a black band hugging each label inside the lifted
    # card, flush to the text with no padding.
    MARK = '▌'

    def self.render_tab_strip(screen : Screen, rect : Rect, labels : Array(String),
                              active : Int32, focused : Bool, prev_start : Int32 = 0,
                              hidden : Set(Int32)? = nil, *,
                              marked : Set(Int32)? = nil, bg : Color = Theme.bg) : Int32
      return prev_start if rect.empty? || labels.empty?
      active = active.clamp(0, labels.size - 1)
      segs, start, last, vis_last = strip_layout(rect, labels, active, prev_start, hidden)
      segs.each do |(i, label, seg)|
        # Every draw is clipped to the chip's own interior. With widths in columns the label
        # fits exactly, so nothing truncates today — but an unclipped `screen.text` is bounded
        # by the SCREEN, not the pill, which is what let a mismeasured label bleed into its
        # neighbour silently. Binding the ink to `seg` makes render structurally unable to
        # paint outside the rect the hit-test hands back.
        ink_end = seg.right - 1 # exclusive: the trailing pad column, which ink never reaches
        mark = marked.try(&.includes?(i)) || false
        if i == active
          paint_active_chip(screen, seg, label, ink_end, focused, mark, bg)
        else
          paint_inactive_chip(screen, seg, label, ink_end, mark, bg)
        end
      end
      screen.cell(rect.x, rect.y, '‹', Theme.muted, bg) if start > 0
      screen.cell(rect.right - 1, rect.y, '›', Theme.muted, bg) if last < vis_last
      start
    end

    # Use the strip's index, tag, status and selection styling. Reserve the
    # right edge for a marked answer even when a long tag would push it out.
    def self.render_sidebar_row(screen : Screen, row : Rect, label : String, active : Bool, focused : Bool, marked : Bool) : Nil
      num, tags = chip_zones(label)
      cut = chip_status_start(label)
      status = label[cut..]
      prefix = label[0, num]
      room = row.w - 2 - Screen.display_width(prefix) - Screen.display_width(status)
      tag = clip_name(label[tags...cut], (room // 3).clamp(1, 12))
      text = prefix + clip_name(label[num...tags], {room - Screen.display_width(tag), 1}.max) + tag
      unless status.empty?
        text += " " * {row.w - 2 - Screen.display_width(text) - Screen.display_width(status), 0}.max + status
      end
      if active
        paint_active_chip(screen, row, text, row.right - 1, focused, marked, Theme.panel)
      else
        paint_inactive_chip(screen, row, text, row.right - 1, marked, Theme.panel)
      end
    end

    # The active chip: a filled pill — bright FOCUS_GOLD with auto-contrast ink while the strip
    # holds focus, else a calmer receded gold (FOCUS_GOLD 70% over the canvas) with TEXT_BRIGHT
    # ink: still unmistakably a gold chip, a step below the focus pill, never the near-invisible
    # ACCENT_BG grey band. ACTIVE wins the band; a mark rides it in the pill's own ink — the
    # `Theme.accent` the inactive arm uses would be a second colour sitting in a filled gold
    # pill, reading as a gap in it.
    private def self.paint_active_chip(screen : Screen, seg : Rect, label : String, ink_end : Int32,
                                       focused : Bool, mark : Bool, base : Color) : Nil
      if focused
        bg = Theme.focus_gold
        ink = Theme.ink_on(bg)
      else
        bg = Theme.blend(Theme.focus_gold, base, SUBTAB_DIM_GOLD)
        ink = Theme.text_bright
      end
      screen.fill(seg, bg)
      screen.cell(seg.x, seg.y, MARK, ink, bg) if mark
      cut = chip_status_start(label)
      label = "#{label[0, cut]} #{label[cut + 1..]}" if cut < label.size
      screen.text(seg.x + 1, seg.y, label, ink, bg, Attribute::Bold, width: ink_end - (seg.x + 1))
    end

    # An inactive chip: unfilled, its three label zones tinted (`chip_zones`). The bg is a
    # LOCAL rather than `base` spelled four times: a marked chip fills the selection band
    # first, and text painted on the strip's surface colour would erase the band it was just
    # given — the shape #442's row renderers already avoid.
    private def self.paint_inactive_chip(screen : Screen, seg : Rect, label : String, ink_end : Int32,
                                         mark : Bool, base : Color) : Nil
      bg = mark ? Theme.selection_dim : base
      screen.fill(seg, bg) if mark
      screen.cell(seg.x, seg.y, MARK, Theme.accent, bg) if mark
      num_end, tag_start = chip_zones(label)
      # A name can begin with a combining mark attached to the colon.
      num_end = Screen.cluster_end(label, num_end)
      x = seg.x + 1
      x = screen.text(x, seg.y, label[0, num_end], Theme.muted, bg, width: ink_end - x) if num_end > 0
      x = screen.text(x, seg.y, label[num_end...tag_start], mark ? Theme.text_bright : Theme.text, bg, width: ink_end - x)
      return if tag_start >= label.size
      status_start = chip_status_start(label)
      x = screen.text(x, seg.y, label[tag_start...status_start], Theme.syn_header, bg, width: ink_end - x) if tag_start < status_start
      return if status_start >= label.size
      status = label[status_start + 1..]
      screen.text(x + 1, seg.y, status, chip_status_color(status), bg, width: ink_end - x - 1)
    end

    # What separates a chip's name from the status it ends in (a Repeater sub-tab's answer). The
    # strip draws it as a blank, `1:login 200`; it is a character of its own so that a name like
    # `fix 404` is never read as one.
    CHIP_STATUS_SEP = '␠'

    # Where a chip label's status starts, its separator included; the label's size when it has none.
    def self.chip_status_start(label : String) : Int32
      at = label.rindex(CHIP_STATUS_SEP)
      at && at < label.size - 1 && !label[at..].includes?(' ') ? at : label.size
    end

    private def self.chip_status_color(status : String) : Color
      case status
      when "err" then Theme.red
      when "ok"  then Theme.green
      else            Theme.status_color(status.to_i?)
      end
    end

    # Split a chip label into its coloured zones — {num_end, tag_start}:
    #   * a leading "N:" index run (num_end; 0 when absent — Help's fixed labels),
    #   * a maximal trailing run of " #token" tag groups (tag_start; label size when
    #     none). The run must reach the end, so a Notes first line like "fix #42 now"
    #     keeps its plain colour; a title ending exactly in " #word" is the rare residual.
    #     A trailing status (`CHIP_STATUS_SEP`) belongs to this zone: clipping keeps it.
    # Display-only: label widths are untouched, so the click hit-test never drifts.
    #
    # Public for the `num_end` half alone: the sub-tab picker draws its own index column, so
    # it strips the same "N:" run off a chip label before showing it. That run has exactly
    # one definition and this is it — re-deriving it next to the new caller is the shape
    # AGENTS.md names as a trap.
    def self.chip_zones(label : String) : {Int32, Int32}
      num_end = number_prefix(label)
      ts = chip_status_start(label)
      while (sp = label.rindex(' ', ts - 1)) && sp >= num_end
        break unless ts - sp >= 3 && label[sp + 1] == '#' # " #token", token ≥ 1 char, no inner space
        ts = sp
      end
      {num_end, ts}
    end

    # Pure: the visible sub-tab chips — {index, cell rect} — computed IDENTICALLY to
    # render_tab_strip (shares strip_layout) so a click hit-test can't drift. Used by
    # the Repeater/Notes sub-tab strips. Each `index` is the ABSOLUTE chip index, even
    # when `hidden` filters intervening chips out.
    def self.strip_segments(rect : Rect, labels : Array(String), active : Int32,
                            prev_start : Int32 = 0, hidden : Set(Int32)? = nil) : Array({Int32, Rect})
      return [] of {Int32, Rect} if rect.empty? || labels.empty?
      strip_layout(rect, labels, active.clamp(0, labels.size - 1), prev_start, hidden)[0].map { |(i, _, seg)| {i, seg} }
    end

    # The single source of sub-tab-chip geometry: each visible chip's {index, label,
    # rect} plus the window `start` / `last` position and the last visible position
    # (so render can flag the ‹ / › overflow markers). `hidden` chips are excluded
    # from layout entirely but retain their absolute index in the segment tuple.
    # Reserves a column each edge (the `> rect.right - 1` break) for the markers.
    private def self.strip_layout(rect : Rect, labels : Array(String), active : Int32,
                                  prev_start : Int32 = 0, hidden : Set(Int32)? = nil) : {Array({Int32, String, Rect}), Int32, Int32, Int32}
      segs = [] of {Int32, String, Rect}
      # The absolute indices actually shown, in order (filtered chips skipped).
      visible = visible_indices(labels.size, hidden)
      return {segs, 0, -1, -1} if visible && visible.empty?
      labels = visible.map { |i| labels[i] } if visible
      # DISPLAY width, not `String#size` — the same reason chips_width states below. A chip
      # label is user data (a Repeater session name or CJK path, a Notes first line), and
      # `screen.text` advances by COLUMNS: measuring in characters makes every wide-glyph chip
      # narrower than the cells it paints. Render and the hit-test both read this layout, so
      # they would agree with each other and disagree with the screen — a click on the visible
      # tail of one chip landing on the next. `x`, `rect.right` and scroll_start's `avail` were
      # always columns; they were merely being fed character counts.
      avail = {rect.w - 2, 0}.max
      budget = chip_name_budget(labels, avail)
      # Window over the VISIBLE positions so the active chip stays on-screen; reserve a
      # column on each edge for the ‹ / › overflow markers.
      apos = visible ? (visible.index(active) || 0) : active
      start = window_start(labels.size, apos, avail, prev_start, 2) do |i|
        strip_chip_width(budget ? clip_chip_name(labels[i], budget) : labels[i])
      end
      x = rect.x + 1
      last = start - 1
      (start...labels.size).each do |pos|
        label = budget ? clip_chip_name(labels[pos], budget) : labels[pos]
        seg_w = strip_chip_width(label)
        # A first chip wider than the whole strip (a long CJK session name on a narrow pane)
        # is clipped rather than dropped: `scroll_start` parked the window on it, so dropping
        # it left the strip with no active chip and nothing to click.
        seg_w = {seg_w, rect.right - 1 - x}.min if segs.empty?
        break if seg_w < 3 || x + seg_w > rect.right - 1 # leave the last column for the › marker
        segs << {visible ? visible[pos] : pos, label, Rect.new(x, rect.y, seg_w, 1)}
        x += seg_w + 2 # two columns of breathing room between chips
        last = pos
      end
      {segs, start, last, labels.size - 1}
    end

    # Keep absolute indices for clicks. Without a filter the position
    # already is the absolute index, so the strip needs no mapping.
    private def self.visible_indices(size : Int32, hidden : Set(Int32)?) : Array(Int32)?
      return nil if hidden.nil? || hidden.empty?
      (0...size).reject { |i| hidden.includes?(i) }
    end

    # The longest sub-tab name a strip label builder hands over (`N:` and ` #tags` aside).
    # The strip, not the builder, decides how much of it shows: a builder cannot see the width.
    SUBTAB_LABEL_MAX = 40

    # The name columns every chip keeps before the strip scrolls instead of clipping further.
    SUBTAB_NAME_FLOOR = 16

    # Clip each name zone (between the index and tags) to a single
    # shared column budget — the widest that lets every visible chip fit in `avail`, never
    # under SUBTAB_NAME_FLOOR. A strip with room shows whole names; a crowded one clips them
    # all alike, then scrolls. Binary search: the strip is laid out several times a frame.
    private def self.chip_name_budget(labels : Array(String), avail : Int32) : Int32?
      lo = SUBTAB_NAME_FLOOR
      # Each segment needs at least three cells and each gap two. Once
      # even that cannot fit, no trial width can avoid scrolling.
      return lo if labels.size.to_i64 * 5 - 2 > avail
      return nil if strip_fits?(labels, avail)
      hi = labels.max_of { |label| name_cols(label) } - 1
      return lo if hi <= lo
      while lo < hi
        mid = (lo + hi + 1) // 2
        strip_fits?(labels, avail, mid) ? (lo = mid) : (hi = mid - 1)
      end
      lo
    end

    # A blank name still needs a selectable interior cell. A two-cell
    # segment would stop the packer and hide every tab after it.
    private def self.strip_chip_width(label : String) : Int32
      {Screen.display_width(label), 1}.max + 2
    end

    private def self.strip_fits?(labels : Array(String), avail : Int32, budget : Int32? = nil) : Bool
      remaining = avail - 2 * (labels.size - 1)
      labels.each do |label|
        remaining -= strip_chip_width(budget ? clip_chip_name(label, budget) : label)
        return false if remaining < 0
      end
      true
    end

    private def self.name_cols(label : String) : Int32
      num_end, tag_start = chip_zones(label)
      Screen.display_width(label[num_end...tag_start])
    end

    # `label` with its name zone cut to `budget` columns and ended in `…`; index and tags kept.
    private def self.clip_chip_name(label : String, budget : Int32) : String
      num_end, tag_start = chip_zones(label)
      name = label[num_end...tag_start]
      return label if Screen.display_width(name) <= budget
      "#{label[0, num_end]}#{clip_name(name, budget)}#{label[tag_start..]}"
    end

    # A request target can be a payload of any length, and a label is built every frame.
    CLIP_KEEP = 256

    # `name` in at most `cols` columns, ending in `…` when it was cut. A name shaped like a
    # request line (`GET /api/v1/orgs/acme/members`, what a tab is called until it is renamed)
    # is cut in the MIDDLE: the tabs open on one API share their head and differ at the end.
    def self.clip_name(name : String, cols : Int32) : String
      name = "#{name[0, CLIP_KEEP]}…#{name[-CLIP_KEEP..]}" if name.size > CLIP_KEEP * 2 + 1
      total = Screen.draw_width(name)
      return name if total <= cols
      room = {cols - 1, 0}.max
      tail = request_tail(name, total, room)
      # A label builder's cut is cut again by the strip: one `…` stands for both.
      head = name[0, Screen.column_for(name, room - Screen.draw_width(tail))].rchop('…')
      "#{head}…#{tail}"
    end

    # The end a clipped request-line name keeps: its last path segment with any query, or half
    # the room when that is too long. The method and a column of the path always stay ahead of
    # it; "" when there is no room for that, or when `name` is no request line.
    private def self.request_tail(name : String, total : Int32, room : Int32) : String
      path = request_path_start(name) || return ""
      most = room - path - 1
      path_end = name.index('?', path) || name.size
      slash = name.rindex('/', {path_end - 2, 0}.max) # -2: past a trailing slash
      if slash && slash > path
        tail = name[slash..]
        return tail if Screen.draw_width(tail) <= most
      end
      keep = room // 2
      return "" if keep > most
      start = Screen.column_for(name, total - keep)
      start = Screen.cluster_end(name, start + 1) if Screen.draw_width(name[start..]) > keep
      name[start..]
    end

    # Where the target starts in a `METHOD target` name, or nil for any other. By characters,
    # not a Regex: the bytes are the operator's and need not be UTF-8.
    private def self.request_path_start(name : String) : Int32?
      space = name.index(' ') || return nil
      return nil if space == 0 || name.index(' ', space + 1) || !name.index('/', space + 1)
      space + 1 if name[0, space].each_char.all? { |c| c.ascii_uppercase? || c == '-' }
    end

    # The header hairline (row 1) under the logo row, above the tab menu.
    def self.render_rule(screen : Screen, rect : Rect) : Nil
      return if rect.empty?
      screen.hline(rect.x, rect.y, rect.w, fg: Theme.border, bg: Theme.bg)
    end

    # Renders a right-aligned run of colored chips with dim `·` separators.
    # `min_x` is a left floor the chips never cross (so a left-side badge stays
    # intact at narrow widths); each draw is clipped to `rect.right` so an
    # over-wide chip row truncates with an ellipsis instead of bleeding past it.
    private def self.render_chips(screen : Screen, rect : Rect,
                                  chips : Array(Chip), bg : Color = Theme.panel,
                                  min_x : Int32? = nil) : Nil
      return if chips.empty?
      x = {rect.right - chips_width(chips) - 1, min_x || rect.x}.max
      chips.each_with_index do |chip, i|
        break if x >= rect.right
        x = screen.text(x, rect.y, chip.label, chip.color, bg, width: {rect.right - x, 1}.max)
        if i < chips.size - 1 && x < rect.right
          x = screen.text(x, rect.y, " · ", Theme.muted, bg, width: {rect.right - x, 1}.max)
        end
      end
    end

    # Total drawn width. Uses DISPLAY width, not `String#size`: the bar carries non-ASCII
    # glyphs (`⌘`, `⚙`, the listen dot) whose codepoint count and column count can differ,
    # and `screen.text` advances by display width — measuring any other way would drift the
    # right-anchor (and every hit rect with it) by a cell per wide glyph.
    private def self.chips_width(chips : Array(Chip)) : Int32
      chips.sum(&.width) + 3 * {chips.size - 1, 0}.max
    end

    # The numeric prefix is ASCII, so its byte and character offsets agree.
    private def self.number_prefix(label : String) : Int32
      i = 0
      while i < label.bytesize && label.byte_at(i).unsafe_chr.ascii_number?
        i += 1
      end
      i > 0 && i < label.bytesize && label.byte_at(i) == ':'.ord ? i + 1 : 0
    end

    # Inline badge for the held-intercept count — the one hot state worth flagging
    # on the tab bar (pending requests await a decision). Other tabs carry no count.
    private def self.menu_badge(sym : Symbol, intercept_count : Int32) : String
      return "(#{intercept_count})" if sym == :intercept && intercept_count > 0
      ""
    end

    # Notices may contain arbitrary names and key-like text. Fit them as prose.
    record Notice, text : String do
      def width(limit : Int32) : Int32
        Screen.draw_width_upto(text, limit)
      end

      def required_width : Int32
        {width(12), 12}.min
      end
    end

    alias StatusContent = String | HintRow | Notice

    # Bottom row: a focus-area badge (far left) + contextual key hints + optional right-hand
    # chips (background activity, then gori's own CPU/MEM readout). The badge — TABS / BODY /
    # an overlay name — is a lifted chip so the user always knows which region the keys drive.
    # (The notification unread badge lives on the top bar, next to scope; capture on/off/failing
    # rides the top bar's listen chip; upstream TLS verification is now a settings:network
    # toggle, not a status chip.)
    def self.render_status(screen : Screen, rect : Rect, *, focus : String, hints : StatusContent,
                           activity : {String, Color}? = nil, resource : String? = nil,
                           time : String? = nil, companion : Mascot::Frame? = nil, live : Bool = false) : Nil
      screen.fill(rect, Theme.panel)
      chips = status_chips(activity: activity, resource: resource, time: time, companion: companion, live: live)
      badge, hint_x, chips, tight = status_layout(rect, focus, hints, chips)
      unless badge.empty?
        label = tight ? badge : " #{badge} "
        screen.text(rect.x, rect.y, label, Theme.text_bright, Theme.elevated, Attribute::Bold, width: rect.w)
      end
      hint_w = tight ? rect.right - hint_x : status_hint_room(rect, hint_x, chips)
      if hints.is_a?(HintRow)
        hints.draw(screen, hint_x, rect.y, hint_w)
      else
        screen.text(hint_x, rect.y, fit_hints(hints, hint_w), Theme.muted, Theme.panel, width: hint_w)
      end
      # Floor the chips at the hint start so they can never overwrite the badge.
      render_chips(screen, rect, chips, min_x: hint_x)
      # The companion chip is the one chip that is not a single colour — its rim, lashes, pupils
      # and mouth carry different tones. render_chips has already laid it out (and reserved
      # its width) as a flat label; overdraw those same cells from the SAME layout pass, so
      # the two can't disagree about where it sits. Her plate is Theme.panel, not the
      # canvas — the bar is a lifted band.
      if frame = companion
        each_chip_rect(rect, chips, hint_x) do |chip, box|
          next unless chip.tag == :companion
          break if box.right > rect.right
          Mascot.draw_row(screen, box.x, box.y, frame, Mascot.palette(frame.mood, Theme.panel))
          break
        end
      end
    end

    # The passive readouts give their room to the key hints before any hint is dropped: a
    # beginner needs `^P palette` more than gori's own CPU figure. Meter first, then the clock;
    # keep the activity and companion unless a required choice would disappear.
    YIELDING_CHIPS = {:resource, :time}

    # Rendering and mouse hit testing must use the same badge and chip positions.
    private def self.status_layout(rect : Rect, focus : String, hints : StatusContent, chips : Array(Chip))
      hint_x = status_hint_x(rect, focus)
      chips = yield_chips(chips, hints, rect, hint_x)
      return {focus, hint_x, chips, false} if hints.is_a?(String)
      room = status_hint_room(rect, hint_x, chips)
      if hints.is_a?(HintRow) && hints.preferred_width > room
        if compact = navigation_layout(rect, focus, chips, hints.preferred_width)
          return compact
        end
      end
      required = hints.required_width
      return {focus, hint_x, chips, false} if required <= room

      # Preserve the mode, then trim long dialog titles by terminal cells.
      # Budget the badge from the same padding as the drawing path.
      if focus.ends_with?(" · READ") || focus.ends_with?(" · INS")
        focus = focus.rpartition(" · ")[2]
      end
      budget = status_hint_room(rect, status_hint_x(rect, ""), [] of Chip) - required
      chips = compact_status_chips(chips, budget - {Screen.draw_width(focus), 6}.min)
      focus = Screen.fit(focus, {budget - chips_width(chips), 4}.max)
      {focus, status_hint_x(rect, focus), chips, false}
    end

    # Reclaim the companion's space for a complete action only when
    # doing so helps. Keep live and background status in the budget.
    private def self.navigation_layout(rect : Rect, focus : String, chips : Array(Chip), wanted : Int32)
      # Keep the original available if compact navigation cannot fit.
      chips = chips.reject { |c| c.tag == :companion } if chips.any? { |c| c.tag == :companion }
      x = status_hint_x(rect, focus)
      return {focus, x, chips, false} if wanted <= status_hint_room(rect, x, chips)

      # Keep the mode. At minimum width ASCII may need every remaining
      # cell for a line such as READ Enter:Edit Space:Menu Esc:Strip.
      badge = case focus
              when "BODY", "SUBTABS", "TABS" then ""
              when "READ", "INS"             then focus
              else
                return unless focus.ends_with?(" · READ") || focus.ends_with?(" · INS")
                focus.rpartition(" · ")[2]
              end
      x = badge.empty? ? rect.x : status_hint_x(rect, badge)
      return {badge, x, chips, false} if wanted <= status_hint_room(rect, x, chips)
      return unless chips.empty?
      x = badge.empty? ? rect.x : rect.x + badge.size + 1
      {badge, x, chips, true} if wanted <= rect.right - x
    end

    private def self.compact_status_chips(chips : Array(Chip), budget : Int32) : Array(Chip)
      return chips if chips_width(chips) <= budget
      # The first glyph is the running/paused indicator.
      chips.map! do |chip|
        chip.tag == :activity ? Chip.new(:activity, chip.label[0, 1], chip.color) : chip
      end
      return chips if chips_width(chips) <= budget
      chips.reject! { |chip| chip.tag == :companion }
      # With LIVE already visible, even a one-cell activity indicator
      # plus its separator can crowd out both edit-conflict choices.
      return chips if chips_width(chips) <= budget || !chips.any? { |chip| chip.tag == :ws_live }
      chips.reject! { |chip| chip.tag == :activity }
      chips
    end

    private def self.yield_chips(chips : Array(Chip), hints : StatusContent, rect : Rect, hint_x : Int32) : Array(Chip)
      width = case hints
              in String  then Screen.draw_width_upto(hints, rect.w)
              in Notice  then hints.width(rect.w)
              in HintRow then hints.width
              end
      YIELDING_CHIPS.each do |tag|
        break if width <= status_hint_room(rect, hint_x, chips)
        chips.reject! { |c| c.tag == tag }
      end
      chips
    end

    private def self.status_hint_room(rect : Rect, hint_x : Int32, chips : Array(Chip)) : Int32
      {rect.right - hint_x - chips_width(chips) - 2, 0}.max
    end

    # Keep the longest prefix of whole clauses, including the ellipsis.
    # With a single long clause, truncate at a grapheme boundary.
    def self.fit_hints(notice : Notice, width : Int32) : String
      return "" if width <= 0
      return notice.text if notice.width(width + 1) <= width
      sep = " · "
      start = 0
      remaining = width - 2
      while ending = notice.text.byte_index(sep, start)
        part = notice.text.byte_slice(start, ending - start)
        cost = Screen.draw_width_upto(part, remaining + 1)
        break if cost > remaining
        start = ending + sep.bytesize
        remaining -= cost + 3
        break if remaining < 0
      end
      return Screen.fit(notice.text, width) if start.zero?
      "#{notice.text.byte_slice(0, start - sep.bytesize)} …"
    end

    def self.fit_hints(text : String, width : Int32) : String
      fit_hints(Notice.new(text), width)
    end

    # Where the hint text starts, which is also the floor the chip run may not cross.
    # Shared by render_status and status_bar_chip_at, so the two cannot disagree about the
    # run's left edge — and with it about which cells a chip occupies.
    private def self.status_hint_x(rect : Rect, focus : String) : Int32
      rect.x + Screen.draw_width(" #{focus} ") + 1
    end

    # Hit-test the status row's chips. Mirrors top_bar_chip_at, and for the same reason the
    # chips carry a `tag`: render and hit-test read ONE ordered source, so a chip cannot be
    # drawn in cells the pointer misses. Takes `focus` because the focus badge is what
    # pushes the hint start, and the hint start is the run's floor; `hints` because an
    # overflowing hint makes the readouts yield (yield_chips), which changes the run.
    def self.status_bar_chip_at(rect : Rect, mx : Int32, my : Int32, *, focus : String, hints : StatusContent,
                                activity : {String, Color}? = nil, resource : String? = nil,
                                time : String? = nil, companion : Mascot::Frame? = nil, live : Bool = false) : Symbol?
      return nil unless rect.contains?(mx, my)
      chips = status_chips(activity: activity, resource: resource, time: time, companion: companion, live: live)
      _, hint_x, chips, _ = status_layout(rect, focus, hints, chips)
      each_chip_rect(rect, chips, hint_x) do |chip, box|
        return chip.tag if chip.clickable? && box.contains?(mx, my)
      end
      nil
    end

    # The optional dedicated statusline row (below the status bar) — draws a user
    # script's stdout, already split into ANSI-coloured segments. A nil fg/bg (the
    # script used the terminal default, or reset) resolves to the theme's own colours.
    # The whole row is filled with the canvas bg first so an unclosed colour or a short
    # line can't leave stale cells. Fit the entire line before applying its colours.
    #
    # `failed` says the row is GORI's marker — "⋯ (exit 127)", "⋯ (timed out)" — rather
    # than anything the script printed, and it changes only the default ink: yellow, the
    # caution role, instead of body text. Without it the two are one row of identical
    # grey, so "your command is not running" looks exactly like "your command said this",
    # and an operator reads a broken statusline as a working one reporting bad news. Only
    # the DEFAULT moves: a marker carries no SGR of its own, so nothing here can be
    # overridden by a script — and a script that prints escape codes still owns its colours.
    def self.render_statusline(screen : Screen, rect : Rect, segments : Array(Ansi::Segment),
                               *, failed : Bool = false) : Nil
      return if rect.empty?
      screen.fill(rect, Theme.bg)
      ink = failed ? Theme.yellow : Theme.text
      x = rect.x + 1
      room = rect.right - x
      return if room <= 0 || segments.empty?
      if segments.size == 1
        seg = segments.first
        screen.text(x, rect.y, seg.text, seg.fg || ink, seg.bg || Theme.bg, seg.attr, width: room)
        return
      end

      return if paint_ascii_statusline(screen, x, rect.y, room, segments, ink)

      # An SGR change can be inside a grapheme. Use the style of its
      # first byte and advance across all runs it consumed. Clipping a
      # run at a time could also append unrelated text after an ellipsis.
      line = segments.join(&.text)
      index = start = 0
      boundary = segments.first.text.bytesize
      Screen.each_measured_grapheme(Screen.fit(line, room)) do |glyph, width, stop|
        while start >= boundary
          index += 1
          boundary += segments[index].text.bytesize
        end
        seg = segments[index]
        screen.cell(x, rect.y, glyph, seg.fg || ink, seg.bg || Theme.bg, seg.attr)
        x += {width, 1}.max
        start = stop
      end
    end

    # Check one byte beyond the viewport across style runs. A combining
    # mark at that boundary must still join the preceding character.
    private def self.paint_ascii_statusline(screen : Screen, x : Int32, y : Int32, room : Int32,
                                            segments : Array(Ansi::Segment), ink : Color) : Bool
      left = room
      segments.each do |seg|
        return false unless Screen.printable_prefix?(seg.text, left)
        left -= seg.text.bytesize
        break if left < 0
      end

      truncate = left < 0 && room > 1
      remaining = room
      segments.each do |seg|
        count = {remaining, seg.text.bytesize}.min
        count.times do |i|
          glyph = truncate && remaining == 1 ? '…' : seg.text.byte_at(i).unsafe_chr
          screen.cell(x, y, glyph, seg.fg || ink, seg.bg || Theme.bg, seg.attr)
          x += 1
          remaining -= 1
        end
        break if remaining == 0
      end
      true
    end

    # The right-aligned status chips, TAGGED so render and (were there a clickable
    # chip here) a hit-test would share one ordered source. Ordered least-stable first, so
    # the fixed-width chips anchor the right edge and the transient activity chip shifts
    # only what is to its right. The resource readout is NOT fixed-width — `human_bytes`
    # grows on a digit or GiB boundary (see Resource#format) — so it cannot hold that
    # anchor; it sits left of the clock. Activity and resource render in `muted`: passive
    # readouts, not states the operator must act on.
    private def self.status_chips(*, activity : {String, Color}?, resource : String? = nil,
                                  time : String? = nil, companion : Mascot::Frame? = nil,
                                  live : Bool = false) : Array(Chip)
      chips = Array(Chip).new(5)
      # A live WebSocket session on the focused Repeater tab. Leftmost and transient (comes and
      # goes with the socket), so its appearance shifts only itself, never the anchored chips.
      chips << Chip.new(:ws_live, "● LIVE", Theme.green) if live
      chips << Chip.new(:activity, activity[0], activity[1]) if activity
      chips << Chip.new(:resource, resource, Theme.muted) if resource
      # The clock moved off the top bar so that row can be read as "everything here is
      # pressable" — a wall clock never is. Fixed-width (%I:%M %p is always 8 cells), so it
      # never shifts the chips to its left.
      chips << Chip.new(:time, time, Theme.muted) if time
      # Miss Ring rides last, past the clock, so she reads as sitting ON the edge of the
      # bar rather than wedged into the readouts. That only works because she is fixed at
      # Mascot::BAR_W whatever her face is doing (a spec pins it across every pose, wink
      # and face repertoire) — a chip that breathed out here would drag the entire row with
      # it on every blink. The colour is a placeholder: render_status overdraws these cells
      # per-role once the layout is known.
      # CLICKABLE: she is the notification ring's face — her bubble is the newest note — so
      # pressing her opens the ring, the same overlay the top bar's unread chip opens.
      chips << Chip.new(:companion, Mascot.bar_label(companion), Theme.focus_gold, clickable: true) if companion
      chips
    end

    # The drawn rect of each chip, computed IDENTICALLY to render_chips' x-advance, so a
    # hit-test maps to the same cells.
    private def self.each_chip_rect(rect : Rect, chips : Array(Chip), min_x : Int32, &) : Nil
      x = {rect.right - chips_width(chips) - 1, min_x}.max
      chips.each do |chip|
        yield chip, Rect.new(x, rect.y, chip.width, 1)
        x += chip.width + 3 # the " · " separator
      end
    end
  end
end
