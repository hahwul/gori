require "./empty_guidance"
require "./screen"
require "./theme"
require "./brand"
require "./shortcut"
require "../ql"
require "./viewport"

module Gori::Tui
  # The Help tab: a scrollable keyboard + mouse cheat-sheet, a QL reference, and an About page.
  # Read-only — ↑/↓ (or the wheel) scroll; there's nothing to select. When constructed with a
  # registry, rebindable rows resolve their key column through Hotkeys (same path
  # as the command palette) so a rebind is reflected here.
  class HelpView
    # One rendered line: a section :head, a key/desc :item, or a blank :gap.
    # Help and the popup share KEY_W. Fit once per binding change so
    # scrolling doesn't measure every non-ASCII legend on every frame.
    record Row, kind : Symbol, a : String, b : String, shortcut : Shortcut? = nil, key_label : String? = nil, lookup : Lookup? = nil

    # Left key column width + gap before the description. Long enough for labels like
    # "palette / Settings" / "Key Bindings" so they don't run into the desc text.
    KEY_W   = 20
    KEY_GAP =  2

    # `verb_id` non-nil ⇒ the WHOLE key column is that verb's effective chord. A row naming
    # more than one chord — `^R · ^X` run/stop, a tab's summary line — spells each as a
    # `{verb.id}` token instead, in either column; `shortcut_rows` expands them through the
    # same keymap (Hotkeys.expand). The `verb_id` form is kept for the single-chord rows
    # because it also carries the fallback the registry-less render prints.
    record Item, key : String, desc : String, verb_id : String? = nil, read_copy : String? = nil,
      aliases : Array(String)? = nil do
      # Optional READ motions have no fallback key. Show them only when
      # the current keyset or a saved binding actually supplies one.
      def visible?(registry) : Bool
        return true unless key.empty?
        !!(registry && (id = verb_id) && Hotkeys.binding_for(registry, id))
      end
    end

    # {section title, items} — the source of the rendered rows.
    SECTIONS = [
      {"GLOBAL", [
        Item.new("^key · ⇧key · ⌥key", "Ctrl+key · Shift+key · Alt/Option+key"),
        Item.new("Space", "show actions for this pane"),
        Item.new("^P", "command palette · find an action by name (or click ⌘)", "app.palette"),
        Item.new("?", "show shortcuts for the current tab · ? again opens Help", "help.hotkeys"),
        Item.new("/", "in Help, search by tab name, key or action"),
        # The family's bare key (`Verb::Family#chord`, #1295): no `space` needed on a tab that sends flows.
        # Read from History's opener, so a user who put a Global verb on `>` (which then wins it,
        # `Keymap.global_claims`) is shown `space → >` instead of a bare key that is not this.
        Item.new(">", "send flow to… card, where the tab has one", "send-flow.open.body"),
        Item.new("⇧Z", "display… card, where the tab has one", "display.open.body"),
        Item.new("⇧P", "protocol… card (Repeater, Fuzzer)", "protocol.open.repeater"),
        # The three Global letters fire from the tab bar and as a body's fallback; a tab that
        # binds the letter itself (Probe's `c` dismiss, Evidence's `i` issue) answers it in its
        # body instead (DESIGN.md §7, 2026-09-26). Said once on its own row: on each of the
        # three it pushed `click scope:on(N)` past the popup's 49 columns at 80×24.
        Item.new("c", "toggle capture", "capture.toggle"),
        Item.new("i", "toggle intercept", "intercept.toggle"),
        Item.new("s", "toggle scope lens (or click scope:on(N))", "scope.toggle-lens"),
        Item.new("{capture.toggle} · {intercept.toggle} · {scope.toggle-lens}", "a tab binding the letter answers it in its body"),
        Item.new("^P →", "Match & Replace — open the Rewriter tab", "rules.edit"),
        Item.new("^P →", "Notifications — a opens linked Activity, e filters alerts, j shows jobs", "app.notifications"),
        Item.new("^, / ⚙", "Settings · ^F searches all groups (also ^P → Settings)", "settings.open", aliases: %w[preferences]),
        Item.new("^B", "reveal whitespace (·→␍␊)", "view.reveal-ws"),
        Item.new("^D / ^C ×2", "quit gori"),
        Item.new("q", "back to projects (on the tab bar)"),
        Item.new("^P →", "Go to Help — this tab, with its Query and About pages", "tab.help"),
        Item.new("^P →", "Query language reference — the Query page as a popup (also `?` on an empty filter bar)", "help.query"),
        Item.new("^P →", "Guided tour — a mock UI, then back here (also `gori tutorial`)", "help.tour"),
        Item.new("Key Bindings", "rebind shortcuts (^P → Settings: Key Bindings)", aliases: %w[hotkeys keybindings]),
        Item.new("gori wizard", "re-run the first-run setup (bind · theme · Miss Ring) from a shell"),
      ]},
      {"TABS & FOCUS", [
        Item.new("←/→", "switch tab (on the tab bar)"),
        Item.new("[", "previous tab outside text input", "nav.prev-tab"),
        Item.new("]", "next tab outside text input", "nav.next-tab"),
        Item.new("^P →", "Go back to the last visited tab", "nav.back"),
        Item.new("^P →", "Go forward after going back", "nav.forward"),
        Item.new("^P →", "Recent tabs in this window", "nav.recent"),
        Item.new("Home / End", "first / last row in lists and Help popups"),
        Item.new("PgUp / PgDn", "move one page in the focused list or pane"),
        Item.new("↹ / ⇧↹", "focus ring: tab bar ↔ panes"),
        Item.new("↵ / ↓", "open a tool from the top bar"),
        Item.new("← / →", "Settings → Tabs: choose Tabs or Sidebar for each tool"),
        Item.new("↑/↓ · → · ←", "sub-tab sidebar: switch · enter pane · return to the top bar"),
        Item.new("/", "filter, on a tab that has one — from the tab bar too, where it enters the tab first"),
        Item.new("1-9", "jump to slot N on the tab bar — the same digit again enters its body"),
        Item.new("0", "go to any tab — type to filter, ^S to pin or unpin, ↵ to open", "nav.goto"),
        Item.new("⇧1-9", "jump to sub-tab N of the active tab (on a non-US layout see ^1-9 / f)"),
        Item.new("⇧0", "find a sub-tab — the same picker `f` opens from the strip", "subtab.find"),
        # Seventeen surfaces bind j/k and no hint anywhere named them, so a whole navigation
        # layer was reachable only by guessing. It belongs HERE rather than in each tab's
        # hint: it is a global convention like ^P or ^D, the hints are already at the width
        # the status strip gives them, and spending six cells per tab to repeat one rule
        # would push a tab-specific key off the end.
        Item.new("j / k", "move down / up — anywhere ↑/↓ moves (h/l where ←/→ do)"),
        # The answer to "I have thirty Repeater sessions and the one I want has scrolled off".
        # It earns a line here for the same reason j/k does — the key is real on eight tabs and
        # named on none of them until the operator is already standing on the strip.
        Item.new("f", "sub-tab strip: list + search every sub-tab (⌕, from any chip)"),
        # The menu used to be focus-dependent: the strip's own verbs showed only while the
        # strip was focused, so from a body pane one had to walk focus up before `space` would
        # offer "close this sub-tab". One menu per tab now, and the same nine letters on all
        # nine strips — which is what makes it worth a line here rather than nine. From a pane
        # they sit one level down under the Sub-tabs… row (#1274); on the strip, at the top.
        Item.new("space ▸ Sub-tabs…", "the strip's actions from ANY pane, one level down — the strip's own letters, the same on every tab"),
        Item.new("^1-9", "sub-tab N — the ⇧1-9 alias for terminals that deliver Ctrl+digit"),
        Item.new("Settings: Tabs", "one list — ⇧K/⇧J move a row, and the rows above the seam are the bar"),
        Item.new("{issue.next-item} · {issue.prev-item}", "next · previous item in Issues, Probe or History detail"),
        Item.new("esc", "pop back to the tab bar"),
      ]},
      {"SCREEN LABELS", [
        # The header's standing chips, named once (#1842): nothing else says what they stand
        # for. `Chrome.top_bar_chips` draws scope and probe always and notify while something
        # is unread; `listen_chip` owns the three states of the dot.
        Item.new("header", "scope: the lens · probe: scan mode · notify:N unread, when any"),
        Item.new("● address", "green capturing · yellow OFF · red (N) failed writes · click toggles"),
        Item.new("● address · view", "another gori holds the capture, and this window is view-only"),
        # Every filter bar leads an applied filter with `: ` in place of its idle prompt, and
        # nothing said what the colon was. History's key stands for the family: each bar has
        # its own filter verb, and they share a default.
        Item.new(": query", "on a filter bar or a border: the filter in force · {history.query} edits it"),
        Item.new("/ filter", "on a border or the line under sub-tabs: the key that opens that list's filter"),
      ]},
      {"MOUSE", [
        Item.new("click tab", "switch to it"),
        Item.new("click row", "select · click again opens"),
        Item.new("click pane", "focus · in an editor, place the caret"),
        Item.new("sub-tab chip", "switch · ⌕ at the left lists them all · right-click renames"),
        Item.new("wheel", "scroll / move the selection"),
        Item.new("click outside", "close a popup"),
      ]},
      {"HISTORY", [
        Item.new("↑/↓ · ↵", "move · open the flow"),
        Item.new("⇧B", "back to live — jump to the newest flow and follow it", "history.back-to-live"),
        # `+N` is `HistoryView#unseen_count`: rows newer than the newest one on screen while
        # following, so the flows that arrived since follow went off.
        Item.new("{space:history.toggle-follow}", "follow newest · ⌁follow +N: N new while off · click the chip to toggle", "history.toggle-follow"),
        Item.new("Home / End", "list: first / last flow in current sort order"),
        Item.new("PgUp / PgDn", "page through the list or focused preview"),
        Item.new("^R", "send the flow to Repeater", "history.repeater"),
        Item.new("⇧I", "send the flow to the Fuzzer", "history.fuzz"),
        Item.new("⇧F", "create an issue", "issue.create"),
        Item.new("/", "filter (query language — see the Query page)", "history.query"),
        Item.new("v", "view… — a saved filter under the bar; the {history.view}:name chip names it", "history.view"),
        Item.new("y", "copy flow", "history.copy"),
        Item.new("{space:history.copy-as}", "copy as… — urls · hosts · cURL · raw · req+res pair", "history.copy-as"),
        Item.new("d", "delete selected/marked flows (asks first)", "history.delete"),
        Item.new("⇧X", "clear all History flows (asks first)", "history.clear"),
        Item.new("i", "toggle intercept", "intercept.toggle"),
        # The drill-in STEP is named on all four tabs that have one (Issues and Probe below,
        # Comparer further down): this page is the surface whose whole job is "look a key up",
        # and it named the pair on none of them while ⇧N meant one thing here and the opposite
        # one tab over. Through `{verb.id}` like every other row, so a rebind moves it.
        Item.new("detail", "↑/↓ move · {detail.next-item}/{detail.prev-item} step flow · {detail.select-line} line · ⇧arrows select · {detail.copy} copy · space cmds"),
        Item.new("{detail.toggle-hex} · {detail.toggle-ws} · {detail.toggle-pretty} · {detail.toggle-unicode}", "in detail: hex · whitespace · pretty · Unicode escapes"),
        Item.new("{space:detail.toggle-reflected}", "in detail: mark what the response repeats from the request (^F with nothing typed steps through)", "detail.toggle-reflected"),
        Item.new("Ctrl+A / Ctrl+E", "filter: move to the start / end of the line"),
        Item.new("Ctrl+W / Ctrl+U", "filter: delete previous word / to line start"),
      ]},
      {"REPEATER", [
        Item.new("^R", "send the request · with 2+ marked sub-tabs, pick how: separately, one connection, race, A/B timing", "repeater.send"),
        Item.new("^N / ^W", "new / close a sub-tab — from any pane, not just the strip"),
        Item.new("^P →", "request, name, tags and response, in this window", "repeater.reopen"),
        Item.new("e", "rename the sub-tab (on the strip)"),
        Item.new("/", "filter sub-tabs (tag: name: host: method:)", "repeater.filter-subtabs"),
        Item.new("↹", "complete filter field/value while filtering"),
        # The menu path, not a bare `t`: on the strip `t` MARKS a chip and `⇧T` marks the whole
        # strip (#683), so the row this replaces named the marking key for tagging. Tagging
        # has no chord of its own and never did — the menu letter is the whole route, and the
        # registry spells it (the literal here once said `a` while the menu said `t`).
        Item.new("{space:repeater.tag-subtab}", "tag the active sub-tab (or every marked one)", "repeater.tag-subtab"),
        Item.new("{editor.insert} / {editor.insert-enter}", "enter INS (edit) on request/target · esc back to READ"),
        Item.new("space", "command menu (READ mode on request/target/response)"),
        # Copy is the one READ verb that also works while TYPING: in INS a bare `y` is a
        # literal character (and typing it over a selection REPLACES it), so INS gets the
        # ctrl form. The key column resolves `y` from the verb id; `^Y` is its second chord.
        Item.new("y", "in INS", read_copy: "repeater.copy"),
        Item.new("{repeater.select-line} · ⇧arrows", "select the current line · extend selection"),
        # The §…§ marker trio, same keys and same order as the FUZZER section below — the
        # Repeater grew `^K`/`^T` to match and Help documented neither.
        Item.new("{repeater.auto-mark} · {repeater.mark-word} · {repeater.toggle-decoded}", "auto-mark params · mark word · mark point (manual §)"),
        Item.new("{space:repeater.clear-marks}", "clear every § marker", "repeater.clear-marks"),
        # ^Q, not ^Y — ^Y is Copy in every text box now (see the `y · ^Y` row above). The key
        # column resolves from the verb id, so it follows a rebind either way.
        Item.new("^Q", "edit the decoder chain on the marker at the cursor", "repeater.attach-chain"),
        Item.new("^X", "hex-edit the request · in the response pane, its hex dump", "repeater.toggle-hex"),
        Item.new("^S", "SNI override (on the target)", "repeater.toggle-sni"),
        Item.new("^L", "AUTO-LEN (CL when narrow): recompute Content-Length from the body on send", "repeater.toggle-auto-content-length"),
        Item.new("{space:repeater.toggle-grpc-reframe}", "gRPC: reframe the message on send (on by default; off sends the captured 5-byte length prefix)", "repeater.toggle-grpc-reframe"),
        Item.new("{space:repeater.toggle-grpc-fields}", "gRPC: edit the request message field by field through the loaded .proto (unary calls)", "repeater.toggle-grpc-fields"),
        Item.new("{space:repeater.grpc-json-edit}", "Edit the request as proto3 JSON in $EDITOR. A new key adds a field.", "repeater.grpc-json-edit"),
        Item.new("{space:repeater.grpc-add-field}", "gRPC: set or add one field from path=value, or remove one with -path (by number without a .proto)", "repeater.grpc-add-field"),
        Item.new("^V", "transport HTTP/1.1 ↔ HTTP/2 · WebSocket tab: WS → HTTP/1.1 → HTTP/2 (handshake as plain HTTP)", "repeater.toggle-http2"),
        Item.new("{space:repeater.toggle-http3}", "transport HTTP/3 (QUIC, https only) ↔ HTTP/1.1 · turns HTTP/2 off", "repeater.toggle-http3"),
        Item.new("{space:repeater.cycle-tls-preset}", "TLS: cycle the handshake fingerprint (default → chrome / firefox / safari / curl)", "repeater.cycle-tls-preset"),
        Item.new("{space:repeater.saml-attacks}", "SAML tab: put a signature-bypass variant into DECODED", "repeater.saml-attacks"),
        Item.new("↹", "cycle target → request → response"),
        Item.new("⇧D", "response: toggle diff", "repeater.toggle-diff"),
        Item.new("{space:repeater.follow-redirect}", "response: follow a 3xx one hop, sent like {repeater.send} (another site gets no Cookie/Authorization)", "repeater.follow-redirect"),
        Item.new("{repeater.toggle-pretty} · {repeater.toggle-unicode}", "response: pretty bodies · Unicode escapes"),
        Item.new("{space:repeater.toggle-reflected}", "response: mark what it repeats from the request", "repeater.toggle-reflected"),
        Item.new("^X", "response: hex dump (pane-local)"),
        Item.new("⇧←/→", "response: scroll a long line sideways"),
      ]},
      {"FUZZER", [
        Item.new("⇧I", "send a flow/repeater here (History/Repeater)"),
        Item.new("^N / ^W", "new / close a sub-tab — from any pane, not just the strip"),
        Item.new("^P →", "template and config, in this window", "fuzz.reopen"),
        Item.new("{editor.insert} / {editor.insert-enter}", "enter INS (edit) on target/template · esc back to READ"),
        Item.new("space", "command menu (READ mode on target/template/results/detail)"),
        # NOT `y · O`. The `*.copy-all` verbs are gone — `Runner#read_copy` folds it into one
        # key: `y` copies the selection if there is one, else the whole pane. The row was
        # advertising an `O` that stopped existing when they merged.
        #
        # `y · ^Y`: the template editor grows a ⇧arrow band in INSERT too, where a bare `y`
        # types a `y` over it. The READ letter resolves from the verb; `^Y` is the PINNED half
        # (`Verb::Keymap.pinned_chords`), so it is spelled out and never moves.
        Item.new("y", "in INS", read_copy: "fuzzer.copy"),
        Item.new("⇧arrows", "select text (line or char)"),
        Item.new("{fuzz.automark} · {fuzz.mark-word} · {fuzz.insert-marker}", "auto-mark params · mark word · mark point (manual §)"),
        # NOT `^U clear §` — that was wrong twice over: ^U is fuzz.pretty-template (the tab's
        # own ` PRETTY ` badge says so), and clear-marks has no chord at all. The advertised
        # key silently reflowed the template you had just finished marking by hand.
        Item.new("^U", "pretty-print the template body ({space:fuzz.clear-marks} clears §)", "fuzz.pretty-template"),
        Item.new("^V", "toggle transport HTTP/1.1 ↔ HTTP/2", "fuzz.toggle-http2"),
        Item.new("{space:fuzz.toggle-http3}", "transport HTTP/3 (QUIC, https only) ↔ HTTP/1.1 · turns HTTP/2 off", "fuzz.toggle-http3"),
        Item.new("^S", "SNI override (on the target)", "fuzz.toggle-sni"),
        Item.new("^O", "focus the config pane (payload sets · Mode · Together · Advanced)"),
        Item.new("config", "↑/↓ rows · ↵ edit a set / Add / Together / Advanced · → next Mode or size · Del remove a set"),
        Item.new("{fuzz.set-up} · {fuzz.set-down}", "config: move the payload set up · down — set N feeds position §N"),
        Item.new("Together", "send the payloads N at once, group after group, to test a race; with no § mark, N copies"),
        Item.new("^L", "add a List payload set (one value per line, paste splits)", "fuzz.list-paste"),
        Item.new("set editor", "↹/↑↓ fields · List: ^S saves it as a wordlist · Project: captured data · esc applies"),
        Item.new("{fuzz.run} · {fuzz.stop}", "run · stop"),
        Item.new("↑/↓ · ↵", "results: select · open detail"),
        Item.new("{ · }", "detail: previous · next result, on the pane being read"),
        Item.new("⇧E", "save results", "fuzz.save-results"),
        Item.new("{space:fuzz.sort} · {fuzz.matched}", "sort · matched-only (the MATCH chip)"),
        Item.new("v", "results: status and length distribution (the DIST chip)", "fuzz.dist"),
        Item.new("§N", "on TEMPLATE's border: N markers placed"),
        Item.new("Mode formula", "requests a run sends — sniper's P×N is positions × payloads"),
        Item.new("{space:fuzz.group}", "group results by response shape · ←/→ fold · {space:fuzz.sort} orders rare/common/first", "fuzz.group"),
        Item.new("e", "rename the sub-tab (on the strip)"),
        Item.new("⇧←/→", "detail: scroll a long line sideways"),
      ]},
      # Miner, OAST and JWT had NO section at all, while Sequencer — also a default-hidden
      # tab — has a full one, so "it's hidden" was never the rule being applied. Three tabs
      # whose entire keyboard surface was undiscoverable from the one screen that exists to
      # answer "what can I press here".
      {"MINER", [
        Item.new("{space:history.mine}", "Mine parameters, from History/Repeater — finds params the app accepts but never shows", "history.mine"),
        Item.new("{mine.run} · {mine.stop}", "mine · stop"),
        Item.new("↹", "summary ⟷ findings"),
        Item.new("↑/↓ · ↵", "findings: select · open detail"),
        Item.new("{space:mine.repeater}", "send the selected finding to Repeater (param injected)", "mine.repeater"),
        Item.new("^N / ^W", "new / close a sub-tab — from any pane, not just the strip"),
        Item.new("^P →", "request and config, in this window", "mine.reopen"),
      ]},
      {"JWT", [
        Item.new("^T", "switch decode ⟷ encode", "jwt.toggle-mode"),
        Item.new("^A", "cycle the signing alg (alg=none included)", "jwt.cycle-alg"),
        Item.new("^L", "clear the session", "jwt.clear"),
        Item.new("↹", "cycle INPUT → DECODED → KEY → ATTACKS (decode) / HEADER → PAYLOAD → SECRET → OUTPUT (encode)"),
        Item.new("{editor.insert} / {editor.insert-enter}", "enter INS on an editable pane · esc back to READ"),
        # KEY/HEADER/PAYLOAD/SECRET always capture ordinary letters.
        Item.new("y", "while typing or in ENCODE panes", read_copy: "jwt.copy"),
        Item.new("⇧arrows", "select text in INPUT / HEADER / PAYLOAD (not KEY / SECRET — single-line fields)"),
        Item.new("↵", "KEY: find an HMAC secret with a wordlist · esc stops it"),
        Item.new("↑/↓ · ↵", "attacks: select · copy the selected payload"),
        Item.new("^N / ^W", "new / close a sub-tab — from any pane, not just the strip"),
      ]},
      {"COOKIE", [
        Item.new("^T", "switch decode ⟷ forge", "cookie.toggle-mode"),
        Item.new("^A", "cycle the format (auto / flask / rack / django)", "cookie.cycle-format"),
        # No verb id: cookie.cycle-algorithm has no chord (^G is the shell's go-to-line key), so
        # the OPTIONS `algo` badge is click-only, plus its menu row and the palette. The token
        # spells the menu path; the badge rides the description, since both in the key cell
        # overflowed KEY_W (`algo badge / space …`).
        Item.new("{space:cookie.cycle-algorithm}", "cycle the Django HMAC algorithm (sha256 / sha1) · or click the algo badge"),
        Item.new("^L", "clear the session", "cookie.clear"),
        Item.new("↹", "cycle INPUT → DECODED → OPTIONS → SECRET (decode) / PAYLOAD → OPTIONS → SECRET → OUTPUT (forge)"),
        Item.new("↵", "SECRET: find the secret with a wordlist · esc stops it"),
        Item.new("c", "the same from INPUT or DECODED, or stop it", "cookie.crack"),
        Item.new("{space:cookie.load-decoded}", "seed the FORGE payload from the decoded cookie", "cookie.load-decoded"),
        # Same shape as the JWT row above: the letter follows a rebind, the `^Y` pin does not.
        Item.new("y", "while typing in an editable pane", read_copy: "cookie.copy"),
        Item.new("^N / ^W", "new / close a sub-tab — from any pane, not just the strip"),
      ]},
      {"OAST", [
        Item.new("{oast.listen} · {oast.stop}", "start listening · stop"),
        Item.new("↑/↓ · ↵", "callbacks: select · open detail"),
        Item.new("⇧F", "promote a callback to an Issue", "oast.issue"),
        Item.new("{oast.add-provider} · {oast.edit-provider} · {oast.toggle-provider}", "providers: add · edit · enable/disable"),
        # Two copies, opposite directions of one interaction: the payload gori SENT (list) and
        # what came BACK (detail). Only the detail's can be a chord — `validate_chords!` allows
        # one `y` per scope — so the list's is named by its space-menu letter.
        Item.new("{oast.copy-callback} · {space:oast.copy}", "detail: copy the callback · list: copy the last generated payload URL"),
        Item.new("{space:repeater.oast-insert}", "Repeater · Fuzzer: insert an OAST payload into the focused editor", "repeater.oast-insert"),
      ]},
      {"DOM", [
        Item.new("m", "turn the hooks on / off: they add gori's script to HTML pages in scope", "dom.hooks"),
        Item.new("↑/↓ · ↵", "select · open the detail"),
        Item.new("{dom.open-page} · {dom.open-script}", "open the page's flow · the script's flow in History"),
        Item.new("u", "Events: also list writes that match nothing the page received", "dom.show-all"),
        Item.new("⇧F", "file the selected row as an Issue", "dom.issue"),
        Item.new("d", "delete the selected row", "dom.delete"),
        Item.new("⇧X", "clear every event and listener of the project (asks first)", "dom.clear"),
      ]},
      {"STEPS", [
        Item.new("{space:repeater.steps}", "Repeater · History: send the marked sub-tabs or requests here, in order", "repeater.steps"),
        Item.new("{steps.run} · {steps.run-variant}", "run the normal flow twice and every variant · only the variant under the cursor"),
        Item.new("{steps.stop}", "stop after the request in flight", "steps.stop"),
        Item.new("↑/↓ · ←/→ · ↵", "steps · variants · what the answer changed"),
        Item.new("{steps.add-variant}", "add a variant: skip, repeat, move or send the step as another session slot", "steps.add-variant"),
        Item.new("{steps.add-step} · {steps.request}", "add a Repeater sub-tab as a step · go to the step's request there"),
        Item.new("{steps.move-up} · {steps.move-down}", "move the step in the normal flow"),
        Item.new("{steps.open} · {steps.runs}", "open the cell's request in History · show one past run"),
        Item.new("{steps.issue}", "file this answer as an Issue whose retest repeats it", "steps.issue"),
        Item.new("{steps.delete}", "delete the variant under the cursor, or remove the step", "steps.delete"),
      ]},
      {"SEQUENCER", [
        Item.new("{space:history.sequence}", "Send to Sequencer, from History/Repeater/Sitemap — replay + analyze a token", "history.sequence"),
        Item.new("Send selection to…", "Choose Sequencer to use selected text as manual token samples"),
        Item.new("c", "configure the token location (cookie/header/regex/position/jsonpath) + goal", "sequence.configure"),
        Item.new("{sequence.run} · {sequence.stop}", "run collection · stop"),
        Item.new("↹", "cycle config → samples → analysis"),
        Item.new("↑/↓ · ↵", "samples: select · open detail"),
        Item.new("⇧E", "export report", "sequence.export"),
        Item.new("^W · e", "close · rename the sub-tab (on the strip)"),
        Item.new("^P →", "request and config, in this window", "sequence.reopen"),
      ]},
      {"COMPARER", [
        Item.new("{comparer.pick-a} · {comparer.pick-b}", "pick flow A · flow B"),
        Item.new("←/→", "compare requests ⟷ responses"),
        Item.new("{comparer.next-change} · {comparer.prev-change}", "next · previous CHANGED row (the same pair the drill-ins step with)"),
        Item.new("{space:comparer.toggle-fold}", "fold the unchanged runs, keeping context", "comparer.toggle-fold"),
        Item.new("⇧←/→", "h-scroll both columns (long lines)"),
        Item.new("w", "swap A ⇄ B", "comparer.swap"),
        Item.new("^N / ^W · e", "new / close / rename comparison sub-tab"),
        Item.new("{space:history.compare}", "Send to Comparer, from History — fills the active sub-tab", "history.compare"),
      ]},
      {"EDITORS", [
        Item.new("Home / End", "line start / end in text and History detail"),
        Item.new("⇧Home / ⇧End", "select to line start / end"),
        Item.new("Ctrl+Home / Ctrl+End", "buffer start / end · Alt/Option also works", aliases: %w[alt+home alt+end]),
        Item.new("Ctrl+← / Ctrl+→", "move by word · Alt/Option also works", aliases: %w[^left ^right ⌥← ⌥→]),
        Item.new("Ctrl+Backspace", "delete word to left in INS · Alt/Option too", aliases: %w[⌥⌫]),
        Item.new("^Z", "undo in READ and INS", "editor.undo"),
        Item.new("{editor.redo} · ^⇧Z", "redo in READ · in READ and INS, where the terminal tells ^⇧Z from ^Z", "editor.redo"),
        Item.new("", "READ: top of pane", "editor.top"),
        Item.new("", "READ: bottom of pane", "editor.bottom"),
        Item.new("", "READ: next word", "editor.word-next"),
        Item.new("", "READ: previous word", "editor.word-prev"),
        Item.new("", "READ: append after the caret", "editor.append"),
        Item.new("", "READ: append at line end", "editor.append-line-end"),
        Item.new("", "READ: insert at line start", "editor.insert-line-start"),
        Item.new("^G · ^F", "go to line · find (↵/↑↓ step)"),
        Item.new("  where", "Repeater · History detail · Intercept · Notes · Project · Decoder · Fuzzer"),
        Item.new("^F then tab", "find & replace — ↵ swaps every match (one undo step); editable panes only"),
        # READ-mode edits (`Tui::ReadEdit`). Tokens, so the vim keyset's ⇧V reaches the row;
        # `dd`/`yy` are spelled out because their verbs are keyless outside that keyset.
        Item.new("{repeater.select-line} then {editor.delete} · {repeater.copy}", "READ: select the line, then delete or copy it", "editor.delete"),
        Item.new("{editor.paste}", "READ: paste the last copy or delete after the caret (whole lines go below)", "editor.paste"),
        Item.new("dd · yy", "vim keyset: delete · copy the caret's line"),
        Item.new("^E", "open the field in $EDITOR"),
        Item.new("^B", "reveal whitespace"),
      ]},
      {"TARGET", [
        Item.new("Sitemap", "↑/↓ · {sitemap.query} filter · ↵ open/fold"),
        Item.new("o", "Sitemap: open flow", "sitemap.open-flow"),
        Item.new("⇧G", "Sitemap: fold query variants", "sitemap.toggle-query-fold"),
        Item.new("⇧E", "Sitemap: export OpenAPI", "sitemap.export"),
        Item.new("{sitemap.mark-toggle} · {sitemap.mark-all}", "mark a row · mark all"),
        Item.new("{sitemap.toggle-grouping} · {scope.toggle-lens}", "fold groups · toggle scope"),
        Item.new("{space:sitemap.tag}", "tag"),
        Item.new("{space:sitemap.js-scan}", "JS scan"),
        Item.new("{space:sitemap.show-history}", "every request of this path, in History"),
        Item.new("{space:sitemap.toggle-untested}", "only what you have not tested yet"),
        # A Discover run's suppression counters (`Discover::RunStats`), under the tab they
        # are drawn on: abbreviations with no other legend.
        Item.new("fp-cut · dedup", "Discover: soft-404 look-alikes dropped · URLs already seen"),
        Item.new("tmpl · clust", "Discover: skipped as one URL shape · as one repeated page"),
        Item.new("drift", "Discover: probes dropped once a directory's baseline went stale"),
        Item.new("Params: R", "↩ there: the value came back in a response (reflected) — try injection"),
        Item.new("⇧Y", "Params: copy all names", "params.copy-names"),
        Item.new("n", "Diff: add note", "diff.note"),
      ]},
      {"ISSUES", [
        Item.new("n", "new issue", "issues.new"),
        Item.new("⇧E", "export issues", "issues.export-key"),
        Item.new("{issues.mark-toggle} · {issues.mark-all}", "mark a row · mark all"),
        Item.new("⇧arrows", "select a range"),
        Item.new("{editor.insert} / {editor.insert-enter}", "edit issue notes"),
        Item.new("{issue.select-line} · {issue.copy}", "notes · select line · copy"),
        Item.new("{issue.retest}", "open RETEST for steps, assertions and the last run"),
        Item.new("RELATED row 1", "the original flow · {issue.goto-link} opens it in History"),
        Item.new("↵", "RELATED · view exchange or open session"),
        Item.new("{issue.goto-link} · {issue.freeze-link} · {issue.repeater-flow}", "RELATED · source · freeze · Repeater"),
        Item.new("⇧X", "clear all issues", "issues.clear"),
      ]},
      {"PROBE", [
        Item.new("↑/↓ · ↵", "move · open finding"),
        Item.new("{probe.open-evidence} · {probe.mode}", "show source · change mode"),
        Item.new("{probe.dismiss-selected} · {probe.toggle-closed}", "dismiss · show dismissed"),
        Item.new("{probe.filter}", "filter findings"),
        Item.new("{space:probe.toggle-group}", "group by check, by site, or not at all"),
        Item.new("{space:probe.confirm-smuggling-selected}", "check whether a smuggling finding reaches other users"),
        # The global lens chord goes to source here. Show the tab's menu route.
        Item.new("{space:probe.scope-toggle}", "toggle scope"),
        Item.new("Probe band", "+CLOSED includes dismissed findings · C H M L I show severity"),
        Item.new("⇧X", "clear all findings", "probe.clear"),
      ]},
      {"EVIDENCE", [
        Item.new("↵", "open evidence", "evidence.open"),
        Item.new("⇧E", "export evidence", "evidence.export"),
        Item.new("{evidence.copy} · {evidence.filter}", "copy · filter"),
        Item.new("{evidence.compare} · {evidence.issue}", "compare · open issue"),
        Item.new("{evidence.source} · {evidence.repeater}", "show source · send to Repeater"),
        Item.new("Space", "more actions"),
        Item.new("{evidence.delete}", "delete evidence"),
      ]},
      {"AUTHORIZE", [
        Item.new("↑/↓ · ↹", "choose request · switch identity"),
        Item.new("↵", "open the selected result; ↹ keeps the line you are reading"),
        Item.new("{space:authorize.comparer}", "compare the selected identity with the baseline"),
        Item.new("{authorize.issue}", "file an issue with both exchanges attached"),
        Item.new("{authorize.run} · {authorize.run-all}", "run pending · run all"),
        Item.new("{authorize.identities}", "manage identities"),
        Item.new("⇧X", "clear queue and results", "authorize.clear"),
      ]},
      {"NOTES", [
        Item.new("{editor.insert} / {editor.insert-enter}", "edit note"),
        Item.new("^N / ^W", "new / close a note sub-tab"),
        Item.new("^P →", "text only, in this window", "notes.reopen"),
        Item.new("{notes.select-line} · ⇧arrows", "select line · extend selection"),
        Item.new("{notes.copy}", "copy selection or whole note"),
        Item.new("Space", "more actions in READ mode"),
      ]},
      {"PROJECT", [
        Item.new("←/→ · ↵", "switch sub-tab (↑/↓ in sidebar) · enter pane"),
        Item.new("{editor.insert} / {editor.insert-enter}", "edit description"),
        Item.new("{project.select-line} · {project.copy}", "description · select line · copy"),
        Item.new("Space", "more actions in READ mode"),
      ]},
      {"ACTIVITY", [
        Item.new("{activity.filter-source} · {activity.filter-level} · {activity.filter-actor}", "filter by source · level · actor"),
        Item.new("{activity.detail}", "read full event details"),
        Item.new("{activity.find} · {activity.open} · {activity.copy}", "filter · open · copy"),
        Item.new("⇧X", "clear the activity feed", "activity.clear"),
      ]},
      {"INTERCEPT", [
        Item.new("/", "Condition", "intercept.filter"),
        Item.new("c", "Direction", "intercept.direction"),
        Item.new("i", "Catch on/off", "intercept.toggle"),
        Item.new("Enter / e", "Edit held message"),
        Item.new("f", "Forward selection", "intercept.forward"),
        Item.new("d", "Drop selection", "intercept.drop"),
        Item.new("⇧F", "Forward all held", "intercept.forward-all"),
        Item.new("y", "Copy message or selection", "intercept.copy"),
        Item.new("^L", "Editing · CL recalculates Content-Length when lit"),
      ]},
      {"DECODER", [
        Item.new("{editor.insert} / {editor.insert-enter}", "enter INS on INPUT · esc back to READ"),
        Item.new("INPUT READ", "⇧arrows select · {decoder.copy} copy · space cmds"),
        Item.new("INPUT INS", "⇧arrows select · ^Y copy (bare y types a `y`)"),
        Item.new("chain", "always editable — base64 > url-encode > sha256 ( > | , )"),
        Item.new("↹ / ↵", "complete the suggested converter (popup)"),
        Item.new("OUTPUT", "↑/↓ move · ⇧arrows select · {decoder.copy} copy"),
        Item.new("^X", "cycle text/hex/base64", "decoder.mode"),
        Item.new("{decoder.save} · {decoder.load}", "save the chain under a name · pick from the saved chains"),
        Item.new("chain library", "shared by every project · picker: type to filter · ^X deletes an entry"),
        Item.new("^N · ^W", "new · close conversion sub-tab"),
        Item.new("⇧1-9 · e", "switch sub-tab · rename (on the strip)"),
        Item.new("space", "command menu from the strip, tab bar, INPUT READ or OUTPUT (a literal space while typing)"),
      ]},
      {"REWRITER", [
        Item.new("{rewriter.add} · ↵/e", "add a Match & Replace rule · edit the selected one"),
        Item.new("{rewriter.toggle} · {rewriter.delete}", "enable/disable in this project · delete the selected rule"),
        # Two rows: both menu routes in one key cell overflow KEY_W and print `space → s · space →…`.
        Item.new("{space:rewriter.scope}", "move the rule global ⇄ project"),
        Item.new("{space:rewriter.toggle-default}", "flip a global rule's default everywhere"),
        Item.new("G / P column", "global (every project) or project · G* = this project overrides its default"),
        Item.new("{rewriter.move-down} / {rewriter.move-up}", "reorder within a scope — globals apply first, then project rules"),
        # ↹, not `[ / ]`: those are the global next/prev TAB (`nav.next-tab`), and this tab's
        # sub-tabs ride the focus ring (`RewriterController#pane_advance`).
        Item.new("↹ / ⇧↹", "switch sub-tab: rules · extract · bindings"),
        Item.new("↓ past the list", "the editable preview sample, and the same message after the rules run"),
        # NOT "y copies the OUTPUT · ^Y copies the INPUT": `rewriter.copy` is ONE verb with two
        # chords, and `rewriter_copy` branches on the FOCUSED PANE, not on which chord fired —
        # `^Y` on OUTPUT copies the OUTPUT. The real split is mode, not pane: the INPUT sample
        # is always typing, so there `y` is a literal character and `^Y` is the only copy.
        Item.new("preview", "⇧arrows select · {rewriter.copy} copy (OUTPUT) · ^Y copy while typing (INPUT sample)"),
      ]},
      {"COLORMARKER", [
        Item.new("{colormarker.add} · ↵/e", "add a History row-colour rule · edit the selected one"),
        Item.new("{colormarker.toggle} · {colormarker.delete}", "enable/disable in this project · delete the selected rule"),
        # Two rows: both menu routes in one key cell overflow KEY_W and print `space → s · space →…`.
        Item.new("{space:colormarker.scope}", "move the rule global ⇄ project"),
        Item.new("{space:colormarker.toggle-default}", "flip a global rule's default everywhere"),
        Item.new("{colormarker.move-down} / {colormarker.move-up}", "reorder — the FIRST enabled match paints the row, the rest are skipped"),
        Item.new("style", "full = tint the whole row · strip = one colour cell ahead of TIME"),
        # Full History QL (`Colormarker`'s two tiers): `header:`/`size:`/`dur:`/`body:` work too.
        Item.new("when:", "History QL — host: path: status: header: size: dur: … · ↹ completes"),
        Item.new("↹ · ↓ past list", "CUSTOM COLOURS pane — a add · ↵/e edit · d delete (name + #hex)"),
        Item.new("custom colour", "a global name the picker offers everywhere; its hex is absolute, not theme-relative"),
        Item.new("Hidden by default", "Press 0 to open it. Use Settings: Tabs to give it a slot next to Rewriter"),
      ]},
      {"OVERLAYS", [
        Item.new("palette / Settings", "↑/↓ · ↵ · esc"),
        Item.new("confirm", "←/→ choose · y / n · ↵"),
        Item.new("Settings: Mouse", "toggle mouse support, and what releasing a drag does"),
        # No row for the save/load library modal here: the DECODER section already states it,
        # and the key column truncates at ~20 cols anyway ("save / load a libra…"), so a
        # second copy would be both redundant and unreadable.
      ]},
    ]

    # The shortcut headings follow the tab IDs. Sitemap lives under Target.
    def self.tab_section(tab : Symbol) : String
      tab == :sitemap ? "TARGET" : tab.to_s.upcase
    end

    @shortcut_lines = ShortcutLines.new
    @search_lines = ShortcutLines.new
    # The popup shares the tab's logical rows, but has different margins.
    # Retain just its last unfiltered layout across visits.
    getter rows : Array(Row)
    getter popup_lines = ShortcutLines.new
    @scroll : Int32 = 0
    @search_page : Symbol? = nil
    @search_query = ""
    @search_preedit = ""
    @search_origin_scroll : Int32 = 0

    getter search_query : String

    def initialize(@registry : Verb::Registry? = nil)
      @rows = HelpView.shortcut_rows(@registry)
    end

    # Built by the first search: at rest neither Help surface shows them. The popup reads the
    # same list, so `/ race` answers alike on both.
    @actions : Array(Row)?

    def actions : Array(Row)
      @actions ||= HelpView.action_rows(@registry)
    end

    # Rebuild from the live registry (call after a hotkeys save so Help stays honest).
    def reload(registry : Verb::Registry) : Nil
      cancel_search
      @registry = registry
      @actions = nil
      @matches = nil
      @rows = HelpView.shortcut_rows(registry)
      @popup_lines = ShortcutLines.new
      @scroll = 0
    end

    # A class method, not an instance one, because the palette's Shortcuts popup renders the
    # SAME rows without owning a HelpView. Going through here rather than reading SECTIONS is
    # what keeps the popup honest: the key column is resolved from the live keymap below, so a
    # rebind (or the ⌥ alias) reaches both surfaces or neither.
    def self.shortcut_rows(registry : Verb::Registry?) : Array(Row)
      # One heading and at most one gap per section. Some optional
      # shortcuts may be hidden in the current keyset.
      rows = Array(Row).new(SECTIONS.sum { |_, items| items.size + 2 })
      SECTIONS.each_with_index do |(title, items), si|
        rows << Row.new(:gap, "", "") if si > 0
        rows << Row.new(:head, title, "")
        items.each { |item| rows << resolve_item(registry, item) if item.visible?(registry) }
      end
      rows
    end

    private def self.resolve_item(registry, item) : Row
      return undo_row(registry, item) if item.verb_id == "editor.undo"
      if id = item.read_copy
        return copy_row(registry, id, item)
      end
      legend_row(registry, item)
    end

    private def self.legend_row(registry, item) : Row
      key = item.key
      desc = item.desc
      if registry
        # A verb-id row with no chord is a menu-only verb: its key column is the menu path,
        # read off the registry rather than trusted from the literal (#1274 — three rows
        # had drifted to letters the menu no longer used), or `^P → <title>` for a
        # palette-only one (#1282, `Hotkeys.route`).
        if id = item.verb_id
          key = Shortcut.reference(registry, id)
          key = item.key if key == "(unbound)" && (item.key == "^P →" || id == "settings.open")
        end
        key = Shortcut.expand(registry, key)
        desc = Shortcut.expand(registry, desc)
      else
        key = Hotkeys.expand_menu_paths(nil, key)
        desc = Hotkeys.expand_menu_paths(nil, desc)
      end
      # Retag both columns: a verb-id row and the `{verb.id}` tokens already resolve
      # through the keymap, but the keyless rows (^N/^W, ^G/^F, ^1-9) and the claimed
      # chords named inside descriptions are hand-written literals.
      short = Hotkeys.retag(key)
      full = Shortcut.legend(short)
      if registry && key != "^P →" && (id = item.verb_id) && id != "settings.open"
        full = Shortcut.guide(registry, id).try(&.full) || full
      end
      shortcut_row(Shortcut.new(full, short), Hotkeys.retag(desc), registry, item.verb_id, item.aliases, named_ids(item))
    end

    # The verbs a row already names, so a search does not list one of them again as an action.
    private def self.named_ids(item : Item) : Array(String)
      ids = [] of String
      if id = item.verb_id
        ids << id
      end
      {item.key, item.desc}.each do |text|
        next unless text.byte_index('{')
        text.scan(Hotkeys::SPACE_TOKEN_RE) { |m| ids << m[1] } if text.byte_index("{space:")
        text.scan(Hotkeys::VERB_TOKEN_RE) { |m| ids << m[1] }
      end
      ids
    end

    ACTIONS_HEAD = "ACTIONS"

    # Where an action runs, when that is not its scope's own name.
    private ACTION_PLACE = {
      Verb::Scope::Sidebar         => "tab bar",
      Verb::Scope::Body            => "History",
      Verb::Scope::HistoryDetail   => "flow detail",
      Verb::Scope::IssuesDetail    => "issue detail",
      Verb::Scope::ProbeDetail     => "Probe detail",
      Verb::Scope::OastCallbacks   => "OAST",
      Verb::Scope::Dom             => "DOM",
      Verb::Scope::Steps           => "STEPS",
      Verb::Scope::Jwt             => "JWT",
      Verb::Scope::Diff            => "Retest diff",
      Verb::Scope::ProjectDesc     => "Project",
      Verb::Scope::HostOverrides   => "Project",
      Verb::Scope::Env             => "Project",
      Verb::Scope::ProjectActivity => "Activity",
      Verb::Scope::Editor          => "text editor",
    }

    # Every action of every tab as a row: its keys, its title and the tab it runs in. The sheet
    # above is written by hand and names the keys worth learning, which is a fraction of the
    # registry, so an action it does not name used to read as one gori does not have.
    def self.action_rows(registry : Verb::Registry?) : Array(Row)
      return [] of Row unless registry
      palette = Shortcut.guide(registry, "app.palette").try do |key|
        arrow = ConsoleGlyphs.ascii? ? " ->" : " →"
        Shortcut.new(key.full + arrow, key.compact + arrow)
      end
      rows = Array(Row).new(registry.size)
      registry.each do |verb|
        next if verb.hidden? || verb.scope.palette_open?
        keys = Hotkeys.binding_for(registry, verb.id) || registry.menu_keys(verb.id) ? Shortcut.guide(registry, verb.id) : palette
        next unless keys
        place = ACTION_PLACE[verb.scope]? || verb.scope.to_s unless verb.scope.global?
        desc = place ? "#{verb.title} (#{place})" : verb.title
        lookup = Lookup.new(keys, verb.title, nil, verb.keywords, [verb.id], place)
        rows << Row.new(:item, keys.compact, desc, keys, keys.fit(KEY_W), lookup)
      end
      rows.uniq! { |row| {row.a, row.b} }
    end

    # INS handles Ctrl+Z before the keymap. READ can use a different key,
    # or lose it to a saved binding when switching keysets. The editor
    # scope has no menu of its own to fall back to in the latter case.
    private def self.undo_row(registry, item) : Row
      pin = Verb::Chord.new("z", ctrl: true)
      pin = Hotkeys.alt_twin(pin) || pin if Hotkeys.alt_alias?(pin.key)
      read = registry ? Hotkeys.binding_for(registry, "editor.undo") : pin
      keys = Shortcut.chord(pin, false)
      desc = read ? item.desc : "undo in INS"
      if read && read != pin
        key = Shortcut.chord(read)
        keys = Shortcut.new("#{key.full} · #{keys.full}", "#{key.compact} · #{keys.compact}")
        desc = "undo in READ · undo in INS"
      end
      shortcut_row(keys, desc, registry, nil)
    end

    # The primary binding falls back to the pinned Ctrl+Y when READ copy
    # is unbound. Both columns must describe that same effective pair.
    private def self.copy_row(registry, id, item) : Row
      read = registry ? Hotkeys.binding_for(registry, id) : Verb::Chord.new(item.key)
      pin = Verb::Chord.new("y", ctrl: true)
      if registry && (!read || !copy_pin_live?(registry, id, pin))
        keys = Shortcut.guide(registry, id) || Shortcut.new("(unbound)", "(unbound)")
        modes = "in READ"
      elsif read && read != pin
        key = Shortcut.chord(read)
        keys = Shortcut.new("#{key.full} · Ctrl+Y", "#{key.compact} · ^Y")
        modes = "#{key.compact} in READ, ^Y #{item.desc}"
      else
        keys = Shortcut.chord(pin)
        modes = "in READ and #{item.desc}"
      end
      shortcut_row(keys, "copy selection/pane — #{modes}", registry, nil)
    end

    # A pin survives clearing the READ key, but a saved override for
    # another command in this scope can still take the pin itself.
    private def self.copy_pin_live?(registry, id, pin) : Bool
      return false unless verb = registry[id]?
      Verb::Keymap.pinned_chords(verb).includes?(pin) &&
        !Verb::Keymap.displaced?(registry, verb, pin, Verb::OsProfile.active,
          Hotkeys.rebindable_overrides(registry), Verb::Keyset.active)
    end

    # For long palette routes keep the complete key on the left and move
    # the searchable action title to the description, just as in GLOBAL.
    private def self.shortcut_row(keys : Shortcut, desc : String, registry, id, aliases = nil, ids = [] of String) : Row
      label = keys.fit(KEY_W)
      if !label && registry && id && (verb = registry[id]?) && verb.palette_only?
        if palette = Shortcut.guide(registry, "app.palette")
          label = palette.full + (ConsoleGlyphs.ascii? ? " ->" : " →")
          desc = "#{verb.title} — #{desc}"
        end
      end
      # The words the palette finds the same action by ("csrf poc" for Copy as…).
      keywords = registry && id ? registry[id]?.try(&.keywords) : nil
      Row.new(:item, keys.compact, desc, keys, label, Lookup.new(keys, desc, aliases, keywords, ids))
    end

    # Fold only when searched. The two Help surfaces share the same rows;
    # a keymap reload replaces them and their cached spellings together.
    class Lookup
      getter ids : Array(String) # the verbs the row names
      getter place : String?     # an ACTIONS row: the tab its verb runs in

      def initialize(@shortcut : Shortcut, @desc : String, @aliases : Array(String)? = nil, @keywords : Array(String)? = nil,
                     @ids : Array(String) = [] of String, @place : String? = nil)
      end

      # An ACTIONS row is found by what the action is called, never by its keys or its tab: those
      # would put most of a tab's rows under any short word.
      getter action_text : String do
        "#{@desc} #{@keywords.try(&.join(' '))}".downcase
      end

      # Only used when sorting matching actions for a particular tab.
      getter place_title : String? { @place.try(&.upcase) }

      def_equals_and_hash @shortcut, @desc, @aliases, @keywords

      getter text : String do
        "#{@shortcut.compact} #{@desc} #{@shortcut.full} #{Shortcut.legend(@desc)} #{@aliases.try(&.join(' '))} #{@keywords.try(&.join(' '))}".downcase
      end

      # An ordinary key needs only its normalized spelling. Keep the
      # array for bindings with aliases, distinct labels or separators.
      private getter keys : String | Array(String) do
        compact = @shortcut.compact.downcase
        if !@aliases && @shortcut.compact == @shortcut.full && !compact.byte_index('/') && !compact.byte_index(" · ")
          compact
        else
          binding_keys(compact)
        end
      end

      private def binding_keys(compact : String) : Array(String)
        # A slash between arrows isn't a binding for the slash key. A menu
        # path is likewise one route, never a set of stand-alone letters.
        full = @shortcut.full == @shortcut.compact ? compact : @shortcut.full.downcase
        parts = [] of String
        # In ⇧←/→, Shift applies to both directions. Only split the
        # compact navigation pairs, never a literal slash or a route.
        each_binding(compact) do |part|
          unless part.includes?('/')
            parts << part
            next
          end
          if pair = /\A(⇧?)([↑↓←→↵])\/([↑↓←→↵e])\z/.match(part)
            parts << pair[1] + pair[2] << pair[1] + pair[3]
          else
            parts << part
          end
        end
        each_binding(full) { |part| parts << part } unless compact == full
        if aliases = @aliases
          parts.concat(aliases)
        end
        parts
      end

      private def each_binding(text : String, & : String ->) : Nil
        if text.includes?(" · ") || text.includes?(" / ")
          text.split(/ · | \/ /) { |part| yield part }
        else
          yield text
        end
      end

      def exact?(compact : String, full : String, alternate : String? = nil) : Bool
        values = keys
        if values.is_a?(String)
          return values == compact || values == full || values == alternate
        end
        values.includes?(compact) || (compact != full && values.includes?(full)) ||
          (!alternate.nil? && values.includes?(alternate))
      end
    end

    # Keep the original order within each group. Carry the header with
    # each hit so a key in a different tab never appears under this one.
    private class Search
      # These keys belong to the focused widget, outside the rebindable
      # chord grammar. Match a whole search, never the end of "send".
      private def navigation_key(query)
        return unless query.valid_encoding?
        case query
        when "pgup", "pageup", "page up"               then "pgup"
        when "pgdn", "pgdown", "pagedown", "page down" then "pgdn"
        when "home", "end"                             then query
        when /\A(?:ctrl[+-]|\^)(home|end)\z/           then "ctrl+#{$1}"
        when /\A(?:shift[+-]|⇧)(home|end)\z/           then "⇧#{$1}"
        when /\A(?:(?:alt|option)[+-]|⌥)(home|end)\z/  then "alt+#{$1}"
        end
      end

      def initialize(query : String, @preferred : String?, @section : String?)
        # The popup knows the tab but not its focused pane. Prefer the
        # tab's own key, then shared editing keys on tabs with editors.
        @secondary = "EDITORS" if EDITOR_TABS.includes?(@preferred)
        @needle = query.downcase
        if nav = navigation_key(@needle)
          @key = @needle = nav
        elsif chord = Shortcut.search_chord(query)
          label = Shortcut.chord(chord, false)
          @key = label.compact.downcase
          @needle = label.full.downcase
          # The command modifier adds an alias. Ctrl still works even
          # when a sub-tab row advertises Alt and a filter spells Ctrl.
          if Hotkeys.alt_alias?(chord.key) && Hotkeys.claimed?(chord)
            twin = Verb::Chord.new(chord.key, ctrl: chord.alt, alt: chord.ctrl)
            @alternate = Shortcut.chord(twin).full.downcase
          end
        end
      end

      @key : String?
      @alternate : String?
      @secondary : String?
      private EDITOR_TABS = %w[NOTES REPEATER FUZZER INTERCEPT PROJECT DECODER JWT COOKIE ISSUES]

      def select(rows : Array(Row)) : Array(Row)
        groups = StaticArray(Array({Int32, Int32}), 4).new { [] of {Int32, Int32} }
        head = 0
        capacity = 0
        rows.each_with_index do |row, i|
          case row.kind
          when :head then head = i
          when :item
            if priority = rank(row, rows[head].a)
              group = groups[priority]
              # Reserve space for the heading only when the section
              # changes. Adjacent groups may share their boundary heading.
              capacity += group.empty? || group.last[0] != head ? 2 : 1
              group << {head, i}
            end
          end
        end
        result = Array(Row).new(capacity)
        last = -1
        groups.each do |group|
          group.each do |h, i|
            result << rows[h] unless last == h
            last = h
            result << rows[i]
          end
        end
        result
      end

      # The actions the query names, for the end of the results: the sheet's own rows explain
      # more. None for a key or a section name, which those rows answer completely.
      def with_actions(shown : Array(Row), rows : Array(Row)?, help : HelpView?) : Array(Row)
        # Only resolve the registry after ruling out shortcut-only searches.
        return shown if @key || @section || @needle.strip.size < 2
        rows ||= help.try(&.actions)
        return shown unless rows && !rows.empty?
        words = @needle.split
        named = Set(String).new
        shown.each { |row| row.lookup.try { |lookup| named.concat(lookup.ids) } }
        # Keep both groups in sheet order as we match. No intermediate
        # array of every hit or flattened list of already visible ids.
        here = [] of Int32
        elsewhere = [] of Int32
        rows.each_with_index do |row, i|
          next unless lookup = row.lookup
          text = lookup.action_text
          # split yields nonempty words. Both operands are already
          # lowercased, so this is an exact byte search, even for Unicode.
          next unless words.all? { |word| AsciiBytes.index(text.to_slice, word.to_slice) }
          next if lookup.ids.any? { |id| named.includes?(id) }
          (preferred_place?(lookup) ? here : elsewhere) << i
        end
        return shown if here.empty? && elsewhere.empty?
        result = Array(Row).new(shown.size + 1 + here.size + elsewhere.size)
        result.concat(shown)
        result << Row.new(:head, ACTIONS_HEAD, "")
        here.each { |i| result << rows[i] }
        elsewhere.each { |i| result << rows[i] }
        result
      end

      # In full Help only global actions are preferred, so there is no
      # need to uppercase every matching tab name.
      private def preferred_place?(lookup : Lookup) : Bool
        @preferred ? lookup.place_title == @preferred : lookup.place.nil?
      end

      private def mentions_key?(text : String, key : String) : Bool
        return true if text.byte_index(@needle)
        key != @needle && !text.byte_index(key).nil?
      end

      private def rank(row, section)
        return 0 if section == @section
        return unless lookup = row.lookup
        here = @section.nil? && section == @preferred
        if key = @key
          if lookup.exact?(key, @needle, @alternate)
            return 0 if here
            return 1 if section == @secondary
            return 2
          end
          return unless mentions_key?(lookup.text, key)
          # An incidental letter in the current tab must not bury the
          # actual key in another tab.
          return 3
        end
        return unless lookup.text.byte_index(@needle)
        here ? 1 : 3
      end
    end

    def self.search_rows(rows : Array(Row), query : String, *, shortcuts : Bool = false, preferred : String? = nil,
                         actions : Array(Row)? = nil, help : HelpView? = nil) : Array(Row)
      return rows if query.empty?
      if shortcuts
        title = query.upcase
        section = title if rows.any? { |row| row.kind == :head && row.a == title }
        search = Search.new(query, preferred, section)
        shown = search.select(rows)
        return search.with_actions(shown, actions, help) if actions || help
        return shown
      end

      # The Query reference is literal text, even for a field that looks
      # like a chord or a tab name.
      reference_rows(rows, query.downcase)
    end

    # Folding ASCII cannot produce a non-ASCII character. A Unicode
    # column still needs full case conversion (e.g. K can match k).
    private def self.column_match?(text : String, needle : String, ascii : Bool) : Bool
      if AsciiBytes.ascii_only?(text.to_slice)
        ascii && AsciiBytes.contains_ci?(text.to_slice, needle.to_slice)
      else
        !text.downcase.byte_index(needle).nil?
      end
    end

    private def self.reference_rows(rows : Array(Row), needle : String) : Array(Row)
      # Only a search containing a space can span the column separator.
      single = !needle.byte_index(' ')
      ascii = AsciiBytes.ascii_only?(needle.to_slice)
      # Collect small indices first so a broad search copies each row
      # once, even when almost the entire reference matches.
      indices = [] of Int32
      head = nil.as(Int32?)
      rows.each_with_index do |row, i|
        case row.kind
        when :head then head = i
        when :item
          if single
            next unless column_match?(row.a, needle, ascii) || column_match?(row.b, needle, ascii)
          else
            next unless "#{row.a} #{row.b}".downcase.includes?(needle)
          end
          if h = head
            indices << h
            head = nil
          end
          indices << i
        end
      end
      Array(Row).new(indices.size) { |i| rows[indices[i]] }
    end

    def searching? : Bool
      !@search_page.nil?
    end

    def cancel_search : Nil
      if page = @search_page
        restore_search_scroll(page)
      end
      @search_page = nil
      @search_query = ""
      @search_preedit = ""
    end

    # Active search claims text and its own escape/navigation vocabulary before the Help
    # controller's h/l page switching. Modified chords still fall through to the global
    # keymap (^P, ^B, …), and Tab remains the shell's focus-ring key.
    def handle_search_key(ev : Termisu::Event::Key, current_page : Symbol? = nil) : Bool
      return start_search_key(ev, current_page) unless page = @search_page
      handle_active_search_key(ev, page)
    end

    private def start_search_key(ev : Termisu::Event::Key, page : Symbol?) : Bool
      char = ev.char || ev.key.to_char
      return false unless (page == :shortcuts || page == :query) && char == '/' && !ev.ctrl? && !ev.alt?

      # Search belongs to the reference page that was visible when `/` was pressed. The
      # controller cancels it before switching pages, so the query never silently follows the
      # operator from Shortcuts to the unrelated Query/About page.
      @search_page = page
      @search_origin_scroll = page == :query ? @query_scroll : @scroll
      @search_query = ""
      @search_undo.clear
      @search_preedit = ""
      true
    end

    private def handle_active_search_key(ev : Termisu::Event::Key, page : Symbol) : Bool
      key = ev.key
      case
      when key.escape?    then cancel_search
      when key.up?        then search_move(page, -1)
      when key.down?      then search_move(page, 1)
      when key.home?      then search_home(page)
      when key.end?       then search_move(page, 10_000)
      when key.backspace? then search_edit(page, :backspace)
      when key.enter?, key.left?, key.right? # inert while the search field owns the pane
      else
        step = LineEdit.history_action(ev)
        return insert_search_key(ev, page) unless step
        search_edit(page, step)
      end
      true
    end

    @search_undo = LineUndo.new

    private def insert_search_key(ev : Termisu::Event::Key, page : Symbol) : Bool
      char = ev.char || ev.key.to_char
      return false unless char && !ev.ctrl? && !ev.alt?
      return true if char.control?
      @search_preedit = ""
      @search_query, _ = LineEdit.insert(char, @search_query, @search_query.size, @search_undo)
      search_home(page)
      true
    end

    def set_search_preedit(text : String) : Bool
      return false unless searching?
      @search_preedit = text
      true
    end

    # ⌫, ^Z and ^⇧Z. The caret is always at the end here.
    private def search_edit(page : Symbol, action : Symbol) : Nil
      query, _ = LineEdit.apply(action, @search_query, @search_query.size, @search_undo)
      return if query == @search_query
      @search_preedit = ""
      @search_query = query
      @search_query.empty? ? restore_search_scroll(page) : search_home(page)
    end

    private def restore_search_scroll(page : Symbol) : Nil
      if page == :query
        @query_scroll = @search_origin_scroll
      else
        @scroll = @search_origin_scroll
      end
    end

    private def search_home(page : Symbol) : Nil
      if page == :query
        @query_scroll = 0
      else
        @scroll = 0
      end
    end

    private def search_move(page : Symbol, delta : Int32) : Nil
      page == :query ? query_move(delta) : move(delta)
    end

    # Scroll by `delta` lines (the wheel + ↑/↓). render clamps the floor; the top
    # clamp lands in clamp_scroll so a tall pane never scrolls past the last line.
    def move(delta : Int32) : Nil
      @scroll = {@scroll + delta, 0}.max
    end

    # The Runner pops focus to the tab bar when ↑ is pressed at the top (like the lists).
    def at_top? : Bool
      @scroll == 0
    end

    def self.no_matches(focused : Bool) : EmptyGuidance
      key = focused ? Shortcut.new("Esc", "esc") : Shortcut.new("Enter", "↵")
      EmptyGuidance.new("No matching help entries", "Try a different search.",
        focused ? "Clear search" : "Focus Help", key)
    end

    def render(screen : Screen, rect : Rect, focused : Bool = true) : Nil
      return if rect.empty?
      list = render_search_bar(screen, rect, :shortcuts, focused)
      source = visible_rows(:shortcuts, @rows)
      page = source.same?(@rows) ? @shortcut_lines : @search_lines
      rows, @scroll = page.layout(source, list.w, @scroll)
      clamp_scroll(list.h, rows.size)
      if rows.empty?
        HelpView.no_matches(focused).render(screen, list)
        return
      end
      (0...list.h).each do |i|
        li = @scroll + i
        break if li >= rows.size
        HelpView.draw_row(screen, list, list.y + i, rows[li])
      end
    end

    # `key_w` is a parameter rather than the constant because the Query page's left column holds
    # QL EXPRESSIONS, not key chords: `NOT (host:cdn OR host:img)` is 26 columns where the widest
    # chord label is 20, and truncating an example query to `NOT (host:cdn OR ho…` would teach the
    # syntax wrong. Same two-column row, one page's worth of extra room.
    #
    # A class method for the same reason `shortcut_rows` is: the palette's Shortcuts/Query popup
    # paints the same two-column row into its card, and one painter is what stops the two
    # surfaces disagreeing about where the description column starts. It reads no instance state.
    def self.draw_row(screen : Screen, rect : Rect, y : Int32, row : Row,
                      key_w : Int32 = KEY_W) : Nil
      case row.kind
      when :head
        screen.text(rect.x + 1, y, row.a, Theme.accent, attr: Attribute::Bold, width: {rect.w - 2, 1}.max)
      when :continuation
        offset = ShortcutLines.indent(rect.w)
        screen.text(rect.x + offset, y, row.b, Theme.muted, width: {rect.w - offset - 1, 0}.max)
      when :legend
        screen.text(rect.x + 2, y, row.a, Theme.focus_gold, Theme.bg, Attribute::Bold, width: {rect.w - 3, 0}.max)
      when :item
        key_w = ShortcutLines.column(row, rect.w) if row.shortcut
        kw = {key_w, {rect.w - 3 - KEY_GAP, 1}.max}.min
        if keys = row.shortcut
          label = kw == key_w ? row.key_label : keys.fit(kw)
          screen.text(rect.x + 2, y, label || "…", Theme.focus_gold, Theme.bg, Attribute::Bold, width: kw)
        else
          screen.text(rect.x + 2, y, row.a, Theme.text_bright, width: kw)
        end
        dx = rect.x + 2 + key_w + KEY_GAP
        screen.text(dx, y, row.b, Theme.muted, width: {rect.right - dx - 1, 1}.max) if dx < rect.right - 1
        # :gap → blank line
      end
    end

    # Keep search and counts on logical rows. Only drawing and scrolling
    # see continuations. Remember the source row when a resize changes
    # the number of lines above the viewport.
    class ShortcutLines
      @source : Array(Row)? = nil
      @width = 0
      @starts = [] of Int32
      getter lines = [] of Row

      # A new popup lands on a logical section. Before the first paint
      # layout handles the conversion; on reuse the old offsets exist.
      def landing(index : Int32) : Int32
        @starts[index]? || index
      end

      def layout(rows : Array(Row), width : Int32, top : Int32) : {Array(Row), Int32}
        same = @source.same?(rows)
        return {@lines, top} if same && width == @width
        anchor = same ? source_index(top) : top
        first = @source.nil?
        @source = rows
        @width = width
        if first
          # At least one output line and exactly one start per row.
          @starts = Array(Int32).new(rows.size)
          @lines = Array(Row).new(rows.size)
        else
          @starts.clear
          @lines.clear
        end
        rows.each do |row|
          @starts << @lines.size
          append(row, width)
        end
        # Initial tab landings refer to a logical row. Search changes
        # supply their own scroll (zero or the restored visual offset).
        top = @starts[anchor]? || @lines.size if first || same
        {@lines, top}
      end

      private def source_index(top : Int32) : Int32
        return @starts.size if top >= @lines.size
        (@starts.bsearch_index { |i| i > top } || @starts.size) - 1
      end

      def self.column(row : Row, width : Int32) : Int32
        return KEY_W if width >= 60
        label = row.key_label || row.a
        {width // 3, Screen.draw_width(label)}.max.clamp(1, KEY_W)
      end

      def self.indent(width : Int32) : Int32
        width >= 60 ? 2 + KEY_W + KEY_GAP : 4
      end

      private def append(row : Row, width : Int32) : Nil
        unless row.shortcut && width >= 12
          @lines << row
          return
        end
        room = width - ShortcutLines.column(row, width) - KEY_GAP - 3
        remaining = width - ShortcutLines.indent(width) - 1
        if row.key_label.nil?
          # A group of rebound keys can outgrow the entire gutter.
          NoteDetailOverlay.wrap_text(row.a, width - 3).each { |line| @lines << Row.new(:legend, line, "") }
          row = Row.new(:continuation, "", row.b)
          room = remaining
        end
        text = Shortcut.legend(row.b)
        if Screen.draw_width(text) <= room
          @lines << row.copy_with(b: text)
        else
          wrap(row, text, room, remaining)
        end
      end

      # Keep the first words beside the key without splitting a shortcut.
      # The rest can use the wider continuation on a narrow screen.
      private def leading_words(text : String, room : Int32) : {String, String}
        # A printable ASCII column is one byte. The space just beyond
        # the last fitting word can be the delimiter, even on an exact fit.
        if 0 <= room < text.bytesize && Screen.printable_ascii?(text)
          split = text.rindex(' ', room) || return {"", text}
          return {text.byte_slice(0, split), text.byte_slice(split + 1..)}
        end
        used = 0
        bytes = 0
        text.split(' ') do |word|
          used += Screen.draw_width(word)
          break if used > room
          bytes += word.bytesize + 1
          used += 1
        end
        return {"", text} if bytes == 0
        {text.byte_slice(0, bytes - 1), text.byte_slice(bytes..)}
      end

      # Prefer action boundaries over a mid-phrase break.
      private def wrap(row, text, room, remaining) : Nil
        current = ""
        text.split(" · ") do |part|
          combined = current.empty? ? part : "#{current} · #{part}"
          if Screen.draw_width(combined) <= room
            current = combined
            next
          end
          if !current.empty? || room < remaining
            current, part = leading_words(part, room) if current.empty?
            @lines << row.copy_with(b: current)
            row = Row.new(:continuation, "", "")
            room = remaining
          end
          # The rest of a short instruction often fits the full line.
          # Save the split and copy, leaving line breaks to wrap_text.
          if part.bytesize <= room && Screen.printable_ascii?(part)
            current = part
            next
          end
          fragments = NoteDetailOverlay.wrap_text(part, room)
          current = fragments.pop? || ""
          fragments.each do |line|
            @lines << row.copy_with(b: line)
            row = Row.new(:continuation, "", "")
          end
        end
        @lines << row.copy_with(b: current)
      end
    end

    # The tail half of the shared list-viewport arithmetic, alone: this page has no selection
    # to track (↑/↓ and the wheel move `@scroll` itself, and `move` applies the floor), so only
    # the "never scroll past the last full page" clamp applies. `@rows` is the built page the
    # draw loop walks — it is rebuilt whole when the sub-tab changes, which is when a stale
    # offset from a longer page would otherwise strand the new one.
    private def clamp_scroll(h : Int32, size : Int32 = @rows.size) : Nil
      @scroll = Viewport.clamp_scroll(@scroll, h, size)
    end

    # --- the "Query" sub-tab page ---------------------------------------------
    # The QL reference, in the tab an operator is already in. It exists because the language had
    # nowhere to be READ: a filter bar teaches one row at a time, `ql_reference` is an MCP tool
    # for models, and the docs site is not open while you are looking at traffic. Help's own entry
    # for `/` said "filter (query language)" and stopped there.
    #
    # Every row is BUILT from the parser's tables — `QL::SYNTAX_HELP`, `QL::FIELDS` +
    # `QL::FIELD_HELP`, `QL::CAVEATS` — and none is written here. That is the whole point: a
    # hand-authored copy of the field list is what `FILTER_HINT` and `QUERY_HINT` were, and they
    # disagreed with `FIELDS` and with each other for long enough that an operator could not find
    # `-term` on the two surfaces most likely to be asked for it.
    QUERY_KEY_W = 28

    # The default field-help lookup. A constant proc rather than an inline closure because
    # `query_rows`'s default argument would otherwise allocate one per call — the same reason
    # `InterceptFilter::FIELD_HELP_PROC` exists.
    QL_FIELD_HELP = ->(f : String) { QL.field_help(f) }

    # Its own offset, not `@scroll`: the two pages have different lengths, and sharing one would
    # carry the cheat-sheet's position onto this page — where `at_top?` then answers about the
    # wrong page and ↑ pops focus to the strip in the middle of a scroll.
    @query_scroll : Int32 = 0

    def query_move(delta : Int32) : Nil
      @query_scroll = {@query_scroll + delta, 0}.max
    end

    def query_at_top? : Bool
      @query_scroll == 0
    end

    def render_query(screen : Screen, rect : Rect, focused : Bool = true) : Nil
      return if rect.empty?
      list = render_search_bar(screen, rect, :query, focused)
      rows = visible_rows(:query, query_rows)
      @query_scroll = @query_scroll.clamp(0, {rows.size - list.h, 0}.max)
      if rows.empty?
        HelpView.no_matches(focused).render(screen, list)
        return
      end
      (0...list.h).each do |i|
        li = @query_scroll + i
        break if li >= rows.size
        HelpView.draw_row(screen, list, list.y + i, rows[li], QUERY_KEY_W)
      end
    end

    @matches : {Array(Row), String, Array(Row)}?

    private def visible_rows(page : Symbol, rows : Array(Row)) : Array(Row)
      return rows unless @search_page == page && !@search_query.empty?
      if (hit = @matches) && rows.same?(hit[0]) && @search_query == hit[1]
        return hit[2]
      end
      matches = HelpView.search_rows(rows, @search_query, shortcuts: page == :shortcuts, help: self)
      @matches = {rows, @search_query, matches}
      matches
    end

    # The full Help pane keeps the search affordance visible on both reference pages. Unlike
    # the popup it is already inside a framed body, so the field takes one compact row while
    # it is open, the list beginning immediately below it, and none at rest.
    #
    # Only a FOCUSED search field claims the hardware caret. Tab is the shell's focus-ring key
    # and is consumed by the runner before `handle_body_key`, so an active search survives a
    # step out to the strip or tab bar; without this gate the pane would keep stamping
    # `desired_cursor` (and anchoring the terminal's IME composition) inside an unfocused body.
    private def render_search_bar(screen : Screen, rect : Rect, page : Symbol, focused : Bool) : Rect
      if @search_page == page
        screen.fill(Rect.new(rect.x, rect.y, rect.w, 1), Theme.bg)
        px = screen.text(rect.x + 1, rect.y, "search › ", Theme.accent, Theme.bg)
        w = {rect.right - px - 1, 1}.max
        if focused
          screen.input_line(px, rect.y, @search_query, @search_query.size, @search_preedit,
            Theme.text_bright, Theme.bg, width: w)
        else
          screen.text(px, rect.y, @search_query, Theme.text_bright, Theme.bg, width: w)
        end
        return rect.h > 1 ? Rect.new(rect.x, rect.y + 1, rect.w, rect.h - 1) : Rect.new(rect.x, rect.y, rect.w, 0)
      end
      # At rest the search has no row: its key rides the page strip's hairline, the row above
      # this pane, as every list filter does (`Frame.filter_label`). Not on a pane too short
      # to be sure that row IS the hairline.
      Frame.filter_label(screen, rect.x + 2, rect.y - 1, rect.x + rect.w * 3 // 5, "", key: "/ search") if rect.h > 2
      rect
    end

    # Memoised per instance: the tables are constants, so this is the same list every time, and
    # `render_query` runs on the draw path.
    private def query_rows : Array(Row)
      @query_rows ||= HelpView.query_rows
    end

    @query_rows : Array(Row)? = nil

    # Built fresh per call, and deliberately NOT memoised on the class: the callers each hold
    # their own copy for the lifetime they need it (this view above, the palette popup at open
    # time), and neither is on a draw path that would notice. A class-level `||=` would be
    # shared mutable state bought for nothing.
    #
    # `fields`/`help` are parameters because the FIELD LIST is per-surface even though the
    # GRAMMAR is not. Every bar parses through `FilterAst`, so SYNTAX and WORTH KNOWING are the
    # same everywhere — but the Intercept condition accepts nine of QL's eighteen fields and
    # deliberately redefines four of them (`InterceptFilter::FIELD_HELP`: `status:` "scopes to
    # RESPONSES only", `header:` "this leg only", …), and Sitemap adds a `tag:` that never
    # reaches the parser at all.
    #
    # Handing this page QL's tables on those surfaces is precisely the drift `FIELD_HELP`'s own
    # comment says it was merged-not-copied to prevent — a reference stating the opposite of what
    # the bar under it will do. Aliases are filtered to targets that survive `fields` for the
    # same reason: `res.header:` is not "also accepted" where `resp.header:` does not exist.
    # `syntax`, `caveats` and `regex` are the parts of this page that are true of QL and not
    # of every backend that borrows the grammar. Defaulted to QL's, because the store-backed
    # surfaces are QL — but `Issues::Filter` and `Probe::Filter` refuse `~` outright and have
    # no `size`/`dur`/`req.`/`resp.` axes at all, so handing them QL's lists would print a
    # reference page for a language they do not speak. Same correction, and the same reason,
    # as `QuerySuggest.cold_hint`'s.
    def self.query_rows(fields : Array(String) = QL::FIELDS,
                        help : Proc(String, String?) = QL_FIELD_HELP,
                        aliases : Hash(String, String) = QL::FIELD_ALIASES,
                        syntax : Array({String, String}) = QL::SYNTAX_HELP,
                        caveats : Array({String, String}) = QL::CAVEATS,
                        regex : Bool = true) : Array(Row)
      rows = [] of Row
      rows << Row.new(:head, "SYNTAX", "")
      syntax.each { |(example, meaning)| rows << Row.new(:item, example, meaning) }

      # Fields in `FIELDS` order — the order completion offers them, so the page and the Tab key
      # agree about what comes first.
      rows << Row.new(:gap, "", "")
      rows << Row.new(:head, regex ? "FIELDS  (: matches, ~ is regex)" : "FIELDS  (: matches — substring or ordinal)", "")
      fields.each do |name|
        rows << Row.new(:item, "#{name}:", help.call(name) || "")
      end

      live = aliases.select { |_, to| fields.includes?(to) }
      unless live.empty?
        rows << Row.new(:gap, "", "")
        rows << Row.new(:head, "ALSO ACCEPTED", "")
        live.each do |from, to|
          rows << Row.new(:item, "#{from}:", "= #{to}:")
        end
      end

      rows << Row.new(:gap, "", "")
      rows << Row.new(:head, "WORTH KNOWING", "")
      caveats.each { |(what, why)| rows << Row.new(:item, what, why) }
      rows
    end

    # --- the "About" sub-tab page ---------------------------------------------
    # Static centered brand block: same art as the project picker, plus version,
    # author credit, and the repository URL (Links page removed — everything lives here).
    ART_GAP = 1 # blank row between the art and the wordmark (mirrors ProjectPicker)

    def render_about(screen : Screen, rect : Rect) : Nil
      return if rect.empty?
      # Text stack under the art: wordmark · version · blank · byline · github
      text_h = 5
      show_art = rect.h >= Brand::ART_H + ART_GAP + text_h + 1 && rect.w >= Brand::ART_MIN_W + 6
      block_h = show_art ? Brand::ART_H + ART_GAP + text_h : text_h
      top = rect.y + {(rect.h - block_h) // 2, 0}.max

      if show_art
        Brand.draw_art(screen, Brand.art_origin_x(rect.x, rect.w), top)
        top += Brand::ART_H + ART_GAP
      end

      centered(screen, rect, top, "gori", Theme.focus_gold, attr: Attribute::Bold)
      centered(screen, rect, top + 1, "v#{Gori::VERSION}", Theme.text_bright)
      centered(screen, rect, top + 3, Brand::BYLINE, Theme.muted) if top + 3 < rect.bottom
      centered(screen, rect, top + 4, Gori::REPOSITORY_URL, Theme.muted) if top + 4 < rect.bottom
    end

    # Horizontally center `text` on row `y` within `rect` (mirrors ProjectPicker).
    private def centered(screen : Screen, rect : Rect, y : Int32, text : String, fg : Color,
                         attr : Attribute = Attribute::None) : Nil
      x = rect.x + {(rect.w - Screen.draw_width(text)) // 2, 0}.max
      screen.text(x, y, text, fg, Theme.bg, attr: attr)
    end
  end
end
