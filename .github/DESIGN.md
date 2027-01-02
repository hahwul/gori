# DESIGN.md: gori architecture and principles

gori's source comments cite this file two ways: by principle (`(P4)`, `(P6/P7)`) and by
section (`DESIGN.md §4`). Both are load-bearing shorthand: roughly 120 principle citations
across 49 files, so the numbering here is stable. Sections keep their numbers and
principles keep their labels even when the prose around them is rewritten.

Anchor convention: every section carries an explicit `<a id="sN">` and every principle an
`<a id="pN">`, so `DESIGN.md#s4` and `DESIGN.md#p7` keep resolving no matter how a heading
is later reworded.

This document describes what the code does today, reconstructed from the code and its
comments. Where a principle and the code disagree, one of the two is a bug: record which
in [§7](#s7) rather than quietly widening the principle to fit.

<a id="s1"></a>

## §1 Principles (P0 to P8)

Each principle is one rule plus where to go read it in the tree.

<a id="p0"></a>

### P0: Minimal

Do not build a hierarchy or an abstraction speculatively; add structure when a concrete
second caller forces it, not before.

`src/gori/error.cr` defines a single `Gori::Error` base and subtypes only when a `rescue` has to
discriminate. `src/gori/tui/screen.cr` keeps `Screen` to the primitives gori's own chrome
needs, "minimal, grow-as-needed widgets" ([§5](#s5)).

<a id="p1"></a>

### P1: One execution path

A feature is declared once and gets no private dispatch path.

A `Verb::Definition` (`src/gori/verb.cr`) is the one source of truth for a keybinding, a
command-palette entry, and a space-menu entry; all three run the same `#call`. Bindings are
declared only in `src/gori/verb/keymap.cr`, and `src/gori/tui/palette.cr` and
`src/gori/tui/space_menu.cr` both go through the registry rather than re-implementing the
action.

Reach: P1 holds inside the TUI. The `gori run` CLI and the `gori mcp` server do not read the
verb registry; they reach feature parity by calling the same engines ([§2](#s2)), which is a
convention rather than a shared code path. That gap is real, known, and under decision in
issue #357.

**The space menu is one menu per tab, not one per focus level.** `Verb::Definition#section`
is a FOCUS-AREA axis, and for a long time it gated visibility straight through: the card was
`COMMON ∪ the focused pane's section`, so the sub-tab strip's own verbs — new, close,
duplicate, rename, mark, find, filter — showed only while the strip had focus. From a body pane
the operator had to walk focus up a level before `Space` would offer to close the sub-tab
they were looking at. With `⇧1`–`⇧9` landing anywhere on the strip, *what `Space` offers must
not depend on which row the cursor happens to be on*. So on the nine tabs that carry a strip
(Repeater, Fuzzer, Miner, Sequencer, Decoder, JWT, Cookie, Comparer, Notes) the `:subtab` and
`:tab` sections are drawn as one `SUB-TABS` bucket on **every** view: expanded where the strip
or the tab bar has focus, and one `T` **Sub-tabs…** row in a pane (§7, 2026-09-25). The two
sections were always the same idea (the strip's actions, and the strip's search/filter); only
the focus level that revealed them differed.

**The bucket spells an intent with the same letter on all nine strips** — `n` new, `w` close,
`d` duplicate, `e` rename, `t` mark, `f` find, `/` filter, `T` mark-all, `N` clear-marks (the
Repeater adds `g` tag) — and a tab that lacks an intent omits the row rather than spending the
letter elsewhere. That is what makes it one table to learn instead of nine, and it is the
reason the bucket is worth a rule of its own: the nine are reserved in COMMON, which shares the
strip-focused card, and a pane view reserves only `T`.

**When a letter collides, the PANE mnemonic moves, not the strip's.** A strip letter has to
read the same on all nine strips, so moving it costs nine tabs to save one pane; a pane letter
costs exactly one pane. The exception is a pane letter that is the tab's primary verb — which
is why rename is `e` and not `r`: `r` is Send/Run (with `Ctrl-R` beside it) in four of the
nine, and no uniform strip letter is worth taking the key those tabs exist for.
`Registry#validate_menu_keys!` sweeps the merged views at build time, so a collision is a
boot-time raise rather than a silently unreachable row.

<a id="p2"></a>

### P2: not assigned

There is no P2. The label has never been used in the tree, and `CSP2` in
`src/gori/probe/passive/security_headers.cr` is a Content-Security-Policy version, not a
principle. It is left vacant rather than closed up; see [Numbering](#numbering).

<a id="p3"></a>

### P3: No premature generalization of data

Model what the traffic actually contains. Collapsing it into templates is an explicit,
reversible view choice, never a parse-time assumption.

`src/gori/sitemap.cr` gives every distinct URL segment its own node, and only then folds
numeric runs and opaque ids into `{uuid}` / `{hex}` / `{date}` group nodes, above an explicit
threshold, keeping the real children underneath. Folding happens when the tree is built;
the stored rows keep the URL exactly as captured.

<a id="p4"></a>

### P4: The human decides

Holding, editing, dropping, rewriting, and active probing are operator decisions, made
explicitly and auditably, never inferred or auto-applied behind the operator's back.

`src/gori/interceptor.cr` and `src/gori/tui/runner.cr` hold an in-flight message
*indefinitely* for a forward / edit / drop decision; the only timeout is an opt-in guard for
an attached agent, and with no agent ever attached the hold stays indefinite.
`src/gori/rules.cr` (match&replace) is human-configured and persisted per project. Scope,
sandbox, and the active-scan gates are all explicit ([§3](#s3)).

<a id="p5"></a>

### P5: Mediated state

Mutable state is reached only through a narrow facade; nothing reaches across into another
component's raw state.

Verbs get `Verb::ExecContext` (`src/gori/verb/context.cr`) and never touch TUI, proxy, or
store state directly. Tab controllers get `Host` (`src/gori/tui/tab_controller.cr`) and never
call another controller or `Runner`. The Store writer fiber fires replies and events only
*after* commit, so nothing observes uncommitted rows (`src/gori/store.cr`). Project state is
isolated per project DB (`src/gori/project.cr`).

<a id="p6"></a>

### P6: Never stall the data path

The proxy and the Store writer are hot paths; persistence and analysis happen off the
critical path.

`src/gori/store.cr` batches a burst of writes into one transaction to amortize fsync.
`src/gori/proxy/server.cr` and `src/gori/proxy/upstream.cr` set `sync = true` so writes go out
immediately. `src/gori/proxy/head_rewriter.cr` rewrites the head while the body streams
untouched, and body rewrites are opt-in precisely because they cost the zero-buffer path
(`src/gori/proxy/codec/body.cr` streams with `max_bytes` at `Int64::MAX` when forwarding).

<a id="p7"></a>

### P7: Raw bytes are the truth

The captured wire bytes are canonical. Pretty views, decodes, and highlights are derived and
display-only, and a message the codec cannot fully parse still yields its octets.

`src/gori/proxy/codec/http1.cr` never rejects malformed input on capture or replay, only on
the live MITM path where forwarding it would be ambiguous. `src/gori/pretty.cr` never mutates
the input slice. `src/gori/store/models.cr` stores head and body as byte-exact wire octets,
with the parsed columns as a queryable projection. The h2 raw frame log and the WS raw frames
stay the truth even when the assembled view is incomplete.

<a id="p8"></a>

### P8: Pull, not push

There is no queue, inbox, or ranking. You *find* things with a query, and per-row signals are
computed only when a row is on screen.

`src/gori/tui/history_view.cr` is a flat append-only log with a QL bar (`/`) as the only
navigation. `src/gori/store/reads.cr` fetches a flow's passive-signal tags lazily, per
on-screen row. `src/gori/ql.cr` is the analysis surface ([§4](#s4)).

<a id="numbering"></a>

### Numbering

The set is deliberately not contiguous. P2 stays vacant.

Renumbering was considered and rejected: the labels carry roughly 120 citations across 49
source files, so closing the hole would invalidate every citation for a cosmetic gain, and
any comment missed in that commit would silently start asserting a different principle. A
future principle should take P9 rather than fill P2.

P0, P1, P4, P5, P6, P7, and P8 are cited inline in `src/`. P3 is cited once, in
`src/gori/sitemap.cr`.

<a id="s2"></a>

## §2 Architecture and data flow

```
client ──▶ Proxy (proxy/) ──▶ target
             │  scope + sandbox gate, intercept (P4), match&replace, host overrides
             ▼
          Store (store.cr)          single writer fiber + Channel (P6)
             │  flows / ws messages / h2 frames / sse events / issues / notes / sessions
             ▼
   ┌─────────┴───────────┬─────────────────────┐
  TUI (tui/)          CLI (cli/run.cr)      MCP (mcp/tools.cr)
  verbs + tabs        `gori run ...`        agent tools
```

Three surfaces, one engine layer. The TUI, the `gori run` CLI, and the `gori mcp` server all
build on the same lower-level engines (`Repeater::*`, `Fuzz`, `Miner`, `Sequencer`,
`Discover`, `Probe`, `QL`, `Store`). They do **not** share a dispatcher. Surface parity
("every action is also a CLI subcommand and an MCP tool") is a convention, held by each
surface calling the shared engines rather than by one code path. Keeping the surfaces thin
over fat shared engines is what makes that convention cheap to hold, and every parity gap
found so far has been in the surface layer, not the engines.

Concurrency: gori runs on Crystal's cooperative fiber scheduler, never `-Dpreview_mt`.
`Store` funnels all writes through one fiber fed by a buffered `Channel`; reads use the WAL
connection pool directly. `Scope`, `Rules`, `HostOverrides`, and `Interceptor` each guard an
in-memory snapshot with a `Mutex`, and `Rules` and `Interceptor` additionally keep a lock-free
`Atomic` counter so the common no-op case on the proxy hot path takes no lock at all.
Cross-*process* coordination (a second `gori mcp` process driving intercept decisions, or
capture ownership of a project) goes through the flock-based `CaptureLock`/`OpenLock` and
Store bridge tables, not shared memory. Live in-memory objects on the proxy path
(`Rules`, `Bindings`, `Probe::Analyzer` mode, `Scope`, `HostOverrides`) are re-read from
the store — and the global rewriter/colormarker sections from settings.json — on the
capturer's `data_version` tick / headless reload loop. An exclusive `OpenLock` (Compact,
project delete) makes a peer `Store.open` fail rather than proceed unannounced.

<a id="s2-1"></a>

### §2.1 Layering contract

Core subsystems do not know that a surface exists. `store/`, `proxy/`, `probe/`, `fuzz/`,
`miner/`, `discover/`, `sequencer/`, and `oast/` must not reference `Tui::`, `CLI::`, or
`MCP::` in code. Enforced by `spec/layering_spec.cr`; the same set is checkable by hand:

```sh
grep -rnE '\b(Tui|CLI|MCP)::' \
  src/gori/{store,proxy,probe,fuzz,miner,discover,sequencer,oast,authorize}/ \
  src/gori/{store,probe,fuzz,miner,discover,sequencer,oast,authorize}.cr
```

(There is no `src/gori/proxy.cr`; the proxy is directory-only.) A comment may point at a
caller; code may not — so the assertion is that **every hit is a comment line**, not that
there are N of them. The count is not the check precisely because it moves whenever one of
those comments is reworded: this paragraph claimed "exactly one hit" for long enough that
the true figure reached twelve across four files, which is the failure mode the spec exists
to remove.

Dependencies run one way. Surfaces depend on engines, engines depend on `Store` and the
codecs, and nothing depends on a surface. `src/gori/sitemap.cr` and `src/gori/notes.cr` are
the pattern to copy: the data model and the pure algorithms live in a surface-free module,
and `Tui::SitemapView` and `gori run sitemap` are thin layers over it, which is why the CLI
report and the interactive tab cannot drift apart.

One caveat worth naming: the CLI reaches into `MCP::Serialize` for JSON output
(`src/gori/cli/output.cr` and the `src/gori/cli/run/` verbs that print JSON: history, intercept,
evidence, colormarker, fuzz_saved, retest, rewriter). That is surface to surface,
not core to surface, so it does not breach the rule above, but the shared JSON shape should
move to a neutral module the day a third caller needs it (P0: when the second caller forces
it, and it now has).

<a id="s3"></a>

## §3 Scope

Cited from `src/gori/scope.cr`.

Scope is an ordered include/exclude rule set evaluated over `scheme://host/target`. A rule has
a kind (include or exclude) and a match type: `host` (exact, subdomain, or `*` glob,
case-insensitive), `string` (case-insensitive substring), or `regex` (case-sensitive).

It has three distinct jobs, and conflating them is the usual source of bugs:

1. **Display lens.** Everything is captured regardless. When scope is enabled, History,
   Sitemap, and the Comparer flow picker show only in-scope flows; History and Sitemap retain
   their inline scope markers.
2. **Intercept gate.** Out-of-scope flows are not held for a decision.
3. **Sandbox: a hard containment gate.** When on, a request to a host that is not allowlisted
   is blocked outright and still recorded, so the operator sees the blocked attempt (P4/P7).
   A scope with no include rules blocks everything rather than allowing everything: the gate
   fails closed, on purpose, and `Probe::Active` shares that same decision.

Rules live in the Store and are mirrored into an in-memory `Scope` snapshot read on the proxy
hot path; SQL-side and in-memory evaluation are deliberately kept in parity so a query and the
live gate can never disagree.

Active traffic (repeater, fuzz, mine, sequence, discover, active probe) is gated on the same
rule set, through one chokepoint: `Gori::Outbound` (`src/gori/outbound.cr`). The active senders
`Fuzz::Sender` and `Repeater::Sender` take it as a **constructor argument**, so an ungated
sender does not compile (P5). It carries two layers:

- **Layer 1**, before side effects: the include/allowlist decision. Its strictness is the only
  thing that legitimately varies per surface, and the variants are named rather than
  re-derived at each call site: `Outbound.agent` (MCP, refusing anything not included,
  including an unconfigured project), `Outbound.cli` (`gori run`, where an unconfigured
  project stays permissive), `Outbound.interactive` (TUI, no up-front gate because the
  operator typed the target). A Repeater send is judged on its binding-expanded
  request-target (`Plan#scope_requests`), and the sender asks again on the real wire.
- **Layer 2**, per send: Sandbox mode always, plus explicit EXCLUDE rules for an automated
  sweep. Identical on every surface, and applied even when Layer 1 was waived.

Both layers judge the URL anchored on the host actually being **dialled**, not the one in the
request line (`Outbound.scope_url`). A refusal never prints an expanded target, which may
carry a live credential. A raw request may deliberately carry an absolute-form
request line pointing somewhere else, which is a legitimate Host-header, cache-poisoning, or
SSRF test and still goes out verbatim (P7); scoping on that spoofed host would let an anchored
include rule authorise a send to a different origin.

Waiving Layer 1 is only reachable through `--allow-unscoped` / `allow_unscoped:true`, or a
genuinely absent project. Either way the result is a named `Unscoped(reason)` that shows up in
the audit line, never a nil that silently skips the gate.

<a id="s4"></a>

## §4 Query language (QL)

Cited from `src/gori/ql.cr`.

QL is a Lucene/KQL-style boolean filter over captured flows: bare terms for free text,
`field:value` predicates, `~`-prefixed regex, and `AND` / `OR` / `NOT` / grouping.

- `:` fields: `host` `port` `path` `method` `scheme` `proto` `status` `size` `reqsize` `respsize`
  `dur` `header` `body`
- `~` regex on: `host` `path` `url` `header` `body`
- comparison ops (`<=` `>=` `<` `>` `=`) apply to `status`, `port`, `size`, `reqsize`, `respsize`,
  `dur`

It compiles to a SQL `WHERE` fragment plus bound params. Values are always parameterised,
never interpolated, so the projection columns stay injection-safe. Regex terms are evaluated
by the `Gori::SafeRegexp` function that `Store` installs into the connection
(`Store.configure_connections` calls `SafeRegexp.install_fn`, `src/gori/store.cr`), so an invalid pattern or a byte-unsafe body
fails closed rather than crashing the scan.

QL is the only way you navigate History, because there is no queue and no ranking (P8). One
grammar backs all of it: the History `/` filter bar, `gori run history`, the MCP
`list_history` and `ql_*` tools, and the other filter surfaces built on `filter_ast.cr`.

<a id="s5"></a>

## §5 Rendering and chrome

Cited from `src/gori/tui/screen.cr`.

The TUI builds gori's chrome (tab bar, panes, overlays) and its views, nothing more: P0
applied to widgets, "minimal, grow-as-needed widgets" rather than a general toolkit. `Screen`
is an immediate-mode drawing surface with bounds-checked writes; the backend keeps its own
front/back cell grid and, on flush, forwards only the cells that changed since the previous
frame. Measured cost lives in `set_cell`, not in highlighting, which is why `Screen` interns
single-cell strings.

Rendering is a pure function of state. Views hold ephemeral display and edit state and expose
`render(screen, rect, focused)`; controllers interpret input and own persistence through
`Host` (P5). Overlays are modal cards centred over the body. Theming is a `Palette` record,
with built-in and user themes switched at runtime.

History searches and host completions run in controller-owned cooperative fibers. Each
controlled Store read holds its own pooled connection and yields through SQLite's progress
handler; putting a synchronous SQLite call in a fiber alone does not release the scheduler.
The controller publishes only the current query generation, retaining the previous rows
with a searching indicator until then. Capture updates queue one subsequent refresh, while
query, scope and view changes cancel obsolete work. Store close cancels and drains controlled
reads before closing the pool; no progress handler is installed on the writer connection.

Width is measured, never assumed: `Screen.draw_width` reports the cells a string will
occupy, and views that draw per grapheme cluster sum the width per cluster so a wide
character is never half-drawn.

The tab bar is **nine numbered slots** (`Chrome::MAX_SLOTS`), and the digits are the primary
way to move between them: `1`-`9` for a slot, `0` for everything else, `⇧1`-`⇧9` and `⇧0` for
the same two gestures one level down on the sub-tab strip. Four consequences are load-bearing.

`0` opens a **filtered picker**, not a dropdown. Nine slots against a twenty-one tab catalog
leaves twelve tabs off the bar, and twelve is a list you type at rather than one you walk;
the ⋯ dropdown it replaced had no filter, could not reach a tab that WAS on the bar, and
carried a key table of its own. It is `FilterPickerOverlay`, the same card the sub-tab picker
is, so "find me a tab" answers to one set of keys at both levels.

The **temporary tenth tab is unnumbered**. Jumping to a hidden tab force-shows it at the far
right of the bar; it is where the operator is standing rather than a slot they arranged, so it
wears no `N:` and `nav.posN` never resolves to it. A digit painted on the bar and a digit in
the keymap have to agree, or the bar lies about itself — hence `visible_slots` returns the
strip AND the slot count rather than letting a caller infer one from the other.

**Shifted digits are normalised in `Keybind`, not bound as punctuation.** A kitty-protocol
terminal reports `⇧3` as `3` plus a shift flag; every other terminal sends `#`. Folding the
punctuation onto `Chord.new("3", shift: true)` — exactly as a typed capital is folded onto
shift+lowercase — keeps ONE chord in the keymap, one label in Help, and one rebind target.
Binding the punctuation instead would have meant two bindings per key and a Help sheet that
was right on half the terminals.

**The default nine are chosen, not truncated to.** `DEFAULT_HIDDEN` names twelve tabs so the
factory bar is Project · Target · History · Intercept · Repeater · Fuzzer · Probe · Issues ·
Notes — capture, triage, record — and the cap never fires on a fresh install. `TABS` keeps its
own order regardless: reconcile uses it to slot a newly-added tab beside its catalog
neighbours in an existing config, so it must keep meaning "where this tab lives relative to
the others", not "the default bar".

An operator who saved their own layout keeps it, truncated by **position**: their first nine
survive in their order, because that order is what their fingers learned, and re-deriving a
"better" nine from a bar someone arranged is the shell overruling them. The fold is announced
**once** (`Runner.settle_tab_slots` persists the truncated layout, so the notice cannot
repeat) and NAMES the tabs that moved — a tab vanishing off the bar with no explanation is the
one outcome this migration exists to prevent. A saved layout that is byte-identical to the
pre-slots default is the exception: its owner never chose those fifteen tabs, so it is dropped
rather than truncated and they simply get the new default. The cap is a setting
(`Settings.tab_slots?`, default on); off, the bar is unbounded and scrolls as it used to,
`1`-`9` still reach its first nine and `0` still reaches everything.

<a id="s6"></a>

## §6 Data model

The Store's domain types live in `src/gori/store/models.cr`; the schema and its ordered
migrations in `src/gori/store/schema.cr`.

- **Flow**: one captured request/response exchange, plus WS messages, h2 frames, and SSE
  events for streaming protocols. Raw request and response bytes are stored verbatim (P7);
  the body search index is derived from them. Targets are stored ABSOLUTE-form, which is the wire
  truth.
- **Sitemap node**: one node per distinct URL segment (P3), with operator path tags.
- **Issue**: the final output, a human-confirmed finding, triaged, optionally linked to the
  flow, note, or session that evidences it. `flow_id` is the flow it was FILED from — the seed
  `insert_issue` links in the same transaction, and the first row of everything that answers
  "what backs this issue" (the RELATED card, the report's Related list, the JSON/MCP `links`).
  It is not a separate kind of relation; see the 2026-09-12 entry for why it stays a column and
  what a schema fold would have to answer.
- **Frozen evidence**: an immutable copy of ONE exchange — request, response, provenance and
  a SHA-256 of each — taken from a Flow or a Repeater tab at the moment it proved a finding,
  so retention and the next send cannot reach it. Issue membership is mutable and
  many-to-many (`evidence_issue_links`); the bytes and hashes are neither. A snapshot whose
  last Issue link is removed is KEPT as an orphan, findable in the project-wide archive, and
  only its own explicit delete removes it. A Repeater freeze also reports REQUEST DRIFT: the
  row's request is mutable and its response is not rewritten with it, so `repeaters` keeps a
  SHA-256 of the request each send went out with and `Evidence.from_repeater` compares it
  against the request the row holds at freeze time. Decided THEN, from two digests, rather
  than stored on the snapshot — a frozen copy is a statement about its own bytes, and a
  `drifted` column on it would be a statement about a live row that can change afterwards
  (and could not even be recomputed once the tab is closed). Over the SAVED request bytes,
  not the wire: the send seam expands `$NAME` and overlays the active slot, so a wire digest
  would call every tab using either one drifted. A NULL digest is NOT RECORDED, never a
  verdict, so a response persisted before the column existed keeps freezing as it did.
  ONE verb files it. "Link…" and "Link & freeze…" used to sit side by side, which made the
  operator answer "pointer or bytes?" at the moment of FILING — a question about the storage
  model, asked when their attention is on the finding, and whose answer was almost always
  "bytes". So `↵` on an ISSUE row freezes whenever the ref has an exchange, the link is the
  primary act (a refusal, a declined gate or the quota changes what is KEPT, never whether the
  link happened), and the refusal is NAMED in the same toast. The TUI is the surface with an
  operator and a hint line, so it can decide by default; the headless surfaces stay
  MECHANISM-named — `links add` / `add_link` are pointers, `evidence freeze --link` /
  `freeze_evidence` are pointer-plus-copy — because an agent or a script composes verbs and a
  verb that silently did two things would be a worse contract than two that each do one.
  Probe's automatic issue filing does NOT freeze: a snapshot is the operator saying "these
  bytes proved it", and an unconfirmed finding filed by a rule has not said that, nor should
  it spend a bounded budget to guess.
- **DOM event**: what a hooked page reported, one row per call site, page and source, with a
  count. It is the page's own word: a lead for the operator, never a finding by itself.
- **Retest**: an Issue's REPRODUCIBLE check — ordered `issue_retest_steps` (each a Repeater
  session, a role, and at most one assertion) plus a bounded `issue_retest_runs` history and
  its per-step rows. Kept OUT of `entity_links`, deliberately: a link answers what material
  is related, a step additionally carries order, role, assertion and execution state, and
  folding the two would make unlinking a piece of evidence delete a test step. Unlike frozen
  evidence it CASCADES with the Issue — a run summary is a statement about one issue's check
  and means nothing detached from it. A step references its Repeater session live (it sends
  what the tab holds at run time); a result row COPIES what it sent, because a run is read
  weeks later and a row that re-resolved would describe a request that never ran.
- **Note**: the running scratchpad and report.
- **Sessions**: persisted Repeater / Fuzzer / Miner / Sequencer / OAST workbench state.
- **Operator message**: a line the operator sends from the TUI to an attached agent session;
  delivered by the first route that answers — inbox socket, `codex queue`, then the
  unconfirmable `claude/channel` push — and, for anything none of them carried, by the next
  tool result or the `operator_messages` poll. Every attempt is recorded as an
  `agent_delivery` event.

Directories are `0700` (`Paths::DIR_MODE`) and the DB, plus its `-wal` and `-shm`
sidecars, are `0600` (`Store.harden_permissions`).

<a id="s7"></a>

## §7 Decision log

Design decisions that refine a principle, newest last. Append here instead of editing a
principle's wording, so that the label a source comment cites keeps meaning what it meant when
the comment was written.

Format: one `### YYYY-MM-DD: title` block per decision, naming the principle it refines and
the issue or PR that settled it. Adding an entry must not require restructuring anything
above it.

### 2026-08-21: a peer's write must reach the live proxy objects, or fail honestly

Refines: [P1](#p1), [P6](#p6). TUI + MCP coexistence audit.

Three surfaces share one project DB. The gap was not the WAL writer (that queues) but
in-memory objects the capturing process built at open and never re-read: Match&Replace,
extract rules, and probe mode sat on the proxy hot path while MCP `create_rule` /
`set_probe_mode` reported success against the store. The tick (`Runner#apply_external_change`,
headless `App#spawn_reload_loop`) now reloads those objects. Probe mode is adopted from the
persisted row without writing it back, so the tick cannot race a peer's `off` back to
`active`.

Global rewriter/colormarker live in settings.json. The existing 3-way merge is section-granular
and correct for unrelated keys; those two sections hold a list plus its id allocator, so a
wholesale section win minted colliding ids and dropped the peer's rules. They now merge by
rule id, and CRUD re-reads only that section before allocating.

`OpenLock.try_shared` used to give up in ~20 ms and open unannounced. Compact holds the
matching exclusive lock for a second or more, after which a later delete cannot see the
store. `Store.open` now retries on the order of Compact and then fails; unwritable mounts
still proceed. `busy_timeout` still blocks the whole scheduler (SQLite's handler never
returns to Crystal); the comments that said it parked one fiber were wrong, the 5000 ms
value is unchanged.

A `body:` query that cannot drain FTS because a peer holds the writer answers retryable
`FTS_BACKLOG` rather than a short match set (gone since 2026-12-25: a query reads what is not
indexed). `send_request` classifies a rolled-back
`insert_flow` as `PROJECT_BUSY`, not `INVALID_ARGUMENT`.

A guard against a peer is an INTERRUPTION, not a veto. Every refusal added here is one the
operator can answer: the Issues lost-update guard arms a second `esc` (against the version it
showed, so a further peer write refuses again) and names the conflict in the exit prompts, which
are the last point either version can still be chosen. The refusals that are NOT the operator's
to answer — a `body:` query whose index could not drain — retry the contention first and only
report what survives it, because a guard that reports a collision the process could have waited
out is spending the operator's attention on its own scheduling.

The reload tick is on the render fiber, so its cost is a frame. Both settings folds are gated on
the file's bytes and both reloaded lists re-anchor their selection by id, for the same reason
`IssuesView#apply_filter` gives: a list that moves under a cursor re-aims the next keypress.

The single `ui_state` row goes to the capture holder, which is the tiebreak the intercept
bridge already uses — but the holder is not necessarily a window. A headless `gori run capture`
holds the lock and draws nothing, so a lock-ONLY gate published nothing at all while the
operator's view-only TUI was on screen and told the agent it "may not have run". A view-only
window therefore publishes when no UI-bearing holder is: no row, a row a view-only window
wrote, or a holder's row older than `UI_STATE_TAKEOVER`. Both windows write only when their
own view MOVES, so two idle windows never trade the row, and the holder's write is
unconditional — any activity there reclaims it. The row carries `holds_capture` so the reader
can weigh whose view it is. Since #1091 the row also carries the operator's SELECTION; the
2026-09-18 entry below says why that is relayed as a resolved set rather than as its inputs.

### 2026-07-25: this document restored

Refines: none. Issue #353.

`DESIGN.md` was removed in `ae7674a` and never rewritten, leaving the P0 to P8 labels cited in
47 files with no definition anywhere. Restored from `ae7674a^` and re-verified against the
tree, with the numbering kept as it was ([Numbering](#numbering)) and the layering contract in
[§2.1](#s2-1) written as a runnable check rather than a claim.

### 2026-07-25: one reload semantic for the active-traffic scope gate

Refines: [P5](#p5). Issue #354.

The scope gate on active traffic was enforced at roughly twenty call sites across three
surfaces, and the three disagreed on when a running job re-read the rules. MCP re-read them on
a throttled interval; `gori run` snapshotted at start-up and closed the store, so it could not
re-read at all; the TUI re-read only as a side effect of its own `data_version` poll. The
practical result was that a mid-run EXCLUDE or Sandbox toggle stopped an MCP sweep, was
invisible to a CLI sweep, and stopped a TUI sweep by accident rather than by design.

`Gori::Outbound` now owns the reload: before each Layer-2 check it re-reads the scope from its
store, throttled to `Outbound::RELOAD_INTERVAL` (1s). A per-send DB read is too heavy at high
concurrency, and the clock is advanced *before* the blocking reload so concurrent worker fibers
cannot stampede the store. A failed reload is swallowed and the last-known rules stay in force,
degrading to the old snapshot behaviour rather than to allow-everything.

What that buys is uniform for every LONG-RUNNING job (fuzz, mine, sequence, minimize, active
probe) on all three surfaces, which is where the divergence actually mattered. A one-shot
Repeater send builds a fresh decision per send, so the throttle window never elapses within it
and no reload fires; it reads whatever rules its scope already holds, which for the TUI is the
live session scope the `data_version` poll keeps current.

MCP's semantic won because it is the only one that honours a policy change the operator makes
*while* a sweep is running, which is exactly when they most need it to stop. Adopting it on the
CLI meant the read connection now lives as long as the run (`Outbound#close` releases it)
rather than being closed immediately after the snapshot.

The gate is Store-mediated rather than pushed: nothing notifies a running job of a rule change,
the job pulls the current rules on its own schedule ([P8](#p8)). One consequence is worth
stating, because it is a deliberate tradeoff and not an oversight: a rule written at T is
honoured somewhere in `[T, T + RELOAD_INTERVAL]`, not at T, and sends inside that window use
the previous decision. Making it exact would need a per-send read on the hot path, which
[P6](#p6) rules out.

### 2026-07-25: run assembly belongs to the tool, option parsing to the surface

Refines: [P1](#p1). Issue #356 (fuzz, the reference implementation).

Every multi-surface tool re-implemented its "assemble a run" pipeline once per surface. For the
fuzzer, *template parse → auto-mark → payload sets → matcher → config → generator → sender →
engine* existed three times over (TUI `build_engine`, `gori run fuzz`, MCP `build_fuzz_job`),
and the copies had drifted on things a user can see: the TUI never applied the project's
hostname overrides to a fuzz send, and both `gori run fuzz` and MCP ran `Env.expand` over a
seeding flow's target *twice*, so a var whose value itself contained a `$TOKEN` resolved on
those two surfaces and not in the TUI.

`Fuzz::PlanOptions` (a plain struct) plus `Fuzz::Plan.build(options, outbound)` splits the two
jobs that were tangled: parsing an input format is surface-specific and stays put — an
`OptionParser` on the CLI, the args hash on MCP, view state in the TUI — while everything
downstream of the normalized options has exactly one implementation, and `Fuzz::Engine.new` has
exactly one call site. The same split is intended for `Miner`, `Sequencer`, `Discover` and
`Repeater`.

Three specifics worth recording, because they are choices rather than mechanics:

- **The `Outbound` is an argument, never built by the builder.** Layer-1 strictness differs per
  surface on purpose (`Outbound.agent` / `.cli` / `.interactive`, see the entry above).
  Constructing one inside `Plan.build` would collapse that distinction into whichever policy
  was hard-coded, which is exactly the kind of quiet unification this refactor must not do.
- **`Env.expand` runs once, on the raw template and on the resolved target.** Twice is not a
  no-op: expansion is a single pass, so a second pass resolves tokens that the first pass
  *produced*. Once is the behaviour a user can reason about.
- **The scope gate reads the template's BASELINE rendering, not its raw first line.** The TUI's
  template arrives already marked, so the raw line would have fed `/find?term=§VAL§` into the
  Layer-1 check there while feeding `/find?term=VAL` from the CLI and MCP — and a `§` in a path
  position defeats an anchored include rule. Rendering each position's own default back out is
  marker-free on all three.

A surface still owns its own error wording: `Fuzz::PlanError` carries a machine-readable
`reason`, and each surface renders the sentence naming its own flags (`--auto` / `auto:true` /
`^A params`). Sharing the assembly must not flatten three different vocabularies into one.

### 2026-07-26: the verb registry is a TUI concern, and `ExecContext` is a catalogue

Refines: [P1](#p1). Issue #357.

Two comments described a system that does not exist. `src/gori/verb.cr` promised that one
`Verb::Definition` drives "a keybinding AND a command-palette entry (and later an MCP tool +
CLI subcommand)", and `src/gori/verb/context.cr` called `ExecContext` "thin … deliberately
(P0)". Neither the later nor the thin was true: `grep -rn 'Verb::Registry\|Verb::Definition'
src/gori/cli src/gori/mcp` returns nothing, and the interface declares 266 abstract methods.
Both read as descriptions of the present, which cost reviewers time. The comments are now
corrected; the structure is deliberately unchanged.

Measured on `main` at `57f1812`:

- `ExecContext` requires **266** abstract methods: 42 in `verb/context.cr` and 224 more spread
  across the twenty per-tool files in `verb/context/`, which exist only to hold declarations.
- `Tui::Runner` (with its `runner/*.cr` mixins) defines **534** methods and implements all
  266, none missing. It is the only production implementor; `spec/support/fake_context.cr` is
  a recording double.
- Only the 42 root ones are app chrome and cross-tool actions. The other 224 are tool intents
  grouped by tool (repeater 28, issues 23, probe 22, history 17, fuzzer 17, jwt 13 …) —
  surface-neutral in name.

Collapsing `ExecContext` into direct `Runner` calls was considered and rejected. It would
delete the 266 declarations and the indirection, not the 266 implementations, which the
palette and keymap still have to invoke — a large mechanical edit for no behavioural gain. It
would also destroy the two things the interface does buy: one enumerable catalogue of every
action a verb can trigger, and a one-way dependency, since `verb/` names no `Tui::` in code
([§2.1](#s2-1)). Keeping a 266-method abstraction is not a [P0](#p0) minimalism claim, and it
should stop being written up as one.

Wiring CLI and MCP into the registry was also rejected, for a reason worth recording because
it is not obvious from the method names. Those 224 tool intents are surface-neutral in name
and TUI-coupled in semantics: `repeater_send` means "send the ACTIVE sub-tab",
`probe_rule_toggle` means "toggle the HIGHLIGHTED row". A CLI or MCP caller has no selection,
only an id. Making them callable from another surface therefore requires an argument schema
so an intent can name its target — the field `Verb::Definition` records as absent. That
schema is the prerequisite, not a follow-up to the wiring, and it is a project of its own
across ~224 intents.

So P1's reach stays where [P1](#p1) already describes it: one execution path inside the TUI,
parity elsewhere by calling the same engines. Read P1's closing sentence — "that gap is real,
known, and under decision in issue #357" — as settled by this entry: the gap is deliberate, and
what would close it is the argument schema, not registry wiring. If CLI/MCP parity work resumes
at the rate it ran before, revisit, but open the argument-schema issue first.

### 2026-07-26: Discover's seed waives Layer 1, never Layer 2

Refines: [P4](#p4). Issue #364, surfaced by the review of #354.

`Discover::Engine#seed_frontier` put the seed, `<origin>/robots.txt`, `<origin>/sitemap.xml` and
the origin-root soft-404 calibration straight onto the frontier with no `bounded_url` call.
Every URL the crawl derived afterwards was gated normally, which is why it read as a deliberate
seed exemption rather than a hole, but only the *path-confinement* half had ever been reasoned
about (well-known paths live at the origin, so a run confined to `/app/` has to step outside its
subtree to find them). The scope gate rode along with it by accident.

The exposure was not uniform across the four, and the difference is what settles the decision. A
Layer-1 `in_scope` verdict already implies a clean Layer 2, because `Scope#sandbox_blocks?` and
`Outbound#evaluate` both route through `allowlisted_unlocked?` — so for the **seed** the gap only
ever opened where Layer 1 was waived, which is the TUI and any `--allow-unscoped` run. The three
**derived** requests were exposed on every surface, since they are anchored on `Url.origin` and a
path-scoped include rule never covers them.

The two-layer split in [§3](#s3) already answers this, and the answer is asymmetric on purpose:

- **Layer 1 stays waived for all four.** The seed is what a human typed, which is the same
  argument `Outbound.interactive` makes for the TUI, and every surface has already made that
  decision before the engine runs (`Outbound.agent` refuses an out-of-scope seed, `.cli` refuses
  one on a configured project, `.interactive` waives by name; the CLI and MCP enforce the verdict
  right after `Plan.build`, before a single send). `robots.txt` and `sitemap.xml` inherit it:
  they are derived from a seed the operator was already authorised to hit and live at that same
  origin by construction. Re-asking the include question here would only re-ask what the surface
  just answered, and on a path-scoped include rule it would break the calibration on every run
  that has one.
- **Layer 2 now applies to all four.** Sandbox's documented promise in [§3](#s3), that a request
  to a host which is not allowlisted is blocked outright, carries no "unless the operator typed
  it" clause, and `Outbound.interactive`'s own contract already says Layer 2 still hard-stops the
  send. "The operator chose this target" was never an argument about Sandbox. Explicit EXCLUDE
  rules come with it (`sweep_block` semantics, not `send_block`): discover is the most automated
  sweep gori has, and its every other URL is judged by the same predicate.

Three specifics worth recording:

- **A blocked seed fails the run, loudly.** The verdict is taken in `Engine#initialize` and
  `Engine#start` emits it as the run's sole terminal `ErrorEvent` (`Engine::SEED_BLOCKED`); it is
  not a skipped enqueue. A blocked seed blocks everything derived from it, so the alternative is
  a run that finishes with zero findings and no reason, which an operator reads as "there is
  nothing there" rather than "gori sent nothing" ([P4](#p4)). A blocked `robots.txt`/`sitemap.xml`
  is skipped silently instead: the crawl is still meaningful without it.
- **A gated calibration still routes its two dependants.** `@seed_calibration_dir` is set whether
  or not the Calibrate task survives the gate. Without it a robots/sitemap outcome falls back to
  `record_page`, whose raw-status trust reports both as findings on a 200-everything server,
  which is the exact false positive the calibration exists to prevent. With it and no baseline
  they go uncounted: no baseline, no claim.
- **The gate is the engine's injected `ScopePolicy`, not an `Outbound`.** `StoreScope#allowed?`
  is already the negation of `sandbox_blocks? || excluded?`, which is `sweep_block`'s predicate,
  and the engine stays Store-free, which is the whole reason that seam exists.

What this does **not** close, deliberately, because each is a separate decision: brute-force and
calibration probes are still authorised by their *directory* rather than per URL, so a `string`
or `regex` EXCLUDE that matches a child but not its parent does not stop them; and
`Plan.resolve_policy` still hands an unconfigured scope an `OpenScope`, so Layer 2 is absent
entirely on a project with Sandbox on and no rules. Both are closed by the two entries below.

### 2026-07-26: a directory verdict does not authorise the URLs under it

Refines: [§3](#s3). Issue #391, the remaining half of the #364 review.

`enqueue_probes` was the only `@frontier <<` site with no gate: it built `Url.parse("#{bl.dir}#{cand}")`
and pushed a Probe straight onto the frontier, and `process_calibrate` sent `"#{dir}#{bogus_name}"`
`calibrate_probes + extensions.size` times the same way. With the defaults that is **~278 real
requests per calibrated directory on one `allowed?` answer about the directory**.

The reason a directory verdict cannot stand in for its children is that only some rule kinds are
monotone under a path append. `host` rules and `string` INCLUDEs are; `string` and `regex`
EXCLUDEs are not, and neither are the `regex` INCLUDEs Sandbox reads as its allowlist — any
`$`-anchored or length-bounded pattern matches a directory and refuses everything beneath it. So
an EXCLUDE on `logout` / `signout` / `shutdown`, the canonical "do not touch destructive
endpoints" rule, was silently ignored by the brute-forcer even though `logout` ships on line 41
of the built-in wordlist, alongside `admin`, `actuator/env`, `.git/config` and `.env`.

The path confine was escapable by the same append: `Url.parse` collapses dot-segments, so a
wordlist entry of `../admin` under an `/app/`-confined run re-parsed to `/admin`, and
`@confine_path` lived only inside `bounded_url`, which probes never reached.

The fix splits by layer rather than by call site, because the two layers have different contracts:

- **Layer 2 moves to `send_with_retries`,** the single funnel all three send sites pass through.
  Calibration probes are built by a *worker* at send time from a random bogus name, so no
  enqueue-time gate can see them at all; this is the only line that can judge them. Brute-force
  candidates are additionally gated in `enqueue_probes`, which keeps a refused one out of the
  frontier and out of `per_dir_cap` instead of spending both on a send that will be refused.
  A refusal returns a benign `Engine::SCOPE_REFUSED` Result in the shape `CappedBackend` already
  uses for the request cap, and is **not** counted as an error: it is a decision the operator
  asked for, not a failure of the run.
- **The path confine moves to `enqueue_probes` only,** via the `confined?` predicate now shared
  with `bounded_url`. It deliberately does *not* go on the send chokepoint: the origin-root
  calibration and the two well-known paths waive the confine on purpose (previous entry), and
  gating there would refuse them on every path-scoped run.
- **Layer 1 (`containment` / `boundary?`) is deliberately NOT re-asked per probe.** It was
  answered for the directory, which is what the crawl actually reached, and [§3](#s3) makes
  Layer 1 the layer whose strictness legitimately varies per surface. Re-asking it would also
  mean a narrow anchored include silently disables brute-force under a directory that include
  itself admitted. Layer 2 is the layer that is identical everywhere, and it is the one that now
  bites every send.

### 2026-07-26: a rule-less scope is not an absent one

Refines: [§3](#s3). Issue #392.

`Plan.resolve_policy` returned `OpenScope` for `scope.nil? || verdict.unscoped?`, and
`unscoped?` is true exactly when `Scope#configured?` is false — that is, whenever the project's
scope has no *rules*. `OpenScope#allowed?` is unconditionally true, so Layer 2 was absent for the
entire run.

Sandbox is enabled independently of rules (`Scope#enable_sandbox` takes none into account), and
with no include rules `sandbox_blocks?` blocks everything, which [§3](#s3) states is deliberate.
So on a project with Sandbox on and no rules the proxy blocked every request and every other
automated sweep refused — `Outbound#sweep_block` skips only on a **nil** scope, never on a
rule-less one — while `gori run discover` and the TUI Discover tab crawled and brute-forced
completely unrestricted. Discover was the sole fail-**open** tool, in the one configuration §3
singles out as fail-closed.

The fix separates the two questions the old condition conflated. `scope.nil?` — genuinely no
project — keeps `OpenScope`, because there is nothing to consult. A rule-less scope now gets
`StoreScope` like any other. This changes containment not at all: `StoreScope#configured?`
delegates to `Scope#configured?`, still false, so scope-aware containment keeps falling back to
same-origin and `boundary?` is never consulted. The only difference is that `allowed?` starts
consulting Sandbox and EXCLUDE, and on an ordinary rule-less project with Sandbox off both are
false — so those runs are byte-for-byte unaffected.

### 2026-07-26: a request line refuses what frames it and encodes what merely breaks it

Refines: [P7](#p7). Issue #394, the remaining half of the #390 review.

`Headers.safe_url?` rejected CR and LF only, but `Sender#build_get` writes
`GET #{target} HTTP/1.1\r\n` and **space is that line's field separator**. `Extract::ATTR`'s
`"([^"]*)"` captures a space, `Url.resolve` strips only the ends, and `URI.parse` keeps it
verbatim in `path` and `query` — so an ordinary `<a href="/my file.pdf">`, which is common in
handwritten HTML, put `GET /my file.pdf HTTP/1.1` on a real socket. No attacker required. A
lenient origin reads target `/my` and version `file.pdf`, so gori requests a resource it did
not record; a strict one 400s, and that 400 diverges from the soft-404 baseline, which
`Calibrate.hit?` scores at +0.50 — a false-POSITIVE source in the brute-forcer, not a cosmetic
defect. The malformed line then persisted into the stored flow head via `Discover::Persist`
(`Import::Builder::CONTROL_CHAR` is `[\x00-\x1f\x7f]`, which does not cover 0x20), so a
byte-exact Repeater re-send reproduced it.

The rule is not restated here. It is `Proxy::Codec::Http1.request_token_safe?` — no octet
`<= 0x20` or `0x7F` reaches a request line raw — which the #397 fix made the one home for
exactly this class, after gori hit it in three subsystems in a week. Discover adds only the
part that is its own: a **repair** for the half of the class that has one.

The remedy splits by what the octet does to the wire, not by which issue found it:

- **CR and LF frame.** They do not corrupt one request line, they end it and begin a second
  message (#390). No author writes one into an href. They are **refused** — dropped at every
  enqueue by `Headers.safe_url?`, refused at the wire by `Sender#fetch` — which keeps #390's
  disposition intact. Encoding them instead would convert a splice attempt into a real request
  for a URL nobody authored, and put `%0D%0A` rows in the operator's Sitemap.
- **SP, TAB, DEL and the remaining C0 separate fields.** They break one line and cannot start a
  second. A space in an href is a real resource a browser fetches, so refusing it would silently
  shrink a crawl's coverage — the failure mode this project treats as worse than an error
  ([P4](#p4)). They are **percent-encoded**, which is lossless and is what every browser does.

This is deliberately the opposite call from #397, which **refuses** an unsafe redirect
`Location` on the same octet class, and the difference is provenance rather than inconsistency.
A page's own `<a href>` is text that page authored and that a browser would encode before
fetching, so encoding reproduces what the link meant. A redirect `Location` is named by whatever
host answered; encoding it would invent a URL the origin never named while gori recorded it as
sent. Same class, same one predicate, different answer because the input is a different kind of
thing.

Encoded at **parse** (`Url.parse`), not in `build_get`, because a URL must have exactly one
spelling: `visit_key`, `template_key`, the Layer-2 gate question, the `Finding`, and the Sitemap
row `Persist` writes all come off the same `Parts`. Encoding only at the wire would leave the
raw octet in all five, so the scope would judge a different URL than the one sent — the exact
two-spellings bug `Url.gate_url` and the seed's `Url.normalize` were introduced to kill. It also
makes discover ask the gate the already-encoded form every other Layer-2 consumer sees, since
those targets arrive off the wire from a real client. The encoding is idempotent (`%` is not in
the class), which `#{bl.dir}#{cand}` and every re-crawled link rely on.

The **host** is refused rather than repaired, by `Url.parse` returning nil: percent-encoding is
defined for a path, not for a reg-name, and `Import::Builder::HOST_INVALID` already records that
a real host never carries one of these octets. That refusal turned out to close the question
#397 left open. #397 could not demonstrate a live path to the unguarded
`CONNECT #{authority} HTTP/1.1` in `proxy/upstream.cr`; there is one, and it runs through here.
A crawled `<a href="http://ac me.acme.test/x">` passes `Headers.safe_url?` (a space is not
CR/LF) and `same_or_subdomain?` containment, and with an upstream proxy configured its host
reaches `Upstream.dial_via_proxy` verbatim. Refusing at parse makes it unreachable, and refusing
at parse is the only place that covers BOTH synthesized request lines — the GET and the CONNECT —
since the CONNECT is built far below any Discover gate. `sender_spec` pins it on the socket.

`Sender#fetch` now refuses the whole class rather than CR/LF. That costs no coverage — the
repairable half never reaches it, having been encoded upstream — and it means the wire seam can
state the invariant it is there to state: a Discover run never puts a malformed or doubled
request line on a connection.

One instance of the same root cause is knowingly left open, because it is outside this
subsystem: `Import::Builder::CONTROL_CHAR` (`import/builder.cr`) still stops at `\x1f`, so a
raw space in a request target imported from a HAR or `--urls` file is stored and replayed
byte-exact. `HOST_INVALID` covers space, but only for the host.

### 2026-07-26: a path-confined run brute-forces its own subtree, and a run that sends nothing says so

Refines: [P4](#p4). Issue #395, adjacent to #393.

`seed_frontier` took the brute-force base from `Url.dir_of(seed)` — everything up to the last
`/` — while `@confine_path` was derived from the seed's full path. For a **file-shaped seed**
(a path with no trailing slash) the two disagreed: on `http://t/api`, `dir_of` is the origin
root `http://t/`, whose path is neither `/api` nor under `/api/`, so `enqueue_dir` went through
`bounded_url`, the confine refused it, and the seed's own subtree was never probed. With
`spider: false, bruteforce: true` — `gori run discover --target https://acme.test/api
--no-spider`, an ordinary invocation — that was the entire run: `sent=0 findings=[]`, a clean
`DoneEvent`, no reason given.

The issue offered two fixes, and the answer is a third that the confine's own documented meaning
already implies. Widening `@confine_path` from `/api` to `/` would spray the built-in wordlist —
`admin`, `logout`, `.git/config`, `.env` — at the origin root of a run the operator explicitly
scoped to `/api`, which is what the confine exists to prevent. Reporting "brute-force has
nothing to do" answers a question nobody asked: a seed path deeper than `/` means *the subtree
rooted here* (`confined?`), so **the brute-force base is that subtree's root as a directory**,
not the seed's containing directory. `/api` and `/api/` therefore both calibrate `http://t/api/`,
`/a/b` calibrates `http://t/a/b/`, and a seed at `/` is unchanged (no confine, so `dir_of`).

Two consequences are worth stating plainly rather than leaving a reader to discover them:

- The base appends a slash the operator did not type. `/api` and `/api/` are distinct resources
  on an origin that cares, and the probes now go under the latter. That is the only reading
  under which a file-shaped seed has a subtree at all, and it is what `build_discover_seed`
  already does when a run is seeded from Sitemap or History.
- A file-shaped seed with the spider on now calibrates **twice**, at `/api/` and at the origin
  root, where it previously calibrated once. The root calibration is the one #393 added to gate
  `robots.txt`/`sitemap.xml`; it used to be reached because `enqueue_dir` had FAILED and left
  `@dirs` empty. Both are needed once the subtree is really probed. The rows of the issue's
  matrix that already brute-forced something — `http://t/` and `http://t/api/` — are unchanged
  in both request count and destination.

`Url.parse` also now collapses a trailing bare `.`, the one dot-segment shape it let through
(`/a/.` trips none of `..`, `./`, `//`). That was harmless while nothing read the seed's path
back, but this entry's derivation does: a seed of `/api/.` produced the confine `/api/.`, which
nothing can satisfy, and the run went straight back to brute-forcing nothing.

Separately, as the general backstop: **a run that puts no request on the wire now ends in a
terminal `ErrorEvent`** (`Engine::NOTHING_TO_SEND`) rather than a `DoneEvent` with zero
findings. The condition is the send counter, deliberately, and not "seeding enqueued nothing" —
an empty frontier is only the shape this issue found. A frontier whose every task is refused
later by the per-URL Layer-2 gate ends in exactly the same silence, and `SCOPE_REFUSED` is a
benign error, so even the error count stays 0. That state became ordinary the moment the gate
started re-reading the scope mid-run (entry below). A run the operator STOPPED is exempt:
stopping before the first send is a decision, not a failure to have anything to do.

### 2026-07-26: Discover's Layer-2 gate reloads on the same schedule as every other sweep

Refines: [P5](#p5). Issue #396, surfaced by the review of #391.

The entry above for #354 records one reload semantic for the active-traffic scope gate: the
scope is re-read from its store before each Layer-2 check, throttled to
`Outbound::RELOAD_INTERVAL`, "uniform for every LONG-RUNNING job … on all three surfaces".
Discover was not honouring it. Its Layer 2 goes through the injected `ScopePolicy`
(`StoreScope#allowed?`) and not through `Outbound#sweep_block`, so `Outbound#refresh` was never
reached: `cli/run/discover.cr` and `mcp/tools/discover.cr` both use the `Outbound` for
`Plan.build` plus the up-front Layer-1 guard and then hand the engine a policy that never calls
back into it. The result was that `gori run project scope add exclude string logout` in a second
terminal stopped an in-flight fuzz, mine or sequence within a second, while an in-flight
discover — potentially thousands of probes — kept going against a start-time snapshot. Only the
TUI was exempt, and by accident: it shares its live `Scope` object, which its own `data_version`
poll reloads.

`StoreScope#allowed?` now performs the same throttled reload, reusing
`Outbound::RELOAD_INTERVAL` rather than naming a second interval — same clock-before-reload
ordering so concurrent worker fibers cannot stampede the store, same swallowed failure so the
last-known rules stay in force rather than the run breaking or failing open. Threading the
`Outbound` into the engine was rejected for the reason the `ScopePolicy` seam exists at all: the
engine is deliberately Store-free ([§2.1](#s2-1)).

**`configured?` is snapshotted at construction, and that is the load-bearing half of this
entry.** It answers "is there a scope to bound the crawl", which is what switches
`Containment::ScopeAware` between the same-origin fallback and `boundary?` — a Layer-1 question.
Delegating it live would let the reload rewrite the containment mode mid-run, and the direction
it rewrites in is catastrophic: on a project with no rules, an operator adding the single
canonical `exclude string logout` flips `configured?` false to true, and `matches_url?` requires
at least one INCLUDE (`Scope#allowlisted_unlocked?` — an excludes-only scope is deliberately not
an allowed range), so `boundary?` becomes false for every URL. The operator asked to skip one
path and the whole crawl would stop, silently, which is the [P4](#p4) failure the entry above
exists to remove. [§3](#s3) and the #354 entry already draw the line this respects: Layer 1's
strictness is settled per surface before the first byte, Layer 2 is the layer that is identical
everywhere and applied continuously. #396 asked for the second, not the first.

`boundary?` itself needs no reload of its own: its only caller (`bounded_url`) asks it
immediately after `allowed?`, so it already reads whatever that call refreshed.

### 2026-07-26: import is deliberately permissive — the host is a URL, the target is a payload

Refines: [P7](#p7). Issue #400.

Import (`src/gori/import/builder.cr`) feeds the replay path, so it obeys [P7](#p7): it stores and
replays operator-supplied malformed input byte-exact rather than sanitising it. A HAR, OpenAPI
spec or `--urls` file is a file the operator deliberately handed gori, describing traffic they
want to reproduce — a CRLF-bearing request line, a raw space in a target, a duplicate `Host` are
the smuggling *payloads* an operator tests with, not corruption to be repaired. Reproducing a
broken request is the point of the tool. This closes the inverse of how #400 was first filed:
the defect was never that a byte slipped *through* the denylist and replayed; it was that a
denylist rejected the operator's payload at all.

The split that makes this safe to state is **host versus target**:

- A control byte or space in the **path or query** is a URL describing a malformed request →
  store it, replay it byte-exact. `URI.parse` copies a literal control byte verbatim into
  `path`/`query`, and `request_head` writes the target onto the request line as-is, so the
  operator's forged message reaches the wire unchanged.
- A control byte or space in the **host** is not a URL at all — a parse failure, not a payload.
  `URI.parse` copies a reg-name authority verbatim, so `not a url at all` becomes a stored
  "host" of literal spaces. `Builder::HOST_INVALID` (`/[\x00-\x20\x7f]/`) rejects it in
  `endpoint`, and the parser's per-entry rescue skips just that entry. This is the ONE reject
  import keeps, and it is a shape check on a URL, not a judgement on a request.

One `CONTROL_CHAR` regex used to match anywhere in the URL and so did both jobs, rejecting the
payload case along with the parse-failure case; removing it and leaning on the pre-existing
`HOST_INVALID` restores the distinction. The send layer already encodes the same principle:
`Codec::Http1.request_token_safe?` (#399) documents itself as applying only where gori
*synthesizes* a request line from bytes a remote chose, never to operator-replay bytes.
`spec/repeater/import_replay_wire_spec.cr` pins that on the socket — an imported CRLF target
replays byte-exact through `Repeater::Plan`, and the guard's own verdict on those same bytes is
`false`, proving it does not gate the replay path.

Two adjacent guards are NOT relaxed by this decision and stay as they were: `HEADER_INJECT`
(CR/LF/NUL in a header name/value) and `reject_inject!` (the same in method / HTTP version /
reason phrase). Those forge a message boundary the same way a CRLF target does, and whether
import should also carry an operator's header-boundary payload is a separate question #400 did
not settle — left rejected pending its own call rather than widened by implication.

### 2026-07-30: an imported request's Host header is the operator's, and carries its port

Refines: [P7](#p7). PR #488 (the port) and its follow-up (the passthrough).

The entry above names "a duplicate `Host`" as one of the payloads import must preserve, but
`Builder.request_head` was doing the opposite: it skipped every incoming `Host` line and
synthesized one from `uri.host`. Two defects fell out of that, found by replaying imported
flows at a raw-echo origin and reading the bytes it received.

- `uri.host` never carries a port, so the synthesized line dropped it. RFC 7230 §5.4 requires
  the port whenever it is not the scheme default, so a HAR recording `Host: 127.0.0.1:8099`
  was stored — and replayed — as `Host: 127.0.0.1`. Name/port-based routing at the origin saw
  a different request than the one imported, and two imports differing only in port became
  indistinguishable by Host. Only the stored `host`/`port` columns were right, so the raw bytes
  and the JSON projection disagreed.
- Synthesizing at all discarded the operator's own bytes. A recorded `Host: evil.example`, or
  the duplicate `Host` this log already called a payload, was silently replaced — so the
  Host-header attack the operator imported could not reproduce.

Resolved as two halves of one rule: **a recorded Host goes out verbatim — order kept,
duplicates kept — and a Host is synthesized only when the source described none.** The
synthesized form now carries `host:port` unless the port is the scheme default
(`Builder.host_header`, reusing `Discover::Url.default_port?`). Sources that describe no
headers (`--urls`, OpenAPI) are the synthesize case; HAR/Postman/Insomnia are the passthrough
case. `Import::Raw` (Burp) never enters Builder and is unaffected.

Safe because gori already permits a Host that disagrees with the dialled host, deliberately:
the scope gate judges `Outbound.scope_url` — the host actually dialled — never the request
line or this header, which is what makes Host-header testing possible at all
([§3](#s3)). The two guards the entry above kept are untouched: `HEADER_INJECT` still rejects
CR/LF/NUL in any header, and `request_head` now applies the same check to the `host` it is
handed, since that field reaches the start of the head and could forge a boundary there.

### 2026-08-09: a crawler that will not read JavaScript cannot find a modern app

Refines: [P4](#p4).

Discover's two techniques both derive their targets from links, and both stopped at the same
wall. `Engine#extract_links` chose its parser from the response: robots.txt by role, a
`<loc>`-bearing body as a sitemap, an html-like content type as HTML — and **everything else as
`EMPTY_LINKS`**. The spider follows `<script src>` like any other link, so a run spent a real
request on the bundle, decoded it, fingerprinted it, and then discarded every route in it. On
anything SPA-shaped that is the whole application: an API route reachable only from JS is by
construction unlinked, so it was invisible to the spider *and* absent from any wordlist. The
same silence covered every JSON response.

Three changes, all inside the engine's existing gates:

- **`Extract.from_text`** takes the `else` branch. It looks for two shapes — an absolute
  http(s) URL, and a root-relative path *opening a quoted string* — because those are spelled
  identically in JS, JSON, YAML and plain text. The quote is the whole false-positive filter: a
  regex literal (`/foo/g`), a MIME type (`application/json`) and a date all fail it. It runs
  over inline `<script>` in HTML too, and `Engine#text_like?` keeps it off binary bodies, which
  a crawl following `<img src>` and `<link href>` meets constantly and which would each cost a
  full `String#scrub` to feed a regex no image can match.
- **`Engine::WELL_KNOWN`** replaces the hard-coded robots.txt/sitemap.xml pair with the
  registry: `sitemap_index.xml` (the Yoast spelling, and the majority of what `sitemap.xml`
  misses) and the `.well-known/` set, of which OIDC Discovery / RFC 8414 / RFC 9728 are the
  highest-yield documents gori fetches at all — one 200 names authorize, token, userinfo, jwks,
  revocation, introspection and registration as absolute URLs. `.well-known` and
  `.well-known/security.txt` *were* in the wordlist already, which is not the same thing: that
  probes them once per calibrated **directory**, never at the origin on a path-confined run,
  and reads nothing they say.
- **`Source::WellKnown`** carries them, and `Engine#well_known?` is the one predicate deciding
  both the routing and the confidence anchor. The 2026-07-26 entry above reasoned about
  "the seed and its two derived well-known paths"; nothing in that reasoning was about the
  number two. All of these are origin-anchored guesses at a fixed path, so all of them waive
  Layer 1 and the path confine, none of them waives Layer 2, and all of them are graded against
  the origin's soft-404 baseline rather than `record_page`'s raw-status trust — a wildcard-200
  origin answers 200 to `/.well-known/openid-configuration` exactly as readily as to
  `/robots.txt`.

Widening what one response yields makes the **orchestrator** the thing to watch, since
`consider_link` runs there and so does `enqueue_probes`, and that fiber is also the only one
dispatching jobs. Both were paid for in the same change: `Extract` de-duplicates within a body
and caps it at `MAX_LINKS`, and `Url.probe` derives a brute-force candidate by concatenation —
one string serving as both the frontier entry and the `seen` key, which are the same string for
any query-less URL. It is an optimization and never a second opinion: it declines every
candidate `Url.parse` would have rewritten, split or refused, and the caller falls back.
`bench/discover_extract_bench.cr` measures the directory loop at 546µs/805kB before and
233µs/251kB after, and `url_spec` pins `probe == parse` across the whole built-in list.

### 2026-08-09: a soft-404 baseline is a snapshot, and origins change their mind

Refines: [P4](#p4).

`Calibrate` recognises the four shapes of "not found" it was built for, and measuring it
against an origin serving all four confirms that: a custom-designed error page on a real 404,
a 200-everything soft-404, one that quotes the requested path back, and a 302-everything login
funnel each yielded the planted endpoint and nothing else. Two things it does *not* recognise
turned up in the same measurement, and they pull in opposite directions.

**A stale baseline reports the whole wordlist.** A `DirBaseline` is measured once, before a
directory's ~315 probes, and never revisited. When the origin's rate limiter tripped on the
8th request, every remaining probe diverged from that snapshot in status *and* length *and*
content — 0.50 + 0.25 + 0.35, clamped — so the run ended `320 found`, of which **310 were the
limiter, every one at confidence 1.0**. This is the ordinary case on a real engagement, not an
exotic one, and it is the worst failure the tool has: not a missed endpoint but a confident
lie, repeated 310 times.

A status guard (`429`/`503` are not evidence of existence) was considered and rejected as the
whole answer: the new uniform response is as often a 200 block page or a 403 as it is a 429,
so the shape to detect is *uniformity*, not a status class. `DirState` now carries the run of
consecutive cleared-and-alike outcomes, and `DRIFT_RUN` of them means the baseline no longer
describes the origin — re-measure the directory, and swap the new baseline into the `DirState`
every queued probe already holds a reference to. Three details are load-bearing:

- **The first member of a run is emitted; the rest are held.** At the moment it arrives, one
  diverging response is indistinguishable from a real finding, so it is reported. The second
  and later are held until the run either breaks (released — an ordinary directory pays only
  the latency of one more outcome) or reaches `DRIFT_RUN` (dropped). That bound is why
  `DRIFT_RUN` can be generous: raising it spends a few more requests, it does not leak more
  false positives, so 12 sits far above a real cluster of same-shell routes.
- **`drifted` is not enough; the baseline needs a GENERATION.** The flag covers the window
  between declaring drift and the re-measurement landing — and is cleared by the very swap
  that strands the probes still in flight, which were scored against the discarded snapshot.
  Caught in testing as a second false positive surviving the guard. A probe now reads the
  baseline and the generation together and carries the pair back; a mismatch means the verdict
  is evidence about nothing.
- **Re-calibration is capped** (`MAX_RECALIBRATIONS`). A limiter that relents and trips again
  would otherwise re-measure forever. Past the cap the directory stops producing findings and
  says so in `RunStats#drift_suppressed`, which all three surfaces now render.

**And the same measurement found the opposite error.** `WildcardOk` required
`fp_novel && length_div`, and the length band is proportional — `max(16, max // 20)`, 5% of the
page. A real page sharing the error page's template, which is what a CMS or SPA soft-404 always
is, lands inside that 5%: a 524-byte `/soft/admin` against a 545-byte soft-404 sat inside
`[518, 572]` and was never reported, however different its content.

Relaxing it to `fp_novel` alone produced **15,013 findings in one directory** against the
path-echoing origin — because there, content divergence *is* the echo. So the conjunction is
now conditional on a measured property rather than assumed, and the measurement is a byte
search, not an inference: each calibration probe looks for its OWN name in its OWN body. It
has to be direct, and the reason is the good kind of subtle. `Fingerprint.dynamic?` skips
all-hex runs of 12 or more so that ids and hashes cannot move a hash, and `bogus_name` is
exactly 16 hex characters — the reflected name is invisible to the very hash the reflection
would show up in. Inferring the echo from an out-of-cluster fingerprint fails too, and fails in
the direction that matters: one extra token in an 80-token page moves a simhash by fewer bits
than `simhash_distance`, while `swagger/v1/swagger.json` contributes four and clears it, so the
inferred test is *less* sensitive than the thing it predicts. The byte search costs no extra
request, and `DirBaseline#label` reports `wildcard-200 (echoes path)` so an operator can see
which of the two they got.

Net, on the five-variant origin: 320 findings with 310 false positives became 12 with 1 — the
single unavoidable one — while `/soft/admin`, which no configuration could previously surface,
is now found.

The echo conjunction and the "single unavoidable one" were both revised on 2026-12-11 (see
that entry): the echo is now cut out of the body, and one leaked row per drift holds only with
the dispatch-order rule added there.

### 2026-08-16: a race is a count on the plan, not a fifth attack Mode

Refines: [P0](#p0). PR #705.

The Fuzzer's Race (last-byte-sync) mode arrived as `Config#race_count : Int32?`
(`src/gori/fuzz/types.cr`) rather than as a member of `Fuzz::Mode`, which still holds exactly
`Sniper`, `BatteringRam`, `Pitchfork`, `ClusterBomb`.

`Mode` answers one question: how do payload lists combine into the sequence of requests a run
sends. All four members are read by `Generator`, and every one of them produces a stream of
*different* requests. A race produces N copies of the *same* request and bypasses
`Mode`/`Generator` entirely (`Fuzz::Engine#run_race`). Modelling it as a fifth member would
have put a value into an enum that the enum's only consumer cannot consume, and forced an
inert arm into the exhaustive `case` in all three surfaces — structure added to describe a
thing that does not have that shape.

The cost of the choice is that "race" is not spelled the way the other attack shapes are, and
a surface must know to read a second field. That is the right trade while `race_count` is the
only such knob; a second orthogonal send-shape would be the concrete second caller P0 asks
for, and the two should then be generalized together rather than one of them retrofitted into
`Mode`.

### 2026-08-16: a refused send is not an enforcement result

Refines: [P4](#p4). Issues #707, #710.

Extends the 2026-07-26 decision that a run which sends nothing says so, to the case where the
answer is not merely empty but *actively misleading*.

The Authorize tool replays one captured request under several identities and reports whether
access control held. Its verdicts therefore carry a claim about the target. When gori's own
Sandbox or an EXCLUDE rule refuses every send, the run has learned nothing about the target
at all — but the shape of the result is indistinguishable from the shape of a run where the
server rejected every non-baseline identity. Reporting that as `enforced` would state the
strongest possible finding on the strength of traffic that never left the process.

So `Authorize` reports `nothing_sent`, never `enforced`, when every send was blocked, and
says in the same breath that this is not evidence access control works
(`src/gori/mcp/tools/authorize.cr`, `src/gori/cli/run/authorize.cr`). The same reasoning
makes an all-skipped selection raise `PlanError::NothingToSend` carrying the per-flow skip
list rather than returning an empty plan: "we declined to test these four requests, here is
why" and "we tested them and found nothing" are opposite findings and must not share a
rendering.

Authorize also shipped in #707 as a TUI-only tool, against the convention in [§2](#s2) that
every tool reaches all three surfaces over a shared `Plan.build` seam. #710 added
`src/gori/authorize/plan.cr`, `gori run authorize` and the MCP `authorize_*` family. Recorded
here because the gap was not noticed until a structure review looked for it: a new tool's
parity is part of shipping it, not a follow-up, and the seam is the thing that makes the two
non-TUI surfaces cheap enough for that to be true.

### 2026-08-17: a WebSocket flow exports as its handshake plus `_webSocketMessages`

Refines: [P7](#p7). PR "HAR export/import WebSocket messages".

`Export::Har` skipped every `101` by status, on the stated grounds that HAR "has no
representation for WebSocket messages". That was true of the 1.2 spec and false of the format
as it is actually used: Chrome DevTools writes the transcript into an `_webSocketMessages`
array on the entry, and every reader that renders a captured socket reads it. The cost of the
skip was that the one artifact an operator hands to a teammate dropped the only evidence a
WebSocket test produces.

The two obvious repairs were both worse than the skip. Folding the messages into a fabricated
request/response writes an exchange that never happened and — as `skip_reason`'s own comment
says about a status-0 entry — imports straight back as a real one. Inventing a gori-native
field nothing else reads keeps the evidence unreadable to the reader it was exported for.

So the handshake is written as **itself** — it is a real request and a real response — and the
messages ride beside it in Chrome's field. `Import::Har` reads them back into `ws_messages`,
which makes the transcript part of the export→import→export fixed point rather than a one-way
rendering. P7 governs what survives: a message payload keeps its exact bytes, base64 when they
are not valid UTF-8, because an invalid-UTF-8 TEXT frame is an RFC 6455 §8.1 test case and not
corruption to repair. Control frames and the relay's own `[gori] …` advisory rows travel too,
in position, since where an advisory sits is what names the frames it is about.

Two things do not survive, and are stated where they are made rather than left to be
discovered: the V7 frame **shape** has no field in the format (`Export::Har.ws_messages`), and
a message time keeps millisecond fidelity, the same commitment `startedDateTime` already makes
(`Export::Har.epoch_seconds`). `Skip::WebSocket` still exists and now means exactly one thing:
a socket whose transcript is EMPTY, where the entry would carry the upgrade and stand in for
frames that were never captured.

### 2026-08-17: a length declaration is repaired only when asked, and only when unambiguous

Refines: [P7](#p7). PR 7 (the gRPC reframe opt-in).

A gRPC message carries a 5-byte length prefix, and an operator's edit — a hex edit in the
Repeater's gRPC tab, a fuzz payload spliced into the message — changes the payload without
changing that declaration. A real gRPC server rejects the result, and gori used to report
`3 sent · 0 errors` over it. That was fixed by *saying so*: `Fuzz::Progress#grpc_stale`
counts the requests a payload left mis-framed and every surface names it once.

The obvious next step — resync it, the way `Content-Length` is resynced — is the one P7
forbids by default. A deliberately-wrong length prefix is one of the standard gRPC parser
tests, and the same argument `--verbatim` makes for Content-Length makes it here: the bytes
are the test case. So the repair is **opt-in** (`--reframe-grpc`, MCP `reframe_grpc`,
`Fuzz::Config#reframe_grpc?` / `Repeater::PlanOptions#reframe_grpc?`), default **false**, and
the two length declarations in one request deliberately carry **opposite** defaults:
Content-Length is recomputed unless told not to, the gRPC prefix is left alone unless told to.

Even under the opt-in the repair happens only where it is UNAMBIGUOUS. `Proxy::H2::Grpc.reframe`
answers nil — leave the bytes — for a body that already frames end-to-end, for a
client-streaming body (where every prefix present is honest and collapsing them would send a
different message), for a broken streaming body (where "which message grew?" is no longer
answerable from the bytes), and for `grpc-web-text` (whose frames are base64, so no rewrite
stays size-preserving). What is left is the unary case, which is the same shape the Repeater's
gRPC tab has always called reframable. A request the reframe declines is still counted and
still named, so the opt-in never trades a warning for a corrupt body.

Being size-preserving is what lets it run late: only the four length octets change, so the
Content-Length framed over the body stays correct and `Fuzz::Generator`'s payload spans do not
move. It is applied where each tool's bytes become the message — `Generator#emit`, beside the
Content-Length pass, for fuzz; `H2Engine.parse_request` for the Repeater, so the projection
`encoded_request` reports the wire through (MCP `effective_request`, `run show --format raw`)
shows the bytes the send will actually put on it.

### 2026-08-17: Authorize identities are session slots; Bindings is per-slot

Refines: [P4](#p4), [P5](#p5). Extends the 2026-08-16 Authorize entry.

gori had no multi-session primitive. `Env` is one value per key, and `Bindings` (#501) was a
single process-global name→value table, so a project could carry exactly one `$SESSION` at a
time. Authorize needed several and grew its own private answer: an `Identity`, which was a
static header overlay it applied to a captured request before replaying it. That answer was
right and it was in the wrong place — every *other* send seam needed the same thing, and a
second copy under a second name would have made "the admin session" mean one thing in the
Authorize tab and another at a Repeater send.

So there is one type. A **session slot** (`src/gori/session_slot.cr`) is a name, a header
overlay (`set_headers` upsert / `remove_headers` strip), and the extract rules whose observed
values belong to it. `Authorize::Identity` is an alias of it, and the two persist as one JSON
list in one settings row — still keyed `authorize_identities`, because an existing project's
identities *are* its slots and renaming the row would orphan them on upgrade.

`Bindings` is namespaced by that list (`src/gori/session_slots.cr`). A rule some slot claims
writes that slot's table; a rule no slot claims keeps writing the one global table it always
did, which is what makes every playbook written before slots existed keep working unchanged
(`docs/content/playbooks/carry-a-session.md`). Resolution reads the global table with the
**active** slot's written over it, so a slot *shadows* a name rather than introducing a second
syntax to spell — `$SESSION` stays `$SESSION` and the active slot decides whose it is.

The active slot is the send context, and it is applied at the seams that own a request going
onto the wire — `Repeater::Sender`, `Fuzz::Sender`, the intercept forward, and `--bind-from`
by way of the first. `Env.overlay_slot` runs *after* `Env.expand_bindings`: the message's own
references resolve first, then the identity is written over the result, and a `$NAME` inside a
slot's own header value resolves against that slot's table (so `Authorization: Bearer $SESSION`
means one thing on the "admin" slot and another on "user", off one persisted string each).

Three lines this deliberately does not cross:

* **The overlay is header-only.** Content-Length never moves and the body is byte-exact, which
  is what makes it safe to apply to bytes the operator did not author — a captured replay, a
  fuzz template with its payload already spliced. `as-captured` (and no slot at all, the
  default) is the no-overlay baseline.
* **Values still never reach disk.** A slot changes *where* a value lives, never *whether* it
  persists. The active pointer is memory-only for the same reason: restoring "admin is active"
  into an empty admin table on reopen would hand the next send an overlay whose `$SESSION` is
  literal — a 401 with no visible cause.
* **No cookie jar and no auto-login.** A slot carries headers the operator wrote and bindings
  gori observed. RFC 6265 storage, path/domain matching and expiry are a different feature with
  different failure modes, and a macro that decides for itself when to re-authenticate is gori
  acting behind the operator's back (P4). `--bind-from` already replays one flow the operator
  named, which is the same job done explicitly.

The surfaces for selecting and editing slots (TUI, `gori run`, MCP) landed next — see the
2026-08-17 *session slots reach all three surfaces* entry below.

### 2026-08-17: an h2 intercept may buffer a complete body; Match&Replace body still forces h1

Refines: [P4](#p4), [P6](#p6), [P7](#p7). PR #6.

Every HTTP/2 intercept hold used to cover the HEAD only. The reason was structural rather than
a limit: `H2::StreamGate` defers a stream's opening header block and *parks every frame that
arrives behind it* — nothing may overtake a deferred head (RFC 9113 §5.1.1) — so the body was
already in gori's hands, and the hold showed a human the head anyway. A body typed into the
editor was discarded, and `Interceptor::Item#head_only?` existed to let each surface say so
before it acked an edit it could not apply.

The hold now covers head+body when the message declares a `content-length` at or under
`H2::StreamGate::MAX_HOLD_BODY` (1 MiB), or when its head carries END_STREAM and so *is* the
whole message. The queue row then carries the entity, an edit's body is the operator's, and
`release_locked` re-frames it into DATA — moving END_STREAM onto the last DATA frame when the
head had carried it, and leaving it on the trailers when trailers end the message.

Three exclusions keep the head-only hold, each for its own reason rather than by omission:

* **No declared length** — a streaming upload, SSE, a gRPC stream. Buffering means waiting, and
  a body whose end gori cannot predict is a wait with no end ([P6](#p6)).
* **Over the ceiling.** 1 MiB is deliberately below h1's own hold ceiling
  (`ClientConn::MAX_REWRITE_BODY`, 16 MiB), and the asymmetry is the protocol's: an h1
  connection carries one request, an h2 connection multiplexes ~100 concurrent streams, so the
  same number would be a per-connection budget 100x larger on a single-threaded scheduler.
* **A PADDED DATA frame.** Stripping §6.1 padding is `Assembler#data_block`'s job, and a second
  copy of it on the pump fiber would raise where the assembler projects around the failure.

Two consequences are worth stating because they are behaviour changes, not refinements:

1. **The queue row appears when the message finishes arriving, not when its head does.** That is
   h1's own timing (`ClientConn` reads the whole entity before `hold_request`), but on h2 the
   wait also delays later stream opens behind it, because releases follow `@opens` order. It is
   bounded by the declared-length gate — gori only ever waits for an end it can predict — by
   `check_ceiling`, which fails the whole run of slots open past `MAX_DEFERRED_BYTES` plus the
   body it agreed to buffer, and by toggle-off. That last one needed a new seam: a hold still
   buffering has no queue row, so `Interceptor#toggle`'s release cannot reach it. The gate asks
   `Interceptor#holding?` when a frame arrives instead, which is sufficient rather than merely
   cheap — a waiting slot with nothing behind it blocks nobody, and a stream blocked behind one
   only becomes blocked when its own frames reach the gate.
2. **`restore_content_length` does not run on a buffered hold.** The R3-F2 rule (#513) reverts a
   `content-length` an editor computed *for* the operator, because on a head-only hold it
   described bytes gori was not going to send. When the body is held, the edit's body *is* what
   gori sends, so a synced value is simply true and a mismatched one is the §8.1.1 probe the
   operator opened the editor to run. Both go out verbatim — which is what h1 already does with
   the identical edit ([P7](#p7)).

**Match&Replace over a body still forces the h1 downgrade** (`Tls::Tunnel#h2_candidate?`), along
with a body-scoped extract rule and a short-circuit stub, and this decision does not weaken that.
A hold buffers *one* message a human is already waiting on, under a declared length, with the
operator watching. A body rule rewrites *every* matching message on the connection, unattended,
including the ones with no declared length at all — the shapes the hold explicitly refuses to
buffer. They are different bargains, and the downgrade is the honest answer for the second one
until #492 step 5 makes it unnecessary.

### 2026-08-17: a channel that cannot carry the bytes is not a reason to refuse the edit

Refines: [P7](#p7). The WebSocket half of Intercept and of Repeater.

Two surfaces had, for the same reason, stopped short of what the operator was holding the
message to do.

The intercept editor refused to open on a WebSocket BINARY message (opcode 2). The refusal
was correct about its premise — the TextArea round trip is `String.new(raw)` → char ops →
`.to_slice`, which is lossy on non-UTF-8, and on WebSocket that is the common case rather
than the exception — but it answered a *channel* problem by removing the *capability*. You
could hold a protobuf frame, read it, forward it and drop it, and not flip the byte you were
holding it to flip. The answer is the byte channel gori already had: `Tui::HexEdit`, the
Repeater's `^X` buffer, an `Array(UInt8)` that never becomes a String
(`src/gori/tui/intercept_view.cr`, `hex_editing?`). The lossy path is still never taken; it
is simply no longer the only path offered. Where a surface genuinely has no byte channel the
refusal stands and is named — MCP `raw` and CLI `--raw` are text, and both point at
`raw_base64` / `--raw-file` instead.

The WebSocket repeater wrote every recorded client→server message and only then read
(`src/gori/repeater/ws_engine.cr`). A socket carries a conversation, so a script whose Nth
message depends on the answer to the (N-1)th replayed as a burst the server was answering out
of step, and the transcript listed every "out" row ahead of every "in" row whatever the wire
order had been — a derived view contradicting the bytes, which is what P7 exists to forbid.
It now sends one message, drains the answer, and sends the next; the caps and the reassembly
buffer became session state (`DrainState`) so they still bound the whole run and a message
fragmented across an idle gap is still one message. Draining between messages is also what
lets the engine learn mid-script that the peer closed or went away, so it stops and reports
how far it got rather than appending "out" rows for bytes it never wrote. A CLOSE the
*operator* wrote is not a stop condition: "data frames after a CLOSE" is a §5.5.1 test, and
this engine deliberately lets them run it, as it already lets them send a lone CONT or an
unmasked frame.

Not changed, and not by omission: `permessage-deflate` stays unnegotiated and
`Sec-WebSocket-Extensions` stays stripped, and a WebSocket message is still held only when the
catch condition names `proto:ws`.

### 2026-08-17: a declared length is not a deadline

Refines: [P6](#p6). Extends the h2-intercept-buffers-a-body entry above. PR #11.

That entry called the buffering wait bounded, and named its bounds: the declared-length gate
(`holdable_body`), `check_ceiling`, and toggle-off. Two of those three count **bytes that
arrived**, and the third needs a human. So the shape none of them saw was the peer that sends
*nothing*: `POST` with `content-length: 4096` and then silence. No byte arrives, so the ceiling
has nothing to measure; no queue row exists, so `Interceptor#toggle`'s release has nothing to
hand back; and in the request direction that slot sits at the head of `@opens` with every later
stream on the connection parked behind it. A `content-length` promises how big a body is, not
that it is coming.

The wait now has a clock as well as a ceiling. `Slot#waiting_since` is stamped when the hold
starts buffering, and `check_waiting_locked` — which already ran on every inbound frame, for
toggle-off — gives the wait up past `H2::StreamGate::HOLD_WAIT_DEADLINE` (5 seconds) **with
intercept still on**. The exit is the one that was already there rather than a new refusal:
`queue_hold_locked(slot, held, nil)`, i.e. the head-only hold every h2 intercept had before
PR #6. The operator gets a row to forward or drop, the streams behind it move as soon as they
do, and the DATA that eventually turns up streams past untouched.

Still frame-driven, still no timer fiber, and that is the same argument the toggle-off check
makes rather than a weaker version of it: a waiting slot with nothing behind it costs nobody
anything, and the frame that makes a second stream *blocked* — its own HEADERS — is itself an
arrival at this gate, which checks before it defers. A fiber per buffering hold would buy only
the case where the wait is free, and would buy it on the pump's own path ([P6](#p6)).

The cost is stated rather than hidden: a genuinely slow upload that takes more than five
seconds between its head and its last DATA frame is shown to the operator head-only, and its
body goes out unedited. That is a real regression against "the row carries the entity" for slow
honest peers, and it is the trade — gori cannot tell a stalled peer from a slow one without
waiting, and the thing on the other side of the wait is every other stream on the connection.
Nothing else moves: `MAX_HOLD_BODY`, `check_ceiling`'s blasting-peer disposition, and the
"the row appears when the message is complete" timing for bodies that arrive in time are all
unchanged.

### 2026-08-17: a WebSocket drain deadline bounds work, not waiting

Refines: [P6](#p6). Extends the interleaved-WebSocket-repeater entry above. PR #12.

Interleaving made every recorded message wait out an idle gap before the next one left, and
`DRAIN_DEADLINE` was still charged the whole exchange from one `DrainState#started`. So the
60s deadline had quietly become a cap on SCRIPT LENGTH: at the TUI's 3s idle a healthy
30-message subscribe/ack replay was cut off around message 20 — by an origin that had answered
every single message promptly — and `with_unsent_note` blamed "a capture cap", pointing the
operator at `MAX_RECV_*` knobs that had nothing to do with it.

Idle waiting is not work, so it is not charged. A read that ends in `IO::TimeoutError` produced
no frame, and `DrainState#credit_idle` pushes `started` forward by exactly that gap; what the
deadline measures is time spent READING frames, across the whole exchange. The three capture
caps (`MAX_RECV_MESSAGES`, `MAX_RECV_BYTES`, `MAX_DRAIN_FRAMES`) are unchanged and stay
session-wide — they bound how much was captured, which is a different question from how long
the engine ran.

The deadline still exists and still fires, on exactly the case it was written for: an origin
that never goes idle (a keepalive cadence under the idle timeout) is credited nothing, stays
100k frames clear of `MAX_DRAIN_FRAMES`, and would otherwise pin the tab "inflight" for hours.
That stop is now NAMED as the deadline in the unsent-message note, distinct from a capture cap,
because the two have different fixes.

`WsEngine.send` takes the deadline as a parameter defaulting to `DRAIN_DEADLINE`, for the
reason `idle` is already one: the bug is a RATIO (a script longer than `deadline / idle`
messages), and a spec cannot demonstrate it at 60s-scale in a run anyone will wait for. No
surface passes it.

### 2026-08-17: session slots reach all three surfaces

Refines: [P1](#p1), [P4](#p4). Extends the 2026-08-17 session-slots entry. PR #10.

The engine landed with no way to reach it: a slot could only be edited from the Authorize
tab's identities card, and NOTHING could select the active one, so `Env.overlay_slot` was a
seam every send seam called and no operator could arm. This closes that on all three
surfaces at once, as thin adapters — no engine was re-derived, and the layering check
(`spec/layering_spec.cr`) still finds no surface name in `session_slot.cr` /
`session_slots.cr` / `bindings.cr`.

The split each surface makes is the same, and it is the persistence split: **the list is
configuration, the active pointer is send state.**

* **List editing** is one method set on `SessionSlots` (`add` / `update` / `remove` /
  `set_baseline`), so "exactly one baseline" is decided once rather than three times. The
  TUI's identities card is unchanged as a card — but it now reads and writes through
  `Session#slots` instead of the settings row underneath it. That was a live bug: the card
  wrote `Store::AUTHORIZE_IDENTITIES_KEY` directly, so the registry `Bindings` and
  `Env.overlay_slot` hold kept the pre-edit list, and the Authorize tab and a Repeater send
  disagreed about what "admin" was until the project was reopened.
* **Activation** is a picker (`session.slot`, Global/palette, plus a clickable `session:NAME`
  top-bar chip) in the TUI, `set_active_session_slot` on MCP, and `--slot NAME` on
  `gori run repeater|fuzz|mine|sequence|discover`. There is deliberately no
  `gori run session activate`: a `gori run` process sends and exits, so a pointer has nothing
  to span, and persisting one is the exact failure the engine entry rules out. Typing it
  anyway is answered with the flag rather than "unknown subcommand".

Two consequences worth stating because they are UX contracts, not details:

1. **The active slot is READ OUT wherever a send is initiated.** An overlay is applied after
   the editor's bytes, so the Repeater pane shows one request and the wire carries another;
   the `session:NAME` chip, the Repeater's `sending as NAME → host` line, `gori run`'s
   `slot: sending as NAME` on stderr, and MCP's `active` field are the four places that
   reconcile them. The chip is ABSENT while nothing is active — as-captured is the default,
   and a chip that only appears while an overlay is in force makes its appearance the signal.
2. **`--slot` is applied before `--bind-from`.** The seed replay fills the tables of whichever
   slots claim each matched rule, and the run then resolves `$NAME` out of the active one; the
   other order would seed one identity and send as another.

Header values are `[REDACTED]` by default on both new list surfaces (`gori run session list`,
MCP `list_session_slots`), matching `list_env` and the identities card's names-only rows: a
slot's whole job is carrying a credential, and a list is scrollback. `--set` / `set_headers`
parse through `Discover::Headers.parse_lines` — the same parser the TUI form uses — so a
CR/LF-carrying value is refused by name on every surface rather than dropped on one.

### 2026-08-17: the reframe default splits by surface, and hex-editable is not reframe-on-send

Refines: [P1](#p1), [P4](#p4), [P7](#p7). Extends the 2026-08-17 gRPC-reframe entry. PR 13.

The reframe opt-in landed on two of the three surfaces. `gori run fuzz --reframe-grpc` and MCP
`reframe_grpc:` set `Fuzz::Config#reframe_grpc?`; the TUI's Fuzzer never did, so a knob that
exists in the engine was unreachable from the tab most operators actually fuzz from. That is
now a toggle on the ADVANCED card, sitting directly under `Auto Content-Length` because they
are the same kind of knob pointed at the two length declarations one gRPC request carries —
and carrying the opposite default, exactly as the engine entry says they must. The view
neither reframes nor decides what is reframable: it sets one boolean on the `Fuzz::Config`
that `build_engine` already hands `Plan.build`, and `Generator#emit` is unchanged.

The Repeater's gRPC tab had the inverse problem: it reframed *always*, because
`grpc_reframable?` was one flag meaning both "unary, so the payload is hex-editable" and
"reframe on send". Those are different kinds of fact — the first is a property of the capture,
the second is a decision — and fusing them meant the tab could not send what
`gori run repeater send` sends by default. They are split (`grpc_reframe?`, `␣F:FRAME`,
`repeater.toggle-grpc-reframe`); `^X` still needs the first, and only the second is flippable.

**The two defaults differ on purpose, and that is not a parity gap.** Headless the default is
off (P7): the operator names bytes and gori sends them, and a deliberately-wrong length prefix
is a standard gRPC parser test. In the Repeater's gRPC tab the default is **on**, because the
tab's whole reason to exist is that `^X` produces a well-formed unary message — a stale prefix
after a hex edit is the trap the tab already avoids, not a test anyone typed. Turning it off is
how an operator asks for the headless behaviour, and the badge says which one is armed. The
Fuzzer stays off on every surface: there the payload comes from a wordlist, not from a hand
edit, and `Fuzz::Progress#grpc_stale` already reports what a stale prefix cost the run.

Neither toggle is persisted anywhere new. The Repeater's is view state with the same lifetime
as its sibling send knobs (reset to on by `load_grpc`, carried by a tab duplicate); the
Fuzzer's rides the existing `config_json` blob, read back as `|| false` — the opposite of
`update_cl`'s `!= false` — so a session saved before the key existed starts OFF rather than
silently reframing bytes the operator never asked to repair.

---

*Keep this document honest against the code. When you change a subsystem it describes, update
the matching section; when you cite a principle inline, use the labels above.*

### 2026-08-19: a case fold that costs 10x is bought only where it is needed

Refines: [P6](#p6). PR: source audit.

QL's substring fields (`host:` / `path:` / `url:` and bare free text) folded the NEEDLE with
Crystal's full-Unicode `downcase` and the HAYSTACK with SQLite's built-in `lower()`, which is
ASCII-only. For a needle carrying a non-ASCII letter the two never met: a captured
`/Überweisung` was unreachable by `path:` in EVERY spelling, and `InterceptFilter` — the
in-memory implementation of the same predicate — matched the row while History did not. That is
the SQL-vs-memory divergence the 2026-08-13 scope entry already ruled against.

`gori_ci_contains` (Crystal's `downcase.includes?` as a per-connection UDF, `Store::ScopeMatch`)
answers it exactly, and `scope.cr` already routes a `string` rule through it. Routing EVERY
substring term through it does not: measured over 100k flows, `host:` answers in **7ms** through
`lower(col) LIKE ?` and **71ms** through the UDF. Both forms full-scan, so the 10x is not a lost
index — it is a Crystal callback plus two String allocations per row, and History recompiles this
filter on every keystroke. P6 says never stall the data path, and 71ms per keystroke is a stall.

**So the fold is chosen by what the NEEDLE contains** (`QL.contains_cond`): an ASCII needle keeps
the native LIKE, a non-ASCII needle takes the UDF. Every ASCII character folds identically in the
two implementations, so the fast path is exact for the needles that take it — and the whole
pre-existing `spec/ql_spec.cr` SQL corpus is unchanged, which is the evidence for that claim.

Two things this deliberately accepts, recorded rather than hidden:

1. **A residue on the fast path.** A haystack character that folds INTO ASCII under Unicode but
   not under `lower()` — `İ`→`i`, `K`(U+212A)→`k`, `ſ`→`s` — stays unreachable by an ASCII needle.
   Closing it means paying the 10x on every query to serve a case nobody has reported.
2. **Two spellings of one predicate**, which the scope entry warns about. It is safe here only
   because `host`, `method` and `target` are all `NOT NULL`: a NULL haystack would make the arms
   disagree under `NOT` (`NOT (NULL)` drops the row, `NOT (0)` keeps it). A nullable column added
   to this set must re-derive that, not inherit it.

### 2026-08-20: the received request-line is judged by a different rule than the one gori writes

Refines: [P7](#p7). PR: recent-merge audit.

`Codec::Http1.request_token_safe?` is the one home for "may this text go on a request line as one
token" — CR/LF/NUL/SP/HTAB/DEL all refused — and AGENTS.md lists re-deriving it next to a new
caller as a trap. #729's non-HTTP detector (`looks_like_http_request?`) cited that rule and applied
it to the first received byte. Doing so was the trap in the other direction.

The rule is correct for a line gori **synthesizes** (Discover's crawled `href`, the MCP request
builder, the fuzzer's redirect follower): there, an SP is gori forging a request the operator did
not write. It is wrong for a line gori **receives**, where an SP is the operator's payload.
` GET /admin HTTP/1.1` — whitespace before the request-line — is a standard smuggling / WAF
parser-differential probe, and it was being killed at the connection with the flow blaming
`network.tls_passthrough` for the tester's own request. That is exactly the false-positive class
the predicate's own comment swears off, and it sat one row from the `\r\n`-prefixed case
`spec/proxy/codec/http1_spec.cr` already protected.

**So SP and HTAB are carved out of the detector's reject set** (C0-minus-whitespace, plus DEL). No
binary preface begins with SP or HTAB — MQTT `0x10`, AMQP `0x00`, a TLS ClientHello `0x16` are all
caught unchanged — so the carve-out costs nothing the detector exists to buy.

Two things this accepts, recorded rather than hidden:

1. **A whitespace-prefixed non-HTTP protocol waits out the head deadline** again, exactly like the
   SSH/SMTP text banners #729 already documented as a known gap. Same trade, same reason: on the
   first byte a banner and a payload are indistinguishable, and gori does not guess.
2. **Two rules for one shape**, which is normally the thing to avoid. The split is the point here:
   `request_token_safe?` governs what gori WRITES, `looks_like_http_request?` what it READS, and
   a future reader tempted to unify them should re-read P7 first.

<a id="d-2026-08-20-connect-peek"></a>

### 2026-08-20: a CONNECT gori cannot decode is refused in the open, not relayed in the dark

Refines: [P4](#p4), [P7](#p7). Extends the entry above and #729. PR: #755.

#729 closed the case with bytes to judge. The two it left are both on the TLS path, and both were
silence rather than misclassification: a client that sends **nothing** (SMTP/IMAP/POP3/MySQL — the
SERVER greets first) timed out into `ClientConn#run`'s blanket rescue, and `handle_connect`'s peek
routed `0x50` to the h2c relay and **everything else to a TLS server handshake**, so SSH-over-
CONNECT died in OpenSSL — after `reflect_origin_h2` had already fired a real ALPN-`h2` ClientHello
at the SSH server's port.

Two decisions worth writing down, because both had a tempting alternative.

**The timeout stays; what is RECORDED gets narrower.** "Not HTTP" cannot be separated from "slow
HTTP" by clock (#729), and shortening the wait weakens the slowloris bound `HEAD_DEADLINE` exists
for. So the fix is a predicate, not a duration: a flow is recorded only for a connection that sent
**zero** bytes (`Http1::HeadTimeout#received`) and had **never carried a request**
(`@saw_request`). Drop either term and the normal end of a healthy keep-alive connection starts
writing flows, which is the noise that makes the signal worthless. One innocent shape survives
both terms — a browser's speculative preconnect — and is named in the message rather than filtered
out, because on the wire it is not distinguishable from the case being reported.

**Both halves of the peek widened, not just the TLS one.** `0x50` is `POST`, `PUT`, `PATCH` and
`PROPFIND` as well as `PRI`, so the same one-byte assumption sent a plaintext request tunnelled to
port 80 into the HTTP/2 relay — which dials the origin and then dies at `Frame.read_preface` —
while the identical request spelled `GET` took the refusal arm. Behaviour split on the first letter
of the method. `Server` had already solved this for its listeners with a four-octet floor and a
comment stating that a CONNECT tunnel carries only a ClientHello or a preface; that premise is what
this entry refutes, so the predicate moved to `H2::Frame.preface_prefix?` and the TLS twin to
`Tls::ClientHello.record_start?`. Both callers now share one home, and only the two arms that
COMMIT to a protocol read past the first byte — every refusal still decides on one octet.

**A non-TLS CONNECT is refused, not blind-tunnelled**, though the code to relay it sits in the
next branch and doing so would make `ssh -o ProxyCommand='nc -X connect …'` work with no operator
action. #729 turned that trade down on its own terms and it still holds: a silent uncaptured relay
is the anti-pattern `settings/network.cr` names ("a bypassed host is otherwise INVISIBLE"), and
gori already HAS an explicit per-host spelling of exactly that relay. `Settings.tls_passthrough?`
is consulted one branch ABOVE the peek, so the refusal's advice is a one-step fix rather than a
description of some other mode — and the operator, not the first byte on the wire, decides which
hosts leave the capture path (P4).

**The listener peek needed the record too, not just `ClientConn`.** `Server#serve_reverse` and
`#serve_transparent` route on `client.peek`, which blocks *before* any `ClientConn` exists — and
those listeners are the only ones a plaintext server-speaks-first protocol can reach, since
SMTP/IMAP cannot traverse a forward proxy without a CONNECT. (The `socks5` listener, added later,
is a third: it reuses `peek_first` and records the same way, plus its own record for a client that
never sends the greeting.) Recording only in the request loop
would therefore have put the fix everywhere except where #729 says it matters most. Hence
`ClientConn.record_silent_client` in class form: one sentence, reachable without an instance. Those
two sites re-raise after recording, so the accept path still closes the fd and frees the slot — the
change is the silence, not the teardown.

Four things this accepts:

1. **`handle_connect`'s peek read staying silent when IT times out.** A client that opens a tunnel
   and then holds it without a ClientHello is a speculative preconnect, and it is not the shape
   above either — that one sent zero bytes, this one sent a CONNECT. A client that genuinely must
   let the far side speak first is served by listing the host, which skips the peek entirely.
2. **`Tunnel#intercept`'s handshake failure is a `gori.log` line, not a flow**, unlike the
   refusals beside it. There is no `RawRequest` to project one from — the request is exactly what
   the failed handshake prevented, the same reasoning `serve_h2c_prior_knowledge` already applies
   to its own refusal — and the dominant member of that population is a client that does not trust
   the CA yet, which retries. Threading a reason back out through the `TlsMitm#intercept` seam so
   `handle_connect` could record against the CONNECT it holds is the alternative, declined on
   seam-churn grounds for a diagnostic that says the same sentence every time.
   `intercept_self_page` keeps its bare rescue: a client reaches the CA-download page *because*
   it does not trust the CA, so a failure there is the expected first step, not a fault to report.
3. **One flow per silent connection, uncapped** — and the same for `refuse_non_tls_connect`. The
   bounded form (`notice_downgrade`'s once-per-{host, reason} set) is not reachable from a
   per-connection object, and both new records match the discipline of the sibling they sit
   beside: `record_non_http` (#729) and `refuse_h2c` (#731) each write one flow per occurrence for
   an equally retry-prone population. `Server`'s `MAX_CONNECTIONS` slot cap bounds the rate. If
   this floods, the four should get a shared bound together, not one of them alone.
4. **A text banner that speaks and then waits is still silent** — an SSH client that sends its
   banner and blocks for the server's has `received > 0`, so the zero-byte term excludes it. That
   is the term that keeps a slowloris drip from writing a flow per connection, and the banner is
   indistinguishable from a version-fuzzing payload on the first line anyway (the entry above).
   #729 left three shapes; this closes the two that can be told apart from a payload.

### 2026-08-22: an h3 `Alt-Svc` is removed only because the operator said so, and never in silence

Refines: [P4](#p4), [P7](#p7). No issue — the HTTP/3 half of a protocol-coverage sweep.

gori does not intercept HTTP/3. QUIC is UDP and every listener here is a TCP socket, so an
origin answering `Alt-Svc: h3=":443"` is inviting the client onto a transport nothing in this
process can read. What gori had was detection — `Probe::Passive::Tech`'s `tech_http3` and the
once-per-host `alt_svc_h3` event — and no remedy, which leaves the operator holding the one
failure mode where "I found nothing" and "I could not see it" look identical.

`network.strip_alt_svc` is that remedy, and it is **off by default** because of P4 rather than
caution. gori edits a message the operator did not ask it to edit in exactly one place today,
and that place earns it: leave `Sec-WebSocket-Extensions` in the handshake and History presents
a deflate stream as the payload, so not editing would make gori lie about its own capture. An
unstripped `Alt-Svc` costs no capture fidelity. It costs a client, silently — which is a reason
to offer the switch, not to throw it for the operator.

Three decisions inside it:

1. **Per field, and only the fields that advertise h3.** `Alt-Svc: clear` is RFC 7838's "forget
   the alternatives you cached", the one spelling of this header gori most wants delivered; a
   plain `h2=":8443"` alternative is another TCP port, still tunnelled and still captured.
   Neither is removed. A field naming both goes whole rather than being re-spelled: value
   surgery would put gori's own rendering of a remote-chosen field on the wire for a saving
   that buys no visibility.
2. **Before Match&Replace, on both transports** — the opposite of where the 101's
   `Sec-WebSocket-Extensions` strip sits, and not in disagreement with it. That one prevents a
   protocol desync and so must have the last word over any rule. This one is a blanket policy,
   so a response rule that puts the header back is the operator saying so about ONE host,
   explicitly, and that outranks a switch they threw for all of them.
3. **The store keeps what gori delivered**, which is the answer a Match&Replace head rewrite
   already gives, and the flow's `advisory` quotes what was removed. The consequence is worth
   stating rather than discovering: the passive rule reads the STORED head, so a CAPTURED
   response stops fingerprinting `tech_http3` once the strip is on. That is the right trade in
   both directions — the advisory carries the same evidence per flow, and the event was a
   warning about a bypass that can no longer happen. It is the proxy path only: a response
   gori itself elicited (Repeater, Fuzz, Discover, MCP `send_request`, import) is built by
   `Outbound`, never reaches the seam, and still carries the origin's `Alt-Svc` — which is the
   right way round, since the strip exists to keep a CLIENT on a readable transport and gori's
   own sender has no client to lose.

On HTTP/2 the strip costs the connection its HPACK passthrough: removing a field means
re-encoding the block, and re-encoding is one-way per direction (see `H2::HeadRewrite`'s class
comment), so every later response head on that connection is re-encoded too and gori's encoder
does not index. That is a bytes-on-the-wire price the operator buys visibility with, paid only
while the switch is on — and it is why the h2 half filters the decoded fields directly instead
of going through the h1-text rewrite seam, which refuses any head it cannot round-trip and
would therefore skip exactly the heads most worth stripping.

The parse has one home (`Gori::AltSvc`) and the probe rule delegates to it. Two spellings of
"advertises h3" would mean a flow flagged for a header gori had already taken off the wire, or
a header removed with nothing saying so.

Not addressed, and not fixable here: a host on `network.tls_passthrough` is never decrypted, so
its `Alt-Svc` cannot be stripped; and an h3 route can reach a client out of band (a DNS HTTPS
RR), which no response-side strip reaches. Nor is a field-name spelled with whitespace before
the colon (`Alt-Svc : h3=…`) — `parse_headers` keeps that name unstripped, so gori's own gate
does not recognise the field either, and a conforming recipient rejects it too (RFC 9112 §5.1).
The scan takes `parse_headers`' CRLF line view precisely so that it can never see a field the
projection did not: an LF-framed scan reached inside a value that smuggled a bare LF, and the
head it left behind cost the client a 200 it had been receiving with the switch off. An
obs-fold continuation is dropped with the field it belongs to, and the block is handed the
JOINED value — more than the projection records, deliberately, because this decides what
leaves the machine rather than what gori filed.

### 2026-08-22: a SOCKS5 listener is the pinned-destination path, with the CONNECT threat model

Refines: [P1](#p1), [P7](#p7). No issue — the inbound half of a protocol-coverage sweep.

gori spoke SOCKS5 in one direction only. `network.upstream_rules` has reached an origin THROUGH
someone else's SOCKS proxy for some time (`ssh -D`, Tor, a jump host), while a client that can be
pointed at a proxy but not at an HTTP one — `ALL_PROXY=socks5://`, a runtime whose only proxy
setting is SOCKS — had no way in short of a kernel redirect rule. The `socks5` listener mode is
that way in.

**It is not a new MITM path.** After the handshake, a SOCKS5 connection is the transparent
listener's situation with a better answer: a `{host, port}` from outside the byte stream, routed
on the first byte into the same three arms. `serve_transparent_tls` became `serve_pinned_tls`
when it acquired its second caller, which is what the body always was — TLS whose destination
was DECLARED rather than requested in-band, by the kernel or by a CONNECT request.

**The cleartext arm takes `fixed_host`, not `origin_dst`.** The reverse listener's shape, not
the transparent one's. `origin_dst` pins the DIAL and nothing else, which is right when the
destination came from the kernel and the `Host` header is the only name anyone has; here the
client DECLARED an authority, so on that arm the authority is what History and the scope gate
are told, and a `Host` the same client also chose does not outrank it. The header still goes to
the origin byte-exact (P7) — it is the client's own bytes, and gori is not being asked to
rewrite them. `CONNECT` is refused outright on any pinned connection, reverse included: it is
the one request shape that never reaches `resolve_forward`, so answering it at all would make
the pinned destination negotiable by the client that was just pinned to it.

**On the TLS arm the SNI still wins the NAME**, and that is not the same claim reversed. A
certificate has to be minted for the name the client is about to verify, so `serve_pinned_tls`
keeps `sni || dst[0]` — the leaf, the passthrough list, the Sandbox and History all follow the
SNI — while the DIAL is pinned to the declared destination. That is the split transparent mode
already had between a name and an address, and it is why `dial_addr` carries the SOCKS
destination rather than replacing the name with it. A ClientHello with no SNI falls back to the
declared destination for both.

**The guards do not come with the path.** `serve_transparent` deliberately carries no self-loop
test: `OrigDst.lookup` already refuses the socket's own address, and on that listener nothing
else chooses a destination. SOCKS5 hands the choice to the client, which is the forward-proxy
CONNECT threat model, so it gets the CONNECT answer — the loop test and the Sandbox gate both
run BEFORE `succeeded` goes back, and each refusal is a reply code (0x02, "not allowed by
ruleset") the client can report rather than a connection that drops for no stated reason. Two
tests and not one: `loops_to_self?` resolves host overrides first, so an override pointing back
at this listener is a loop the raw name does not show, while `Settings.serving_address?` is the
one a SOCKS5 client makes reachable at all — it can name a SIBLING socket, the primary
forward-proxy bind included, which no per-listener test sees. On the CLEARTEXT arm the
per-request `loops_to_self?` inside `ClientConn` stays armed on top of both (that one is per
REQUEST, and a keep-alive connection can carry a request for a host the handshake never named);
the TLS and h2c arms have no per-request leg to arm, which is why the handshake gate is where
this is decided rather than an extra layer of defence.

**Every refusal is a flow**, which is #729 and #755's lesson one protocol over. A SOCKS listener
that closes connections in silence is indistinguishable from a broken one, and the population
that reaches this listener by mistake — an HTTP client pointed at the wrong port, a tool asking
for UDP ASSOCIATE — is exactly the one that needs to be told.

Two deliberate refusals in the protocol itself. **NO-AUTH only**: the forward-proxy listener
beside it has no authentication either, and a SOCKS listener asking for a password would be
claiming an access control the rest of the process does not have. **CONNECT only**: BIND needs
a socket opened on the client's behalf, and UDP ASSOCIATE is a datagram relay — the same reason
HTTP/3 is out of reach, since every listener here is a TCP socket. Both are answered with the
code RFC 1928 defines rather than by hanging up.

The wire vocabulary has one home (`Proxy::Socks5`) and both ends use it. gori is now a SOCKS5
client and a SOCKS5 server in the same process; two spellings of what a byte means is how those
two would drift. The first-byte test on this listener is the TWO-byte `ClientHello.record_start?`
(#755) rather than the one-byte test the other listeners use, because a SOCKS listener is where
a non-HTTP protocol is most likely to arrive — `ssh -D` is what most people point at one — and
feeding an SSH banner into an OpenSSL server handshake because its first octet happened to be
0x16 helps nobody.

### 2026-08-23: a service description is a document, not the operator's payload

**Decision.** `Import::XmlMini` — the namespace-aware reader `Import::Wsdl` is built on —
REFUSES a `<!DOCTYPE>` outright, rather than ignoring it and carrying on. That is stricter than
P7, and the strictness is the point: the axis P7 actually names is provenance, and a WSDL is
not the class of bytes P7 protects.

`Import::Raw` is the P7 path. A Burp item's `<request>` holds the wire bytes the operator
captured and will replay; a lying `Content-Length`, a CRLF in the target and a duplicate `Host`
are the payload, and `import/burp.cr` goes out of its way not to scrub them. `Import::Burp`'s
own fixtures carry a benign DOCTYPE, because Burp writes one.

A WSDL holds no such bytes. It is a description gori READS in order to build a request that did
not exist before, and every octet of it reaches the wire only after passing through the XSD
skeleton generator. Nothing in it is evidence. So the two questions a DOCTYPE raises have
different answers than they would on the capture path:

* **Ignoring is not neutral.** An undeclared `&payload;` left in the document decodes to
  nothing, and the `<soap:address location="&payload;/svc">` it sat in becomes a silently WRONG
  endpoint — an import reported as a success that seeds requests at the wrong host. A refusal
  with a message is strictly better than a quietly corrupted seed request.
* **Refusing costs nothing.** Neither WSDL 1.1 nor XML Schema has any use for a DTD, so a
  DOCTYPE in a `.wsdl` is a generator bug or an attack, and no working document is lost.

The security consequence is a side effect of that, not the argument for it, and it is closed at
the root rather than by a counter someone has to remember to check. No external entity can be
declared, and `XmlMini` has no file or network I/O to dereference one with — so there is no XXE.
No internal general entity and no parameter entity can be declared, and `XmlText::NAMED_ENTITIES`
is the fixed five-entry XML predefined table where an unknown `&foo;` stays VERBATIM rather than
expanding — so entity expansion is O(1) in the input by construction, and billion-laughs has
nothing to expand. The same reasoning is why `Import::Wsdl` never follows an `xsd:import`
`schemaLocation`: an importer that fetches one is an importer with the I/O this reader exists
to not have.

Two smaller consequences of the same distinction. `XmlMini` SCRUBS invalid UTF-8 on the way in,
where `Import::Burp` must not — a byte that cannot be text has no meaning in a document whose
only outputs are names, URLs and placeholder values. And an out-of-scope PORT (an
`http:binding`, a JMS transport, a relative address) is reported as a NOTE rather than counted
in `skipped`: `skipped` means a malformed entry, and a .NET WSDL publishing `FooHttpGet` beside
`FooSoap` is not damaged. When nothing at all was generated the first note becomes the error
message, so "every port here is HTTP GET/POST" is a sentence the operator gets to read instead
of the generic "no flows found".

### 2026-08-23: the Fuzzer sweeps a WebSocket, and the handshake is part 0 of its position space

The Repeater could re-establish a WebSocket and replay its frames; the Fuzzer could not touch
one. `gori run fuzz --repeater N` and MCP `fuzz_start{repeater_id}` both refused a WS session in
so many words ("the Fuzzer sweeps HTTP requests, not a framed WebSocket exchange"), which left
the one protocol gori captures, filters (`proto:ws`), intercepts, exports and replays with no
path to the tool an operator reaches for after all of those. gRPC never had this gap and never
needed one: it is a content type over h2, and the Fuzzer has ridden h2 since it existed.

**One variation is one whole session** — dial, handshake, the payload-spliced frame script,
drain, close. The alternative, reusing one socket across payloads, is faster and dishonest: a
WebSocket is not request/response, so nothing attributes an inbound frame to the payload that
provoked it, and the engine's own `WsEngine.exchange` interleaves send-and-drain precisely
because a burst cannot be read back in step. Concurrency therefore means N simultaneous sockets,
which is what it costs to get an answer that means anything.

**A `Fuzz::WsScript` composes one `Template` per part under ONE global position index space**,
rather than a flat delimited pseudo-document. A frame payload is arbitrary bytes — a BIN frame, a
protobuf, a deliberately-invalid-UTF-8 §8.1 test — so no sentinel is safe (P0), and every
buffer-level pass in the pipeline would read a non-request: `urlencoded_positions` would find a
"form body" past the first blank line and `AutoEncode` would percent-encode into a JSON frame.
The composite works because every attack mode, `--mark`, each `¦chain` and the payload-set
contract are defined over the payload-VALUE vector and not over a buffer — so `Mode`,
`Generator`'s four mode methods, `PayloadSet` and `refuse_unusable_chains` are untouched.

**The handshake is part 0 of that space, not an un-fuzzable prefix.** A WS upgrade head IS an
ordinary HTTP request head, so `Template` already fits it; marking `Sec-WebSocket-Protocol` or a
cookie in the upgrade is a real test that would otherwise need a refusal. It also keeps the four
passes that read a request as a request — `urlencoded_positions`, `AutoEncode`,
`ContentLength.sync_at`, `Outbound.request_target` — aimed at the one part that is one. The
frames get none of them, and `emit_ws` deliberately does not `shift_spans` a frame across the
handshake's Content-Length rewrite: they are separate buffers, and shifting would move each
frame's payload exclusion off the payload.

**The result is ADAPTED into `Repeater::Result`, not made first-class.** `Fuzz::Sender#send_ws`
synthesizes head = the handshake head (so `status` is the 101 and `--mh` works) and body = the
inbound DATA payloads concatenated, so `Fuzz::Matcher` needs no WebSocket branch and every
surface keeps working. Three exclusions from that body are load-bearing: outbound rows (else a
`--mr` naming the payload self-matches), CONTROL frames (a clean `1000 Normal` close was
appending `\x03\xE8` to every body until a spec caught it), and gori's own `[gori]` advisory
rows. `truncated` maps onto the existing `incomplete?` rather than inventing a second spelling,
and `timed_out` stays false because a WS drain ends on idle by design.

What the row gains is the pair a constant 101 cannot express — `ws_close_code` and
`ws_frames_in` — on the exact precedent of `grpc_status`/`grpc_message`, which exist because a
gRPC `:status` is 200 whether the call was granted or denied. Measured against a local origin
refusing quoted input: three payloads, three `101 · matched` rows, and `close 1000` / `close
1000` / `close 1008` as the only bit separating them.

**Refusals are `Fuzz::WsError < Gori::Error`, not new `PlanError::Reason` members.** That enum is
`case … in`-exhausted by three surfaces, one of which is the TUI Fuzzer tab — out of scope here,
and unable to produce a WebSocket refusal at all. Same argument `ChainError` already makes: a
refusal with no per-surface idiom ("`--race` is HTTP-only" reads identically everywhere) is
written once by the builder and carried by each surface's existing `Gori::Error` path. Only two
things are genuinely refused — `race_count`, and frames handed to a template with no `Upgrade:`
— plus `--http2` and `--record-history` at the surfaces. The merely INERT knobs
(`follow_redirects`, `timeout`, `auto_calibrate`) are reported through `Plan#ws_ignored_knobs`
instead: refusing a run over a flag that changes nothing is hostile, and staying silent is how an
operator comes to believe a sweep followed redirects it never followed.

`--record-history` is refused rather than faked. A recorded WS variation would be a flow whose
head declares `Upgrade: websocket` — so `FlowDetail#websocket?` answers true — carrying a 101
with a synthesized body no 101 has and ZERO `ws_messages` rows: it renders as a WebSocket with an
empty transcript, and re-seeding a repeater from it yields a session with no frames. The honest
version (the handshake as a flow PLUS the transcript through `insert_ws_messages`) needs
`Fuzz::Result` to retain the transcript under `keep_bodies`, which is a retention-budget change
of its own. The TUI Fuzzer tab stays HTTP-only for now, which is the one place this round leaves
the three surfaces short of parity.

### 2026-08-26: the active Scope lens follows flow selection into Comparer

Refines: [P4](#p4). PR #809.

Scope is a display lens rather than a capture boundary: out-of-scope flows remain canonical
project data, but a list used to select a flow should not immediately reveal rows the active lens
just hid in History and Sitemap. The Comparer passes `Scope#filter` to the flow picker so the
Store applies scope before limiting the results. The entity-link picker keeps its unscoped query.

An empty Comparer list names the active filters and tells the operator to close the picker before
changing them. The Store search reports a SQLite failure separately from an empty result.

### 2026-08-26: upstream proxying is fail-closed for app-owned egress

Refines: [P1](#p1), [P4](#p4), [P5](#p5). #434.

`network.upstream_proxy` used to govern the proxy/send engines but not the updater or OAST's
stdlib HTTP clients. That made the setting read as a catch-all while two owned request paths
could still leave directly. The routing decision now stays in `Settings.upstream_route(host)`
and every app-owned socket, including those service clients, is opened by `Proxy::Upstream`.
An invalid declaration or a failed HTTP CONNECT/SOCKS handshake is a proxy error before any
origin socket; there is no direct retry. The existing blank project pin and ordered `direct`
rules remain explicit operator choices, not accidental fallbacks.

The scalar and ordered rules use the conventional SOCKS distinction uniformly: `socks5`
resolves destination names locally and sends an address literal, while `socks5h` sends RFC 1928
`ATYP DOMAIN` for proxy-side DNS. The local lookup is an intentional operator choice, visible in
both settings editors and the reference documentation rather than an implicit leak. Resolution
failure is a DNS error before the proxy socket is opened; there is still no direct retry. The
proxy endpoint itself is always resolved locally.

Project-scoped proxy authentication is one JSON value in the owner-only project DB, with the
method derived from the pinned route: HTTP Basic for an HTTP CONNECT proxy, RFC 1929 for
SOCKS5. Enabling it turns an inherited catch-all into an explicit project pin; otherwise a
later global edit or first-match rule could send the credential to a different proxy. A
malformed value or credentials without that pin is an invalid route for a matching
destination and fails before an origin socket. The Project editor shows the password only
while its row is focused and masks it again on leave; object inspection and status text remain redacted. Global rules retain
their environment-variable indirection so a shareable `settings.json` still contains no
proxy password.

`net.upstream_destination_host` is a project-only gate in front of the routing precedence.
Missing or `*` preserves the old proxy-all behaviour; a non-match is explicitly direct and
does not fall through to the global rule table or scalar. The same loader installs the gate
for TUI, headless and MCP surfaces, so every gori-owned dial receives the same answer.

### 2026-08-27: agent presence is a flock+sidecar marker, not a DB row

Refines: [P1](#p1), [P6](#p6). #815.

That a `gori mcp` server is attached to a project was recorded nowhere on disk. Three constraints
ruled out a DB heartbeat row: the project picker never opens project databases (it stats files),
a `--read-only` server cannot write one, and a periodic write moves `data_version` and makes every
watching TUI reload rules/scope/bindings on each beat. So presence is a per-process marker under
`<canonical db_path>.agents/`, held for the session with an exclusive flock — the same split as
`CaptureLock` + `CaptureStatus`: the flock is the truth about liveness (the kernel frees it on
SIGKILL, where no `ensure` runs) and the JSON body is decoration. Readers sweep any marker whose
lock they can take. The TUI polls the directory on the DV tick OUTSIDE `apply_external_change`,
because a marker moves no `data_version`. #1091 added a second kind — a gori TUI *window* — and
gave it its own directory rather than a field in the body: `count` must stay parse-free for the
project picker's render path, `parse_entry` has to fall back to a kind when a body will not
parse, and a bound `Tools` always has its own `mcp` marker, so a body-carried kind would have
made "is a window open?" answerable only by a reader that never forgets to filter.

### 2026-08-28: CVSS in issues — optional wire representation with live derivation

Refines: [P4](#p4), [P7](#p7). #575.

An issue finding can record an optional CVSS vector string or numeric score. This is NOT captured
wire, so P7's "keep the bytes as they arrived" does not apply to it: an operator's typing is the
input, and the standard already defines the canonical form of the thing they typed. `Store#insert_issue`
/ `#update_issues` normalise on the way in — the shard's canonical vector (metrics in spec order,
uppercase, every temporal/threat/environmental metric preserved) or a bare score unchanged — so two
operators filing the same finding, one pasting a scanner's lowercase form, leave ONE string in the
column. Every export prints it verbatim and anything downstream keys on it, so two spellings of one
vector is two values. Normalising at the write rather than in each surface that validates one is the
usual chokepoint argument: three validating surfaces are three places to forget.
A value that scores as nothing is kept exactly as given — the surfaces refuse to write new ones, so
anything unscorable reaching the store is legacy or imported, and NULLing it would lose data the write
was never asked to judge.
Verbatim is not the same as unchecked — every write path (TUI, `--cvss`, MCP `cvss`) REFUSES a string
that scores as nothing, because the column is read back through a parser and a value only its own raw
bytes can see is a field written on a command that reported success.
Severity (Info..Critical) is automatically derived from the score band whenever a valid CVSS vector or
score is supplied without an explicit override, across TUI, CLI (`--cvss`), and MCP (`cvss`).
Query filtering (`cvss:>=7.0`, `cvss:3.1`) resolves both numeric comparisons and vector substrings.

SARIF's per-rule `security-severity` folds each result to ONE number — a real CVSS score where the
issue carries one, its severity band's floor where it does not — and takes the maximum. Ranking the
score and the severity as two separate axes lets an unscored Critical be badged as its scored Low
sibling, which inverts the badge's whole promise ("the worst under this rule").

The operator-facing half is one input, not two. The issue form's `cvss` row is a LAUNCHER (`↵` opens
the calculator); the calculator holds the only editable copy of the value, as a `vector:` text field
above the metric rows that build one. Two editable copies of one value on two cards is how they
drift, and a form whose `↵` means "create" cannot also mean "open the builder". The calculator opens
on the LEAST severe vector it can spell, not the worst: a default that files a 9.8 Critical on a bare
`↵` puts a number in someone's report that nobody chose.

The builder writes v3.1 and v4.0, and treats them as SEPARATE ASSESSMENTS rather than two spellings of
one. v4.0 asks questions v3.1 does not (`AT`, and the Vulnerable/Subsequent impact split that replaces
`S`) and FIRST's own guidance is that the two do not convert, so the `version:` row translates nothing:
each version keeps its own selections while the card is open. A translated vector would put a score in
someone's report that nobody assessed. Any version the parser knows is still stored and scored as
typed — the builder is what is limited to two, not the field.

### 2026-08-28: a gRPC field position is a NAME, and a chain over it acts on the value

Refines: [P1](#p1), [P3](#p3), [P7](#p7). Extends the 2026-08-23 WebSocket entry (the composite
position space) and the 2026-08-17 gRPC-reframe entry. PR for #843.

The `.proto` lens landed in three parts and only two shipped: with a descriptor set loaded a
captured message renders as named, typed fields (#823) and the Repeater's `␣E` form edits one and
re-encodes (#837). Fuzzing one was missing, and the reason it could not simply be marked is the
whole design. A `§…§` position is a BYTE RANGE. The value of an `int32` field is the octets of a
varint, so marking one means wrapping markers around a wire encoding — and `-3` is ten
sign-extended octets as `int32`, one zigzagged octet as `sint32`, and something else again as a
`bool` or an enum. There is no payload an operator can write into that range that means anything.

**So the position is the DECLARATION, named rather than marked**: `--field role`, MCP `fields`,
the Fuzzer's **gRPC field(s)** row. The payload is TEXT and `Protobuf::Encoder` — the encoder
#837 specced against a reference-encoded message — decides the bytes. `Fuzz::GrpcFieldTemplate`
is a sibling of `Fuzz::WsScript` and makes the same argument it does: every attack mode, `--mark`,
each position's `¦chain`, `PayloadSet` and `AutoEncode` are defined over the payload-VALUE vector,
so a composite that concatenates its parts' position lists into one index space leaves `Mode`, the
generator's four mode methods and the payload layer untouched. The request's own `§…§` positions
are part 0 and the fields follow, which is what lets a Pitchfork lock a header to a typed field.

**Which fields exist, and which of them can carry a typed value, has ONE author** (P3):
`Protobuf::Lens.read` plus `Protobuf::Encoder.seed`, the same pair the `␣E` form reads its rows
through. #837 renders a field the schema does not declare, and one whose wire type the declaration
contradicts, as READ-ONLY, because re-encoding either would mean picking the schema over the
bytes — the guess the lens exists to avoid. The Fuzzer refuses them as positions for the same
reason and names it, and `^X` / a `§…§` over the octets remains the way to send what the schema
calls impossible. A second notion of "which field is this" is exactly what P3 forbids.

**Everything not fuzzed is COPIED** (P7). A variation is `Protobuf::Encoder.replace`-d out of the
capture's own octets once per field — a splice, not a serializer — so an undeclared field number,
a group, a non-minimal varint some other producer emitted and the unparsed tail of a truncated
capture all survive the whole run. Rendering every position with its own default reproduces the
seed request byte for byte, which is the property the run rests on rather than a nice-to-have.

**The 5-byte prefix follows the message here, and that does not weaken the 2026-08-17 default.**
That entry makes `--reframe-grpc` opt-in because a deliberately-wrong prefix is one of the
standard gRPC parser tests — and it is a statement about a payload spliced into BYTES. A field
position re-encodes the message through the schema at the operator's request, so a prefix
measuring the old length would make every request in the sweep a framing-layer rejection and
nothing else. It is `Proxy::H2::Grpc.frame`, the framer `␣F:FRAME` is built on, not a second one;
a frame whose flag byte carries anything but the compressed and trailer bits is refused rather
than normalized, because gori cannot re-emit it verbatim.

**A `¦chain`, `--encode` and the processor pipeline transform the TEXT, before the declared type
turns it into bytes.** The question is genuinely ambiguous and the other reading is not
defensible: what comes out of `Encoder.encode` is a tag plus a payload the declaration describes,
and base64-ing or hashing THAT yields octets no declaration describes, under a length prefix that
honestly measures garbage. It is also not a test anyone loses — byte-level mutation of a gRPC
body is what a `§…§` position over the same bytes already does. So the chain acts where the value
is still a value: `--field name¦base64-encode` sends the base64 of the payload AS that string, and
the same chain on an `int32` is refused up front, because base64 text is not an integer.

**Refusals arrive before the first dial** (the argument `refuse_unusable_chains` already makes for
a converter). Unlike a chain, "can this declaration hold this text" is answerable with no side
effect and no target, so the payload set is dry-run against the declaration at plan time — bounded,
because a payload set is not, with a render-time backstop that reports the reason on the row and
leaves the capture's octets in place rather than sending something else in silence.

The Miner is deliberately absent: hidden-parameter discovery over a typed schema is a different
question, since the schema already tells you the fields.

### 2026-08-29: the event log gets a human window, and stays one layer below the ring

Refines: [P4](#p4), [P8](#p8). Extends the #124 event-feed entry. Issue #864.

The `events` table records every agent mutation and send, and `log_agent_action`'s own comment
says why: so the AI's activity is *"visible to the human (and tailable via `list_events`)"*. Only
the second half was built. `events_after` served the MCP tool and nothing in `src/gori/tui/` had
ever named the table, so the audit record P4 rests on — the human can see what was decided on
their project — was readable only by the process being audited. The Project tab's ACTIVITY pane
is the missing reader, and the interesting decisions are about what it must NOT become.

**It is a query, not a queue** (P8). A filter bar over a bounded page, the way History is a query
over flows: no inbox, no unread badge, no ranking, and nothing is pushed. Which settles the
question the notification ring raises by existing. `[event log] --(promotion policy)-->
[notification ring]` is a layering, and the two ends differ by orders of magnitude — the ring
holds a hundred notes in memory and dies with the project; the log holds fifty thousand rows on
disk and is the record. Merging them would either drown the interrupt channel or truncate the
record, so this change moves nothing between them: the promotion policy is untouched, no event
becomes a notification, and the pane pushes nothing back.

**A narrowed list narrows in SQL, and then must be bounded — at the retention cap, not below it.**
`list_events` selects `source`/`kind` in Crystal after fetching its page, which is right for a
forward cursor whose `next_cursor` is the max SCANNED id, and wrong for a screenful: a
`source:bindings` chip over a feed of agent rows would hand the operator an empty pane while the
matches sat two pages down. So `events_recent` puts every narrowing in the WHERE — and nothing
indexes `events`, so a predicate matching nothing cannot short-circuit on the LIMIT and scans
until the table runs out, on the fiber that paints the screen.

`recent_agent_actions` met this first and answered with an id floor at `MAX(id) - 5000`. Copying
that constant here was the plan and the measurement refused it: on a full 50k-row feed the
filtered backwards scan answers in **~0.9 ms**, and the windowed form measured *slower* once its
extra `MAX/MIN` lookup was counted. A tighter window buys no time and costs correctness — every
match below it renders as "no events match", a false statement about the operator's own project,
which is the [absence-reads-as-clean](#p4) failure in its purest form. So the window is
`@events_retention` itself: in a store being trimmed the whole feed is inside one window and the
bound can never truncate, while a store that is *not* being trimmed is still bounded.
That store is reachable — `trim_events` runs off FLOW inserts, so an MCP-only process that writes
events and captures nothing grows the table past its cap — and there the pane says
"in the newest N events" rather than claiming nothing matched. The bound and the sentence that
describes it are one decision; a bound whose truncation is invisible is worse than none.
`next_before` carries the same distinction: it names the window edge, not nil, when the window
rather than the feed ran out.

**Absence has two meanings and the pane must not confuse them.** `rows.empty?` means "nothing has
happened" only while nothing is narrowing the list; the moment a chip is on it means "your filter
is hiding it", and the two send the operator in opposite directions. The pane asks the feed
separately, and says the two things in different words — the same discipline History keeps with
`@no_flows`. For the same reason `events_recent` does not rescue to `[]`: `recent_agent_actions`
may, because it garnishes a notification that goes out either way, but here the rows ARE the
answer and a swallowed error rendered as "no activity" is the one reading that tells someone to
stop looking.

**The cursor is an event id.** The list is newest-first and PREPENDS, and an attached agent writes
into it while the operator reads. A row-index cursor slides onto a neighbour the moment that
happens, so `↵` acts on an event nobody selected — the failure `NotificationsOverlay#index_in`
documents. `id` is `AUTOINCREMENT` and never reused, which is what makes it the anchor.

**`↵` honours the producer's declared target rather than guessing.** A row carrying `goto_tab`
chose that tab when it was written — Probe's H3 notice names the Probe tab even though it also
carries a flow — so the declaration wins and `flow_id` is the fallback, which is what makes the
binding failures (the rows that carry only a flow) open the exchange that explains them. The
resolution is a pure function of the row, so an unknown `goto_tab` resolves to nothing rather
than to a Symbol no tab answers to: the feed is written by other processes and outlives any one
build's tab catalog.

**Out of scope, deliberately: any new event producer.** A silent failure that is not in the feed
yet is a one-line `insert_event` in its own change. This one surfaces what was already written —
including the level the feed spells two ways, `"warn"` everywhere and `"warning"` from the
Sequencer, which the filter matches as a set because rows already on disk cannot be respelled.

**The feed had to learn WHO, and the answer already existed.** The first cut recorded what agents
and engines did; a scope rule the operator edited in the TUI and one an agent rewrote through MCP
were indistinguishable, on the one surface whose job is telling them apart. `flows` had answered
the same question since #770 — `source_surface`, spelling it `tui`/`cli`/`mcp` — so `events.actor`
takes those three words rather than minting a second vocabulary for one axis ([P3](#p3)). It is
ambient (`FlowSource.surface`, set once per entry point) and not threaded through, because the
config seam below is shared by all three surfaces and 26 `Scope.load` sites deep: an argument
would have to be carried through five model APIs to arrive somewhere the caller already knew. One
process is one surface, so there is nothing for two callers to disagree about. NULL stays a real
answer — a row from before the column, or an engine acting on nobody's behalf — because a default
would make every un-updated path claim to be a surface it is not.

**Config changes are recorded at the MODEL, not at the surfaces.** `Scope#add`,
`HostOverrides#update`, `Rules#toggle` and `Env.save_project` are what all three surfaces reach,
so one site per change covers TUI, CLI and MCP at once. Recording per surface would be three
copies of each, and the CLI is reliably the copy that gets forgotten — the same argument
`apply_external_change` makes for reloading models rather than views. The gate is the store's own
answer: every one of these returns whether the write COMMITTED (several had to be fixed to, in
earlier entries), and an attempt recorded as a change would put a rule in the audit trail that
never gated a request.

**An audit line must not leak what it exists to protect.** `$KEY` vars are the one config surface
whose content is secret by default, so the line carries NAMES and a count and never a value; an
upstream proxy URL has its userinfo redacted, and the scrubber stays inside the AUTHORITY —
reaching past it turned `http://corp.example/a@b` into `http://••••@b`, erasing the host the line
exists to record. A rewrite rule is named by its match and never by its replacement, which is the
half an operator pastes a token into.

**An MCP-driven change is recorded twice, deliberately.** `log_agent_action` writes the call and
its outcome (including the refusals a config event never sees); the config event writes the value
the tool name cannot carry. Two questions, two rows, one `actor`, separated by the source chip —
a single row would have to drop one of the halves.

### 2026-09-02: a denied baseline anchors nothing, and `Same` must not read as a bypass

Refines: [P4](#p4). Extends the 2026-08-16 Authorize entry.

That entry drew the line at traffic that never left: a run whose sends were all refused reports
`nothing_sent`, never `enforced`, because the shape of "we learned nothing" is indistinguishable
from the shape of "the server held". The same substitution reaches the *other* headline through a
door that entry did not cover.

Authorize's finding is `Same` — a non-baseline identity was served what the baseline was served —
and every surface aggregates a row holding one to BYPASS. The word claims the identity under test
obtained the protected resource. It cannot be true when the BASELINE got a 4xx or a 5xx: the
privileged request this run is anchored on was refused too, so a matching denial is two refusals
and evidence of nothing. In practice that covered the most ordinary inputs the tool has — a
captured flow that 403s, any 404 in a `--query` selection, and the case an operator hits weekly, a
baseline slot whose session cookie has expired, which painted every request in the run red.

So `Judge.verdict` returns `Review` against a denied baseline, in the same position and for the
same stated reason as the `baseline.error` guard immediately above it: a baseline that cannot
anchor a comparison must not have one asserted against it. `Review` is the verdict whose whole
meaning is "the operator judges", the row keeps both statuses on screen, and no finding is lost —
a 4xx/5xx baseline can never have been served the resource, so there was no bypass under it to
miss. The demotion is stated rather than left to be inferred (`Target#baseline_denied?`): a CLI
note per request plus a run tally, MCP's `baseline_denied_count` and a per-result field, and the
TUI's run summary — because a row that quietly stops being red is the same silence this section
keeps refusing.

A 3xx baseline is deliberately NOT included. `302 → /login` is a denial and `302 → /dashboard` is
a grant, and only the `Location` separates them, which is exactly what `redirect_verdict` reads.

### 2026-09-03: `verbatim` is literalness, and it reaches the send seam

Refines: [P4](#p4), [P7](#p7). Issue #910.

`Plan.expand_requests` deliberately leaves a DECLARED session binding for the send seam, so that
a Repeater tab carrying `Authorization: Bearer $SESSION` picks up the live identity on every send
instead of freezing whichever value was held when the tab was built. `verbatim` is the operator
saying, about the same kind of draft, that these bytes ARE the message. The two intentions
genuinely collide, and the collision was being resolved silently in favour of the binding: every
verbatim surface set the BUILDER flag (`expand_request: false`) and nothing else, so a stored
`GET /api?$TOKEN=1` left for the origin as `GET /api?SECRETTOKEN123=1` under a flag whose help
text reads "no `$VAR` expansion". That is a request nobody wrote, and it puts a live credential in
the position the operator chose as a PAYLOAD and into the target's access log.

The operator's word wins, on a field of its own. `PlanOptions#expand_bindings?` (default on) is
carried into `Repeater::Sender`, which ANDs it with `evidence?` once — `resolve_bindings?` — and
every site that reaches the `$NAME` pass asks that one predicate. NOT `evidence: verbatim`, which
reaches the same seam and works: `evidence?` is PROVENANCE, a `--verbatim` send is the operator's
own draft, and spending the provenance word on literalness would make every later reader of it
wrong about who wrote the bytes. (`Fuzz::Sender` does spell this `evidence`, and that is not
drift — there it is *defined* as the maximal verbatim span, so the two words already name one
thing on that side of the tree.)

The flag is set on all three surfaces in one change — `gori run repeater send --verbatim`, MCP
`send_request{raw|repeater_id, verbatim}` — plus the WebSocket handshake head and its frames, and
a spec drives each through its own glue rather than through a hand-built `PlanOptions`. This seam
had already drifted between exactly these surfaces twice, both times because one of them was
edited alone.

The scope gate moves with the pass, and that is the half worth naming: `Sender#refusal` derives
its URL from the bytes AFTER the binding pass, so switching the pass off in `wire` alone would ask
the Sandbox about `/api?SECRETTOKEN123=1` and then put `/api?$TOKEN=1` on the wire — one
path-scoped rule away from a decision taken about a URL that never existed. `send_ws` carried its
own copy of `wire`'s two lines and that copy expanded unconditionally, so the handshake of a
WS tab seeded from a capture was expanding where the HTTP path had stopped; it now goes through
`wire`, and the TUI names the withheld tokens on the WS status line the way the HTTP one already
did — [P4](#p4) is why the suppression is stated rather than merely done.

Making the two agree meant making the gate read `wire`'s OUTPUT rather than deciding a second
time. `send_wire` re-ran the binding pass over bytes already through it, asserting in its own
comment that this was a no-op; it is not, because the pass also CONSUMES the `$$` escape, so the
second run resolved the `$TOKEN` the first run produced from `$$TOKEN`. `refusal_wired` is now the
single implementation of "may these bytes go out" and every send site hands it the final slice —
which also takes a send-group from 2N full-message passes to N. Two consequences are worth
stating rather than leaving to be discovered: under `verbatim` NOTHING interprets the `$` grammar,
so `$$name` is no longer consumed either (write `$name` — it cannot resolve there anyway); and
this is LAYER 2 only. Layer 1 (`request_scope_url`, `repeater_scope_verdict`) still reads the
pre-seam draft, so a send that does expand is asked about two different targets by the two layers.
That is older and wider than this seam — it asks whether an include list should be matched against
a live credential at all — and `verbatim` narrows it, since with the pass off both layers read one
URL.

The SESSION SLOT overlay is deliberately NOT switched off with it, and the answer is stated rather
than inherited. `verbatim` says which BYTES; a slot says WHOSE identity, and an operator asks both
in one command (`--slot admin --verbatim`). Letting the byte answer veto the identity one would
send that command as the stored identity while the operator named another — a silent substitution
in the one direction [P4](#p4) refuses. The no-overlay answer already has a name and it is
`as-captured`. A `$NAME` in a slot's own header value is the one `$NAME` in gori guaranteed to be
a reference and never a payload, so resolving it takes nothing literal away from the operator's
bytes.

### 2026-09-04: TLS to an upstream proxy is a new scheme, and the proxy leg has its own trust

Refines: [P0](#p0), [P4](#p4), [P5](#p5). Issue #3.

An upstream HTTP CONNECT proxy could only be reached in cleartext. `https://` in
`network.upstream_proxy` was already accepted and already meant *the plaintext form* — a
compatibility reading that predates gori speaking TLS to a proxy at all.

**The scheme was not reclaimed.** Redefining `https://` would have moved every existing
operator's egress onto a ClientHello their proxy may not answer, on upgrade, with no edit — the
one shape [P4](#p4) refuses. So `https://` keeps its meaning byte-for-byte and
`Settings::UPSTREAM_TLS_KIND` (`http+tls`) is the new spelling, used as BOTH the rule `kind` and
the URI scheme because those two grammars name one transport and a second word for it is how
they drift. The ambiguity is *reported* rather than enforced: `upstream_proxy_advisory` names
both fixes, `upstream_proxy_warnings` emits it at the two sites `outbound_tls_warnings` already
uses, and editing the split proxy fields in either settings editor normalizes the stored value
to `http://` on save. An untouched value is never rewritten. A portless `http+tls` address
defaults to 443, not 8080: falling back to the plaintext default would dial the cleartext
listener of the same appliance.

**The proxy leg's trust policy is separate from the origin's, and that separation is the
feature.** `network.upstream_proxy_ca` and `network.upstream_proxy_insecure` govern it;
`verify_upstream` / `--insecure-upstream` and the `outbound_tls` table do not, and cannot.
`-k` is a statement about one broken origin, and letting it also stop authenticating the proxy
that carries every session would disarm the one hop the operator did not choose to inspect.
Mechanically the two are separate SSL_CTX caches — the origin's key is
`{verify, alpn, outbound-TLS policy}`, all three of which belong to the destination, so sharing
it would present an origin's client certificate to the proxy and offer `h2` on a leg that only
ever speaks an HTTP/1.1 CONNECT. SNI and the verified name are the PROXY's own hostname, never
the origin's and never a hostname override: an override is a resolver override for the
destination an operator names in a request, and applying it to the proxy would let one table row
redirect the hop carrying the credential. A rejected proxy certificate says so in the proxy's
terms and explicitly declines to offer `--insecure-upstream` as the fix.

**The TLS wrap happens before any request byte.** `CONNECT` names the origin and
`Proxy-Authorization` is a reusable credential; in the plaintext form both are readable by
anything on the path to the proxy. `dial_via_proxy` therefore wraps first and writes second, and
the spec asserts this from the fixture's side — the proxy reports only what it read *after* the
handshake. An `https://` origin through such a proxy is TLS inside TLS, and the origin's
certificate is still verified end to end under its own policy.

**Every dial entry point now returns `IO?`.** `Upstream.dial`/`dial_result` handed back a
`TCPSocket?`, which cannot represent a TLS socket to a proxy. Widening it was mechanical
everywhere except `HttpTransport.wrap_tls`, because the proxy, Repeater, Fuzzer and Miner paths
already read and wrote an `IO` — the h1/h2/WS engines and `ConnPool` were typed that way from
the start. Close ownership stays exact: the TLS wrapper takes `sync_close: true`, so closing the
returned socket closes the descriptor, and `close_proxy_leg` covers the window between the
connect and the wrap where the constructor has raised and nothing else owns the fd
(`Socket::Client.new` frees the SSL object but does not close the io it was handed).

Per-rule TLS fields were deliberately not added ([P0](#p0)): one policy covers every `http+tls`
hop today, and a second TLS proxy with a different trust anchor is what should force the table
column.

<a id="d-2026-09-04-ws-over-h2"></a>

### 2026-09-04: RFC 8441 replaces the handshake, so the transport is an `IO` and not a second engine

Refines: [P1](#p1), [P7](#p7). Issue #733.

gori captured a WebSocket opened over HTTP/2 and could not re-open one. The gap was never the
frames — RFC 8441 §5.1 replaces the WebSocket HANDSHAKE and nothing else, so an h2 socket carries
the byte-identical RFC 6455 frames an HTTP/1.1 one carries, and `H2::WsCapture` already read them
with the same codec the h1 relay runs. What was missing was a way to OPEN the socket, and every
surface said so in its own words: three seeds refused, `gori run repeater <flow-id>` sent the
operator to a session route that also refused, and the TUI handed over a plain HTTP tab plus a
status line explaining what it was not carrying.

The seam is an `IO`. `Repeater::H2WsStream` does the extended CONNECT and then presents that
stream's DATA payloads as a byte stream, and `WsEngine`'s scripted exchange — `run_session` →
`exchange` → `drain` → `finish` — runs over it unchanged. A second engine would have meant a
second `DrainState`, a second set of the three §5.4 reassembly moments, a second answer to "did
the peer close", and a second copy of five capture caps, for a protocol whose frames do not differ
at all ([P1](#p1)). The capture side had already drawn this line for the same reason: `WsCapture`
is a reassembler over one codec, not a second parser.

The accounting is borrowed, not re-derived. `H2Engine::SendFlow`, `apply_settings`, `credit`,
`write_header_block`, `window_update`, `ack`, `goaway_reason`, `rst_reason` and the two frame
strippers went public for this, the way `exchange` went public for `H2Pool`. A flow-control window
kept in two places is how the halves of one connection start disagreeing, and `H2Engine`'s own
history has three defects of exactly that shape recorded in its comments.

The BYTES pick the transport, never a flag. An extended CONNECT head and an `Upgrade:` head are
two handshakes for one protocol, and the capture says which it was: `Proxy::WS.extended_connect_request?`
reads the `CONNECT` line plus the `X-Gori-Protocol` marker that `HeadCodec.synth_request` writes
for the `:protocol` pseudo-header, and `WsEngine.send` branches on it. This is the rule
`Repeater::Plan` already followed in picking `WsEngine` over `Engine` — it reads the FINAL wire,
not the stored text — and it is what keeps a surface from being able to disagree with the request
it is about to send. `WsEngine.replayable?` is the one predicate every seed, gate and engine choice
asks; `upgrade_request?` stays the h1 half alone, because it is also what selects the h1 dial.

Nothing is invented ([P7](#p7)). `:protocol` comes from the head's own marker line, which
`H2Engine.parse_request` now folds back into the pseudo-header it was projected from — the exact
inverse of the synthesis, and the fix for a captured extended CONNECT that used to go out as an
ordinary h2 request carrying gori's diagnostic line as a regular field. `:method` and `:path` are
the request line's, and a header the operator kept is a header the origin sees. An h1 handshake is
not fabricated so that the seed can dial, which was the refusal's own argument and remains right.

Every way this fails is REPORTED, because the failure mode a replay path must not have is looking
like a clean run with an empty transcript. An origin that does not advertise
SETTINGS_ENABLE_CONNECT_PROTOCOL is a refusal naming the setting — RFC 8441 §3 forbids sending the
stream without it, so gori does not try and see. A non-2xx is a refusal carrying the origin's own
head, so `answered?` is true exactly as it is for a 403 to an h1 upgrade. A RST_STREAM, a GOAWAY
or a send window that never reopens raises `IO::Error` carrying the peer's stated reason, which
the drain already turns into `DrainState#gone_reason` and from there into the result's note, with
the frames already exchanged kept. And `keep_key` says it has nothing to keep rather than being
ignored: §5.1 carries no `Sec-WebSocket-Key`.

One knob's meaning narrows. `--http2` + a WebSocket script was refused outright; it is now refused
only against an `Upgrade:` handshake, since HTTP/2 has no upgrade mechanism (RFC 9113 §8.1) and an
extended CONNECT IS the h2 form — where `http2` is true by construction from the seed. The
`ws_http_only` / `^V` escape hatch has two stops rather than three on such a tab: WebSocket, or
the CONNECT as a plain h2 request. There is no HTTP/1.1 form of those bytes, and offering one
would have sent `CONNECT /chat` down an h1 socket, where it names a host and not a path.

Out of scope, deliberately: HTTP/3, and Match & Replace or per-message intercept on an h2 socket.
Those two still need a length-CHANGING DATA rewrite, which is what #492 step 5 was closed over,
and the capture advisory keeps saying so.

### 2026-09-05 — History reads yield and cancel without changing QL

Debouncing limits how often a search starts, not how long SQLite owns the single scheduler
thread. A result limit bounds returned rows, not the work needed to find them. History now
uses opt-in Store query controls: an exclusively checked-out read connection installs a
progress handler that yields periodically and interrupts cancelled work. The writer never
gets this handler, and Store close drains controlled reads before finalizing connections.

The controller owns one search worker and one host-completion worker, each with one
replaceable pending request. Query generations prevent obsolete results from being
published; capture updates wait for completion and queue one refresh. Previous rows stay
navigable with an explicit searching indicator. QL predicates, full-project coverage and
the result cap stay unchanged, including short body terms and byte-safe regex matching.

`bench/history_filter_bench.cr` measures query time, scheduler gaps, allocations, cancellation
and capture throughput on 10k/100k/500k fixtures. With 500k 1KB bodies, an absent body regex
held the scheduler for 2.7–3.0 seconds synchronously versus 9–11 ms with query controls;
allocations and total query time were comparable. This is cooperative scheduling, not a
hard deadline: a single regex callback or filesystem operation cannot be preempted.

### 2026-09-11: a named stdin flag reads a pipe, and a terminal is refused

Refines: [P0](#p0), [P4](#p4). Issue #1034.

`--request-stdin` shipped on the rule that a flag the operator NAMED makes blocking until EOF
the answer to what they asked for: a `^D` notice on a tty, then the read. That treated a
terminal as a quiet pipe with a human on the far end. It is not one, and each difference lands
on exactly this door:

- The line discipline **echoes**. The raw request the flag exists to keep out of the process
  listing and the shell history — `Cookie`, `Authorization`, a PII body — goes into the
  scrollback instead, and under a PTY-driven harness into the captured transcript. The flag
  closed one copy of the secret and opened another.
- **`^D` is not EOF.** In canonical mode it flushes the pending line, so a request with no
  trailing newline takes two — one to deliver the last line, one on the now-empty line — and a
  driver that sends one hangs.
- **`MAX_CANON`** truncates a line at 1024/4096 bytes before gori is handed an octet.

Driving termios is not out of reach — `Termisu::Termios` already runs the TUI's pane, and its
`Terminal::Mode.password` clears ECHO — but it answers only the first bullet. Canonical mode
still flushes on `^D` and still truncates at `MAX_CANON`; raw mode removes keyboard EOF
outright. There is no setting under which a terminal delivers a byte-exact multi-line request
and then ends, so the door is refused rather than half-built (P0) and the refusal names the
spellings that work (P4). `Run.stdin_terminal_error` is the one verdict and
`Run.read_stdin_text` the one door.

**What the rule covers:** every stdin road an operator names by FLAG — `--request-stdin`,
`--notes-stdin`, and the four that spell stdin `-` (`sequence --tokens`,
`authorize --identities`, `rewriter --response-file`, and `-` on a `--…-file` flag) — plus a
PATH that resolves to a terminal (`--request-file /dev/stdin` under a tty), which
`read_input_file` checks on the open it was already making.

A WORDLIST path is covered too, through `Gori::TtyPath.terminal?` — one predicate for the
three loaders (`Fuzz::Payload::WordlistFile`, `Miner::Wordlist`, `Discover::Wordlist`), each
raising what its own error funnel already catches. The predicate stats before it opens:
`character_device?` is true for every terminal and false for a FIFO, so the probe never opens
the named pipe whose open would BLOCK until a writer arrives — the one source the lazy
wordlist reader exists to serve. That pre-check is why the predicate has one home rather than
three copies.

**What it does not:** the IMPLICIT stdin roads (`fuzz`/`mine`/`sequence` sources, `decoder`,
`jwt`, `cookie`, `notes`) keep their own `unless STDIN.tty?` fallback — there a terminal means
"no source was given", not "the operator asked for this one". They do share the explicit
doors' `IO::Error` rescue now (`Run.read_stdin_fallback`): fd 0 closed by a cron or systemd
unit used to reach the operator as a Crystal backtrace on all seven.

A pipe and a `< file` redirect are non-tty file descriptors and are unchanged, byte-for-byte,
so no script or CI job moves. A pty-backed but non-interactive fd 0 — `ssh -t`, `docker -t`,
`script -q -c` — IS refused, deliberately: gori cannot tell it from an operator's terminal
without reading termios flags the harness may have set either way, and refusing with a named
alternative beats echoing a secret into a transcript on a guess.

`spec/cli/run/stdin_terminal_spec.cr` drives both arms against real file descriptors (an
`IO.pipe`, a redirect, and a `/dev/ptmx` master) and sweeps `src/gori/cli/` for a direct STDIN
read that carries neither the explicit guard nor an implicit road's own `STDIN.tty?` check.

### 2026-09-12: ↵ shows the exchange in place, and a second key navigates

Refines: [P1](#p1), [P4](#p4). The Issues detail's RELATED card (#1038 follow-up).

RELATED lists two kinds of row and `↵` used to answer them two different ways: a LIVE row
teleported to History/Repeater/Fuzzer/Miner, a FROZEN row opened a read-only card over the
detail. One key, two behaviours, in one list — and which one you got depended on a badge two
columns to the left of the cursor. The project-wide Evidence tab already had the right
grammar, `↵ open · s source`, so RELATED takes it: **↵ SHOWS the row's exchange in place, `s`
GOES to the tab it lives in.** Each key does one thing on every row.

A LIVE row is shown through an `Evidence::Snapshot` of the source as it is now, on the same
card the frozen copy uses — not through the History drill-in, even for a flow that has a live
id to hand it. The argument is the one already written above `EvidenceViewer`: the drill-in's
verbs act on a live id (delete it, link it, probe it, send it to the Repeater), every one of
them would have to be gated behind "you are only reading", and one missed gate is an operator
deleting the flow they thought they were reading. ↵ on a RELATED row is a READ; reading must
not put destructive verbs one keystroke from the reader. The card's one action, `f`, only
ever ADDS — it freezes what is on screen onto the open issue and flips the title to
`FROZEN EVIDENCE #N` without closing.

The snapshot comes from `Evidence.snapshot_for`, the builder the freeze itself uses, so what ↵
shows and what `f` would keep are the same bytes by construction rather than by two code paths
agreeing. Its refusal sentences are written for a freeze ("…then freeze the exchange"); ↵ keeps
the FACT verbatim from that one builder and re-points only the advice at the key this path has
(`s`), and only when the source is still there for `s` to open.

A LIVE view says so everywhere the frozen one says "frozen": the title (`LIVE hist #12`), the
provenance line (`as it is now · not frozen`), the border slot, and the chip strip (`live copy
— retention or the next send can change it`). It also names REQUEST DRIFT, which a frozen card
can never carry because the freeze gate asks about it first — a live card is looking straight
at a Repeater tab whose request was edited after its stored response, and not saying so would
be the card presenting two halves as one exchange.

**Fuzz and miner rows are the honest exception.** A session is a template plus a run and has
no single exchange to put on a card, so ↵ there navigates, and the hint token swaps to
`↵ open session` rather than promising a view that cannot exist. It is read off
`Evidence.freezable?` — the same predicate the freeze gate and the `f` token read — so the
three cannot disagree about which rows have an exchange.
### 2026-09-12: the primary flow is the first related row

Refines: [P1](#p1), [P4](#p4). The Issues detail's RELATED card, continuing the ↵/`s` entry above.

An Issue relates to traffic four ways — `issues.flow_id`, `entity_links`, frozen evidence,
retest steps — and it used to PRESENT the first of them as a different KIND of thing from the
rest. The detail drew `flow  GET /login → 200` as a meta row above the RELATED card; the
Markdown report wrote `- **Flow:** …` above its `### Related` list; and both had to hide the
flow from the list underneath (`Links.dedupe_issue_flow`) so it would not appear twice. Three
places spelling one fact, and the operator arriving at the card with one question — what backs
this issue — got the answer split across a line and a list in two vocabularies.

So the primary flow is simply the FIRST RELATED ROW. `Links.issue_links` is the one ordering:
primary first, exactly once, then the other links in link order, then the frozen copies. The
row is LIVE-badged like any other pointer, which makes every key on the card mean one thing on
every row — `s` opens it in History (the act the removed `o` had its own key for), `↵` shows
its bytes, `f` freezes them, `r` sends it to the Repeater. The meta block drops from four rows
to three and NOTES gains the row, which is the pane an operator reads and types in.

`r` moved with it. It used to read `issues.flow_id` and nothing else — a card verb acting on a
fact the card did not show, while the cursor sat on a row it ignored — and now takes the row
under the cursor: a live flow's capture, or a FROZEN row's frozen request through
`duplicate_evidence_into_repeater`, the builder the Evidence tab's own `r` calls, so the
WebSocket-handshake caveat cannot drift into two wordings. A cursor on a row it cannot send —
a fuzz or miner session, a live Repeater row `s` already opens — FALLS BACK to the first flow
row, because that is what the key meant before it looked at the cursor at all.

A `flow_id` whose `entity_links` row is missing SYNTHESISES the row (`id = 0`, never removable
by id) rather than dropping it. `insert_issue` has written that link since the table existed,
so the shapes that reach it are an issue filed before that migration, an imported project, or
a link deleted by SQL — and in all three the issue's own seed would otherwise vanish from the
card and the report. A pruned flow is NOT one of them: `detach_flow_refs` nulls `issues.flow_id`
along with the link, so an issue whose evidence was pruned has no primary rather than a
dangling one.

**The column stays.** `issues.flow_id` is the seed `insert_issue` links from in one
transaction, the source of the SARIF result's `webRequest`/`webResponse`, and what
`gori run issues create --flow`, MCP `create_issue(flow_id:)`, the Probe analyzer's automatic
filing and the Sequencer's promotion all write. It is also kept as a field in the JSON export
and in MCP `get_issue`/`list_issues`, documented there as "the first linked flow" — the compat
spelling of `links[0]`.

What a later SCHEMA fold would need, in the order it would have to answer them:

- **The five writers.** Every one passes a flow id positionally to `insert_issue`; folding the
  column means each writes a link instead, and `insert_issue` loses a parameter that four
  surfaces' argument validation is currently written against (`--flow`'s range and existence
  refusals, `create_issue`'s two `flow_id` errors).
- **SARIF.** `Export.sarif` reads `f.flow_id` per issue to build `webRequest`/`webResponse` and
  the result's location. Without the column it would have to pick a flow out of the links —
  which means the ORDER in `entity_links` becomes load-bearing for a document format, where
  today it is only a display order.
- **Order itself.** `list_links` orders by `(created_at, id)`, and the primary is first only
  because `insert_issue` writes it in the issue's own transaction. A fold needs an explicit
  rank (a column on `entity_links`, or a `role`), or "the first one" stops being a fact.
- **The JSON/MCP field.** `flow_id` would become derived (`links[0]` where kind is flow) or be
  dropped, which is a breaking change for a reader that has only ever read the field.
- **The dedupe that is left.** The "Manage links" card still takes the primary OUT
  (`Links.dedupe_issue_flow`), because it lists REMOVABLE pointers and the primary is a column
  — removing its row there would delete an `entity_links` row and change nothing on screen. A
  fold is exactly what would make the primary removable, and that card is where it would show.
### 2026-09-12: the editor keys are verbs, and the focus dimension is a scope at the head of the chain

Eleven text-editor panes answered `i`, `↵`, `x`, `y` and `b` with a hand-rolled arm in their
controller's `handle_body_key`, which the Runner dispatches *before* the keymap. So those keys
were not rebindable, did not appear in the hotkey editor as anything that worked, and silently
shadowed whatever the keymap held for the same letter — including chords the verbs beside them
already declared. `repeater.select-line` had carried `x` since it was written and could never
fire; `project.select-line` and `project.copy` had their chords REMOVED to stop advertising a
rebind that moved nothing; the Repeater response carried a bare `b` that aliased the global
`^B` in one pane and nowhere else. KEY_AUDIT §1.4/§2d/§2e is the full list.

The root cause is one sentence: **`Keymap#lookup` is keyed by `Scope` alone, and a `Scope` names
a TAB.** The Repeater binds one scope across a request EDITOR and a read-only RESPONSE, so
"`↵` starts typing here, `↵` re-sends there" was not a thing two chords could say, and the
second meaning had to be hand-rolled. Every arm in the audit is a pane disambiguating itself
because the table could not.

The fix is a **scope CHAIN** rather than a second key in the table. `Verb::Scope::Editor` is
consulted first, then the active tab's scope, then Global, each link gated by `available?`
(`Runner#resolve_verb_id`; an unavailable TAB link no longer hands its key to Global, see
2026-11-25). Editor joins the chain only while a text-editor pane holds focus —
`TabController#editor_pane?`, which every editing controller answers — and drops out the moment
focus leaves. Two properties follow, and they are the whole argument for the chain over the
alternatives:

- **The tab keeps its vocabulary.** Editor sits AHEAD of the tab scope, not instead of it, so
  `{repeater.copy}`, the Notes sub-tab keys and the Global breath keys all still resolve behind
  it. A per-pane scope that REPLACED the tab's would have cost every editor pane the rest of
  its tab.
- **The read-only pane beside an editor is not an editor pane**, so Editor is absent from the
  chain there. That is what lets `↵` be `editor.insert` in the Repeater request and
  `repeater.send-enter` in the response with two ordinary chords — the exact case the keymap
  could not express — and it keeps `insert_key_refusal` meaningful, since the pane that refuses
  `i` is by definition the pane the Editor scope is not on.

The alternative considered was an `available:` gate reading the focused pane, which is what
`read_edit.cr` already does for `x`/`y`. It works for a verb that exists once per tab and does
not scale to a verb that should exist ONCE: `editor.insert` would have become nine near-identical
registrations, and a keyset respelling the family would have had to name all nine.

**Editor is a KEYMAP scope, not a MENU scope.** The space menu renders exactly one `Scope`, and
an EDITOR bucket merged into the eight tab menus has no collision-free set of mnemonics — the
letters free across all eight are `G I J Q U W X Z b j u z`, and `SpaceMenu#verb_for` is a
first-match find, so a clash makes one entry silently unreachable. The editor family is
discoverable instead through the hint strips (which name it with `{editor.insert}` tokens, so a
rebind reaches them), the Help sheet's verb rows, and `settings:keys`.

What did NOT become a verb, and why: **`esc`** and **`^Z`/`^F`/`^G`** are registered but sit in
`Hotkeys::FIXED_IDS`, because a hardcoded handler answers each before the keymap and always
must — `esc` is how you leave a pane that is swallowing every printable, and the three Ctrl
chords are guard-claimed (`CLAIMED_CTRL_LETTERS`). They are declared so Help can name them and
so a keyset has a row to give a second, bare spelling. **⇧arrow selection** stays structural:
`Keybind.from_event` encodes it, but the extend-selection semantics live inside `TextArea` /
`ReadPane` motion, not in a chord. And **nothing that edits was added** — no delete-line, no
open-line, no join. A READ-mode pane is a caret, a selection and a copy; naming keys for
operations that do not exist would make the keyset a promise the editors cannot keep.

### 2026-09-12: an editor keyset is a mapping, and the order is user > keyset > profile > default

Vim users stumble on exactly one gesture in gori's editors: READ mode is helix-shaped, so `x`
selects the line and `y` then copies the selection, where the same hand wants `V` then `y`.
Everything else in the pane — `i` in, `esc` out, `y` copies, ⇧arrows extend — gori already
spells the way vim does.

So the answer is a **keyset**: a named bundle of key overrides for the small, fixed set of
editor verbs, which is precisely what `OsProfile::OVERRIDES` already is, one layer up. It is
NOT an emulation, and the distinction is load-bearing rather than modest. An emulation implies
an operator-pending grammar (`d` waiting for a motion), registers, counts and text objects,
and gori's READ pane has none of those to drive — a `ReadPane` is a caret, a selection and a
copy. `Verb::Keyset::VIM` therefore contains only rows that RESPELL a verb that already
exists, and the things it cannot offer are named in `docs/content/guide/hotkeys.md` rather
than approximated: `gg`/`dd`/`yy` (a `Chord` is one keystroke), `:42` (`Verb::Reserved` keeps
bare `:` for the command line), and delete (there is no delete-line in a READ pane to bind).

**The order is `user > keyset > OS profile > declared`** (`Keymap.effective_chords`), and that
ranking is the feature. A keyset placed ABOVE a per-verb rebind would mean picking `vim`
silently undid work the operator did in `settings:keys`; below it, a keyset is a better
DEFAULT that a single rebind can still overrule. It is also why `Hotkeys.default_for` — what
the editor's "reset" row reverts to — takes the keyset: reverting to the `x` a verb file
declares would hand a `vim` operator a key their keyset does not use, from a button labelled
"default". Each layer REPLACES rather than merges, and a keyset row keeps `pinned_chords` for
the same reason a user override does: nothing may carry `^Y` off with `y` and leave a pane
with no way to copy in INS.

Two safety properties, both checked rather than argued. `Registry#validate_chords!` now sweeps
the full (OS profile × keyset) matrix, because a keyset substitutes a BUNDLE at once —
`vim` moves fifteen select-line verbs onto `⇧V` in one step — so a verb that later claimed one
of those letters in one of those scopes would shadow silently and only for the operators who
picked that keyset. And `spec/verb/keyset_spec.cr` sweeps the vim bare letters (`u` `/` `a`
`g` `⇧G`) against the eight scopes an editor pane can belong to: the Editor scope sits ahead
of the tab scope, which `validate_chords!` cannot see, so a hit there is a DISPLACEMENT that
must be documented rather than discovered. The one intentional hit is `u` in the Repeater's
read-only response, where Unicode escape display takes priority; the request editor still
resolves `u` in the leading Editor scope to `editor.undo`.

What the keyset deliberately leaves alone: the enable/disable `x` on the four rule lists (that
`x` is a state change, not a selection — KEY_AUDIT F4; since the entry below, all four toggles
are `t` and there is no such `x`), and `intercept.select-line`, which
ships keyless because the Intercept queue spends nearly every letter. A keyset respells keys;
it does not hand one to a pane whose author decided against it.

### 2026-09-12: one bare letter, one question — the settled key grammar

Refines: [P4](#p4). The key-consistency audit's F2/F3/F4/F6/F7, on top of #1050, #1051 and
the first-moves pass (#1054).

gori's bare letters had drifted into meaning different things on tabs a hand moves between in
one gesture. The audit measured it — 586 verbs, 34 scopes, 639 chord bindings — and the answer
is not "one universal per letter" but **one question per letter**, settled below. A new pane
action takes a letter from this table only if it answers that letter's question; otherwise it
starts at L3 (the space menu), which is what the key budget in `docs/content/guide/hotkeys.md`
has always said.

| Key | The question it answers |
|---|---|
| `↵` | show this row **in place** |
| `o` | open this row's own detail — `↵`'s alias, and nothing else (Sitemap is the named exception: `↵` expands a tree node there) |
| `s` | go to the tab this row lives in; where a row has no source, the Global scope lens |
| `d` | delete or dismiss the selected row |
| `y` | copy |
| `t` | flip this row's flag — mark on a list, enable/disable on a rule list |
| `a` | add a new row here |
| `e` | edit the selected row |
| `/` | filter this list |
| `f` | freeze (evidence contexts) · find (the sub-tab strip — a different tier) |
| `r` | send this to the Repeater |
| `^R` | run |
| `w` | swap A ⇄ B |
| `x` | select this line |
| `⇧X` | wipe this tab (asks first) |
| `space` | this tab's command menu |

Three exceptions are deliberate and are documented rather than resolved, because each is a
tab's own loop key and internally coherent:

- **Intercept `f` = forward**, with `⇧F` = forward all. That tab's `f`/`⇧F` family reads as one
  thing, and forwarding is what an operator does there many times a minute.
- **History → Repeater and Repeater send stay `^R`**, which predates this table.
- **The Project ACTIVITY feed's `s` cycles the source chip.** Folding it into that pane's `/`
  bar needs the bar to parse `source:`/`level:`/`actor:`; it is a free-text query handed to
  `events_recent(query:)`, and the chips are separate SQL parameters.

This entry settles the half the two entries above it left open. The keyset one records that
it "deliberately leaves alone… the enable/disable `x` on the four rule lists (that `x` is a
state change, not a selection — KEY_AUDIT F4)" — F4 is settled here, so there is no such `x`
left to leave alone: all four toggles are `t`, and `⇧V` under the vim keyset now reaches a
select-line verb in every editor-capable scope with nothing else wearing the letter.

Two mechanisms keep the table true rather than aspirational. `Registry#validate_chords!` and
`#validate_menu_keys!` run at boot for every OS profile and raise on a same-scope chord
collision, a dead capital-letter chord, or two verbs deriving one space-menu key inside one
displayable view. Neither can see a CONTROLLER arm that claims a letter the registry also
binds — the shape that made four verbs rebindable in the Hotkeys editor and inert in practice
— so `spec/tui/one_key_one_meaning_spec.cr` sweeps every scope per letter, and a body that
declines a key by name is the pattern to copy (`SequencerController#handle_body_key`).

A space-menu **mnemonic** is a different keyspace from a chord: it is reached after `space`, it
need only be unique within one displayable view, and it is a stable action identity. Where a
chord moves and its old letter still reads best in the menu, the letter stays — `probe.open-
evidence` is `s` on the body and `o` in the menu, and both swaps are `w` on the body and `s` in
the menu. What a menu letter must never do is name a key the tab answers differently: that is
why the sub-tab strip's letters and its menu's letters were unified (#1055), and why
`sitemap.tag` gave `T` up to `sitemap.mark-all`.

### 2026-09-17: a slot header copied off the wire is a snapshot, and stays byte-literal

Refines: [P4](#p4), [P7](#p7). Extends the 2026-08-17 *Authorize identities are session slots*
entry. Issue #1086.

A slot could only be built from a login RESPONSE. When the login response set no cookie and
carried no `Authorization`, and the credential was sitting in the authenticated REQUESTS
captured right after it, there was no sanctioned path at all: the operator read the value with
their own eyes and pasted it into an env var. That is the one move an agent client cannot make
— reading a credential into the model's context is exactly what gori's `[REDACTED]` defaults
exist to avoid — so the copy has to happen server-side, from flow to slot, with the value never
crossing a surface.

**The caller names the headers; gori detects nothing.** `create_session_slot{from_request_flow_id,
copy_headers}` and `gori run session from-request <id> --copy-header NAME` copy exactly the
named request headers, last wire field per name, and refuse atomically on a missing name. A
`Cookie:` jar comes across whole or not at all. The alternative — guessing which of
`X-API-Key`, a CSRF pair or a bespoke signature triplet is the credential, and which crumb of a
browser cookie jar is the session — is a heuristic that both over- and under-reaches, and the
operator already knows the answer.

**Three headers are refused by name** (`SessionFromFlow::REFRAMING_HEADERS`): `Content-Length`,
`Transfer-Encoding`, `Host`. A slot is applied to a DIFFERENT message than the one it was
copied from, and the 2026-08-17 entry's first line — the overlay is header-only, so
Content-Length never moves and the body is byte-exact — is exactly what an upserted copy of one
would break. None of the three is a credential, so the refusal costs the feature nothing. It is
a refusal rather than a silent drop: a caller that named one asked for it.

**A captured value is not re-read as syntax.** That is the clause this entry narrows. The
2026-08-17 entry says a `$NAME` inside a slot's own header value resolves against that slot's
table; that holds for the overlay an OPERATOR wrote, and must not hold for bytes gori lifted
off the wire. A session cookie that happens to contain `$BIND.SESSION` is a cookie, not a
reference, and expanding it would send a value the origin never minted — the provenance axis
again (P7: the axis is where the bytes came from, not what they look like). So a slot carries
`literal_headers`, the names whose values came from a flow, and `resolve_values`,
`Env.slot_literals`, and the env-syntax migration all skip them. Both flow-built paths mark
their headers, `from-flow` included: it was always a snapshot of response bytes and the
difference only became visible once a marker existed to state it.

The marker is keyed by header NAME because `overlay_head` upserts by name — for a name typed
twice only the LAST row reaches the wire. The identity form reconstructs the marker from the
displayed text on every save (`AuthorizeIdentityOverlay#surviving_literals`) and keeps it only
while that last row is still the captured bytes: editing it, or adding a hand-written row under
the same name, makes the name manual again. Anything looser sends a hand-written `$BIND.TOKEN`
as its own spelling, which is a 401 whose cause is invisible.

What this deliberately does not do: scope the slot to the flow's host. A slot applies to every
send that names it with `--slot`, host-scoping would be a second scope language beside §3, and
the honest answer for now is that one slot is one identity — said in the CLI banner, the MCP
tool description and the reference docs rather than enforced.


### 2026-09-18: the operator's selection is relayed, not re-derived

Refines: [P4](#p4), [P5](#p5). Extends the 2026-07-26 *verb registry is a TUI concern* entry.
Issue #1091.

An operator who had marked four rows in History could not hand them to an agent. `ui_state`
carried the active tab, the focused pane and ONE cursor flow id, so "do X with what I selected"
ended in reading ids off the screen and pasting them — the exact move the whole MCP surface
exists to remove, and the one an agent cannot make on its own.

**The payload carries the ANSWER of the target rule, never its inputs.** Every batch-capable
verb in the TUI reads one resolver — `Runner#history_target_flow_ids`, `IssuesView#target_ids`,
`SitemapView#target_keys`, `InterceptView#target_ids`, `TabController#target_subtab_indices` —
and each spells the same rule: the marks if any are set, else the cursor row (and, where a
detail overlay is open, the flow it pins, which is what the keys on screen would act on). So the
row publishes `ids` plus `target_source`, and deliberately not a `marked_ids`/`cursor_id` pair
for the reader to combine. A rule re-derived on a second surface is a rule that drifts, and it
would drift first in the case the feature was built for.

**This is the argument the verb registry never had.** The 2026-07-26 entry names the blocker
for reaching the 318 verbs from CLI or MCP: a verb takes its target from TUI selection state
instead of naming it, and what is missing is an argument schema, not registry wiring.
`list_history{ids}` is that argument for the one shape that matters most, supplied through the
`ui_state` facade — the registry stays a TUI concern, and `Tui::` is still not reachable from
`mcp/`.

**Sitemap addresses pairs, so it gets its own key.** A sitemap mark is `{host, path}`, not an
integer, and it reports `nodes` with no `ids` key at all rather than a polymorphic array whose
element type depends on a sibling field. `kind` is what a reader branches on. It carries the raw
mark keys and not `target_endpoints`, which resolves through the current tree and silently drops
a key the tree no longer holds — a narrowing of the operator's selection on its way out.

**The gate is a change detector, not a heartbeat.** What it leaves OUT is as deliberate as
what it holds: the live `/` filter text moves on every keystroke, and including it turned
typing a query into ~3 `settings` commits a second — each one a commit that bumps
`data_version` and makes every watching TUI reload rules, scope and bindings, which is the
churn the 2026-08-27 presence entry gives as its reason for not being a DB row. The visible
row count covers the same ground at the moment the debounced search actually lands, and the
payload still carries the text, read at write time. The same line separates the two mark
counts: the identity reads an O(1) unpruned size (a stale cache key is harmless, and the
prune itself moves it) while the payload prunes, because a phantom there is a lie.

**The publish gate is derived, not counted.** The row is rewritten only when
`Runner#ui_state_identity` moves, and no mark gesture touches any of its four original members —
which is why marking four rows published nothing at all. The added component reads the same
state the payload serialises (`SelectionIdent`: mark count, cursor, visible rows, query, view,
scope lens, marked chips) rather than a revision counter bumped at each of the ~14 mutators.
A counter is an unbounded obligation whose missed bump reproduces exactly this bug, and no
payload spec can see the drift because the payload reads the state and the gate reads the
counter. The audit that makes the derived form sound: in all four views an add only arrives from
a gesture that moves the count, and a removal only from a prune that lowers it. The accepted
residual is named rather than hidden — a reload that leaves count, cursor and row total
identical while sliding one marked row out of the window leaves `marked_hidden_count` stale
until the next gesture, which is a decoration field and self-healing.

**Liveness is evidence, not proof.** A `ui_state` row has no expiry and the TUI writes it only
when the view MOVES, so an old timestamp under a live window means the operator is sitting
still, not that the row is stale. The window marker and `recorded_at` answer different questions
and neither corrects the other: the tool reports both, adds a note when they look like they
disagree, and answers `tui.unknown` rather than `live:false` when it has no database path to
look beside. A selection is capped at 200 ids with `marked_count` kept true and `truncated` said
out loud, and that cap sits under `list_history{ids}`'s own, so a relayed History selection is
always fetchable in one call.

### 2026-09-20: MCP has two eras, and the request says which one

Refines: [P1](#p1). MCP `2026-07-28`.

MCP removed its own handshake. Through `2025-11-25` a session opened with `initialize` and
everything after it inherited the version negotiated there; `2026-07-28` made the protocol
stateless — every request carries its protocol version and the client's capabilities in
`_meta`, every result names a `resultType`, list results carry cache hints, and
`server/discover` is the one RPC a server MUST implement so a client can ask what it is
talking to before it commits. gori now serves both, from one stdio process.

**The era is read per request and never latched.** Under the modern revision there is
nothing to latch it to: the spec is explicit that an open connection is not a session and
that a client may interleave unrelated conversations over one stdio process. `Server#era_of`
reads `_meta` on every request, and the only server-side state left is what it always was —
job handles, OAST sessions, the project binding — each named by an explicit identifier the
client passes back, which is what the statelessness rule actually asks for.

**The era decides the envelope, never what a tool does.** `tools/call` dispatches into the
same handler either way; what changes is `resultType`, the `_meta` server identity and the
cache hints around it. That is deliberate: a second surface for a second revision is a second
thing to keep in step, and [§2](#s2)'s whole argument is that parity survives only
where there is one implementation under the surfaces. A legacy result is byte-identical to
what it was, which is not politeness but the spec's own rule — a missing `resultType` reads as
`complete`.

**A handshake client is answered with a handshake revision, even when it asks for a modern
one.** `initialize` IS the legacy opening; naming `2026-07-28` back would promise per-request
semantics to a client that has already opened a session and has no way to switch. A version
we do not speak is refused with `-32022` and the list we do — and that refusal is load-bearing
in the other direction too: for a dual-era client probing us on stdio, a *recognised* modern
error is how it learns the server is modern and must NOT fall back to `initialize`. Which is
also why `server/discover` is the one request exempted from the metadata gate — answered
when it names no version at all, and when it names one but declares no capabilities:
refusing "tell me what to say" for not having said it first sends that client back to the
handshake for no reason, and a bootstrap probe has nothing to declare yet. The VERSION half
of the gate still applies to it, because that refusal is the signal.

**Cache hints are `private`, and discovery's TTL is zero.** A cached response is keyed by
method plus params, and `{"method":"tools/list"}` is the same key for every gori on the
machine — so `public` would let a shared cache serve one operator's `--tools`-narrowed
catalogue to a different server's client. Nothing there is user-specific; it is
SERVER-specific, which the cache key cannot see. `tools/list` is otherwise cacheable, because the
catalogue is a pure function of the start-up flags — with one exception that the TTL is read
off rather than asserted beside: a read-only server that is still unbound advertises
`create_project` and loses it on the first bind, so while that is ahead of us the answer is
zero. `server/discover` gets `ttlMs: 0` outright, because its `instructions` name the bound
project and `switch_project` moves that mid-session — the same drift `instructions_text`
already warns every client about (#1003), answered here by refusing to let a client cache the
sentence that would go stale.

**What a stateless server may write to stdout closes three doors, and gori walked through
all three.** The revision allows exactly a response, a notification belonging to a request
in flight, and a notification on an acknowledged `subscriptions/listen` stream. A
conformance sweep found gori doing none of those correctly: the `claude/channel` push
(#1090) is a free-running courier frame, so the capability is now declared to the handshake
era only — the socket, Codex-queue, tool-result and poll routes carry the same message off-stream, for
every client, which is why nothing the operator can see is lost. `subscriptions/listen` is
answered rather than refused, with the empty filter the spec asks for when a server supports
no notification type, then closed the way a server closes a stream it is ending itself;
holding it open was never an option, because one worker fiber runs one request at a time and
a stream that never delivers would starve every tool call behind it. And a batch member that
has declared a modern revision is refused, because the array frame does not exist there —
receiving batches stays, since `2025-03-26` made that mandatory and we still advertise it.

**The catalogue may not move, so the one tool that moved it stopped.** `tools/list` "MUST
NOT vary per-connection or as a side effect of other requests on the connection", and
`create_project` was listed on a live `unbound?` — a read-only client that bound a project
lost a tool mid-session. It is now advertised always and refuses at call time, which is
where its gate always was; the listing was only ever telling the client what exists. That
is also what lets the cache hint be a flat number instead of a state-dependent one, and
`spec/mcp/protocol_spec.cr` asserts the invariant rather than a comment claiming it — the
failure is invisible from inside one connection, because the client is holding a list it was
told to trust.

**An unknown tool is a protocol error, and a tool that ran and failed is not.** The spec
names the split and puts "Unknown tool" on the protocol side with the code. gori answered
both with `isError`, which files a name that never reached a tool in the bucket a client is
told to hand back to the model for a retry. The `--tools` refusal moves with it, and its
sentence — written to tell an agent where the rest of the catalogue went — survives as the
error's `message`. What stays a tool result is every code from a tool that actually ran.

**`readOnlyHint` is derived from the gate, with the exceptions spelled.** The hint a client
uses to decide what it may run unattended defaults to `!gated`, because `--read-only` serves
exactly the tools that neither mutate nor dial — one declaration, so the hint and the gate
cannot drift apart. The flag exists for the two populations where they disagree, and is
refused by the macro anywhere it would be redundant: gated READS (`fuzz_status`, `list_jobs`,
`preview_rule` — gated because the workbench they report on is), and ungated WRITERS that
gate themselves (`switch_project`, `create_project`, `probe_scan` whose `active: true` sends,
`oast_poll` which dials and files what it catches, and the two message tools). `read_only`
with `agent_action` is a compile error: an agent action is by definition a mutation or an
outbound send. `openWorldHint` is emitted only where it can be answered — `false` beside a
read tool, and left to the spec's conservative default everywhere else, because an action
tool may or may not reach the network and the population that does includes the fuzzer.

### 2026-09-20: absent is not one thing — a filtered tool and a gated tool differ

Refines: [P1](#p1), [P4](#p4). `--tools` + `instructions`.

`instructions` is the first thing an MCP client hands the model, and it is read as fact. Under
`--tools='list_*'` it named ten tools `tools/list` did not carry, beginning with the sentence
that opens it: "Call ql_reference before writing queries", on a server with no ql_reference.
The mechanism to prevent that already existed and was already used — the operator-messages
note asks `advertises?` before it is appended — it had simply never reached the rest of the
text.

**Every sentence that names a tool is now assembled from the tools that exist**, clause by
clause, and a sentence whose subject is entirely absent is dropped rather than shipped naming
nothing. The backstop for a name added later without that treatment is one sentence that
appears only under a filter: the surface was narrowed on purpose, and `tools/list` is the
authority.

**But `--read-only` is not `--tools`, and the difference is the whole point of that
paragraph.** A gated tool is absent and restorable — saying so is why the read-only sentence
exists, and it legitimately names tools the current listing does not carry. A filtered tool is
absent and not coming back. `Tools#advertises?` reads everything *but* the gate — the `--tools`
filter and the operator's Preferences permission switches (see the 2026-09-27 entry) — which
makes it exactly the predicate for "would this be here if the gate were lifted" — so the
read-only paragraph runs its names through the same call and promises only what a restart
would actually restore.

**And the catalogue's cost is now said out loud on every start.** 179 tools is ~197 KB, about
50,000 tokens an MCP client loads before the first question and keeps for the session;
`--tools` is the lever, and it was announced only to the operators who had already found it.

### 2026-09-20: a cancelled request stops the work, and the tools layer is only ever asked

Refines: [P4](#p4), [P1](#p1). MCP `notifications/cancelled` (#1103).

The spec's MUST for a cancellation ("MUST NOT send any further messages for it") was met and
its two SHOULDs ("stop processing the cancelled request", "free associated resources") were
not. For every short tool that was invisible. For `probe_scan{active:true}` it was the
opposite of P4: a client that had withdrawn its request still had real attack probes sent on
its behalf, up to `PROBE_ACTIVE_MAX_FLOWS` flows of them, and the resource gori was failing to
free was a third party's server. "Cancel and retry" did not work either — the retry queued
behind the run the client had abandoned.

**The seam is a predicate, and it lives on `Tools#call`.** `Server#handle_tools_call` knows
the JSON-RPC id and the tools layer must not learn it, so the transport hands down a
`Proc(Bool)` closed over the key — one optional argument on the one method every tool call
already passes through, rather than a token threaded through 179 handlers that 176 of them
would ignore. It is held for the life of that call and cleared in an `ensure`: the worker
serves one request at a time, so a predicate that outlived its call would answer the next
tool's poll with a previous caller's cancellation. The engines below it take `stop : Proc(Bool)`
or a core-owned token (`Repeater::Minimize::Stop`, which grew a second way to be armed for
callers that can only be asked) and know nothing about MCP — `Probe`, `Repeater` and `Retest`
stay on the core side of §2.1.

**The non-consuming read is a separate method from the consuming one.** `Server#cancelled?`
DELETES the key, because at the write sites it is a one-shot suppression. A running tool
polling that one would clear the flag on its first read and the answer would be written after
all — so `cancel_probe` asks without consuming, and the end-to-end spec asserts the empty
output that pins the difference.

**Which tools stop is a listed decision, not an emergent one.** `probe_scan`,
`minimize_repeater` and `run_retest` poll it; the list on `Tools#call` names them and says why
each of the others does not. Two of those reasons are worth keeping: `cookie_crack` is pure
CPU over a wordlist with no outbound and no yield point, so the reader fiber never runs during
it and the notification is not even parsed until it finishes — a check there would be code
that cannot fire, and what it would be protecting is the operator's own CPU. And the `*_start`
tools are deliberately exempt: they return a `job_id` immediately, so cancelling the call that
started one would suppress the id while the job ran on, which is the opposite of what the
client asked for. `stop_job` is that surface.

**What a stopped run leaves behind is what really happened.** A cancelled request gets no
response at all, so nothing here shapes a partial report — the job is only to stop. A retest's
sends keep their History rows and its run row keeps its `Skipped` remainder (P7: record the
wire; with no answer owed to the caller that row is the operator's only trace). A scan writes
nothing mid-run, and the one thing it does write — the out-of-band promotion — is skipped,
because it exists to put those findings in a report the stopped run does not have. The one
place a stop had to be given a new refusal is `minimize_repeater`'s `apply`: a stop during
calibration aborts, but a stop mid-search returns `aborted: false` with the removals proven so
far, and applying those would rewrite the stored request under a caller who will never learn
the session changed.

### 2026-09-20: a delivery route is ranked by what it can confirm, and a shut door is not the end of the chain

Four routes carry an operator message to an attached agent (#1090), and "best available first"
turned out to name two different orderings. The one that shipped put the `claude/channel` push
at the head because it is the newest and the most native; the ordering that survives review
puts it LAST, because it is the only one that cannot say whether it landed.

**The route that reports back outranks the one that does not.** The inbox socket and `codex
queue` both answer — a write that lands or a CLI that says why not — so either of them retires
the message from the poll backstop (`AgentDelivery::CARRIED`). A channel push to a session that
never registered the channel is dropped without a word. Putting it first meant `mcp.channels`,
an opt-in preview, silently took the socket away from every Claude Code session not launched
with the development-channels flag: the one route that wakes an idle session, traded for a
frame nobody could tell had been discarded. The setting's own description said the push rides
"on top of" the socket; the code said "instead of". Confirmability is what breaks the tie, and
it is the same axis `CARRIED` already uses — the ordering and the retirement rule now read off
one fact instead of two.

**A route that fails falls through; only a route that ANSWERS ends the chain.** The socket
route used to commit on the existence of the path. A path is not a listener:
`/tmp/cc-socks/<pid>.sock` outlives the process that bound it and pids are reused, so a `gori
mcp` under another client can find a dead Claude socket at its parent's pid — and committing to
it cost the `codex queue` hand-off that would have worked. What the failed attempt said is
carried into whatever row does land, because the operator gets one delivery row per message and
a refusal the chain walked away from is otherwise invisible.

**A cursor that only advances when something goes out does not advance.** The tool-result carry
(layer four) computed its next cursor and then discarded it on the `nil` return — the path it
takes on nearly every call. Its idle gate (`high <= @messages_cursor`) therefore never closed
against a feed that grows for any other reason, and the event feed is the firehose every gori
action writes to: each tool call on the surface paid an unindexed `kind = 'agent_message'` walk
of the whole feed rather than the one `MAX(id)` scalar it advertised (0.96ms against 0.005ms
over 50k rows, growing with the project), and five of another session's messages wedged the
layer for good. Advancing a cursor past rows that will never be sent is not marking them
delivered — nothing is emitted on that path, so there is nothing a failed emit could take back.
The courier and `operator_messages` had the rule right; the third reader of the same feed did
not, which is the argument for `each_event_of_kind` owning it.

### 2026-09-21: an empty gori upstream adopts the process proxy convention

Refines: [P4](#p4), [P5](#p5). Issue #1114.

`network.upstream_proxy` being blank used to mean that every gori-owned dial was direct, even
when the process had been launched with `HTTP_PROXY`, `HTTPS_PROXY`, or `ALL_PROXY`. That is a
surprising split from the command-line tools gori is commonly run beside, and it made a
container or a corporate workstation silently bypass its required egress proxy.

**The environment is a last-resort route, not a second settings table.** The existing
operator-owned decision remains the authority: project destination gates, project pins, the
ordered `upstream_rules` table (including `direct`), and a non-empty global scalar all win
before the environment is consulted. Only an empty global scalar reaches the environment
fallback, and `NO_PROXY` / `no_proxy` is applied there. This keeps a deliberate gori exception
from being overridden by ambient process state while still making an unconfigured install
behave like its surrounding tools.

**The original scheme is part of the route query.** HTTP origins choose `HTTP_PROXY` and then
`ALL_PROXY`; HTTPS origins choose `HTTPS_PROXY`, `HTTP_PROXY`, and then `ALL_PROXY`, with
uppercase names preferred over their lowercase compatibility spellings. The dialer carries
the origin scheme to the one `Settings.upstream_route` seam so the capture path, engines,
updater, and OAST traffic do not each invent a precedence rule. A malformed selected value is
an invalid route and fails closed; it never silently falls through to a direct origin.

**Environment URL schemes follow the established convention only at that boundary.** An
environment `http://` value is a plaintext HTTP CONNECT hop and `https://` means TLS to that
proxy; credentials in process URI userinfo are accepted because they are not persisted. The
persisted `network.upstream_proxy` `https://` spelling remains the historical plaintext form,
so adopting the convention cannot reinterpret an existing settings file.

**Loopback is direct before `NO_PROXY` is read.** `localhost` and any loopback or unspecified
address literal (`127.0.0.0/8`, `::1`, `0.0.0.0`, `::`) never take the environment route, whether
or not `NO_PROXY` names them — the same answer Go's `httpproxy` and curl give. A profile that
exports `HTTP_PROXY` for the corporate egress does not mean "send my own machine's traffic
there", and doing so both failed every local test and disclosed the local request-target to a
third party. It keys on the DESTINATION only — a proxy that itself sits on `127.0.0.1` is still
used for a remote target — and it holds on every dial, the TLS passthrough relay and the blind
CONNECT tunnel included: those now ask for the TLS origin's variable, and a loopback target
still answers "direct" before that variable is read. The carve-out belongs to the environment
arm only: a rule, scalar, or project pin that routes loopback through a proxy is an operator
decision and still wins.

### 2026-09-22: the MCP surface answers about itself before it answers about the project

Refines: [P1](#p1), [P4](#p4). Issues #1136, #1138, #1140, #1142.

Four defects found by driving the stdio server directly, and one shape under all of them: a
question about the *call* was answered as though it were a question about the *data*.

**The envelope is checked before the message is read as one.** `handle_message` looked at
`method` and nothing else, so `{"jsonrpc":"1.0"}`, a message carrying no version member at
all, and ids of every JSON shape were executed — and answered in a `"jsonrpc":"2.0"` frame,
which rewrites the client's message into one it never sent and teaches a client that ships a
serialisation bug that it speaks 2.0. `envelope_error` is the one predicate, read by the
reader's `ping` fast path and by the worker, so the two fibers cannot disagree about what a
request is. An id the spec does not allow is answered at `null` (the spec's own rule for a
request whose id cannot be determined); a legal id is echoed, because a client is holding a
promise for it.

**A schema that omits `additionalProperties` is a promise the validator breaks.** gori refuses
any undeclared argument — a mistyped `verbatm:true` left `verbatim` off and the caller measured
a request it never sent — while all 179 root schemas said, in JSON Schema, that extras were
fine. The client was handed one contract and scored against another, so a typo it could have
caught locally travelled to the server instead. `additionalProperties: false` now closes them.

**The `_`-prefixed exemption is honoured and not advertised, and that asymmetry is the
point.** Spelling it in the schema needs `patternProperties`, which is outside the JSON Schema
subset several clients accept when they convert an MCP `inputSchema` into their provider's
tool schema — one unparseable keyword on all 179 tools costs such a client the whole
catalogue, to promise an extension MCP puts in `params._meta` rather than in
`params.arguments`. So the validator stays the more PERMISSIVE of the two. Only one direction
of disagreement can hurt a caller: a schema that promises more than the validator accepts
sends a legal-looking call to its refusal, while a validator that accepts more than the
schema promised can never surprise a caller who followed the schema.

**What the name IS comes before whether a project is bound.** `Tools#call` ran the unbound
gate first, so on an unbound server a typo and a tool `--tools` had hidden both came back
"no project bound" — masking a protocol error, and sending the agent to bind a project so it
could retry a call that was never going to exist. `UNKNOWN_TOOL` is a protocol error (the
transport turns it into -32602, per the 2026-09-20 entry above); `NO_PROJECT` is a tool result
the model is meant to act on. Classify the name, then gate the project.

**And the recovery out of the unbound state follows the filter, like every other sentence.**
The 2026-09-20 entry made `instructions` name only the tools `tools/list` carries; the
`NO_PROJECT` error, `project_info`'s note, the two tool descriptions that point at a binder,
and the startup log were all still naming three fixed tools. `Tools#project_recovery` is the
one home, and `instructions` appends the same words rather than dropping the sentence, so the
first text the model reads and the error it hits ten calls later do not disagree.

**A lister is not a binder.** The recovery set is `list_projects, create_project,
switch_project`, but only the last two BIND: `list_projects` reads a page and changes nothing.
A server that serves it alone can therefore hand the agent every project's name and then
refuse every one of them — the same retry loop, entered from the other side — so
`unbindable?` asks for a PICKER (`Tools::PROJECT_PICKERS`), not for any of the three.
`Server#unbound_note` had always drawn that line in prose ("list_projects to see available
projects" against the two that "pick"); it is now the predicate as well. When no picker is
served the honest answer is that the recovery is not in the agent's hands at all — the
operator has to restart — and that is said once at start-up on stderr, from both unbound
entry points (`--no-project` and the degrade-to-unbound path a bad database takes), because
stderr is the only surface the operator who made the mistake is looking at.

### 2026-09-23: the catalogue's weight is measured, not written down, and a profile is a list of names

Refines: [P4](#p4). `--tools` profiles, #1137.

Every number gori had written about its own MCP catalogue was wrong by the time #1137 measured
it: the guide said about 160 tools, and 53 under `--read-only`, of a 179/62 registry; the
`--tools` help and two comments said ~43k tokens of a `tools/list` past 200 KB. A size compiled
into help text or prose drifts the moment a tool lands. So the weight is measured where it is
spent: `gori mcp` builds the listing it is about to serve (`Tools.catalogue_json`, on a storeless
instance — exact, because the listing may not vary with the connection) and logs its size on
every start. The guide keeps one table of counts and sizes, and
`spec/mcp/catalogue_size_spec.cr` fails when a row drifts from the build.

**The full catalogue stays the default.** Narrowing it is a trade the operator makes, and a
default that hid the workbench would read to an agent exactly like a gori without it — the
failure `--tools` already refuses to produce by accident.

**A profile is a list of names, never a glob.** `--tools=@recon` and `@minimal` resolve inside
the same spec grammar, so they compose (`@minimal,send_request`, `-@recon`). A glob would let a
profile grow with the registry — `list_*` gains every new lister — which is the silent growth
#1137 was filed about, moved inside the lever meant to contain it. A tool joins a profile by
being written into `ToolFilter::PROFILES`. Every profile keeps both project pickers, since
`switch_project` has nothing to switch to on a host with no project yet (#1136), and a
member's description may not send the agent to a tool the profile leaves out: the model reads
it as fact, and each such pointer is a call spent on `UNKNOWN_TOOL`. The spec holds the
exceptions — mentions that are not instructions — in a list with a reason each.

### 2026-09-23: a command that names one setting pins it; a card saved whole folds

`gori run project network set KEY VALUE` (#1115) writes the same `net.*` rows as the TUI's
Project settings card, and deliberately does NOT share the card's rule that a value equal to
the global is stored as "inherit". The card needs that rule: it is saved whole from what it
displayed, so it cannot tell a value the operator typed from an inherited one left alone, and
without the fold every save would freeze a copy of the global into the project. A command
that names one key has no such ambiguity — `set` says pin, `unset` says inherit — and folding
there is wrong in one case that matters: an empty `upstream_proxy` is a DIRECT pin, while
"inherit" still lets `upstream_rules` and `HTTPS_PROXY` route the project through a proxy. So
the command pins and says so when the pin equals the global; the card keeps folding.

Both surfaces keep the one invariant that is about safety rather than ergonomics: credentials
pin the upstream they were validated against, in the same write (`set_settings`), so a busy
store cannot leave a password beside an address it was never entered for.

**A per-send override edits the send, not the session.** `repeater send --path` (#1116) sends
the session's request to another target and leaves the stored request AND its last response
alone: storing another endpoint's answer beside the row would show the tab a response to a
request it does not hold, and make the next `--diff` compare against the wrong endpoint. The
same line holds for `--headers-only` / `--max-body` (#1119): they shape what is printed, never
what is sent, stored or recorded.

### 2026-09-23: a generated User-Agent follows the handshake it rides on, and a header set is not a token

`$GEN.USER_AGENT` (#1112) drew from every browser alike, so with the `chrome` TLS preset most
sends claimed Firefox or Safari over a Chrome-shaped ClientHello, the mismatch bot management
keys on first. #1153 narrows the plain name to the family of the preset the dial will really
use: the send's own override (#844) when it has one, else the destination's `outbound_tls`
rule, judged on the dialed host exactly as `Upstream.dial_tls_result` judges it. It applies to
`https`/`wss` only, and `curl` or no preset leaves the whole list. The explicit
`USER_AGENT_CHROME`/`_FIREFOX`/`_SAFARI` names stay the operator's choice. The narrowing
never leaves the list in force: with an operator list (#1154) that has none of the preset's
browser, the plain name keeps drawing from the whole operator list. An engagement may require
an identifying UA, and the plain name promised the operator's list, not a browser.

The mint happens before the dial, so the send path has to carry the dial to it:
`Env::Generation.for_dial(host, scheme, tls_preset)`, used by Repeater, Fuzz (and so Authorize,
Miner, Sequencer and Probe through `Fuzz::Sender`), Discover and Intercept. The failure the
issue named is a *forgotten* site, which is silent: one leftover `Generation.new` on a send
path mints a Firefox UA over a Chrome hello and no test notices. So
`spec/send_seam_generation_spec.cr` sweeps `src/gori` and holds every dial-less construction to
a named reason and count, and every send-side expansion to a passed context, the same shape
as the stdin-door sweep. The family is resolved lazily, so a fuzz run that never names the
token never pays the preset lookup.

`Sec-CH-UA` stays out of `$GEN`. Chromium sends it; Firefox and Safari do not send the header
at all. A token can change a value but cannot delete the line it sits on, so `sec-ch-ua:
$GEN.…` is wrong for two of the three families whatever it mints. And its brand list carries
Chromium's per-major GREASE entry, which gori would have to reproduce exactly rather than
approximate. If gori grows client hints, they belong to the TLS preset, as a header set the
preset owns and emits only when it is a Chromium one.

### 2026-09-23: the `chrome` preset owns its client hints, read off the User-Agent the request carries

#1174 answers the header-set question the #1153 entry left open. Under the `chrome` preset
(the send's override, else the destination rule, resolved as `$GEN.USER_AGENT` resolves it),
every gori-originated `https` request gets the three low-entropy hints Chrome sends by default:
`sec-ch-ua`, `sec-ch-ua-mobile`, `sec-ch-ua-platform`. The issue's three questions:

**Where it is applied.** At the send seam, on the final bytes: `Env.client_hints` runs after
`$NAME` expansion and after the slot overlay, as the last header-only pass. It does not mint
beside `$GEN.USER_AGENT`. It reads whatever User-Agent the request carries at that point, a
`$GEN` mint, the slot's header or a literal, and derives the brand list's seed and version
from that UA's own major. The two cannot disagree, because one is computed from the other.
Every seam that calls `overlay_slot` also calls `client_hints`, and
`spec/send_seam_generation_spec.cr` holds the two counts equal per file. The one named
exception is the intercept forward: those are a client's own bytes on the proxy path, and a
browser that sent no hints must not gain them in transit. Field-native h2 sends take neither
pass, for the reason `Sender#send_fields` gives. The preset lookup runs only once the head
contains `Chrome/` at all, so a run that never sends a Chrome UA still never pays for it,
which keeps the promise the #1153 entry made about lazy resolution.

**Operator bytes win (P7).** A request that already has any `sec-ch-ua*` header (including a
high-entropy one) belongs to the operator, and gori adds nothing beside it. Completing a
partial set would mix two sources in one header family. A typed User-Agent is never touched;
the hints follow it. There is no mismatch warning. gori-written hints cannot mismatch, so the
only possible mismatch is between hints and a UA the operator typed, and that may be the test
itself (probing a UA/client-hint consistency check). Under the `chrome` preset, a User-Agent
of another browser gets no hints. The handshake/UA disagreement it shows is #1153's open
warning question, and a per-send warning across a fuzz run would be noise, not signal.

**Where the algorithm comes from.** It is ported from Chromium at
`ab1ade5d1fa5f1c0b2bf80ab48d9b9cb25aa3c95` (`components/embedder_support/user_agent_utils.cc`:
GREASE brand, stable shuffle, platform; `base/version_info/version_info.h`: OS names; blink's
`user_agent_metadata.cc`: RFC 8941 serialization). The spec replays the vectors from that
revision's `user_agent_utils_unittest.cc`, not from captures: a capture shows the output for
one seed, and the unit tests pin the function itself. Faithfulness decides what gets no
hints: only a UA in the exact shape Chrome's `BuildUserAgentFromOSAndProduct` writes counts.
Edge, Opera and other Chromium browsers append a product token and send a brand their own
code chooses, which Chromium's source does not state, so they get none. That includes the
built-in corpus's Edge line. A WebSocket handshake gets none either, because Chromium's
source does not establish that hints are sent there. Header names are lowercase and go
immediately before `User-Agent`, the order Chrome uses on a navigation.

### 2026-09-23: a report that leaves the machine redacts credential headers; an interchange document does not

`gori run issues --format sarif` (and the TUI's SARIF export) writes `Authorization`,
`Cookie`, `Set-Cookie` and the API-key headers as `[REDACTED]` unless `--include-sensitive`
is passed (#1191). The line is the one #1002 drew for `history --format json`: a structured
document meant for another system (a code-scanning upload, a CI artifact, a dashboard) takes
the redacted default, and HAR stays verbatim because an interchange document has to carry the
message in full to be replayed. SARIF cannot replay anything, since its `headers` object
already combines repeated fields, so it belongs on the redacted side. The predicate moved to
`Redact.sensitive_header?` (redact/headers.cr) so the exporter asks the same list as MCP and
the CLI without depending on a surface. The TUI export has no opt-in, the same choice its
evidence export makes. The Markdown issue report still embeds each linked flow's head
verbatim. It is a human-readable report rather than a machine feed, and changing it is a
separate decision.

### 2026-09-24: a search across projects reads each database raw and read-only, never through `Store.open`

Refines: [P5](#p5), [P6](#p6). #1229.

The picker's `^F` searches the captured flows of every registered project (`Gori::ProjectSearch`),
so an explicit search now opens project databases, which the picker's render path still never
does (see 2026-08-27). `Store.open` is the facade P5 names, and it is the wrong door here even
with `read_only: true`: it still migrates a stale schema and refuses a newer one, and a host with
hundreds of projects spans a dozen schema versions, so one keystroke would have migrated most of
them. The search goes around it in the one direction that cannot change state. Each database is
opened through the C API with `SQLITE_OPEN_READONLY`, because the shard hardcodes
`READWRITE | CREATE` and ignores `mode=ro`, and only the `flows` columns and `flows_fts` that V1
created are queried, plus V4's `fts_dirty` where it exists, so the bodies the index has not reached
yet are scanned under the indexer's own rule (`Store.body_fts_text`). A read-write connection is not a reader, since closing the last one
checkpoints the WAL into the db file. A READONLY one never does, which was measured against a live
writer and a crashed session's WAL on macOS and Linux. The exception is a WAL database with no
`-wal` beside it, a cleanly closed project on Linux, where READONLY creates a fresh `-wal` stamped
now and `Project#last_modified` would reorder every project list around the search. That shape is
read with `immutable=1`, chosen from the file header rather than from a failed open, and re-read
once if the file changed during the read. The work is cooperative (P6): one database at a time, a
`QueryControl` progress handler so a keystroke cancels mid-query, and a 100 ms busy budget rather
than the store's five seconds, because SQLite's busy wait blocks the single-threaded scheduler.

### 2026-09-24: a gori shell is one terminal's environment, and gori does not adopt its own injection

Refines: [P4](#p4), the 2026-09-21 entry. #1238.

`gori run shell` and the palette's **Open shell** point one terminal's tools at gori (`Gori::ShellEnv`),
the way **Open browser** points one browser. Nothing global changes. The proxy variables and the
trust variables live in that shell, and the only file written is a CA bundle under `~/.gori/shell/`.

**The bundle keeps what the terminal already trusted.** Most trust variables (`SSL_CERT_FILE`,
`CURL_CA_BUNDLE`, `GIT_SSL_CAINFO`, …) replace a tool's store rather than add to it, so pointing
them at gori's root alone breaks every host gori does not intercept. The bundle is the operator's
own `SSL_CERT_FILE` (else the system roots) plus gori's root, named by the hash of its content.
A regenerated CA, an updated system store or a different enterprise bundle therefore gets a new
file rather than a stale one, and a bundle that already holds the root is reused as it is. A CA
variable the terminal set for one tool keeps its own base in the same way.

**The address comes from the capture, not from settings.** The CLI reads `CaptureStatus` only
while the capture lock is held, because the live port can differ from the configured one after a
fallback. The marker now also records the CA the session signs with, since `--ca-dir` is chosen
per process and another process cannot derive it.

**The environment arm skips a value a gori shell exported.** A gori started inside the shell would
otherwise adopt the parent as its upstream through the 2026-09-21 fallback, and every request it
made would be captured twice. Only the exact value the shell wrote (`GORI_SHELL=1` plus
`GORI_PROXY`) is skipped. An explicit rule, scalar or project pin still chains on purpose. The
shell records what it replaced or unset as `GORI_SHELL_ORIG_<NAME>`, and the environment arm falls
back to that record, so a nested gori still reaches the terminal's own egress proxy and its
`NO_PROXY`. A shell opened inside a shell starts its trust from the same record rather than from
the outer bundle, which would otherwise keep the outer gori's root trusted.

**The TUI hands its terminal to `gori run shell`, not to `$SHELL`.** Crystal's runtime ignores
SIGPIPE, and an ignored signal survives `exec`. A shell spawned directly passed that on to every
pipeline, so `yes | head` printed "Broken pipe". The CLI resets it right before its own `exec`.
The handoff also uses termisu's `full_cooked` rather than `suspend`'s cooked mode, which leaves
OPOST and ICRNL off. An editor sets its own termios and never noticed, but a shell passes that
state to every command it runs. Open shell here is refused while intercept is on, because held
requests are released from a screen the shell is covering.

### 2026-09-24: a pasted curl command is operator bytes read with curl's meaning, minus curl's own identity

Refines: [P7](#p7). #1244.

A curl command an operator pastes (Repeater → Paste cURL, Import: cURL, `--curl`, MCP `curl`) is
theirs, so it is read with curl's meaning of every flag, measured against curl 8.7.1 on a raw
listener, and not with `gori run send`'s. The two disagree on `-b`, which is a cookie in curl and
a body in `send`, and Chrome's "Copy as cURL" emits cookies with `-b`. Where curl sends the bytes
as typed, so does the import: a `-H` line keeps its spacing and its argv position, a CR/LF inside
`-H` or `-X` goes out as written (curl does the same), and a stated `Content-Length` stays beside a
longer body. Where curl REFUSES, so does the import, for example on whitespace or a control byte in
the URL. `--request-target` is curl's own verbatim door and is honoured. Two things are left out on
purpose. curl's `User-Agent: curl/…` and `Accept: */*` describe the client that ran the command,
not the request the command describes, and keeping them would break the export round trip,
because a capture with no User-Agent exports with no `-H` for one. Transport flags (`-k`, `-x`,
`-L`, `--resolve`) are ignored and named, since gori dials through its own settings. The
round trip `Export::Curl` → `Import::Curl` returning the same bytes is the contract
(`spec/curl_round_trip_spec.cr`). Holding the export to it found two cases where running the
exported command sent something other than the capture: curl collapses `..` path segments and
adds a form Content-Type to a body that had none. The export now writes `--path-as-is` and
`-H 'Content-Type:'` for those cases.

### 2026-09-24: unknown rewrite labels stay inert until this binary understands them

#1242. A settings file or project database may have been written by a newer gori. Project
databases have no constraint on the rewriter enum columns, and settings parsing historically
clamped an unrecognised label to that field's live default. Thus a future `short_circuit` op
could become `replace` in an older binary and rewrite traffic. Keep each raw label beside its
total enum projection in `MatchRule`; `inert?` is the shared gate for replacement and
short-circuit selection. Settings saves retain the raw strings, non-string values and unrecognised extra keys, keeping those rows inert so newer fields do not widen matching, and reordering any inert neighbour is refused in both scopes. TUI, CLI and MCP list the raw
labels and explain the unsupported fields; they refuse to edit, duplicate, reorder or enable such a rule while
allowing deletion. Unknown ops count as might-execute so profile import requires `--allow-commands`. The scope is the rewriter grammar fields (`target`, `part`, `op`, and
`match_kind`), plus unrecognised keys on settings rules, so the guard also covers a label added to an existing enum.

### 2026-09-24: a fuzz run can end itself, and the archive need not keep every row

#1240. Refines [P4](#p4) (the operator decides what leaves the machine) and [P6](#p6). Two
additions, both surface-neutral through `Plan.build`.

`stop_on` lets a run end when its work is done rather than when the payloads run out: a match
count (`Config#stop_after_matches`) or a SEPARATE match/filter condition
(`Matcher#stop_condition`). The condition is a `Matcher` used as a spec container, never
`build`-called — `Matcher#build` evaluates it through `matches_precomputed?` on the same
decoded body/text/metrics it computed for the run's own verdict, so a stop condition costs no
second decode. The trigger is `Engine#record_result`, the one bookkeeping path `worker_loop`
and `run_race` share, and it is exactly `stop`: in-flight requests finish. An operator stop
that lands first wins: an in-flight row meeting the condition afterwards is still flagged
`stop_hit`, but the verdict stays `stopped`. "Stop when the body
no longer says `Invalid password`" is a condition with only a filter regex — the matcher's
existing way of expressing absence. Calibration sends are not results, so they never trip it.
A new terminal verdict `Terminal::ConditionMet` names the ending; it is an enum so a consumer
`case`s it exhaustively rather than mapping an unknown string to `:error`. The CLI exits 0 on
it (the condition was the goal), and race mode refuses the pair (`StopOnError`): a race group
is released in one write, with no per-response verdict to fire on.

`keep: interesting` (`Fuzz::Keep`) filters the ARCHIVE only — the CLI/MCP saved run and the
TUI spool behind Shift-S — never the live pane or MCP's live cache. It keeps the rows
`Result#interesting?` names (matched, plus error/chain-error/re-send/incomplete/stop rows),
the one predicate every retention decision reads so the surfaces cannot drift on "interesting".
The run's counters stay whole-run and `idx` stays the engine's payload index, so a kept row
holds its real position and the gaps are the dropped rows; `fuzz_runs.keep` records the policy
so a filtered archive reads "12 of 100,000 kept" instead of a lost run. Pause-on-condition is
deliberately left out: it needs a plain pause verb first, and the engine's pause still drains
the worker buffer (`Engine#pause` parks only the dispatcher).
### 2026-09-24: JSON Unicode decoding is a view, and `u` belongs to the read-only response

Refines: [P4](#p4), [P7](#p7). #1248.

Pretty-printing a request is a write-back action, so it only adds JSON whitespace. It must keep
string escape spellings, duplicate members, number tokens, lone surrogates and even invalid
UTF-8 bytes inside strings as the operator entered them. The response and History detail have
a separate `u` view toggle: it decodes valid `\\uXXXX` escapes for display, marks the decoded
ranges, and leaves the captured bytes and copy/search data untouched. Hidden Unicode and
control characters render as named badges, with emoji joiners/selectors retained in context.

In the Repeater, the response is read-only and outside `Scope::Editor`, so its default `u`
action occupies that tab-scope chord; the request editor remains in `Scope::Editor`, where
vim's `u` still means undo. An explicit user rebind wins over that default in keymap collision
resolution. The English and Korean hotkey guides and `spec/verb/keyset_spec.cr` record this
cross-scope exception.

### 2026-09-25: response mocking is a short-circuit sub-kind, and map-local is its one fall-through

#1237 grows the #511 stub into a directory (Map Local), a snapshot of a captured response, and
close/reset/hang faults with a delay. They are a `respond` sub-kind of `op = short_circuit`
(`match_rules.respond`/`respond_args`, V33), not new `RuleOp` members. An older binary reads an
unknown op as inert only since #1242. It reads a `dir` row as a stub whose body file is a
directory, and a `fault` row as a stub with an empty head, and every release since #511 answers
both with the 502 stub. A `respond` label or `respond_args` key this binary does not know keeps
the row inert, on the #1242 terms.

The request path of a `dir` rule is the client's bytes naming a local file, which is a new sink.
It is confined rather than repaired or passed through ([P7](#p7) governs the wire, not the
filesystem). The path is percent-decoded once. Dot segments, dotfiles, NUL and backslash are
refused before any filesystem call. The file's realpath must sit under the root's. A refusal is
a recorded 404 and never reaches the origin.

"A claimed request never reaches the origin" gains exactly one exception: a `dir` rule with
`fallthrough`, for a file that is simply absent. It declines at claim time, before anything is
answered or dialed, and the next rule (or the origin) takes the request. A refused path, a
missing root and every other sub-kind still fail closed.

A delay and a hang pin a fiber, an fd and an accept slot, so they are bounded twice ([P6](#p6)):
120 s per wait, and 256 held connections process-wide. Past the cap a hang closes at once, a
delay is skipped, and the flow says which. The rule that answered is recorded as text in
`flows.source_ref`, so a mocked response stays attributable after the rule is edited or
deleted. A mock from History is a decoded snapshot, never a reference, because flow ids are
reused.

### 2026-09-25: a saved fuzz run points at its stop row; the engine names it, not the rows

#1270. Completes the #1240 entry above. A `condition_met` run now records which result tripped
it as `fuzz_runs.stop_idx` (V34), carried from `Engine#check_stop_condition` on
`DoneEvent#stop_index` and written by the checked terminal update — only on a `condition_met`
finish, and only when the run's own archive holds that `idx`, so a `save_failed`/`stopped` run
never points at evidence that is not there.

One run-level pointer, not a per-row `stop_hit` column, because the rows cannot say which of
them it was. An `after_matches` stop trips on a plain match whose `stop_hit?` is false; with
concurrency, in-flight rows that finish after the stop can meet the condition too, so the
lowest flagged `idx` is not the row that fired; and an operator stop that lands first leaves a
flagged row on a run with no stop at all. Only the engine sees the ordering, so it names the
row — and `record_result` judges it BEFORE the blocking `ResultEvent` send, with no yield since
`@matched` moved, or a worker parked on a full event buffer resumes to read another worker's
match as its own Nth. Every surface reads the run's field: the TUI marks the row whose index matches
(`FuzzerView#stop_row?`, live and reopened alike), the CLI and MCP print/emit `stop_index`.
The live per-row `stop_hit` flag stays live-only. A run saved before V34 reads NULL — not
recorded — and nothing backfills it, for the same three reasons.

### 2026-09-25: JavaScript references are derived rows, never flows, and a scan marker is per flow

Refines: [P3](#p3), [P4](#p4), [P6](#p6), [P7](#p7). #1243.

`JsRefs` reads endpoint literals out of JS responses and inline scripts already in the store and
persists them in `js_refs` (V35). They are NOT written as flows, not even Pending ones: a flow
reads as "a request was attempted" in History, QL, HAR and the OpenAPI export, and nothing was
sent. They attach to the Sitemap at the tree level only (`Sitemap.attach_js_refs!`, after the
build and before tags and folds) and never through `Store#sitemap_entries`, so every consumer
of the traffic read — OpenAPI, `Diff`, `representative_flow_id`, tag confirmation — stays
traffic-only, and a reference node never carries a method, so every "N paths" count is still
a count of traffic.

Persisting was chosen over the parameter inventory's recompute-per-read because the tree reloads
on every data_version tick and re-lexing megabyte bundles per reload is the cost the inventory
avoids only by being asked rarely. The rows are projections of their flow's body and are
deleted with it in all four delete paths (`delete_flow_one`, `clear_flows`, `Store#prune`,
`prune_old_flows`). Which flows were scanned is a per-flow marker (`js_ref_scans`), not a
watermark: `flows.id` was a reused rowid before V39, so after a `history clear` new captures got ids below
any "scanned up to" mark. The marker carries the extractor's `VERSION`, so changing extraction
rescans without a migration, and it is written in the same transaction as the flow's rows, so
a rolled-back batch leaves the flow unscanned rather than marked done with nothing.

A literal is page-authored bytes: it resolves through `Url.resolve`/`Url.parse` and
`Headers.safe_url?`, like a crawled href (a separator is encoded, CR/LF is refused). A
root-relative literal in an external script resolves against the page its captured request's
`Referer` names, and against the script's own origin — flagged `guessed` — only without one.
Everything that passes those filters is stored, and scope and host visibility are applied at
READ time, because a reference dropped at scan time could never come back once its flow is
marked scanned. The host rule: a host the project has traffic for is shown; one it never
captured is shown only when a scope include names it, which keeps a bundle's `www.w3.org`
namespaces out of the tree without a hard-coded denylist.

The scan is on demand only for now; a background mode on the Analyzer's passive fiber would tie
references to the Probe mode, where "off" would silently mean "no references". Relative
literals without a leading `/`, `.map`/JSON bodies, and copying the page's credentials into a
Repeater request built from a reference are all left out on purpose.

### 2026-09-25: a session slot refreshes itself before a send, never after a response

#1233. A slot was a static snapshot and said so ("No auto-login … gori acting behind the
operator's back (P4)"), so a long Fuzz, Authorize, Retest or agent run went on after the token
expired and collected 401s. A slot now carries `refresh` (Repeater session ids, in order) and
`refresh_before` (`off` | `jwt-exp` | `ttl=`), and `Gori::SessionRefresh` replays the steps —
by hand, or before a send the policy says is due. This narrows the old refusal rather than
reversing it: gori runs only requests the operator put in the slot's list, under a policy the
operator set on it, and every one is logged (History `src:refresh`, one `session` event, the
`⟳`/`!` chip). What gori still never does is decide from a RESPONSE that it should log in
again. Retry-after-401 is out because it produces wrong answers, not just complexity: in
Authorize the 401 is the verdict, a fuzz row would stand for two requests, race mode cannot
retry, and a refresh that itself 401s needs loop protection against an account lockout.

- **A step is sent AS the slot, not by activating it.** `activate` is process-global and would
  hand every in-flight send in another tab the refreshing identity. `PlanOptions#refresh_slot`
  resolves the step's `$BIND.*` from that slot's table (`Env.expand_bindings(as_slot:)`),
  observes its response into that table (`Bindings#observe(as_slot:)`), and writes no overlay —
  the login must not carry the stale credential it replaces (open question 1: no overlay).
- **The before-send hook is asked for every identity a send goes out as** (open question 2):
  the active slot at `Repeater::Sender#wire`, every `Fuzz::Sender` send (race: before the group
  is dialled), Discover, the Miner hook backend — and each Authorize identity by name in
  `send_one`, since that sender wears no active slot. It lives in a leaf
  (`session_refresh/hook.cr`) so the send seams do not depend on the Repeater, and it answers
  only while its binding table is `Env.layer`, so a hook a closed project left behind is inert.
  An automatic refresh uses the SURFACE's gate (`Outbound.interactive`/`.cli`/`.agent`) and
  never inherits a send's own waiver; a manual one may pass its own.
- **Failure never blocks the send and never repeats quickly** (open question 3): single-flight
  per slot (a closed `Channel` wakes every waiter; no `-Dpreview_mt`, so a latch is enough), a
  30 s cooldown after a failure, automatic refresh off after 3 in a row until a manual refresh
  succeeds. A slot whose last refresh failed is due again after its cooldown whatever its
  policy reads: a TTL counted from a step-1 CSRF that DID rebind would otherwise call the slot
  fresh while its session token stayed stale — which is also why a TTL counts from the last
  SUCCESSFUL refresh, or before one from the OLDEST claimed binding, never the newest. A
  refresh whose steps all answered but rebound none of the slot's claimed bindings, or that
  leaves a `jwt-exp` slot still inside its skew, counts as a failure: "succeeded but still due"
  is a login before every send with no cooldown in front of it.
- **Never on the TUI's event loop.** A before-send refresh asked from the UI fiber
  (`SessionRefresh.ui_fiber`) runs on a fiber of its own and that one send goes out with the
  value it has; the Repeater's send takes `wire_bytes` on its send fiber so the common path
  waits for the fresh value there. An automatic refresh re-reads the slot list first, so a
  step whose tab was closed is refused rather than resolved to whatever took its id.
- **A `gori run` command reads through a read-only store**, so a refresh there writes its
  History rows and event through a writable handle the same project already holds, or holds
  them for the next writable open of that project (`hand_over`, keyed on the database path) —
  never into another project's.
- **A deleted step detaches, it does not re-bind.** `Store#delete_repeater` negates the id in
  the slot blob in the same transaction (#1160's encoding), editing the JSON in place so a key
  this build does not know survives. `SessionSlots#reload` prunes per-slot binding tables only
  when an IDENTITY field moved (`SessionSlot#same_identity?`), or closing a step's tab would
  have wiped every slot's live token in every process.
- **Per process**, like the values themselves: a TUI refresh does not update a running
  `gori mcp`, and `gori run session refresh` rebinds a table that ends with the command.

### 2026-09-25: a menu outside the registry borrows the app's letters

Refines: [P1](#p1). #1274.

The Project Picker runs before any project is open, so its space menu is a hand-rolled table
rather than registry verbs. It had drifted into its own dialect: rename `r`, export `e`, clear
marks `n`, letters matched case-blind, an unmapped key ignored, and Import jumping behind
Delete once marks were set. An operator learns one set of mnemonics, so a menu outside the
registry spells a shared intent with the app's letter (rename `e`, export `E`, clear marks `N`,
delete `d`, open `o`), matches case-sensitively, dismisses on an unmapped key with the same
j/k/h/l fallback, and keeps one row order whether or not marks exist, with the destructive
entry last. Caps Lock no longer reaches the picker's lower-case entries, as it never did in the
app. `ProjectPicker.space_entries` and `.space_key` are pure so `spec/tui/project_marks_spec.cr`
can pin the letters.

### 2026-09-25: a space-menu letter is checked against every key its tab answers first

Refines: the 2026-09-12 entry above. #1274 WP0.

That entry's rule — a menu letter must never name a key the tab answers differently — had no
check. `validate_menu_keys!` compares menu against menu and `validate_chords!` chord against
chord; nothing compared the two. `spec/tui/menu_letter_meaning_spec.cr` now does, and it looks
past the keymap's single scope because the operator's keystroke does:

- **every OS profile × editor keyset.** `vim` respells a bundle (⇧V select-line, editor `/`
  `a` `g` `⇧G`), so a letter clean under `helix` can clash for the operators who picked `vim`.
- **the Editor scope**, which `Runner#resolve_verb_id` consults ahead of the tab while a text
  editor pane has focus — helix `i` is "insert" in the Repeater request pane.
- **the sub-tab strip's raw keys** (`r` rename, `t` mark, `h/j/k/l` move), which the keymap
  cannot see and which share the card with COMMON when the strip has focus.
- **the Global fallback**, for a letter the tab leaves unbound: a menu `c` whose space was
  dropped stops capture, and an `i` holds all traffic. The scope lens is the one Global
  whose fall-through is harmless (a reversible view filter), and the only one excused.

Exceptions are listed as exact `{menu verb, other meaning}` pairs with a reason, never as a
`(scope, letter)`, so a later row on the same letter is still caught; an entry that stops
violating fails the spec until its line is deleted. The list started as the 67 pairs standing
when the guard landed, and the #1274 work packages shrink it. The guard covers the SHIPPED
defaults — a user rebind that recreates a clash is the Hotkeys editor's `Conflicts` check.

### 2026-09-25: the menu's movement keys never run a destructive or outbound row

Refines: the entry above. #1274 WP1, first stage.

Inside the space menu `j`/`k`/`h`/`l` move the selection only when the open card does not use
that letter, so one reflexive keystroke moved in one card and ran an action in the next — and
in the JWT and Cookie cards `k` cleared the session, in the Decoder's `l` its input, with no
prompt and no undo. The first stage keeps that fallback and moves every row that destroys,
overwrites or reaches out off the four letters:

- **Every workbench clear is `K` and asks first** (JWT, Cookie, Decoder, Notes), skipping the
  prompt only when the session is already empty — `notes_clear`'s rule, now shared. JWT and
  Cookie **load decoded** overwrite the encode editors and are `L`.
- **OAST listen is `r`**, as `r` runs every other tab's job, and resume is `R`, its chord.
- **Probe's bulk dismissals are `G`/`H`**, the capital forms of the one-issue `c`.
- **Destructive bands close the card.** `SpaceMenu#split_semantic` used to append a
  half-tagged bucket's untagged rows after DANGER and WIPE, so Notes led with Clear. The
  untagged band now sits ahead of them, which is what GROUP_ORDER always promised.

Whether the fallback stays and `h`/`j`/`k`/`l` stop being menu letters altogether (Link is `k`
on six tabs) is settled after the grouped menu lands, when most cards fit one column.

### 2026-09-25: a pane-local key is declared on the verb, not hidden in its gate

Refines: the R1 guard entry above. #1274 WP2 #3, #4, #13.

The Repeater's bare `p` (pretty bodies) and `⇧D` (diff) and the Fuzzer's `v` (distribution
sidebar) were bound tab-wide, so they fired in the request and template panes, whose menus
spell the same letters for pretty-print-request, the decoder chain and clear-selection. An
`available:` lambda could have hidden the key there, but the guard cannot read a lambda, and
the palette would have lost the row as well.

- **`Definition#chord_sections`** names the sections (the controller's `command_section`) in
  which the verb's chords fire; nil means the whole scope. It gates the KEY only: the palette
  and the space menu still follow `available?` and `section`.
- **Out of its sections the press walks on** (`Keymap#resolve`, the scope chain
  `Runner#resolve_verb_id` now calls). So a gate on a letter Global binds would reach
  capture, intercept or the lens. The R1 guard models that walk, and a gated key is no clash
  for a menu row drawn only in other sections. (This said "like an unavailable verb". Since
  2026-11-25 an unavailable tab verb holds its key instead; the pane gate still walks on.)
- `ExecContext#focused_section` is the value it is checked against, and the same one the
  space menu renders for.

A later R1 exception whose two meanings live in different panes of one tab can take this
instead of an allowlist line.

### 2026-09-25: a menu letter in UI text is read from the registry

Refines: the two entries above. #1274 WP3/WP8.

Help's verb-id rows resolved a chord through the keymap, but a menu-only verb has no chord, so
the row printed its hand-typed `space → X` unchecked — and three had drifted (Tag subtab `a`
for `t`, gRPC reframe `F` for `R`, and a row naming `oast.promote`, which never existed). The
same literal sat in toasts and hint strips, and in the Sitemap filter's `tag:` help (`T` for
`m`).

- **`Hotkeys.menu_path` is the one place a menu path is spelled.** A Help row whose verb has
  no chord prints it; hint text writes `{space:verb.id}`, which `Hotkeys.expand` resolves next
  to `{verb.id}`. When the menu grows a second level, that function is what changes.
- **No registry never prints the token.** It reads "the space menu" instead — the
  `{fuzz.sort}` footer bug in a new shape is what this rules out.
- **`spec/verb/hint_token_expands_spec.cr` scans `src/gori`** for a literal `space → <key>`
  outside comments, and every `{space:…}` token must name a verb with a menu row. A row named
  by its TITLE ("space → Mine parameters") names no letter and is left alone.

### 2026-09-25: a recurring intent spells its menu letter once, in a lexicon

Refines: the 2026-09-12 bare-key table. #1274.

That table settled bare letters by question, but the space menu's letters were still chosen row
by row, and they drifted the same way: seven list filters said `f` in the menu while their key
was `/`. A verb now declares `intent:` and `Verb::Lexicon` supplies the letter, so the grammar
holds by construction rather than by review — a verb with an intent cannot also spell a
`mnemonic:`. 288 of the 466 menu rows declare one; 277 of them were already on the letter.

- **Two tiers.** A *reserved* letter (`/` `d` `x` `y` `Y` `S` `t` `T` `N` `X`, and the strip's
  own actions) is spent on nothing else anywhere in a scope that has the intent. A *preferred*
  letter is the intent's where it exists and free for a local row elsewhere; reserving all
  thirty-odd app-wide would leave a dozen letters for the rows that are genuinely one tab's.
- **Boot refuses what has no exceptions** (`Registry#validate_intents!`): an unknown intent, an
  intent beside a mnemonic, a menu `X` on anything but a `:wipe` verb in group `:wipe`, and a
  pane verb wearing one of the strip's nine (`n w d e t f / T N`) on a tab that has a strip —
  even a strip that lacks that action, since the nine read the same on all nine strips.
- **The spec holds what needs judgement** (`spec/verb/lexicon_spec.cr`): the reserved sweep, and
  a menu verb whose id names an intent (`…filter`, `…copy`, `…delete`) must declare it, so a new
  row cannot opt out silently. Both keep exact-row allowlists that fail once an entry is stale.
- **An intent on one tab is not an entry**, and some recurring rows stay untagged until another
  decision lands: Link `k` and add-host `h` (the `h`/`j`/`k`/`l` decision), go to source and
  Probe's open, History/Detail delete `D`, file-as-issue on Probe `p` and Evidence/Diff `i`
  (Diff's `a` is pick A), Miner's filter `F` (its strip owns `/`), Notes' find `s`.

### 2026-09-25: the palette's typed search finds the focused tab's actions

Revises: "the palette and the space menu are disjoint" (`Registry#for_scope`'s comment). #1282,
first stage.

The space menu is the only surface that lists a tab's actions, and it has no query line, so every
action anyone might ever need had to be a row on it. The palette already is the typed-search
surface, so its search now covers them too:

- **Browse stays app control.** With an empty query the palette is today's curated Global list,
  exactly.
- **Typed search is scope-aware.** `Ctrl-P` captures the same `ActionContext` (scope, section,
  sub-tabs bucket, marks banner) `Space` does, and both list from `Registry#for_view`, so they
  cannot disagree about "what can I do here". The palette keeps the actions with no menu letter.
  They rank first under THIS TAB, ahead of Global's matches. Each group is ranked on its own, so
  rows do not jump between groups while you type.
- **Captured, then re-checked.** Availability is read before the palette takes `@overlay`, since
  some gates read it (an open History detail). A tab pick is re-checked after the palette closes.
  Closing the palette puts back a History detail it was opened over, so the pick runs where its
  chord would (P1).
- **The space menu still has no query line.** Search already has a home.

Editor-scope verbs are not searched: the space menu does not list them either. Which rows move
off the space menu into palette-only placement is stage 2, after the grouped menu lands.


### 2026-09-25: the space menu gets a second level, for verb families

Refines: [P1](#p1) and the R1 guard entry above. #1274 WP9.

A tab's cross-tool sends were eight rows and eight letters each, and the letters drifted per tab
(Send to Fuzzer was `z` on History and `F` on the Repeater). A `Verb::Family` now draws them as
one row, **`>` Send flow to…**, whose card lists the members. Every member is still a
`Definition` and runs through `Definition#call`; only the menu's presentation is new.

- **Membership reuses `intent`.** A family's letter table (intent → level-2 letter, in row order)
  is the only place a member's letter is spelled, so one intent reads one letter in every scope
  by construction. Lexicon intents and family intents are disjoint, and boot refuses a member
  that also spells a `mnemonic:`.
- **`pinned:` keeps a member at level 1 too**, on its own letter: Send to Repeater stays `r`
  (`R` on the Fuzzer and Miner) and is also `> r` everywhere. Only a pinned member keeps a
  `mnemonic:`; `menu_key` is the level-1 key alone, and nil for an unpinned member.
- **A family row is static.** It is drawn whenever the view registers a member, never decided by
  `available?` and never collapsed into a lone member. With nothing available the card says so
  instead of dismissing, so `space > r` typed blind cannot fall through to the pane's bare `r`.
  The row sits in its family's band, in the first bucket that holds a member.
- **R1 governs level 1 only.** A family key is checked like any menu letter (the guard sweeps
  `family:<id>` rows); level-2 letters are reached after two keys, never by a dropped space, so
  they are exempt. They are never `h`/`j`/`k`/`l`, which a sticky card needs for navigation and
  which keeps the pending `hjkl` decision open.
- **Validation is per view at both levels**: level 1 is every row's key (family keys included),
  level 2 is one member per intent per view — per view and not per scope, since the Repeater's
  request and response panes never render together.
- **`esc` and `⌫` go back one level**; `esc` at level 1 closes, and an unmapped key closes the
  whole menu. A sticky family re-opens its card after a member runs unless that member opened
  something of its own, and `ExecContext#menu_state` draws a row's `●`/`○` or value. Both wait
  for the toggle families.
- **One tool-letter table** (`Verb::TOOL_LETTERS`) serves this card and the Send selection to…
  picker, so Sequencer is `s` in both. Decoder keeps the `d` that picker taught first, so Discover
  is `D`. With Discover gone from level 1, History's and the detail's Delete take the lexicon
  `d` (the entry above listed them as waiting on this).

### 2026-09-25: the toggles are two sticky families that show their state

Refines: the entry above. #1274 WP9.

The view and transport toggles cost a level-1 letter each, and one toggle read three letters:
hex was `e` in the History detail, `x` in the Repeater request pane and `h` in its response pane,
because select-line owns `x` in two of the three. Two families now hold them.

- **`Z` Display…** holds what changes how a pane *draws* what it holds: hex, pretty, Unicode
  escapes, whitespace, diff, envelope/decoded, static assets, follow, columns, the Sitemap's
  folds and JS references, the Fuzzer's matched-only and distribution lenses, and the
  Comparer's pane and fold. A write-back (pretty-print request, pretty-print template) changes
  the request and stays a direct row, and so does the Fuzzer's sort, the key a results triage
  presses most. The key is not `V`: under the `vim` keyset `⇧V` selects a line in every pane
  the row is drawn in, which the R1 guard reports.
- **`P` Protocol…** holds what changes what a Repeater or Fuzzer request *sends*: HTTP/2,
  SNI, auto Content-Length, the WebSocket key, gRPC reframe and field editor, and the TLS
  fingerprint. Fuzzer Save results takes the export `E` to free `P`.
- **Sticky, with a state column.** After a member runs the card comes back at the same row,
  and `ExecContext#menu_state` draws `●`/`○` or a value (the TLS preset's name). The tab in
  front answers through `TabController#menu_state`; the shell answers for its own flags
  (pretty, whitespace, the static lens). The card stays closed when the member opened
  something — an overlay, a picker, a prompt, or a pane that took the keys
  (`TabController#pane_captures_keys?`: INSERT, the SNI field, the request hex editor, the
  gRPC field list) — or moved focus; `SpaceMenu.resume_sticky?` is that decision.
- **A member is a toggle.** `^T` drops a `§` marker on a tab with no envelope/decoded split, a
  write, so Display…'s envelope row is its own verb (`repeater.toggle-envelope`), listed only
  where there is a split. The History detail's Copy flow copied the raw request, which Copy as…
  already offers, and is gone.

### 2026-09-25: a menu letter is never h, j, k or l

Closes: the WP1 first-stage entry above ("settled after the grouped menu lands"). #1274.

Inside the space menu `j`/`k`/`h`/`l` move the selection only when the open card does not use
that letter. With Link on `k` in six tabs and add-host on `h`, the same reflex moved in one card
and acted in the next, and a sticky family card, which stays up after a row ran, made the next
reflex keystroke likelier still. The fallback stays; the letters go.

- **No row wears one, at either level.** `Registry#validate_intents!` refuses a level-1 letter
  (a pinned member included, and a letter derived from a chord as much as a mnemonic) in
  `Family::NAV_LETTERS`, and `Family#validate!` refuses one as a family's key or a level-2
  letter. Global and Editor draw no card and are exempt (`Registry::NO_SPACE_MENU`).
- **The movers take lexicon letters.** Link… and Manage links are `:link` → `L`, add-host is
  `:scope_add` → `H`. Discover's run stepping is `J`/`K` (`[`/`]` are Global tab switching, which
  a dropped space would reach), the Fuzzer's list paste `A`, and Activity's level filter `v` in
  the menu while its bare `l` stays.
- The Project Picker's hand-rolled menu already had no row on the four; it keeps the same
  fallback.

### 2026-09-25: the space menu is for the frequent, the palette for the long tail

Closes: the #1282 first-stage entry above ("which rows move off the space menu … is stage 2").
#1282.

Once the palette's typed search found a tab's actions, a rare action no longer needed a
space-menu row to be reachable, and the busiest cards were still two or three columns (the
Repeater request pane drew 30 rows, the Fuzzer template 28). A verb now declares where it is
listed: `menu: :palette` (`Verb::Placement`) gives it no space-menu row at either level, and
the palette's search finds it from its own tab. The default stays `:space`.

- **The criterion.** A row goes to the palette when it only repeats a direct chord for an
  editing or navigation convenience (Mark word `^K`, Decoder Save/Load `^S`/`^O`, a rule
  list's reorder `⇧K`/`⇧J`), or when it is a once-a-session configuration action (Minimize
  request, Use as refresh for slot…, Change prefix). The first set is 37 verbs; the busiest
  views drop to 25 and 22 rows.
- **Nothing else changes about the verb.** Its chords fire as before, it runs through
  `Definition#call`, and its `available?` gate is the palette's too. It keeps its `intent`:
  the placement is where it is listed, the intent is what it means, and the letter comes back
  from the lexicon if the verb ever returns to the menu.
- **No row means no letter rules.** `menu_key` is nil, so the boot validators and the R1
  guard have nothing to check. `Registry#validate_intents!` refuses a palette-only verb that
  spells a `mnemonic:` (a letter no card draws), belongs to a family or is pinned (its family
  would draw it), or is hidden (the palette would not list it either).
- **Every surface names the route that exists.** `Hotkeys.route` is the menu path for a menu
  row, and for a palette-only verb its effective chord, else `^P → <title>` spelled from the
  palette's own effective chord. Help's key column and every `{space:…}` token go through it,
  so a hint never sends the operator to a row the verb does not have.
- **Not a row budget.** Which rows move is decided per verb against the criterion, never by
  counting a view's rows, so adding an unrelated verb cannot push another one off the menu.

### 2026-09-25: the SUB-TABS bucket is one row in a pane, and expanded on the strip

Revises: #1055 ("the bucket rides along with every pane view"). #1274 Decision 8.

#1055 made the strip's actions reachable from every level of a tab, which was right, but by
drawing all of them in every pane card: nine or ten rows of the Repeater request pane's 25 were
the strip's, and the nine letters were reserved in every pane, which is what pushed Mark word,
the JWT/Cookie lens toggles and others off their natural letters.

- **Discoverable as one row.** A pane view draws the bucket as **`T` Sub-tabs…**
  (`Registry::SUBTABS_FOLD`), whose card is the whole bucket on the letters it already had. It
  is not a registered family: membership is the section, and each row's level-2 letter is its
  own `menu_key`, the nine that were already uniform on all nine strips. The row is static,
  like a family row.
- **Expanded where the strip is focused.** With the strip or the tab bar focused the strip is
  the context, so the bucket stays at level 1 and there is no Sub-tabs… row. `n` from the strip
  is `T n` from a pane; `Hotkeys.menu_path` prints the pane path unless told the strip has focus
  (the palette's hint column knows).
- **`T` keeps its reflex.** It was Mark all sub-tabs; from a pane it is now `T T`.
- **Frequent rows stay direct.** `pinned:` now also keeps a SUB-TABS verb at level 1 in the pane
  views (Paste cURL, `U`); New and Close keep `^N`/`^W`.
- **Letters.** The strip's nine stay reserved for COMMON, which shares the strip-focused card;
  a pane verb is free of them except `T`, which `validate_menu_keys!` checks per view. The freed
  letters are not reassigned here.
- **Mark sub-tab joins the menu** on `t`, the strip's own raw `t` (the active chip only, without
  the strip's step right, which from a pane would switch the sub-tab being edited). Tag moved to
  `g`, which ends the one standing R1 pair between a menu letter and the strip's raw keys other
  than rename's `r`.

### 2026-09-26: a family's key works bare, and a chip reads its path from the registry

Refines: the verb-family entries and "a menu letter in UI text is read from the registry"
above. #1295.

- **A family may bind its own key bare** (`Verb::Family#chord`). Send flow to… does: `>` opens
  its card from any tab that has a member, through the menu's own open and descend
  (`Runner#open_space_family`), so the bare key and `space >` are one path. It is bound once per
  scope by a hidden verb (`Registry#register_family_openers`), never Global, and the R1 guard
  reads that verb as the family row's own meaning. Display… and Protocol… keep `space`: `Z` and
  `P` are letters a pane may still want.
- **A chip is a menu path too.** A border badge or a tight hint spells it with
  `Hotkeys.menu_chip` (`␣Pr`), and the guard that refuses a literal `space → X` refuses a
  literal `␣X`. A view takes the session's registry from its controller; without one the chip
  is a bare `␣`. (The border-badge half is superseded by the 2026-11-07 entry: a badge no
  longer spells a key or a path at all. The guard and `menu_chip` for a tight hint stand.)
- **One chord may advertise two verbs** when one of them answers both panes: the Repeater's
  `^X` toggles the focused pane's hex, so the response row declares `chord_of:` and shows it. A
  scope still binds a chord to one verb; boot checks the chord is live in the row's section.
- **A family row joins a band only beside another row of it.** Where nothing else of its
  bucket is in the family's band, the row stays with the untagged rows, so no card draws a
  header over the family row alone (ProbeDetail's `─ SEND ─`).
- **Show all is one Display… intent** (`:show_all`, `a`): Probe's closed issues and the Params
  tab's standard headers are the same lens, on the letter both tabs already answer bare.

### 2026-09-26: no level-1 `c` or `i` where the tab leaves the letter to Global

Closes: #1274 Decision 10 (the eight Global fall-through pairs in the R1 guard). #1295.

Global binds three bare letters, `c` (stop capture), `i` (hold all traffic) and `s` (the scope
lens). On a tab that does not bind the letter itself, a menu row on it is one dropped `space`
away from the Global action, and for `c` and `i` that action is silent and changes what the
proxy does. The scope lens stays excused: it is a view filter the next `s` undoes.

- **The rows move.** `:set_status`, `:duplicate_rule` and the new `:clear_marks` (the Repeater
  and Fuzzer marker clears, one intent now) are `C` in the lexicon, so each moves on every tab
  at once. JWT's Copy attack token is `C`, like Copy re-signed token in the pane beside it.
  Diff's Add issue is `F`, its own `⇧F`, since `a` is Diff's pick-A.
- **The guard is the rule.** The R1 guard already reports a Global fall-through; with the
  eight allowlist lines gone, a new `c`/`i` row on such a tab fails it, and the only way back is
  an allowlist line with a reason. A tab that binds the letter itself (Probe's `c` dismiss) is
  unaffected, because the press never reaches Global.

### 2026-09-26: the other R1 pairs, closed by a rule or a move

Refines: the R1 guard entry above. #1295.

- **vim motions are a rule, not eight allowlist lines.** Under the `vim` keyset an editor pane
  answers `a` `g` `⇧G` `/` and `⇧V` with append, top, bottom, find and select line, and eight
  menu rows share those letters. A dropped space there runs the motion a vim hand expects,
  which moves or selects and never writes, sends or deletes, so the guard exempts those verbs
  by id (`VIM_MOTIONS`) under that keyset only. Undo (`u`) and helix's `i` insert are not in
  it, and an example fails if an exempt verb moves into an acting band (send, triage, danger,
  wipe) or out of the vim table.
- **The strip's rename key is `e`.** The menu's Rename is `e` on all nine strips and its `r`
  is Send/Run on four of them, so the strip moves to the menu's letter rather than the menu to
  the strip's, and strip `r` does nothing (`^R` still sends from the Repeater strip). The
  project picker already renamed on `e`.
- **The Fuzzer's Save results is `⇧E`,** the Export chord of four tabs. Its `⇧S` was also
  what a typed menu `S` (Send selection to…, on every Fuzzer view) sends to the keymap.

### 2026-09-26: later reversals in the #1274 entries, and the rules their review added

Refines: the 2026-09-25 #1274/#1282 entries and "no level-1 `c` or `i` where the tab leaves the
letter to Global" above. #1274, #1295.

The log is append-only, so the statements that later entries overturned are named here instead
of being edited in place.

- **Pane rows and the strip's nine.** The lexicon entry has boot refuse a pane verb on any of
  the strip's nine letters. Since the SUB-TABS fold only COMMON reserves them, and a pane view
  reserves only `T` (`validate_menu_keys!`).
- **The Miner's filter `F`.** The lexicon entry's reason, "its strip owns `/`", went with the
  fold. The row keeps `F`; the reason no longer holds.
- **Pane-local keys.** The pane-local key entry's reason, that the request and template menus
  spell `p`, `⇧D` and `v` for other rows, now holds only for the Fuzzer template's `v` (Clear
  selection). The gate stays: in those panes the lenses draw nothing.
- **Write-backs.** The toggles entry keeps pretty-print request and pretty-print template as
  direct rows. Both are palette-only on `^U` now, and so is the decoder chain (`^Q`).
- **Save results.** The toggles entry gives it the export `E`. It is palette-only, on `⇧E`.
- **Discover's `J`/`K` and the Fuzzer's list paste `A`.** The h/j/k/l entry gives them menu
  letters. All three are palette-only (list paste keeps `^L`).
- **The tab bar is app-level focus.** With the tab bar focused, `Space` still lists the tab's
  rows, but a bare key resolves Sidebar → Global. A tab's own loop letter that Global also binds
  (`c` or `i`, such as Probe's `c` Dismiss) therefore stops capture or holds traffic there, not
  the row's action. That is accepted: on the tab bar the Global keys win by design, and the tab
  keeps its letter everywhere else. The R1 guard models the tab bar and allowlists these pairs
  by name, so "the press never reaches Global" above holds everywhere but the tab bar.
- **A pane that owns its keys has its own scope.** Help and the Project tab's NETWORK settings
  pane are `Scope::Help` and `Scope::ProjectSettings`, verb-less, not History's `Body`: a
  borrowed scope drew that tab's static family rows and answered its bare family keys.
- **The keymap's layering reaches the family openers and the hints.** A chord a configured layer
  (user, keyset or OS row) puts on a Global verb keeps a family's bare opener off it on every
  tab (`Keymap.global_claims`); `space >` still opens the card. `Hotkeys.binding_for` never
  advertises a chord the keymap fires as another verb in that scope (`Keymap.displaced?`), so a
  footer, Help or the palette does not name a default an override took.
- **`chord_of` names an owner, never a chain.** The target has a chord of its own and no
  `chord_of`, in the same scope with that chord live in the row's section; boot refuses anything
  else (`Registry#check_chord_of!`). The Hotkeys editor shows the borrowed key as "(via
  <owner>)" and sends an edit to the owner's row.
- **The hint scan reads every spelling of a path.** Besides `space → X` and `␣X`, it refuses an
  arrowless `space X` / `Space X` and a spaced `␣ X` chip in a non-comment source line.

### 2026-09-26: timing analysis lives in the Repeater, is synchronous, and compares a pair (#1246)

The differential timing oracle from PortSwigger's "Listen to the whispers" — send two variants
many times and judge which is slower by response ORDER and quartiles, not eyeballed latency — is
the measurement layer on top of the #1236 synchronized-release race. Three decisions, so a later
reader does not re-litigate them:

- **Repeater, not the Comparer** (the issue's title said `feat(comparer)`). The Comparer is a
  static two-sample diff: `ComparerSlot` holds a snapshot's bytes, the diff rows are memoized, and
  there is no repetition, engine hookup or async-result channel anywhere in it. The selection this
  feature wants is two LIVE drafts sharing one origin and transport — which is exactly what the
  marked sub-tab gesture (`t`) and `collect_race_members` already produce for `repeater.send-race`.
  So the verb is `repeater.timing-analysis`, a sibling of send-race, and reuses its collector,
  origin/transport signature check, and off-fiber launch. Folding a run loop into the Comparer
  would have fought its whole design.
- **Synchronous, not a background job.** gori's other repeated-sampling tools (Fuzzer, Sequencer,
  Miner, Discover) are start/status/results/stop jobs because they can run unbounded. Timing is a
  bounded pair-vs-pair measurement (`Stats::MAX_ITERATIONS`), so it is one call that returns a
  `Report`, the shape `race_requests` has — one MCP tool, one CLI subcommand, and the TUI wraps the
  same call in a fiber for progress + an esc-cancel, rather than four job verbs per surface.
- **A pair only in v1.** The engine (`Repeater::Timing`) races whatever it is handed, but the order
  test and the verdict are defined over two variants; `>2` is left to a later change, as the issue
  scoped it.

The math is a pure `Repeater::Timing::Stats` (percentile quartiles + a two-sided binomial sign test
on the order bias, `Math.erfc` for the tail, a `SMALL_SAMPLE` floor that clamps to Inconclusive) and
a shared `Timing::Present` renderer, the `Sequencer::Stats`/`Present` split — so the CLI `--format
json` and the MCP tool cannot drift, and the TUI card reuses `Spark` for the distribution.

### 2026-09-26: Display… and Protocol… open bare too, and R1 sweeps level 2 behind a dead key

Revises: "a family's key works bare" above ("Display… and Protocol… keep `space`") and the
verb-family entry's "R1 governs level 1 only". #1310.

A level-2 letter is not always reached after two keys. With no bare binding for `Z`, a dropped
`space` made `Z` a no-op and read the member letter bare: `Z c` (Columns…) stopped capture on
History, `P c` (auto Content-Length) did the same in the Repeater, `P 2` (HTTP/2) jumped to the
second tab, and `Z x` selected a line under the helix keyset. Before the families, those rows were
capitals, which never reach Global.

- **Both toggle families bind their key bare**, `⇧Z` and `⇧P`, as Send flow to… binds `>`:
  a hidden opener per scope that has a member, never Global. No scope, keyset or Global bound
  either key where a member is drawn; `⇧P` stays previous-item in the detail views and the
  Comparer, which have no Protocol… member. The member letters do not move, so one intent still
  reads one letter on every tab.
- **The R1 guard sweeps level 2 wherever the family key answers nothing** (`bare_answer`: the
  Editor link, the tab's scope where the chord is live in every view of the row, then Global),
  checking each member letter as it checks a level-1 row. A family with a working bare key is
  not swept, because its letters are only ever read inside the card.
- **The strip answers its raw keys, then Global.** A focused strip keeps its own navigation,
  mark and picker keys (`> f` opens the sub-tab picker and the Comparer's `Z t` marks the chip),
  then resolves an unhandled chord in `Scope::Global` only. It never dispatches into the active
  tab or Editor scope, so `?` works there without typing through into the pane.

### 2026-09-27: MCP permission groups are a third reason a tool is absent

Preferences › AI › MCP permissions switches off groups of `gori mcp` tools from gori itself, where
`--read-only` and `--tools` are decided in the agent's install. Four groups — `send`, `intercept`,
`write`, `projects` (`Settings::MCP_PERMISSIONS`) — all on by default. Reading is never a group.

- **Declared per tool, next to its handler**: `@[Tool(permission:)]`, required on every
  `agent_action` tool by the registry macro, and on every other writer by
  `spec/mcp/tool_permissions_spec.cr`, which names the operator channel as the one exemption.
  A group never splits a `requires:` workflow.
- **The same two answers as `--read-only`**: absent from `tools/list` and refused with
  `TOOL_DISABLED`, and the three predicates compose (`Tools.serves?`). `advertises?` reads the
  switches, because a restart without `--read-only` does not bring a switched-off tool back.
- **The arguments decide where one mode sends**: `Tools#call_denied_permission` is the one place
  for that — `probe_scan{active}` and `set_probe_mode` raised to an active mode are `send`. A new
  call-shaped sender goes there, not into its handler.
- **Latched at start and never fail-open.** Read once per `gori mcp` process, like `channels`. A
  settings file the start could not read in full is re-read for this section alone, and denies
  every group when even that fails.
- **Its own settings section** (`mcp_permissions`), because the save merge reconciles whole
  sections: sharing `mcp` with `channels` let one window's stale copy of the denials win.
- **Groups are capabilities, not destinations.** Intercept control still lets an agent forward
  an edited held request, and those bytes reach the target with Send traffic off. Turning off
  both is what stops an agent's bytes reaching a target; the docs say so.

### 2026-09-27: what the operator is owed from the agent channel while nobody is watching

#1090 made the channel a notification, not a mailbox: a TUI seeds its tails at the feed's end
when it opens. Three follow-ups keep that rule and carve out what the operator is owed.
#1322, #1323, #1324.

- **Replies get a watermark, not a replay.** `agent_reply_seen` in the project's `settings`
  table (two projects are two feeds) records the last reply a window showed. It moves forward
  only. A window writes it when its live drain announces a reply, when the ring opens and when
  it closes. The next window to open pushes ONE addressed note for `(watermark, cursor]`, whose
  detail lists the newest fifty. Delivery rows and every other feed row keep the seed-at-now rule.
- **"Addressed to the operator" is the kind; who is speaking is the source.** `gori run notify`
  writes the `agent_reply` shape under a new `script` source (`actor: cli`), so one drain and one
  watermark serve both, and the ring's `ai` marker, which reads the source, stays off a shell loop.
- **A question is closed by exactly one message.** An `ask_operator` question is an
  `agent_question` row with no state column. It stays open until an `agent_message` with
  `in_reply_to` exists, and that message is also how the answer travels, so every delivery route
  carries it without a route of its own. `Store#insert_event_unless` checks and inserts in one
  `BEGIN IMMEDIATE` transaction, so the operator's answer and the expiry cannot both land.
- **The asker expires its own question.** The `gori mcp` courier closes an unanswered question
  when its time is up. It is the one process that must hear about it, and with no TUI open
  nothing else would write it. The TUI also stops offering it on the clock and when the asker's
  marker is gone, because an answer addressed to a dead pid is read by nobody.
- **A question never takes focus.** It is a ring note Miss Ring holds, plus an `ask:N` chip. The
  card opens only from the ring's `↵`, the chip or `app.answer-agent`, because a card that
  appeared mid-edit would turn the next keystroke into an answer. `esc` means "later", and `x` is
  the explicit dismissal the agent hears. An answer is a request, like any operator message: the
  frame says it authorizes nothing, and scope still decides what is sent.

### 2026-09-27: `flows.id` and `h2_connections.id` are AUTOINCREMENT, switched in place (#1343)

Both were `INTEGER PRIMARY KEY` without AUTOINCREMENT, so a clear or a delete of the newest
flows handed the next capture an id that had named another flow, and every holder of one (a
mark, a link, frozen evidence, an MCP cursor or job result, a peer process that never saw the
delete) pointed at the wrong traffic. #1342 patched the consumers that were visibly wrong. V39
removes the cause: an id, once issued, is never issued again. The consumer guards stay as
defence in depth.

- **In place, not rebuilt.** AUTOINCREMENT does not change a table's on-disk format, only how
  the next rowid is picked, so `Schema.autoincrement_in_place` edits the stored CREATE text and
  bumps `schema_version`, the change SQLite documents for format-preserving edits. 2–7 ms at
  1 GB and at 3.4 GB. The V10-style rebuild that #552 measured and refused on open (16 s at
  50k flows) is 5–7 s per GB under the write lock with its verification, and it leaves the file
  twice its size until a compact, because the old table's pages go to the freelist.
- **The rebuild stays as the definition and the fallback.** V39's statements are the rebuild, so
  a bare connection replays one definition, and `migrate!` runs them whenever the edit is
  refused, the CREATE text is not the one V1 wrote, or the edited text does not reparse to the
  same columns (the savepoint puts the old text back first). The edit lifts
  SQLITE_DBCONFIG_DEFENSIVE for its statements, because macOS's system libsqlite3 has it on and
  refuses `writable_schema`.
- **The fallback proves its copy before any DROP.** `verify_v39_copy` compares every non-BLOB
  column of every row, by value and storage class (`IS` alone compares under column affinity,
  so a TEXT `'443'` equals the INTEGER a copy converted it to), plus BLOB lengths, sampled BLOB
  bytes, the FTS rowids at both ends and every `h2_connections` row. A mismatch rolls the whole
  upgrade back. A disk that fills during the copy is reported with the free space it needs
  (about twice the project file), not as a bare SQLITE_FULL.
- **Seeded past every reference, not `MAX(id)`.** `sqlite_sequence` starts above every column
  that can hold a flow id, the FTS rowids and the negated evidence sources, so an emptied table
  cannot hand a stranded reference its id back. V10's rule, applied to `flows`.
- **A read-only open may migrate it.** `Store.open(read_only: true)` already upgrades a stale
  schema; at milliseconds that stays acceptable. The cross-project search reads raw and never
  migrates, and the column set it reads did not change.
- **Not done here.** `entity_links` still deletes a flow's links rather than keeping them as
  `(stale)`, and the History marks, colour memos and MCP `since` check still guard against a
  reused id. Each can be relaxed on its own now that ids are monotonic.

### 2026-09-27: eight more tables get AUTOINCREMENT, the way `flows` did (#1344)

Extends V10 (fuzz and miner sessions) and the `flows` entry above to every other table whose id
leaves the process: `repeaters`, `probe_custom_rules`, `probe_issues`, `issues`, `match_rules`,
`scope_rules`, `host_overrides` and `fuzz_runs`. Each was `INTEGER PRIMARY KEY` without
AUTOINCREMENT, so deleting the newest row or wiping the table gave the next insert an id that had
named another row. The holder is usually another process (`gori mcp`, `gori run`, a peer TUI),
which never saw the delete. The audit reproduced three cases. A promoted Probe finding linked its
issue to an unrelated Repeater tab. A recreated custom rule inherited `custom_p_<id>` and with it
the deleted rule's suppressions and dismissed rows. `add_retest_step` with a wiped issue's id
passed the gone-issue guard. V40 does all eight in one migration.

- **In place per table, rebuilt where it must be.** `migrate_v40` hands every eligible table to
  V39's `autoincrement_in_place`, now given a table list, in one edit: the same savepoint, cookie
  read-back and column-shape check. The edit is a blind `replace()` of the rowid phrase, so
  eligibility (V39's too) is anchored to what gori writes: the first column is
  `id INTEGER PRIMARY KEY`, the phrase appears once in any case or spacing, and the text has no
  AUTOINCREMENT, CHECK, GENERATED or comment. A crafted archive with the real clause lowercased
  and the phrase inside a CHECK would otherwise have the edit land in the CHECK and fail every
  row. As a second guard, `PRAGMA quick_check` must pass on each edited table before the
  savepoint is released. An ADD COLUMN appends a plain declaration and leaves the rowid clause
  alone, so every table any gori wrote is eligible. A table that is not, or all eight when SQLite refuses the
  edit, takes the V10-shaped rebuild, which V40's statements spell and a bare replay runs.
  `Schema::TableRebuild` spells each table once and derives the copy, the swap and the seed.
  One table that must be rebuilt does not cost the others their edit. On a 466 MiB project with
  5,000 Repeater tabs (50 MB of responses), 10,000 findings and 100k flows: 16 ms in place,
  about 0.2 s rebuilt.
- **The rebuild proves its copy before any DROP.** `verify_rebuilt_copies` checks the column list
  on both sides, then totals (count, MIN/MAX id, `SUM(length())` per column), then every column of
  every row, BLOBs included, by value and storage class (V39's `v39_same`). These tables are
  small enough for that; the `flows` fallback samples its BLOB bytes. A mismatch rolls the whole
  upgrade back, and a disk that fills names the tables it was rebuilding.
- **Seeded past everything that still names a row.** That covers the columns and polymorphic refs
  (negated, detached ones by magnitude), the session slots' refresh steps and the disabled-rule
  set in `settings`, and the custom rule codes in findings, suppressions and OAST probes. It also
  covers the provenance a flow carries in `source_ref`: a Repeater tab id, `issue #N step M`,
  `project rule #N`. That text is read from `idx_flows_list`, which covers it, never from `flows`.
  Only an integer below 2^62 counts, judged per reference before its maximum is taken, so one
  odd value (an imported file named `issue #999…`, text in an id column) cannot hide the real
  ones beside it. No gori issues such an id, and a sequence at the top of int64 would fail every
  later insert with SQLITE_FULL.
- **The consumer guards stay.** Detached retest and refresh steps, `evidence_source_alive?` and
  the Repeater evidence count still guard, because a database upgraded from before V40 can hold
  references that were already re-bound. Closing a Repeater tab now also clears
  `probe_issues.sample_repeater_id`, since a pointer at a closed tab opens nothing. That runs on
  the writer fiber at every close, so V40 adds a partial index on the column, on either path,
  rather than scan every finding ([P6](#p6)).
- **Not migrated.** `extract_rules`, `oast_providers`, `color_rules`, `saved_views` and
  `entity_links` keep reusable ids. Where one leaves the process the surfaces address it another
  way. A saved view's pointer is cleared by the saved setting on every surface
  (`SavedViews.clear_active_if`). A link is removed by its (owner, ref) pair, which is UNIQUE, and
  never by its row id.

### 2026-09-28: the in-place AUTOINCREMENT edit reads no row, and `since` trusts the high-water mark

Two statements above are overturned here rather than edited in place. The #1344 entry's "as a
second guard, `PRAGMA quick_check` must pass on each edited table" no longer holds, and neither
does the #1343 entry's listing of the MCP `since` check among the guards against a reused id.

#1344 added `quick_check` on every edited table as a second guard behind eligibility. On `flows`
that walks the whole table, every body's overflow chain included: 10–16 s through `migrate!` on a
3.3 GB project, against 0.1–0.15 s without it, measured. That undid V39's reason for editing in
place: a peer waiting on the 5 s `busy_timeout` got `database is locked` on the first open after
an upgrade, and `gori mcp --read-only` held the write lock as long.

- **Eligibility is the guard, and it is read from the text.** What `quick_check` caught, an edit
  that landed somewhere other than the rowid clause, is what eligibility rules out before the
  edit: the phrase exactly once and as the first column, no CHECK, GENERATED, comment or
  AUTOINCREMENT, and now no WITHOUT ROWID tail either (SQLite refuses AUTOINCREMENT there). Under
  those conditions the blind `replace()` can only extend the rowid clause, so a read-back of the
  edited text would compare it with itself and was not added. The cookie read-back and the
  column-shape check stay. A spec cuts a body's overflow chain on disk and requires the edit to
  succeed regardless, so a check that reads rows cannot come back unnoticed.
- **MCP `since` is judged against the high-water mark.** `list_history` refused a cursor above
  `MAX(id)`, which before V39 meant the ids had restarted. Afterwards it meant "the newest flow was
  deleted" or "history was cleared", and the refusal sent a tailing agent back to since=0 to
  re-read everything, although the next capture lands above its cursor. The bound is now the
  highest id ever issued (`sqlite_sequence`, or `MAX(id)` where that row is missing).
  A cursor beyond it was not issued by the project as it stands and is still refused, without
  guessing why.

### 2026-09-28: scope and the sandbox are their own MCP permission group (#1348)

The 2026-09-27 groups put the five scope writers (`add_scope_rule`, `update_scope_rule`,
`delete_scope_rule`, `set_scope_enabled`, `set_sandbox`) under `write`, so an operator could not
let an agent record issues and notes without also letting it widen the scope or turn the sandbox
off. They now sit in a fifth group, `scope` ("Change scope & sandbox"), and `write` no longer
covers them. #1327 was untagged but already on main, so a `write: false` written by that build
must not read as "scope allowed" after the upgrade: an absent `scope` beside a denied `write`
is denied, and the serializer writes `scope: true` for the one combination that needs it.

- **It fences the fence, not the send.** `allow_unscoped:true` still lifts Layer 1 for a send
  with this group off; Layer 2 (the sandbox and explicit excludes) still applies to the bound
  project. Stopping an agent's out-of-scope sends is Send traffic's switch, the same
  "capabilities, not destinations" rule as Intercept control. Two writers outside the group also
  move where a request lands, and are deliberately left where they are: host overrides (`write`)
  remap an in-scope hostname's address, and `projects` can bind a project with no sandbox.
- **Reading stays ungrouped.** `list_scope` is served with the group off: an agent that is
  told SCOPE_BLOCKED still needs to see why. The hints that name `add_scope_rule` (`list_scope`,
  `ql_explain`'s `scope:` note, `list_history`'s `in_scope` note) name the operator instead
  when it is not served (`Tools#add_scope_rule_hint`), the way `no_binder_recovery` does for
  the binders. So does a SCOPE_BLOCKED remedy (`Tools#scope_remedy`): "add an include" becomes
  the operator's beside `allow_unscoped:true`, and "delete the EXCLUDE rule", which no waiver
  lifts, names only the operator.

### 2026-09-28: `sequencer_sessions` is AUTOINCREMENT too (#1354)

V10 left `sequencer_sessions` out because no link can name a session (`LinkRefKind` has no
`Sequencer` variant), and #1344 did not revisit it. A link is not the only holder. A peer TUI
keeps each tab's row id, and closing the newest session and opening another handed that id to the
new row. A peer whose tab was locked (unsaved edit, collection running) then took the new row for
its own tab in `reconcile`, and its next save overwrote the other operator's session. An Activity
row's `goto_session_id` opened the new session the same way. The test for leaving a table out is
"can anything outside this process hold its id", not "can a link name it".

- **V41 moves it the way V40 moved eight tables.** `migrate_v40` became
  `move_to_autoincrement(conn, rebuilds, version)`, shared by V40 and V41: in place where the
  CREATE text is gori's, the verified rebuild otherwise. The seed reads the events that point at a
  Sequencer session and any `sequencer` link, filtered like every other seed.

### 2026-09-29: a fuzz result's shape is a versioned fingerprint of its answer, and one aggregator clusters it (#1351)

The Distribution sidebar answers "how are the metrics spread", not "which responses are actually
different". Every result now carries `Fuzz::Result#shape`, and `Fuzz::Clusters` groups rows by it
for the TUI, `gori run fuzz show --clusters` and MCP `fuzz_results` / `get_fuzz_run`. The issue's
four open questions, answered:

- **What the key holds.** The outcome (a response, or a failed send folded to a coarse
  `Shape::ErrorClass`, since raw error text quotes hosts, ports and timings), status, gRPC
  status, the incomplete/timed-out flags, the WebSocket close code (folded in by
  `Result#with_ws`, the one seam that has it), the set of header names minus the ones that vary
  per response or with body size, the normalized `Location` and `Content-Type` values, and the
  decoded body with the job's own payload bytes masked (as generated, as spliced after a `¦chain`,
  HTML-escaped in each server's quote spelling (`&#39;`, `&#039;`, `&#x27;`, `&#34;`, `&apos;`),
  percent- and JSON-escaped, the last also Go-style `\u003c`), numbers and id-like tokens
  folded to one value marker (a random hex id is sometimes all digits), whitespace runs folded. NOT
  `length`, `words` or `lines`: a reflected payload moves all three, which is the split the
  masking exists to prevent; a cluster reports their range. No JSON-structure parse: the token
  normalization already folds values, and a structural walk would be a second decode (P6).
- **Stable across runs, within one `Shape::VERSION`.** A fixed hash over a versioned normalization, not
  Crystal's per-process seeded `#hash`, because the id is persisted (`fuzz_results.shape`, V42)
  and compared between a live job and its saved run. A normalization change bumps the version,
  which changes every id rather than silently merging old rows with new ones. Rows saved before
  V42 have no shape; they cluster by `Shape.approximate` (outcome + words/lines) in a separate key
  space and every surface marks those clusters approximate.
- **The representative is the lowest-index member.** Live results arrive out of order and a saved
  run is read in index order; the lowest index is the one rule both pick the same row under, and
  it makes offset paging deterministic (ties break on it too).
- **Opt-in arguments, not a `fuzz_clusters` tool.** `clusters: true` and `cluster: "<id>"` on the
  two tools that already page a run's rows keep one paging contract and one place an agent looks.
  The default row page is byte-identical.

Bounded throughout: the fingerprint reads the decoded body's first 16,384 NORMALIZED units (a
masked payload, a value, a word, a whitespace run or a punctuation byte each count one), capped at
256 KiB raw, plus one bit for whether the body went on (~46 µs on a large page, 0 B/op,
`bench/fuzz_shape_bench.cr`). Units, not bytes: a result page that echoes the query at its top
shifts every later byte by the payload's length, so a raw-byte window ended at a different place
for every payload and split the very cluster it existed to form. The price is that a difference
far below the window does not split a shape; the cluster's length range still shows it.
`Clusters` holds at most 4096 shapes and
counts later new ones as `overflow_rows`, and a saved run aggregates from the keyset-paged scalar
stream. There is deliberately no SQL `GROUP BY` twin: legacy rows cannot be grouped in SQL, and a
second implementation of one predicate is the drift the Scope SQL/in-memory pair already taught.
A live MCP job's aggregate sees every result while its row cache keeps only `interesting?` rows,
so a cluster of ordinary answers may list no member rows; the page says so (`members_retained`,
`members_note`) instead of implying the cluster is empty. The TUI's header drawn from a cluster's
metrics-only representative (its members all evicted from the display window) says the row left
the window, never "not retained", and seeds no Repeater/Comparer tab.

Known gaps, each a heuristic trade-off rather than an oversight:

- A needle is tried where a normalized unit starts, never inside a letter/digit token, and it
  has no word boundary. The two pull against each other: masking inside tokens would catch a
  marker spliced into an existing value (`user=adm§x§` echoed as `admx'`), and masking anywhere
  already lets a common-word payload (`div`, `header` from a content-discovery list) mask the
  page's own markup, so identical 404s split. Neither is fixed by a rule the fingerprint can
  apply to one response alone; the second is the one worth revisiting (e.g. not masking a
  plain-word needle inside markup).
- A failed send's class is read off its message text, so a host name in the message can pick
  it (`tls-gw.example.com`). A structured error kind on `Repeater::Result` is the real fix.
- A gRPC body is hashed as its wire bytes, so a payload that changes a message's length
also changes its 5-byte prefix and varint lengths, and a gRPC sweep can split one answer into a
few shapes by payload length. Deframing with `Grpc.scan_wire` first is the fix when it matters;
`grpc_status` is already its own key part, so a denied call never merges with a granted one.

### 2026-09-29: a wordlist is a file in a global catalog, and a bare name reads the working directory first (#1353)

`~/.gori/wordlists` was a convention only the TUI Fuzzer knew: its completion listed it, and inserted
an absolute path because the engine opened whatever it was handed relative to the working directory.
CLI, MCP, Miner and Discover took a path and nothing else, so a list saved once could not be picked
by name outside one text field. `Gori::WordlistCatalog` is the naming and placement layer over that
directory, and nothing more.

- **The contents stay files.** Not `settings.json` and not a project database: a file keeps the
  global-versus-project boundary (a project never inherits a list; a name is something the operator
  typed), reads lazily (`Fuzz::WordlistFile` walks a multi-GB list without materializing it) and is
  what an operator already drops in that directory by hand.
- **One resolution rule, in one place.** `WordlistCatalog.resolve` returns a value containing `/`
  unchanged, byte for byte, and looks a bare name up in the current directory first and the catalog
  second, so a file you have right here still beats a saved list of the same name. A bare name found
  nowhere comes back as typed and the consumer reports it in its own words, now saying where it
  looked. `Fuzz::WordlistFile`, `Fuzz::Presets` (the `NAME:FILE` merge), `Miner::Wordlist` and
  `Discover::Wordlist` call it, so the CLI, MCP and the TUI Fuzzer agree without a per-surface copy.
  The TUI cookie-crack field does not: it takes an inline secret list as well as a path, and a bare
  word there resolving to a file would replace a secret the operator typed.
- **The bytes are never normalized.** A blank line and a `#` line are payloads to the Fuzzer and
  formatting to the Miner and Discover (`merge_user_file`), and both are right for their tool. The
  catalog writes and copies verbatim and lists from `stat`; a line count reads at most 32 MiB and a
  value preview only happens on request, bounded. Values appear in no listing.
- **A name is a filename, never a path.** Letters and digits of any script, `_ . + -` and inner
  spaces, at most 200 bytes, never leading with `.` or `-`. No separator or control character can
  occur, and the staging file (`.NAME.gori….tmp`) is a hidden name the catalog never lists.
- **Writes are atomic, owner-only, and never an accident.** `DurableFile` stages the file at 0600 in
  the 0700 directory. Without `overwrite` the install is a hard link, which fails when the name is
  taken, so a save that races another lands as a refusal and not a replace; the `exists?` before it
  only stops a doomed save from staging gigabytes. A symlink a save would write through, or replace,
  is refused (delete it first), and `rename` moves a link as a link.
- **MCP treats it as a write.** `save_wordlist`, `rename_wordlist` and `delete_wordlist` sit in the
  `write` group (the catalog is a global record an operator lets an agent keep), work with no project
  bound, and `delete_wordlist` needs `confirm:true` like the other irreversible ones. `get_wordlist`
  returns values only with `include_values:true`.
- **The history remembers names, and the path when the name would lie.** `Settings.canonical_wordlist`
  is the key: a catalog list and the absolute path an older gori inserted are one entry.
  `Settings.remembered_wordlist` is what is stored, the name unless a file of that name in the working
  directory would shadow it (a bare name reads the directory first). There the path is kept, because
  the pick was inserted as a path for exactly that reason and the entry must not turn into the
  working-directory file the next time. The completion asks `resolve` when it inserts — its rule is
  not copied — so it still writes the shorter spelling whenever the name is enough. Two spellings
  that differ only by that shadow share a key, so starring or recording one replaces the other rather
  than listing a file the history cannot tell apart twice. The LIVE Run-row estimate stats the same
  `resolve_path` the engine opens.
- **Every writer goes through the catalog.** The Params `w` export used to write its own 0644 file
  and replace one of the same name. It now saves through `save_values`: 0600 like the rest, and a
  second press in the same second takes the next free `-2`, `-3` name rather than failing.

### 2026-09-29: a project payload source is read by the plan builder, and secrets stay out unless asked (#1352)

Fuzzer and Miner could only take values typed, listed in a file, or generated, while the project
already held the target's own vocabulary. `Gori::PayloadFrom` is a QL selector plus a projection
(`param-names`, `param-values`, `path-segments`, `js-endpoints`, `extracted`), and a surface only
parses its own syntax into a normalized `Spec`.

- **The plan builder reads the project.** `Fuzz::ProjectSource` and `Miner::PlanOptions#project_names`
  are built with nothing resolved, and `Plan.build` resolves them against `PlanOptions#project`,
  before the sets are paired with the pipeline. That is the same seam every tool has, so the CLI, MCP
  and the TUI cannot differ on caps, secrets or refusals, and the resolved size is what the preflight
  and the confirm already count. The read is never on the proxy path or the Store writer (P6): it is
  the parameter inventory's newest-first, id-cursor-paged walk, one flow in hand at a time.
- **Strict, bounded, reproducible.** The QL is refused for an unknown field, a dropped term (which
  would broaden the selection) or a regex that cannot compile. Flows, distinct values, total bytes
  and one value's length are capped, and what ended a read is on its report. `js-endpoints` is one
  store read (`JS_REF_READ_MAX`), so it applies one less than that as its value cap and the report
  names the cap that applied; `max_flows` does not bound it. The order is the walk's,
  first sighting wins. An empty source is a refusal, because a zero-request run reads as "nothing
  there".
- **Values are the captured value (P7).** A source does not trim, filter for framing bytes or
  re-encode. `param-values` are decoded once, as `Params` reads them, so a query or form position's
  own rule encodes them once; `path-segments` stay as captured, which is what a path position takes.
  A value holding CR, LF or NUL is kept and counted, because dropping it would decide for the operator
  which captured bytes are payloads.
- **Secrets are opt-in, and the opt-in is reported.** The default reads query, form, multipart and
  JSON only, and withholds any value `ParamInventory::Sensitivity` would mask (the same policy, now
  public, rather than a second list of secrets), a JavaScript endpoint with a credential-shaped
  segment included. Names are not withheld: a name is not a value. `extracted` is credential
  material by nature and refuses without the opt-in. Every report carries the policy and, on MCP,
  no value at all. The opt-in is an argument the caller passes, as `get_flow`'s `include_sensitive`
  is: an agent that may read a flow's raw headers may also ask for these, and the run says
  `SENSITIVE INCLUDED`.
- **Nothing live becomes durable.** `extracted` re-applies the stored extract rules (their host glob,
  their condition, `TokenExtract`) to stored responses, as a History display column does. The
  memory-only binding table (#501) is not read, and saving a list from project data is its own
  explicit act (`wordlist save --payload-from`, `save_wordlist{payload_from}`) that names the project.
  A value a one-value-per-line file cannot carry (it holds a line break) is left out of that save
  and counted, through `WordlistCatalog.one_per_line`: the predicate `save_values` refuses on, so
  what a file cannot hold is decided in one place.
- **A run with no named project reads nothing.** `--request` and stdin are deliberately outside any
  project, so a source there is refused rather than pointed at the most recent project.
- **Miner precedence is fixed.** Explicit names, the project's names, the built-in list, then the
  user wordlist, first sighting wins. The TUI Miner popup keeps its no-text-field rule and keeps
  seeding neighbour names itself; the Fuzzer's payload editor gets a Project type.
- **Left for later.** Provenance is per source (query, projection, counts), not per value; a
  per-value flow id would cost memory the caps are there to bound.

### 2026-09-29: a request-time macro is a gate on WHEN saved sessions run, and a failure is never a clean row (#1350)

Refines: [P1](#p1), [P6](#p6), [P7](#p7). Issue #1350, the follow-up to #1233.

A form token or nonce that rotates on every page load dies long before its session does, so #1233's
clock (`jwt-exp`, a `ttl`) cannot refresh it: a sweep gets `200` for its first candidate and `403`
for the rest, and reads as "the payloads were tried". A macro is a list of saved Repeater sessions a
Fuzzer or Miner run replays BEFORE a candidate. It adds no extraction and no injection mechanism.

- **Extraction and injection are the ones that exist.** The steps go through `Repeater::Plan`, so the
  existing extract rules (`TokenExtract`, `Bindings#observe`) rebind `$BIND.NAME`, and the candidate
  resolves it at send time (`Fuzz::Sender#send`) or through the active slot's header overlay. The
  placeholder is `$BIND.NAME`; `§…§` is a payload position, and reusing it for a non-fuzzing value
  would have made one marker mean two things. Steps are sent as the ACTIVE slot, overlay included,
  the opposite of a #1233 refresh, which must not carry the credential it replaces: a CSRF page
  needs the session the candidates are sent as, and the rebind lands in the table they resolve from.
- **`Config#request_macro` is the whole interface.** A surface parses its own input (`--macro*`,
  MCP `macro_*`, the ADVANCED rows / the mine popup) into a `RequestMacro::Spec`; `Plan.build`
  freezes the sessions, validates them, and builds a `Lane`. Nothing surface-specific exists below
  that line. The error is a `Gori::Error`, not a `PlanError::Reason` (three surfaces `case` that
  exhaustively, and the sentence names sessions and extract rules, which read the same everywhere);
  `Fuzz::ChainError` is the precedent.
- **An epoch is the unit of sharing, and a barrier is what makes it true.** `every N` means a value is
  used by the next N candidates; the steps of epoch k+1 do not start until every candidate of epoch
  k has left. Without the barrier, "N candidates share a value" is a hope: a slow candidate could
  pick up the next epoch's value at its send. The consequence is stated in the plan before the first
  request: `every 1` (the default) serialises the run, because a one-time value cannot be shared by
  two workers without changing the test, and `every N` leaves `min(concurrency, N)`. Candidates are
  counted in the order they reach the gate. A race is one unit (the steps run once, before the
  group is dialled) and the cadence must cover the group, or it is refused rather than silently
  shared. Answers to the issue's open questions: the steps run before the first candidate (it opens
  the first epoch); a failed macro skips the candidate or stops the run, and never sends the last
  value; `$BIND.NAME` only.
- **A failure is an error row, never a clean one.** The candidate is not sent; its row carries
  `RequestMacro::ERROR_PREFIX`, is counted in `errors`, and is not retried (the steps would fail again
  against the endpoint that just failed). A failed run opens no epoch, so the next candidate tries
  again. `skip` ends the run after `FAILURE_LIMIT` failures in a row (#1233's reasoning: a broken
  login must not be sent once per payload), `stop` on the first; ending a run is the engine's act,
  through the `ErrorEvent` every surface already turns into `error`. A budget spent or a stop between
  two steps is the run ending, not the macro breaking, and is not counted. There is no "send anyway
  with the last value": that row's verdict would be about a stale token.
- **The steps are the run's traffic.** Layer 1 at build and on every run (a scope edited mid-run
  stops the next one) and Layer 2 as `sweep_block`, not `send_block`: an automated sweep's traffic
  holds an operator's exclude. They are charged to `max_requests` through `Budget` (`CappedBackend`
  implements it, so `Progress#requests` counts them), held to the run's rate through its `pace`, and
  a stop lands between two steps. A Miner probe the gate refused after the cap had charged it is
  refunded, since the cap sits outside that decorator; a `reserve` that does not fit sticks
  `cap_reached?`, so that refund cannot reopen the budget and let the mine mark every remaining
  name tested. The plan-time race budget counts the macro's one run of steps with the group, and
  calibration holds back one candidate plus its steps, because neither can be split at the cap.
- **A macro that cannot change what is sent is refused.** Extraction and injection meet at a
  `$BIND.NAME` in the request the candidate goes out as. If no candidate can name a binding the steps
  rebind (a captured template is sent as captured and substitutes nothing, `Fuzz::Sender#evidence?`),
  every candidate would carry the stale value and the sweep would report `403` as verdicts, so the
  plan refuses, naming the two ways out. Same for a project with no enabled extract rule, and a step
  holding live `§…§` markers or a WebSocket handshake.
- **Where it hooks.** The Fuzzer gates each candidate attempt in the engine (`candidate_send`,
  `ws_send`, `race_send`, the calibration samples; not a redirect hop, which carries no template).
  The Miner has no fixed candidate list, so it gates each request the engine puts on the wire with a
  `Fuzz::Backend` decorator (`Miner::MacroBackend`), like `HookBackend`, which is what reaches the
  baseline: an app that rotates a token per request answers an un-tokened calibration probe with
  the same `403` as a candidate.
- **Visible, and never a value.** History rows with source `macro` (`source_ref` `macro step N`), one
  event per failure (capped per run), a plan line before the run, a tally in `Progress`. Messages carry
  binding names and counts. The TUI Miner popup, which has no text field, picks one saved session by
  id from the project; several steps and `expect` are CLI and MCP. Left for later: a per-slot
  macro (the steps a slot owns and a run can borrow); per-worker token contexts, which would let a
  per-request macro keep its concurrency for a target whose token is per connection rather than per
  session; and recording the macro on a saved fuzz run, which is a `fuzz_runs` column and so a
  schema change for a reporting field. Until then a saved run's macro is in the plan line it
  printed, the `macro`-sourced History rows, and the `macro:`-prefixed rows of any candidate it
  failed.

### 2026-09-30: a profile may serve a tool in one mode, and one table spells every argument alias (#1392–#1395)

Refines: [P1](#p1), [P4](#p4). `gori mcp` — `ToolFilter`, `Tools#tool`, `Tools#call`.

- **A profile can withhold arguments, and naming the tool lifts it.** `@recon` needed the passive
  `probe_scan` that fills the triage list it already carried, and not the active half that sends.
  Splitting the tool in two would have grown every catalogue to serve one profile, so a `Profile`
  carries `withheld` (tool → arguments): they leave that tool's emitted schema, so the argument
  validator — harvested from the same output — refuses them with no second list, and `Tools#call`
  answers a SET one with `TOOL_DISABLED` naming the spec (a `false` is dropped, since it asks for
  the mode that is served). The description has to follow the schema, or it advertises a refused
  mode. Any other term that selects the tool (a name, a glob, the "everything" a leading
  subtraction starts from) serves it whole: the profile is a default, the operator's term a decision.
- **Aliases are one table, advertised and folded, never `required`.** `Tools::ARG_ALIASES` names
  alias → canonical per tool. `tool` emits the alias as a copy of the canonical's schema (every
  schema is `additionalProperties:false`, so an unadvertised alias is refused client-side) and
  drops the canonical from `required`, because "one of these two" is not expressible at the top
  level in the schema subset clients accept and `required: ["id"]` rejects `{flow_id}`; `call`
  enforces the requirement instead, naming both. `call` folds the alias before dispatch, so no
  handler knows aliases exist; two spellings with different values are refused.
- **A read tool may write per call, and is then treated as a writer for that call.** `probe_scan`
  (`active`, now `persist`) was the one case; `export_openapi{output_path}` joins it. Such a tool
  is `read_only: false`, refused per call under `--read-only` and under the permission group the
  mode belongs to (`call_denied_permission`), and logged as an agent action per call
  (`agent_action?`) — while its report-only mode stays served everywhere.
- **The default body is small only when the rest is reachable.** `get_flow` and a recorded or saved
  `send_request` inline `AUTO_BODY_BYTES` of a body when the call names no size, with a `more`
  pointer to `get_response_body_chunk`. An unrecorded send keeps the full default: cutting a body
  there would leave its tail nowhere to be paged from. `outputSchema` and a shorter text form were
  declined: MCP says structured output SHOULD be mirrored in text, and gori declares no schema
  the `{items}` wrapper could contradict (see `Server#emit_structured`).

### 2026-09-30: a Sitemap root is an origin, and a tag still belongs to the host (#1371)

Refines: [P3](#p3), [P7](#p7). #1371, #1372.

The tree was rooted on the bare host, so `http://h:19021`, `http://h:19022` and `https://h:8443`
were one root: `paths` output could not be turned back into a URL, and every row action resolved
"the path on this host" to whichever service answered it last (Discover from a host row guessed
`https://<host>`). A root is now one ORIGIN — scheme, host and port (`Sitemap::Origin`, labelled
by `Url.authority`) — built from `Store#sitemap_origin_entries`, and everything read off a row
keeps to it: `representative_flow_id` and `js_ref_sightings` take the scheme and port, the
parameter inventory keys its rows by origin, the OpenAPI target set is keyed by `Sitemap::Origin`,
and the CLI and MCP narrow the same two reads with `--origin` / `origin`.

- **Identity and host questions are kept apart.** A row's identity (marks, anchors, expand
  state) is its root's label; a question a host answers — a `host` scope rule, a scope marker, a
  `string` scope seed (port-free by `QL::URL_EXPR_NO_PORT`) — is asked about `Node#host`. The
  label is display, never a key into host-keyed data.
- **A tag stays keyed on (host, path).** V17's key is the host, and `sitemap tag --host` and
  `set_sitemap_tag` name one. A memo therefore shows under every origin of its host, and a commit
  stamps all of them in place. Per-origin tags would be a key change on three surfaces and a
  schema version; nothing asked for one.
- **The host-level tree stays for the retest diff.** `Sitemap.build` over (host, method, target)
  triples is what `Diff::Templates` folds: it compares hosts across two engagements, where the
  ports a service ran on need not match. MCP `list_sitemap` keeps `collapse_transport` as its
  documented host-level merge.
- **A JavaScript reference is keyed by origin too (V43).** `js_refs` was `UNIQUE(host, path,
  flow_id)`, so a bundle naming `http://h:8080/p` and `https://h/p` kept one; the rebuild adds
  scheme and port and copies the rows as they are, so nothing is rescanned. A reference to an
  origin the tree lacks grows a root when its host is known, and not when that origin has captured
  traffic a lens hid (`JsRefNode#origin_captured`), which is re-derived after any delete: flow ids
  are never reused (V39), so rows were deleted exactly when the count grew by less than the
  newest id did.
- **Cost.** The origin read selects five columns of the same covering index; at 100k flows it is
  6.6 ms against the host read's 4.5 ms, on a reload that runs only while the tab is active. With
  hide-static on it reads the wide index rather than `idx_flows_sitemap_nonstatic`, which lacks
  scheme and port; widening that index is a migration of its own and was not needed to stay
  covering and sort-free.

### 2026-09-30: `gori run` defaults are for scripts: a pinned default project, one JSON shape, curl's letters (#1383, #1386, #1387)

Refines: [P1](#p1), [P7](#p7). Issues #1383–#1389, from dogfooding 0.7.1.

A script reads what the CLI prints and nothing else, so a default a human would notice and correct
is a default a script silently obeys. Three were wrong in that way.

- **The default project is pinned, not guessed.** "Most recently active" is a fact about the last
  WRITE, so `notes create --project demo` re-aimed every later `--project`-less command. The CLI now
  reads, in order, `GORI_PROJECT` and a persisted `gori run project switch` pin before that fallback
  (`CLI::Run.default_project`), and a pin that names nothing is REFUSED, never skipped — falling
  through to the recent project is exactly the re-aim the pin exists to stop. This is `gori run`
  resolution only: `ProjectRegistry.default_of` is unchanged, the TUI opens what the operator picks,
  and MCP keeps its own binding (`GORI_MCP_PROJECT`, the workspace). Not done: making an explicit
  `--project` write leave the recent-project order alone; that order is the db's mtime, shared with
  the TUI picker, and the pin makes it irrelevant to a script.
- **`json` is one document, `jsonl` is lines, on every command.** `history` and `capture` answered
  `json` with JSON Lines while every other command answered with an array, so `| jq length` meant
  two things. Streaming stays streaming: `history` writes its array row by row, and `capture` opens
  its array at once and closes it from the printer's `ensure` on `--for`, `--max` or a signal, so
  what a consumer collects is always one document. `fuzz`'s array is written in index order through
  a reorder buffer that holds only the concurrency window. `--json` is registered by the same
  helper as `--format` (`CLI::Run.format_flag`) so it cannot be missing from a new command.
- **A curl-shaped command takes curl's letters.** `gori run send` borrowed curl's shape and gave
  `-b` the body; a curl user's `-b 'admin=1'` became a body on a GET. `-d` is the body now (POST and
  a form Content-Type unless `-X`/`-H` say otherwise), `-b` the cookie, joined with curl's `;`. A
  `-b` value with no `=` — a cookie-jar file to curl, and the shape of an old `-b '{"a":1}'` body —
  is refused rather than sent. The defaults live in the CLI's option handling, not in
  `Repeater::UrlRequest.structured`, which MCP shares and whose `body` never meant curl's `-d`.

Two shared seams moved down to make the parity real rather than copied: the send-error classifier
(`Repeater::SendError`, formerly MCP's `network_error_kind`/`send_error_code`/`send_retryable?`) and
Match & Replace for a direct send (`Repeater::RequestRules`, formerly MCP's
`maybe_apply_request_rules`). Renaming the flags whose meaning differs across commands (`--target`,
`--header`, `-n`, `--unsafe`, `--owner/--id`) is left to additive aliases; a rename would break the
scripts this entry is about.

### 2026-09-30: TUI key routes stop at the owning scope, and hints follow live bindings (#1374, #1375)

Refines: the 2026-09-25 R1 entry above.

- A focused sub-tab strip answers its raw navigation and mark keys, then resolves an unhandled
  chord in `Scope::Global` only. The active tab and Editor scopes never receive a strip key.
- Key chips and help text that name a rebindable action derive the key from the registry. When a
  pane is unfocused, its state chips name the state instead of implying its key is active there.
- Intercept's empty-state card only shows forward, drop, filter and direction keys while its body
  is focused; otherwise it tells the operator to focus the body first.
- `↑` at the first line in Repeater INS is editor motion; only READ mode can hand that edge to
  the focus ring. Capture-off is a yellow `OFF` signal in the top-bar listener chip.

### 2026-09-30: cancelling a one-shot MCP send closes its socket (#1391)

Refines: [P4](#p4), [P1](#p1). MCP `notifications/cancelled` (#1391).

The 2026-09-20 cancellation decision treated `send_request` and `send_websocket` as indivisible
one-shot work. That left a silent origin holding the only MCP worker until its timeout, blocking
every later tool call even though the reader had already handled the cancellation. The request's
own cancellation remains cooperative: while an HTTP or WebSocket engine owns its one-shot socket,
a bounded watcher polls the same non-consuming predicate and closes that socket when the client
cancels. HTTPS has two ownership phases: the shared dial watches the underlying transport socket
while OpenSSL performs the TLS handshake, then the sender watches the completed SSL socket during
the exchange. TCP connect itself keeps its existing timeout. The watcher is joined before the
engine returns, so cancellation releases both the connection and its fiber; no default timeout
changes. Loopback TLS specs cover a silent post-handshake read and an origin that stalls after
ClientHello, including the SSL close-from-watcher path. The server still emits no response for a
cancelled JSON-RPC id, as required by MCP.

**The worker stays serial.** `Store` reads have a WAL pool and writes still funnel through its
single writer, but the shared `Tools` instance also carries per-call cancellation state, current
project bindings, and operator-note claims. Running nominally read-only calls beside a send would
need a broader per-call state and project-switching design; closing the canceled send already lets
the queued call proceed promptly without adding that concurrency surface.

### 2026-09-30: denied MCP permissions leave a bounded Activity marker

An attempted call to a switched-off Preferences permission is evidence that the operator's gate
refused an action, even though no handler ran. Record it as `agent_permission_denied`, separate
from `agent_action` so readers do not treat a refusal as executed work. Keep only the tool and
permission group; never persist the call arguments. Coalesce repeated denials for the same
tool/group for the lifetime of that MCP server's binding to a project, so a retry loop writes one
row rather than one per call. The existing project event retention remains the outer disk bound.
The globally read-only MCP mode has a read-only store and therefore cannot write this marker;
neither can an unbound server with no project event feed.

### 2026-09-30: a bare-LF response head is accepted, framed off its LF reading, and never reused

Refines: [P7](#p7), and the response half of the framing rule (`Http1.framing_ambiguous?`).

An origin that ends its response-head lines on a bare LF (`HTTP/1.1 200 OK\n…\n\nbody`) was
never framed: every head reader stopped only on CRLFCRLF, so a close-delimited origin's reply
reached the client as nothing and a keep-alive one stalled to the head deadline, while the same
page rendered direct. RFC 9112 §2.2 lets a recipient accept a lone LF and browsers do; embedded
devices and legacy CGI are exactly what an operator points gori at.

- **Responses only.** `Http1.read_response_head_result` is the one upstream response reader (the
  proxy, `Repeater::Engine` and so every active tool, the WebSocket handshake) and also ends a
  head on its EARLIEST blank line, `\n\n`, `\r\n\n` and `\n\r\n` included — once a start-line
  has arrived, so a stray `\n\n` in front of the next response is read past as before. A request
  head stays CRLFCRLF-only: its peer is the operator's own client, which is why the request rule
  is the blunt one.
- **A CRLF-only reader is still a party.** It does not stop at a bare-LF blank line; it reads on
  to the next CRLFCRLF (`…\r\nX: a\n\r\nContent-Length: 5\r\n\r\n`). When that CRLFCRLF is
  already buffered and the two readings frame the body differently, the reader returns the
  LONGER head, which then parses strictly and is refused by `framing_ambiguous?`. "Differently"
  is the framing values disagreeing, or, with the same values, a body being declared at all
  (a Content-Length other than 0, any Transfer-Encoding): the body then starts at a different
  byte for each reader. With no body declared only the head/body split inside the one message
  differs — a close-delimited body ends at the close for every reader, a length-0 one ends at
  gori's head and the rest stays on a connection gori retires and flags — so that head is
  kept. The same rule now covers a CRLFCRLF head that a lenient reader ends early, which main
  forwarded framed by the longer head. The cost, accepted: an
  LF-only head that declares a length, followed in the same segment by a body holding a CRLF
  blank line, is refused too, because a strict reader genuinely frames that message otherwise.
  A CRLFCRLF not yet buffered cannot be seen; the next two points bound that.
- **The terminator picks the reading.** `parse_response_head` reads a head ENDED on a bare-LF
  blank line on LF (a CR before the LF goes with it); every other head keeps the strict CRLF
  scan, including a CRLFCRLF head with a bare LF inside, which `framing_ambiguous?` keeps
  comparing as before. For an LF-terminated head the comparison is between two LF-lenient
  readers, and a lone CR, an obs-fold or whitespace before the colon on a framing header is
  still refused. Stored heads take the same parse, so Probe, export, evidence and MCP see the
  status and headers, and `strip_header_lines` (Alt-Svc, WebSocket extensions) walks the same
  lines, so it still never sees a field the parse does not.
- **Bytes stay as they came.** Nothing rewrites an LF to CRLF, on the wire or in the capture.
  Response Match&Replace is not applied to such a head (the flow says so): every rewrite helper
  frames a head as CRLF lines, and a rewritten bare-LF head ends somewhere else for the client.
  A held one is split at the same blank line the reader used (`Http1.response_head_end`).
- **One response per connection.** A connection on which any head of the exchange (an interim
  1xx included) ended on a bare-LF blank line is never reused (`ClientConn#origin_keep_alive?`,
  `ConnPool.reusable_response?` via `Result#lf_framed?`), and the proxy checks the retired
  socket for bytes waiting past the framed body without blocking (`Proxy::SocketResidue`, the
  pool's checkout probe, moved under the proxy for this) and says so on the flow — the leftover
  can no longer surface as the next request's response. `send_pipeline` is left alone (a group
  send on one socket is the operator's own desync test); Probe's request_smuggling treats a
  bare-LF leg of its differential as inconclusive rather than a Critical.
- **Visible.** Probe's passive `bare_lf_response` flags any bare LF in a response head.

h2 has no line endings and is unaffected.

### 2026-10-01: a held message is evidence; the intercept editor expands only the names the operator typed (#1416)

Refines: [P7](#p7), and the parity invariant for the intercept edit (AGENTS.md "Three surfaces").

The TUI intercept editor ran the `$ENV`/`$GEN` pass, with every escape consumed, over the whole
buffer, and that buffer is seeded from the held message's own bytes. So appending one byte to a
request line substituted a project secret into a captured `a=$ENV.FOO`, minted a value for a
captured `$GEN.UUID`, turned `pa$$word` into `pa$word`, and resynced Content-Length to match —
for a held response too. CLI `intercept edit` and MCP `intercept_forward_edit` forward verbatim,
so the same edit put different bytes on the wire depending on the surface.

- **Per name, the Repeater's evidence rule.** A name the held message arrived with stays literal
  (`Env.literal_keys` of the seed, passed to `Env.expand_wire(literal:)`, which covers GEN as
  well as ENV in the one pass); a name the operator types is still a reference, which keeps
  #524's typed `Authorization: Bearer $ENV.TOKEN`. When a typed name collides with a captured
  one, gori cannot tell the occurrences apart and evidence wins. The set is re-derived from the
  seed bytes on `Env.highlight_rev`, and the editor is handed the same bytes to paint.
- **No escape is consumed** (`unescape: Owns::None`): a `$$` in captured bytes is two bytes the
  client sent. The accepted cost is the one every evidence path already pays — an operator's own
  `$$ENV.X` is forwarded as typed.
- **Not head-only.** Expanding the head and treating the body as bytes would still substitute
  into a client header or query string that carries `$ENV.X`; the axis is provenance, not where
  in the message the byte sits.
- **The surfaces still differ, by design and only there.** CLI and MCP expand nothing; the TUI
  additionally resolves names the operator typed into the held message. Neither expands or
  unescapes a `$` the client sent (both still resync Content-Length and promote the head's bare
  LFs, which are the edit's framing, not its tokens).

### 2026-10-02: READ-mode editors delete and paste; `dd`/`yy` are a two-press operator, not a chord

Refines: the 2026-09-12 keyset entry (a keyset is a mapping) and R1 of "one bare letter, one
question". Both said there is no delete in a READ pane, so a keyset had nothing to put on `dd`.
The operator asked for the edit itself: in gori's helix grammar, select and then act (`x` then
`d` / `y`, and `p`); under the vim keyset, `dd`, `yy` and `p`.

- **One engine, replayed through the pane's own key path** (`Tui::ReadEdit`). A READ-mode edit
  enters INSERT, hands the span to the editor, and replays ⌫ or a paste through the same
  `handle_key` a refused bulk paste uses (`Runner#replay_paste`). It never splices a buffer
  itself, because eight panes each do their own work after an edit — Content-Length, the
  Fuzzer's `§` guard, a note's save — and a direct splice would skip it. `p` is therefore the
  operator's own paste in every respect P7 cares about. Leaving INSERT goes through the pane's
  `editor_exit_insert`, which now does what `esc` does everywhere: an Issue's notes save there,
  and a save refused over a peer's rewrite keeps INSERT and its own message.
- **The paste register is gori's own** (`Tui::Register`), filled by every `Clipboard.copy` and
  every READ-mode delete. It does not read the system clipboard: OSC 52's read half is refused
  or prompted for by most terminals, and `pbpaste`/`wl-paste` exist on no SSH session. Outside
  text still arrives by terminal paste, which opens INSERT (#1124). A delete fills the register
  only, so it never overwrites the operator's system clipboard. Whole-line copies and deletes
  are LINEWISE and paste as lines below the caret's line; the writer states it.
- **`dd` / `yy` are held by the Runner, not the keymap.** `editor.delete-line` and
  `editor.yank-line` are keyless verbs the vim keyset puts on `d` and `y`; the first press arms
  (`Runner#finish_editor_op`), the same verb again runs it on the caret's line, `esc` cancels,
  and any other key cancels with a word. The second press is taken ahead of the digit family,
  so `d2` cannot jump to tab 2. There are no motions after an operator, no counts and no named
  registers: `dw` is cancelled, not guessed at.
- **R1 gains a rule-based exemption, `EDITOR_EDITS`** (`spec/tui/menu_letter_meaning_spec.cr`).
  Inside a text editor `d`, `y` and `p` are the editor's letters. A dropped `space` before the
  menu's `d` (Duplicate, Delete issue) or `y` (Copy) edits or copies the text in that pane: one
  buffer, undoable (a delete in one `^Z`, a paste the way a terminal paste in that pane undoes),
  and a toast that says what happened. The set names verbs, and the guard holds
  each member to Scope::Editor, READ-only availability and the `:none` band; it is never a send,
  a triage or a wipe. The same pass stopped treating a row drawn only on the sub-tab strip as an
  editor view, since `Runner#editor_pane?` needs body focus.
- **The verbs never gate on "is there a selection".** A false `available?` would let `d` fall to
  the tab's own `d`, which deletes the selected flow, issue or rule in sixteen scopes. In an
  editor pane the letter is the editor's; a `d` with nothing to delete says so.

### 2026-10-03: how far the vim keyset goes, and the four tests a new vim key has to pass

Refines: the 2026-09-12 keyset entry and the 2026-10-02 READ-edit entry. gori is a proxy whose
text panes hold requests, notes and tokens; a vim hand should not trip on its reflexes there,
but gori is not becoming vim. A review of the keyset found it short on the basics: `h`/`l`
moved only in the Repeater, a line selection grown by one row cut mid-line on a delete, and
`esc` left the pane with the selection still armed for the next `d`. Fixing those and adding
`w`/`b` and `⇧A`/`⇧I` drew the line this entry records. A vim key is added only when it passes
all four:

1. **The operation already exists in the editors.** The keyset names keys; it does not grow
   editing operations (2026-09-12). `w`/`b` are the editor's ⌥←/→ word step; `⇧A`/`⇧I` are
   End/Home then INSERT, as `a` is one column then INSERT. `e` (end of word) has no such
   operation and is not offered.
2. **One keystroke, or the one two-press operator.** `dd`/`yy` stay the only sequences
   (2026-10-02). No counts, no motion after an operator, no text objects, no `.` repeat, no
   `:` commands. `g` alone is the top.
3. **It takes no key gori already answers in that pane.** A menu letter it meets is fine when
   the vim key only moves, selects or starts typing (`VIM_MOTIONS`); a live binding is not.
   That is why `$` (it arrives as ⇧4, the Global sub-tab jump) and `0` (Go to tab) are left
   to End and Home.
4. **A vim hand does it without thinking in a pane holding a request.** Move, select a line,
   delete or yank it, paste, undo, find, start typing. `x`, `o`/`O`, `J`, `r`, `c`, `v`,
   `n`/`N`, marks and macros fail this test or test 1, and stay in INSERT or out.

Where a fix is not vim-specific it is not keyset-gated: `h j k l` in every READ pane, a line
selection that stays whole lines under ⇧↑/⇧↓, and `esc` over a READ selection clearing it
(`Runner#handle_key`, ahead of every pane's own `esc`) apply under both keysets. The one
vim-only behaviour is the plain `j`/`k` that grows a `⇧V` selection, which is what makes `V`
usable at all, and with it `g`/`⇧G` grow the selection to an edge (`V` `G` `d`); the keyset
is named at select time (`TextReadState#select_line`), so the wizard's practice pad answers in
the keyset it is showing. At a pane's first or last line a held `⇧V` counts as a selection
being grown (`TabController#editor_line_held?`, ORed into each READ ladder's `selecting`), so
`k`/`j` there stay in the pane instead of handing focus on with the lines still armed; ⇧↑/⇧↓
follow the same rule in every ladder now, as Project and Issues already documented.

Discoverability goes to a playground in Preferences → Keys (the wizard's pad plus each
keyset's full key list), not to more keys. It only tries: the keyset is set on the row above
it, and a second setter in the card was one more way for the two to disagree.

### 2026-10-03: Repeater scope follows the final request-target

Refines: [§3](#s3) and the 2026-09-03 `verbatim` entry above.

That entry deliberately left Layer 1 on `Plan#bytes` while Layer 2 followed the send seam, to
avoid matching a path include against a live binding. The split let a strict MCP or CLI scope
allow a draft path and then send a different, binding-expanded path. Every up-front Layer-1
gate (MCP, `gori run`, Retest, macros, session refresh) now reads `Plan#scope_requests`, the
same side-effect-free prediction Layer 2 already used, so a refused send fires no session
refresh first. `Repeater::Sender` repeats Layer 1 on the real wire, which a refresh can still
move. Refusals never print the expanded target. `verbatim` still decides whether bindings
resolve; when they do, the scope rule follows the bytes that leave gori.

### 2026-10-04: the held Intercept editor opens in READ, and catch holds requests by default

Refines: the 2026-09-12 entry "the editor keys are verbs, and the focus dimension is a scope at
the head of the chain", which the Intercept's held-message editor had never joined.

A first-time walkthrough found two Intercept defaults that disagreed with the rest of gori.
`⇥` into the held message opened it in INS, so the `i` that the tour, the Repeater and the
Fuzzer all teach as "enter INS" became a byte (`iGET /…`). The pane now opens in READ when the
focus ring enters it, through the same `EditorPane` / `TextReadState` seam the Repeater and
Fuzzer use: it joins `Scope::Editor`, `i`/`↵` enter INS, `esc` steps INS → READ → queue, and
the border draws the real mode. `↵`/`e` on the queue still mean "edit" and go straight to INS.
Holding is unchanged. READ navigation and selection leave the buffer alone; the READ edits
(`d`, `p`, `dd`, undo) reach it through `Scope::Editor`, which replays them through the pane's
own INS path (`ReadEdit`), so they mark the hold edited exactly as typing does. A forward of a
hold nobody edited is still the held bytes verbatim (P7).

Catch defaulted to both legs, so forwarding a request held its response too and the client hung
until a second `f`, while the tour said "Intercept holds each request". The default is now
requests only, and `c` cycles requests → responses → both. An explicitly chosen direction
(TUI, `gori run intercept direction`, MCP `intercept_set_direction`) behaves exactly as before.
The cost is that a `status:` condition, which only a response can match, now needs `c` set to
responses or both before it holds anything. Every surface says so rather than refusing it, since
either half can change next: the TUI condition bar and its toasts, and a `note` beside the
`intercept_set_filter` / `intercept_set_direction` ack and on `gori run intercept filter` /
`direction` (`Interceptor.direction_note`, over `InterceptFilter.response_fields`).

### 2026-10-04: the setup wizard no longer asks for an editor keyset

Reverses the wizard's KEYS step (#1462); the keyset itself and the Preferences → Keys
playground (2026-10-03 entry above) are unchanged.

A first run asked "how should a text editor's READ keys feel?" with a practice pad, before the
user had opened a single editor. That is jargon and a decision a beginner cannot make yet, and
the default (helix-ish) serves them fine. The wizard is now NETWORK → THEME → COMPANION →
REVIEW and never writes `editor_keyset`, so re-running `gori wizard` keeps a choice made in
Preferences. REVIEW's Editor keys row shows the saved keyset and the palette entry that changes it
(Settings: Keys, its title read from the registry; no chord, since REVIEW's Shortcuts row can
change the palette's modifier before finish). MIN_H stays 15: REVIEW was already the tallest step.

### 2026-10-09: MCP `decode` reads a bare format name as its decode half

The catalog registers `base64`, `hex`, `url`, `gzip`, `html` and the other bare names as aliases
of the ENCODE converter, and the Decoder tab and `gori run decoder` keep that: their names promise
no direction. The MCP tool is called `decode`, though, so `decode{spec:"base64"}` double-encoded
its input with `isError:false`, and agents looped on the plausible output; a `note` naming the
trap did not stop them (#1554). The tool now runs such a token's decode counterpart
(`Tools.inverse_of`), per token in written order. A spelled direction (`base64-encode`,
`gzip-compress`), a canonical name (`raw-deflate`), a hash and a one-way transform run as typed.
The divergence from the other two surfaces is deliberate and stated in the tool description.

### 2026-10-10: the rule tables V40 left alone move to AUTOINCREMENT too (V46)

Overturns the #1344 entry's "Not migrated" line for four of its five tables. It held that where
an `extract_rules`, `oast_providers`, `color_rules` or `display_columns` id leaves the process,
the surfaces address the row another way. That was true of saved views and links only: MCP
`update/delete/set_*_enabled` and `move_color_rule`, `gori run rewriter extract rm` /
`colormarker rm` / `oast providers`, and the TUI OAST edit form all name these rows by id. A
peer's delete of the newest row followed by a new one handed its id on, and a stale holder then
updated or deleted the new row; an OAST token landed on a provider the agent never chose. V46
moves them the way V41 moved `sequencer_sessions` (`move_to_autoincrement`), and seeds
`oast_providers` past every session that still names a provider. `saved_views` and
`entity_links` stay as they were: nothing outside the process holds their ids.

### 2026-10-11: an agent may author steps and commands, but not arm them

Refines #1233 and the MCP permission groups. #1233 waives Layer 1 for a slot's automatic refresh
because the operator chose both the steps and the policy. An MCP `write` agent could set both, and
the TUI then sent agent-chosen requests carrying live `$BIND` values to any host. From MCP,
`refresh_before` is now only `off`, and a change to an armed slot's steps (the list, or a step's
request or target) disarms it — the line archive import already drew. The new `exec` group gates
what an agent writes or switches on that runs a program (a pipe or exec rule, a Miner hook, a
fuzz `exec:` chain), checked per argument inside the tool rather than by hiding it; it is ANDed
with the tool's own group, so no stored denial loosens across the upgrade. It does not stop an
operator-enabled exec rule that `probe_scan` runs. Likewise an OAST endpoint is "operator
configuration" only when the operator configured it: an inline or agent-saved server is judged by
the Sandbox's `send_block`.

### 2026-10-11: OAST always verifies TLS, on every surface

OAST is gori's own service traffic, like the updater, not a target. `--insecure-upstream` / `-k`
exist for an origin with a broken certificate, and `settings/network.cr` already said they must not
relax a hop the operator did not choose to inspect, yet the TUI and MCP passed
`verify_tls: !insecure_upstream` while the CLI always verified. `Oast::HttpClient` now has no verify
knob, so a surface cannot reintroduce the split. A collector on a private CA uses `SSL_CERT_FILE`.

### 2026-10-11: OAST session rows are data, not instructions

The probe minter uses only a session this install has polled (`last_poll_at` stamped by register,
resume or heartbeat), whose correlation id is `[A-Za-z0-9_-]` and whose server URL is a plain
http(s) URL. Archive import clears the stamp, so a shared archive cannot decide where gori sends
out-of-band payloads; resuming the session is what makes it usable. This is P7's provenance rule
applied to remote-chosen identifiers: they are refused, not encoded.

### 2026-10-11: operator- and agent-authored regexes are budgeted by time

Not by PCRE2's `match_limit`: it resets at every start position, so it bounds a scan only to
subject length × limit, and lowering it breaks ordinary backtracking. `SafeRegexp.budgeted`
puts a callout at the start of every attempt (after any leading `(*UTF)`-style option, which
PCRE2 only reads at the very front), and each call site runs its match inside
`SafeRegexp.within_budget`, which arms a deadline for the current fiber: 50 ms plus 50 ms per MiB
of subject, so a legitimate Replace over a 16 MiB body completes while a pathological 64 KiB scan
still stops near 50 ms. Past the deadline the callout aborts with a `Regex::Error`, which every
caller already reads as no match. Arming is explicit because inferring scans from callout
arguments let one scan inherit another's expired deadline and let a pattern's own `(?C)` reset
it: the callout only reads the deadline, and with nothing armed it continues. A gsub whose block
yields (a Pipe hook) collects its matches under the budget and runs the block outside it. Scope
regex rules are exempt on purpose: a tripped exclude would fail open on Layer 2.

### 2026-10-13: a project-wide request budget rides the Outbound chokepoint (#1601)

`net.outbound_max_rps` / `net.outbound_max_requests` hold across every run, surface and process
on one project DB, which per-run `Pacing` cannot. `Outbound#admit` is a separate call from
`sweep_block` / `send_block` because those two also answer preflights, and a preflight must not
spend the budget: it is asked once per real send, after Layer 2 passed (Discover through
`ScopePolicy#admit`, as its Layer 2 already bypasses `sweep_block`). Processes share the budget
by leasing slots from two settings rows in one `BEGIN IMMEDIATE` transaction, sized to ~250 ms of
the rate, so writes stay at a few per second per process (P6); a read-only Store leases on a
reader connection with `query_only` lifted for that transaction. The refusals are `Outbound`
constants in `permanent_refusal?`, not `PlanError::Reason` members: a spent budget is a per-send
result like a sandbox block. Proxied client traffic never reaches `admit`.

### 2026-10-17: a body rule runs on the h2 relay, and gori becomes the sender of that stream (#1628)

Refines: [P6](#p6), [P7](#p7). Reverses "body rewriting on HTTP/2 is not planned".

The old position was that a body rewrite on h2 either fails (a grown body overruns the
receiver's window) or deadlocks (a shrunk one strands the sender's credit). Both are true of a
relay that keeps the windows end to end, and neither is true once gori stops relaying that
stream's DATA and sends it itself. So for a stream a body rule could apply to (decided per stream
on its own host, the h1 tests: not compressed, not a message stream such as SSE, gRPC, Connect or
ndjson, a declared length under `MAX_REWRITE_BODY`), `H2::StreamGate` buffers the body, runs the
same rule engine h1 does, and re-emits:

- **Stream windows are terminated at gori.** Each arriving byte is credited back to the sender;
  the receiver's stream WINDOW_UPDATEs stop at gori, which spends that window itself.
- **The connection window is shared, so it is kept as a debt.** Every byte gori writes on an owned
  stream is credit the receiver will return to gori, so the receiver's connection
  WINDOW_UPDATEs pay that first and only the rest reaches the sender. Until it is paid the sender
  believes it has more window than the receiver gave, so passthrough DATA that would overrun the
  receiver waits in the gate. gori never writes past the receiver's window, so the debt is
  bounded by that window, and the waiting queue by the window the sender believes in.
- **Credit the receiver gave before gori owned the stream** (a client widening its window right
  after the request) was forwarded at the time, so it seeds the owned stream's window.
- **A declared `content-length` holds the head** until the body is in, then goes out true. On a
  request that holds later stream opens behind it (§5.1.1), the same price an intercept hold
  pays. `HOLD_WAIT_DEADLINE` bounds a STALL there — no DATA for that long — and past it the head
  goes out as it arrived and the body follows unmodified. A held response head blocks no other
  stream, so it has no deadline: a slow body is still rewritten, as it was on the h1 path. Stripping the field instead was rejected: it would change every buffered
  request's head, matched or not, which is the protocol-under-test drift the downgrade was
  criticised for.
- **A request is buffered only when it declares its length** (and does not ask for
  `100-continue`). Nothing on the wire tells a finite upload from a full-duplex stream whose
  client waits for the reply before ending the request, and buffering that one deadlocks it. A
  response has no such peer, so a response with no declared length is buffered to its end.
- **Memory is bounded per stream and per direction.** Each stream is credited as it arrives, so
  the per-stream ceiling alone would let many concurrent streams each hold it; the stream whose
  DATA would take a direction's rule buffers past the ceiling spills unmodified instead.

Only connections whose CONNECT host a body rule matches when the relay starts get the path
(`Relay#gates`, the question the downgrade used to ask), so every other connection keeps the
zero-buffer frame path with no added window bookkeeping. Short-circuit rules and body-scoped
extract rules keep the HTTP/1.1 downgrade: neither falls out of this, since one has to answer
without dialling and the other reads an entity the relay buffers only for a rewrite.

### 2026-10-18: a gRPC field edit may ADD a field, and keeps every untouched octet (#1632)

`Encoder.replace` could only swap an occurrence the capture carried, so a proto3 field at its
default (`is_admin`) could never be sent. `Protobuf::Edit` adds the missing half without a
serializer: `set` (`path=value`, by declared name or by number with a `:type`) rebuilds only the
field it names and the containers on its path, and appends a field the message lacks before any
truncated tail. `from_json` keeps a field verbatim when its JSON value still encodes to what the
capture's own projection encodes to, so a padded varint or a `2` for `true` survives an
unrelated edit; a field the JSON cannot show (undeclared, a contradicting wire type) is copied,
and only a key the operator deleted removes one. An unknown key or ill-typed value is refused,
never dropped. Headless, `gori run repeater send --grpc-field` and MCP `grpc_fields` reach the
same `set` through `Repeater::GrpcFields.apply`, which reframes the edited message whatever
`reframe_grpc` says: the edit is gori's, so a stale prefix would be a bug, not the operator's
test. Both TUI verbs are palette-only: the lexicon's `:edit` letter is the strip's reserved
rename on the Repeater tab.

### 2026-10-18: an open event stream is appended in batches, beside the flow (#1631)

An SSE response used to reach the store once, at its end, so History showed nothing while the
stream was open. It now appends while it streams, and P6 decides the shape:

- **Beside the flow, not in it.** The bytes go to `flow_live_chunks` (V50), one row per append.
  Re-updating `flows.response_body` would rewrite the BLOB and its overflow chain every time and
  re-dirty FTS. `get_flow` and `response_parts` join the chunks while the flow is Pending; QL and
  FTS read the column, so they see the body at close. The final write deletes the chunks in its
  own transaction, and `abandon_all_pending` folds them into the body.
- **Fire-and-forget, gap-free.** `AppendLive` is queued like `InsertH2Frame` and dropped when the
  writer is saturated. The tee's offset advances only on a queued append, so a drop makes the
  next chunk bigger instead of leaving a hole. Only the first append, which carries the head,
  publishes `:updated`; chunks move `data_version`, which an open History detail re-reads on.
- **Batched inside `write`, no timer fiber.** An append goes out at 16 KiB pending, or on a write
  that ends an event once 250 ms have passed since the last one. "Ends an event" is the
  refinement the plain time rule needed: the codec tees a chunked body in pieces, and a timed
  append on a chunk-size line held the event behind it until the next event. The known
  ceiling is an event that lands inside the 250 ms window and is followed by silence: it waits
  for the stream's next write, usually a heartbeat. A per-stream timer is the upgrade if that
  ever matters.
- **Off the SSE path nothing changes.** The extra decision is one `Sse.sse?` per streamed
  response, and `sse?` now rejects any value without the bytes `event-stream` before it parses
  (0 B/op, from 160).

### 2026-10-18: an event stream's arrival times live beside the flow, keyed by event index (#1631)

History and the Repeater show `+0.412s` per SSE event, which needs a time recorded on arrival
and kept after the stream closes, when `flow_live_chunks` is gone.

- **Counted on the wire, keyed by index.** `Sse::Arrivals` feeds the stored bytes through the
  same `Sse::Counter` a bounded send uses, de-chunking first (`Sse::WireCounter`, moved out of
  `StreamRun`), and stamps each event the read that ended it. The index pairs with `Sse.events`
  of the same body, which a byte offset could not: the capture keeps the chunk framing, and the
  events are parsed after it is removed. A compressed stream gets no times, and is appended
  on the time rule alone (2026-10-19): its bytes never spell a blank line.
- **Beside the flow, batched, survives close.** `flow_event_times` (V52) holds one row per live
  append, the packed times from index `first`; they ride the `AppendLive` the chunk does, so a
  dropped append drops both and the retry carries both. The final response write replaces them
  with one row holding every time. Reads stop at the first index gap, as the live body does at
  its first offset gap.
- **The row's count is the times' count.** History's `● 42` reads the last row's
  `first + length(times) / 8` for on-screen Pending event streams, once per `data_version` change.
  No `UPDATE flows` per append, which is what V50 exists to avoid. A stream with no times shows
  `●` alone.
- Cost: about 1 ns per stored byte on the SSE path only (`bench/capture_bench.cr`, 64 KiB of
  248-byte events: 77 → 148 µs).

### 2026-10-19: a gRPC JSON edit pairs repeated messages by position, and refuses what it cannot pair (#1632)

Refines the 2026-10-18 entry: "a field the JSON cannot show is copied" held for singular
messages only, and a repeated message rebuilt every element from its JSON.

- Each element of a repeated message (a map too) is merged into the occurrence at its index, so
  bytes the JSON hides inside an element survive. An array whose length changed is re-encoded
  only when every occurrence re-encodes to its own octets; otherwise the edit is refused.
- A key for a field the projection left out (a packed run past `Lens::PACKED_MAX`, a contradicted
  wire type) is refused rather than replacing occurrences the operator never saw.
- A headless field set that changes nothing sends the captured frame, as the TUI does (P7).

### 2026-10-19: an h2 body rule runs over a body held at Intercept, before the operator sees it (#1628)

Refines 2026-10-17. h1 rewrites, then holds; the h2 relay now does the same.

- The rule runs over the body the hold buffered, before the queue row. The result goes out as an
  edit's body, so it cannot be owned flow-control-wise: a growth is applied only within the
  receiver window known for sure (the request's initial stream window; for a response, none past
  what the sender sent). Past that the body goes out unrewritten with an advisory.
- An extended CONNECT (RFC 8441) is a tunnel in both directions: its `:status 200` is never
  owned for a response body rule.
- A rule body counts against `MAX_RULE_BUFFERED` until gori writes it, not until it has arrived.
- A request head held for a body-rule body keeps the stall deadline, not a wall clock (Review r2
  #2). Open option if one upload stalling the connection matters: a wall clock that runs only
  while a later open waits behind the held head, then spill.

### 2026-10-19: an h2 body-rule head hold has a wall while an open waits behind it, and keeps its wire HEADERS (#1658)

Refines both 2026-10-19 #1628 entries and P7. Takes the open option above.

- The stall deadline stays, and nothing queued behind it, a body still arriving is still waited
  for. Once the held request head is first in line and a later stream open waits on it, a wall
  starts. It is `HOLD_WAIT_DEADLINE`, the buffering intercept hold's own 5 s wall, so one slow
  upload costs the streams behind it what a held one does. Past it the head goes out as it
  arrived and the body follows unrewritten, with an advisory. A head queued behind another hold
  runs no wall: spilling it would lose its rewrite and move nothing. Its wall starts when it
  reaches the front, so parallel uploads each get their own 5 s in turn. The existing per-gate
  stall timer carries it, so no new fiber; one deadline for both keeps that timer from sleeping
  past a wall started after it slept.
- A request head deferred only for a body rule, or for order behind one, no longer engages the
  HPACK latch on defer. Rule 1 already keeps every later open behind it, so nothing has been
  reordered yet. The latch engages when a block really goes out ahead of a verbatim head (that
  block is written re-encoded), when trailers park behind one, or when a verbatim head will not
  go out as it arrived (reset, or re-encoded for a rewritten length). In those last cases every
  head queued verbatim behind it is re-encoded too. A verbatim head that goes out after the latch
  is still sound: it reads only from blocks that arrived before it, and those reached the far
  end first. Intercept holds and response-direction holds still engage on defer, because their
  overtakes are routine and their parked trailers would need re-encoding as raw frames.
- Still open: holds still cost every request with a declared length on a body-rule host, whether
  or not a pattern would match it. Cheaper gates (method, content-type) wait for the rule model.

### 2026-10-21: a refusal names the waiver for an exclude where the waiver lifts it (#1694)

Refines the 2026-09-28 #1348 entry's "delete the EXCLUDE rule", which no waiver lifts. That holds for a
sweep (`sweep_block`) and for a hand-authored send under the Sandbox. A hand-authored send with
the Sandbox off passes an exclude once Layer 1 is waived (`send_block`, as on the proxy), so its
remedy names the waiver beside the exclude (`Outbound.remedy(waiver_passes_exclude:)`, asked of
`Outbound#send_passes_exclude?`). The caller says whether it is a send; `check` cannot, because
one verdict serves both kinds of caller. Gating is unchanged, only what the refusal says.

### 2026-10-21: a draft's unresolved `$ENV.X` is refused, and an untouched flow seed is evidence (#1666, #1670)

Refines P7's provenance axis and the #571 rule that a token with no value is literal text.

- Under the namespaced grammar an `$ENV.X` is a reference by construction, the class `$GEN`
  already is (#1591). So AUTHORED request text naming one that resolves to nothing is refused
  before it dials (`Env.unresolved_env`), as `PlanError::Reason::UnresolvedEnv`, the reason a
  `$GEN` that cannot mint uses: no new member, so the surfaces word it with the sentence they
  have. It is asked before the env pass, because that pass consumes the `$$ENV.X` escape. A bare
  `$name`, a verbatim send and a slot header stay literal, as before.
- Where: the Repeater, Fuzzer, Miner and Sequencer plans for a draft; the TUI Repeater's `^R`
  and `%%%` send group (`RepeaterView#env_refusal`); `gori run send` and MCP `send_request{url}`
  (URL path and query, headers, body, a raw request: `UrlRequest.expand`); and the operator's
  own `-H`/`-d`/`--path`/`-X` on `gori run repeater <flow-id>` and on an evidence session's
  `repeater send`.
- Not covered yet by the refusal: Discover custom headers (`Headers.from_flow` may have copied
  them off a capture, with nothing to say so), WebSocket frames, the three minimize paths (a
  draft's unresolved `$ENV.X` is minimized as text), and an operator-typed `$ENV.X` inside a TUI
  evidence tab, which the tab's per-name provenance cannot tell from a captured one and so sends
  literally.
- A Repeater session is evidence while its bytes still equal what its flow seed produces
  (`Repeater::DraftMarkers.evidence?`: `FlowRequest.build` in either request-line form, so a
  `keep_request_line` seed counts). Every headless replay of a session asks it: `repeater
  send`/`race`/`timing`/`ws`/`minimize`, `fuzz --repeater`, MCP `send_request`/`send_websocket`/
  `race_requests`/`timing_requests`/`minimize_repeater`/`fuzz_start`, retest steps, request
  macros and refresh steps. It is asked of the STORED row, and an edited row is a draft.
- A send that adds its own bytes to an evidence session (`repeater send -H`/`-b`/`--path`, a flow
  replay's `-H`/`-d`/`--path`) keeps it evidence per NAME, the TUI's rule
  (`RepeaterView#evidence_send_literals`, `Env.literal_keys` of the captured bytes): the
  operator's `$ENV` expands at the merge, the capture's `$BIND`/`$GEN` names stay literal at the
  send seam, and any other name resolves there. A name the operator types that the capture also
  carries stays literal; gori cannot tell the two apart, and evidence wins. An accepted cost of
  the same rule: the send seam's pass consumes no escape in evidence it does not resolve, so an
  operator `-H 'Z: $$GEN.UUID'` on an evidence send goes out as `$$GEN.UUID`, not `$GEN.UUID`.
- A race or timing group rides one Sender, so it has one provenance: a group that mixes untouched
  seeds and drafts is refused, CLI and MCP, as the TUI race refuses a group whose `evidence?`
  differs. `--verbatim` waives it, since nothing expands for any member.
- A session whose seed flow was deleted is a draft headlessly (nothing is left to compare) but
  stays evidence in the TUI, which keys on `flow_id`. Left as is: the headless reading is the
  conservative one. The same split follows `minimize --apply` (CLI `--apply`, MCP `apply`): it
  rewrites the seed's row, so headless it is a draft from then on, while the TUI tab, keyed on
  `flow_id`, keeps treating it as evidence.

### 2026-10-21: a short-circuit stub and a body extract run on the h2 relay, and no rule downgrades a host (#1635)

Refines: the 2026-10-17 #1628 entry, [P6](#p6), [P7](#p7).

The last two rule terms in `Tls::Tunnel#h2_downgrade_reason` came out, and with them
`H2Offer::ShortCircuitRule` / `ExtractRule` and the h2c refusal for a live rule. Only
`network.http2 = off` downgrades now.

- **A stub answers the stream on the client leg.** The request head is suppressed exactly as a
  sandbox refusal suppresses one (HPACK latch, projection only), so the stream never opens
  upstream. Its body is drained and credited back on the stream and the connection, and the
  answer goes out at the request's END_STREAM, h1's order. The answer's HEADERS come from the
  response gate's own encoder, which never touches the dynamic table, so that leg is not latched.
  Its DATA is queued as an owned stream, so it is paced by the client's windows and the client's
  credit for it repays the connection debt instead of reaching the origin. That is why a stub
  rule switches on the #1628 rule path (`Relay#gates`), and why it needs no other machinery.
- **A fault resets one stream, not the connection.** `close` and a released `hang` send
  `RST_STREAM(CANCEL)`, `reset` sends `INTERNAL_ERROR`. Ending the connection was rejected: on h2
  it would fail every unrelated stream the client multiplexes on it. Delays and hangs wait on a
  fiber per stream with no `MAX_HELD_CONNECTIONS` cap; the origin's own concurrent-stream limit
  bounds them.
- **Stubbed stream ids are remembered in their own set**, evicting the lowest id past
  `MAX_REFUSED_STREAMS`, not in `@refused`, whose ceiling ends the connection: a page polling a
  stubbed endpoint would reach it, and a frame that late on a stream that old is not a blocking
  gate's business.
- **A body extract copies the delivered DATA instead of owning the stream.** Extraction reads; it
  changes no byte. Holding delivery to END_STREAM would trade the client's latency and the whole
  flow-control path for nothing, so `H2::Extract` keeps a copy of what `write` already sent and
  offers head and body at END_STREAM. A padded frame, an event stream or a copy past
  `MAX_REWRITE_BODY` (shared across the connection's copies) is offered as no body, as h1 offers
  a streaming response.

### 2026-10-24: a draft WebSocket frame's unresolved `$ENV.X` is refused too (#1666)

Closes one of the gaps the 2026-10-21 #1666 entry left open. A TEXT frame of a draft session takes
the same refusal as the handshake (`UrlRequest.expand` headless, `RepeaterView#ws_env_refusal` in
the TUI), scripted or live: MCP `send_websocket`/`ws_session_send`, `gori run repeater send`/`ws`,
and a fuzz sweep's typed frames (`Fuzz::Plan`, every surface).
A flow-seeded session's stored frames are evidence and still go out as captured; a bare `$name`
and `verbatim` stay literal.

### 2026-10-25: a slot header's undeclared `$BIND.X` is said, a bare `$id` still is not (#525)

Refines #525's "an unknown token is plan-build's business" for one place: a session slot header
under the namespaced grammar. `$BIND.X` is a reference by its own spelling, so when no enabled
extract rule declares `X` and the slot does not claim it, nothing will ever bind it and the
identity goes out unauthenticated. `Env.slot_literals` reports it (`SlotLiteral#undeclared`,
qualified name) through `Env.slot_env_warning` on a slot write (MCP, `gori run session`) and the
send-time `Run.unbound_overlay_note` (MCP sends and Authorize, `gori run` summaries). A report,
not a refusal; the remedy is the rule plus a `rules` claim, or `$$BIND.X`. A bare `$id`/`$NOSUCH`,
and every name under the bare grammar, stays silent.

### 2026-11-07: a border badge states, the footer names the key, and the badge is one word

Refines: the 2026-09-26 "a chip is a menu path too" bullet, the 2026-09-12 editor-keys entry
(the READ/INS chip), and §5's chrome. Operator feedback on the TUI was "complex" and "hard",
and a walk through the demo project showed why before any key was pressed: the Repeater's three
borders carried twelve keys in five notations (`^V:HTTP/1.1`, `␣Pt:TLS default`, `↵:READ`,
`^U:PRETTY`, `⇧D:DIFF`, `p:PRETTY`), the History detail strip carried eight beside its three
pane tabs, and a footer could run to eleven tokens and push the CPU/MEM read-out off the row.

- **A border badge states what IS; it does not spell a key.** `Frame.badge_text` is the one
  padded ` NAME ` every badge draws and hit-tests (`toggle_badge`, `state_badge`,
  `action_badge`, `right_badge_hit`); the `chord:` half of the old ` chord:NAME ` is gone from
  the helpers and every caller. The transport reads ` HTTP/1.1 `, the fingerprint ` TLS
  default `, a toggle its name lit or muted (` AUTO-LEN `, ` CL `, ` FRAME `, ` DIST `), a run
  control ` RUN ` / ` STOP `, the Intercept bar ` CATCH ON ` and ` DIR REQ `. A badge with no
  state to report and no action of its own — the request's PRETTY, the template's PRETTY —
  is not drawn: it was a key hint dressed as a toggle.
- **SEND and RUN stay buttons**, the one primary action per pane, gold when ready. The RESPONSE
  pane's chips (`DIFF`/`HEX`/`PRETTY`/`unicode`) and the History detail strip's (`hex`/`ws`/
  `pretty`/`unicode`) are not chips any more: the border and strip name only the views that are
  ON (`61ms · 277B · pretty`, the strip's `PRETTY`/`RAW`/`HEX` word), and a click there is a
  click on a border. That is the one deliberate loss of a mouse target; the keys are unchanged.
- **The READ badge is the INS badge's twin.** ` READ ` (6 cells) beside ` INS ` (5), both the
  pane's real mode, drawn unconditionally (the 2026-10-04 contract). ` ↵:READ ` was a key hint
  in a badge's clothing, and the one place on screen the two modes looked like different kinds
  of thing.
- **The footer names the focused pane's keys, in one notation, about seven tokens.** `key
  label` with ` · ` between, modifiers `^` `⇧` `⌥`, glyphs `↵ esc ↹`. What the border stopped
  spelling moves here, for the pane that has focus only (`^R send · ^U pretty · ^L auto-len`
  on REQUEST, `⇧D diff · ^X hex · p pretty` on RESPONSE, `^X hex · p pretty` on a History
  detail). Selection and READ-mode copy are not named: they are the same keys in every text
  pane and the space menu lists both. `^Y copy` stays in every INS strip, because a bare `y`
  is a literal there (`spec/tui/editor_footer_copy_key_spec.cr`'s rule C still holds).
- **The focus label says the pane and its mode.** `TARGET · READ`, `REQUEST · INS`, and
  `RESPONSE` alone where there is no mode to name (`Runner#focus_label`); a bare editor pane
  is `READ` / `INS`. `EDITOR` and `BODY` remain for a one-line input and a list, which have no
  READ to be in. The tour's badge follows (`Tutorial.focus_badge`).

Not changed, on purpose: how READ and INS are entered and left, every chord, the space menu
and the palette. The mode model itself is muscle memory and is a separate decision.


### 2026-11-10: a wide History detail draws the request beside the response

The detail showed one pane at a time, so a 140-column terminal read a five-line request above
twenty blank rows and needed `→` to see the answer. From DETAIL_SPLIT_MIN_W (122) columns of
interior, the detail splits into two cards, as the Repeater's panes are: the request side
(REQUEST, ORIGINAL) on the left, every other pane on the right. The pane chips ride the cards'
top borders, the focused card is gold and the shell around them stays plain, so where the focus
is reads at a glance.

- **The keys are the chain they were.** `←/→` still walk REQUEST → RESPONSE → … and still close
  the detail left of REQUEST; only what is drawn changes. READ stays the entry mode, so moving to
  the other half is the `←`/`→` it always was.
- **One half is the detail, the other a view of it.** The focused half is the full renderer
  (caret, selection, hex, search, hit-tests through `detail_text_rect`). The other shows the last
  pane its side held, read-only, from the line it was left at, and a pane focused again comes back
  there. A click on that half focuses its pane.
- **esc steps out one level.** From the text it goes to the strip, where `←/→` reach the other
  card; from the strip it closes the detail; `q` still leaves from anywhere. It used to close from
  the text, which sent an operator who wanted the request beside a response back to the list.
  The open lands where Settings' default detail pane says, split or not.
- **A saved preference, not a per-open peek.** `history_split_detail` (settings:layout, on by
  default) is how the operator likes to read, so `⇧Z` → Request beside response writes it, unlike
  hex, which is a per-open look.

### 2026-11-10: `?` is the Shortcuts popup, and the Help tab is one more `?` away

**Problem.** `?` is the key a new operator presses first, and it answered with the Help tab at
GLOBAL, whichever tab it was pressed from: the pane, the selection and the place were gone, and
the section they wanted was a scroll away. The card that opens on the current tab's section and
closes back onto the pane already existed (`help.hotkeys`), reachable only by typing its name
into `^P`.

**Decision.**

- **`?` is `help.hotkeys`.** The chord moves from `tab.help`, which keeps no chord of its own.
  `{help.hotkeys}` is the token for "the help key" in hints, Help rows and the tour.
- **`?` again, inside the popup, opens the Help tab.** It is the popup's own key like `/`, live
  only while browsing (in search it is a character), and only on the Shortcuts card: the Query
  reference a filter bar's `?` opens has nowhere further to go.
- **The tab stays where it was.** `0`, the palette's Go to Help and a saved bar slot reach it.

### 2026-11-11: keys stay written `^X`, and three places say what the caret means

**Problem.** `Ctrl+R` reads more easily than `^R` on first sight, and nothing in the app said
what the caret stands for. The project picker, the first screen there is, spelled `ctrl-n`
while every screen after it spelled `^N`.

**Decision.** The spelling stays. `^R` is two cells where `ctrl+r` is six, an 80-column tab bar
has 59 columns of hint and already drops segments, and the caret is one glyph of a set (`⇧F`,
`⌥P`, `↵`, `↹`) that would have to be spelled out with it. What was missing is the bridge, so
it is stated once at each first contact: the wizard's REVIEW row (`^P = Ctrl+P`), the first row
of Help's GLOBAL section and the tour's welcome. The picker spells `^N` like the rest.

### 2026-11-11: an empty tab's menu leads with the one thing it can do (`START`)

`space` on a project with no flows listed Mark all and Clear history and nothing that brings
traffic in. A `:start` band now heads `SpaceMenu::GROUP_ORDER`. It holds a row only while the
tab is empty (History's Open browser, `history.proxied-browser`, gated on
`history_awaiting_traffic?`), and the rows with nothing to act on stand down for the same
stretch. The menu follows `HistoryView#project_empty?` (no flow at all, whatever is typed in
the bar); the card and the footer follow `awaiting_first_flow?`, which also wants an empty bar.


### 2026-11-11: a tab made of cards has no frame around them, and an idle filter has no row

**Problem.** On an 80×24 terminal the Repeater showed 7 rows of request and response out of 24.
The rest was chrome: the outer body frame, the chips, a hairline, a standing `/ filter` row
with a rule of its own, and the cards' borders. The outer frame never took the focus gold on
these tabs (`BodyChrome.shell_focused`, `multi_pane:`), so it was a box around boxes.

**Decision.** A tab whose body is several cards answers `TabController#body_shell?` with false
and draws them on the canvas, as Project always has: Repeater, Fuzzer, Miner, Sequencer,
Decoder, JWT, Cookie, OAST, Rewriter and Colormarker. A single-pane tab keeps its frame,
because there the frame IS the focus mark, and so does a workbench tab with no session open.
The idle sub-tab filter takes no rows: `/ filter · f find` and the chip count ride the strip's
hairline, the way a card's title rides its border, and `/` opens the bar in the same place as
before. Dropping the row outright was rejected: with nothing on screen saying so, `/` is not
discoverable, and the `⌕` pill alone never said `f` either.

Render, the click hit-tests (`body_rect_below_filter`) and the Runner's strip geometry read the
one flag, so they cannot disagree about where the body starts.

### 2026-11-11: Miss Ring stands only where the tab drew nothing

In `body` placement she covered three rows of whatever the tab put in its bottom-right corner
(History's SIZE and DUR, a Fuzzer chart), and #1851 only made the cut legible. The Runner now
watches her corner while the body draws (`Screen#watch`) and, if any glyph landed there, seats
her in the status row for that frame, exactly as a terminal under 100×30 already did. The
saved placement is never written, and an empty corner brings the body sprite back. The price
is the one `bar` placement always had: while she is in the row, her line uses its text slot.

### 2026-11-12: a filter nobody is typing in has no row

**Problem.** #1863 moved the idle sub-tab filter onto the strip's hairline, and the rest of
the app then showed three other dresses for the same thing. An applied sub-tab filter still
took a row and a rule. Issues, OAST Callbacks, Evidence, Project's Activity and Help kept a standing row that said
`/ filter` (or `/ search`), two of them with a list of keys or fields the footer already named. Six panes on `RowFilter` (Discover, Miner, Authorize, Probe Rules,
Rewriter, Colormarker) said nothing while idle and took a row while a query was held. And the
Repeater alone offered the sub-tab filter from its first session.

**Decision.** One rule and one helper, `Frame.filter_label`. A filter at rest rides the
border or hairline directly above the rows it narrows: ` / filter ` idle, ` : query ` while one
is held, with the count the row used to carry at the border's far end. Only typing opens a
row. `RowFilter#shown?` is therefore `editing?`, and each pane draws `render_label` on its own
border. With nothing to narrow and no query held, there is no label.

- **Kept as rows:** History, Target and Probe Findings. Their bar also carries lens chips
  (`v:…`, `⌁follow`, `s scope:…`, the count), so the row is earning its place.
- **Kept as rows:** the `/ search` field of the Shortcuts popup and the hotkeys card. In a
  modal card the field is the card's main control, as it is in Go to tab.
- **The sub-tab filter still starts at two sub-tabs.** Offering it from the first, as the
  Repeater's strip did, was considered and rejected: every `*.filter-subtabs` verb carries
  the ≥2 gate because one chip has nothing to narrow, the Repeater's own verb included. The
  hairline names exactly the keys that do something instead: `f find` from the first sub-tab
  (as `⌕` is), and `/ filter · f find` from the second. The Repeater's override is gone.

### 2026-11-12: say it once (the detail crumb, the History stats, a card's first line)

Four places that said one thing more than once, or said it off the grid the rest of the pane
keeps. Each follows a rule already in force.

- **The detail crumb names the subject only when no rail does.** With the rail up, the open
  row is lit directly above the crumb and the detail's own header repeats the title under it:
  three printings in four rows. `DrillIn::Host#crumb_subject` drops it then, so the crumb
  reads ` ‹ ISSUES · 1/20 `. With no rail (a short pane) the crumb is still the only thing
  saying what is open, and keeps it.
- **The History detail's stats ride the pane's bottom border.** Status, protocol, sizes,
  latency, type and time took a divider and a row under every pane. They are facts about the
  exchange, and the border was carrying nothing (`render_detail_stats`). The strip remains
  for gori's own sentences (provenance, advisories), when there are any.
- **Preferences says the strip's keys once.** The sentence above the card's key row repeated
  it. The key row itself stays: the project picker draws this card with no status row.
- **A card's first line starts one column in, like its rows** (Params' summary, the Host
  overrides and Env format lines), and a typed bar's prompt is `<word> › ` everywhere
  (`filter › `, `search › `).

The palette's System sigil is a muted `·`. A red `×` read as close, or as danger, beside
Guided tour.

### 2026-11-13: a filter picker's keys are the status row's, and 1xx is not an error

Refines the 2026-11-12 *say it once* entry. Found by walking the demo project and reading
what each screen printed twice.

- **A filter picker's bar is a typed bar from the start.** While empty it printed the
  picker's whole `hint`, which the shell already draws in the status row for the open modal:
  one sentence, twice on one screen (Go to tab, Find sub-tab, Link to, Pick flow, the
  libraries). #1038 had made the two one string so they could not drift, but they were still
  two printings. The bar opens on `filter › ` and the caret, as `RowFilter` and Help's search
  do, and the status row is the one place the keys are named. Preferences keeps its key row
  for the reason given on 2026-11-12: the project picker draws that card with no status row.
  The find and replace bars take the same prompt (`find › `, `replace › `).
- **A 1xx status draws in `accent`, the 3xx rung.** `Theme.status_color` ended in
  `else red`, so a WebSocket's 101 and the 1xx bar on Project's AT A GLANCE wore the 5xx
  colour. The Fuzzer and Discover each kept a private copy of the ladder, and the Fuzzer's
  drew a 3xx muted beside a DIST panel that drew it accent. Both call `Theme.status_color`
  now, and `color_semantics_spec` fails on a second ladder.
- **The Shortcuts popup clears its margin when it is at its widest.** A card that stops two
  columns short of the body showed the frame, scrollbar and cursor bar of the pane underneath
  as a second box around itself. On a wider terminal the margin is real context and stays.

### 2026-11-13: what the screen says about state has to be true

Found by doing whole jobs in the demo project (send, fuzz, mine, crawl, hold, write up)
instead of reading first screens. Each of these was a screen stating something the app knew
to be otherwise.

- **A paused job is live but not working.** `Jobs` had no paused state, so a paused crawl
  read `discovering 1` with the spinner turning on every tab but its own. `Jobs#pause`
  marks it; the chip reads `‖ discovering 1 paused`, muted and still, and beside working
  jobs it is named apart (`fuzzing 1 +1 paused`) so the label accounts for every live job
  the statusline counts. An exit prompt still counts it (`any_active?`).
- **A stopped run does not claim a verdict.** A mine halted by hand finished as
  `done — nothing found … (stopped)`. It files as `:stopped` and says how many names it
  tested. The Sequencer's mid-run report is throttled on purpose, so ANALYSIS names the
  sample count it was computed over whenever the run has collected more.
- **A run that can send nothing is refused**, like one with no position (a Numbers set with
  From above To). It used to start, clear the results pane and end on `0 sent`.
- **Turning Intercept off still drops an open editor's changes, and now asks first.** The
  drop is deliberate: `i` is reachable from any tab and a stray press must not put
  half-typed bytes on the wire. The toast was the only notice, came after the bytes had gone
  and was cut short of that clause at 120 columns.
- **One string, one owner.** The Notes links row is one string for the view; two paths that
  change the current note forgot to refresh it. The row asks `link_preview_stale?` when it
  is drawn. The flow detail's chips window themselves inside the pane, its footer sentences
  wrap (three rows at most), and a notification with nowhere to jump opens as a card.

Left alone: a pane keeps INS when focus leaves it (`Frame.mode_badge`). In Notes, the
Repeater and Fuzzer TARGET, Decoder, JWT and Cookie, `↑` on the first line hands focus to the
strip with INS retained, and letters typed next run strip commands. That is the READ/INS
model the 2026-11-07 entry set aside, across six editors, and it wants its own decision.

### 2026-11-13: a hint is a claim, and a default method is a silent no

A third walk, this one checking the hint row against the keys it names, tab by tab.

- **A hint that falls through an `else` names the wrong row.** Project settings' proxy rows
  and the project picker's delete dialog both reached a default arm written for one case
  (`toggle lens`, the action menu's mnemonics). Each has its own arm now; a row that takes no
  key says so. Sitemap's `↵` on a folder reads `toggle`, because it folds an open one.
  The Evidence issue picker reads `↵ pick`: its title names the act and nothing is set.
- **A key is offered only where it is that key.** The Sequencer's empty card is on screen
  from the tab bar and the strip, where its `c` is the Global key that stops capture. Off the
  body the card says the key lives inside the pane and draws no chip for it. Not Intercept's
  `↓ c` route: this tab has a strip, so from the tab bar `↓` lands there and the `c` after it
  is still the Global one. Activity's empty feed names the Clear filters path from the
  registry instead of "space".
- **`reveal_session` is an empty default, and Repeater had not written one.** A jump to a
  Repeater session (an Activity row, a minimize notice) switched tabs and left whichever
  sub-tab was current. At the time, History jumps still opened the tab without opening the flow.
- **Preferences scrolls to the row, not its header.** A one-row section (Reset, Hotkeys,
  Tabs) reported its header as the focused row, so on a short card the row itself was below
  the fold and `↵` opened FACTORY RESET unseen.
- **The hotkey editor asks once before `esc` or a click outside discards**, as Preferences
  does. A rebind answers `✓ bound`, which read as saved.
- **Created is the `.id` sidecar's time**, not the folder's mtime, which moves on every
  open. The earlier of the two, since a legacy project's sidecar is backfilled later.

### 2026-11-13: a sample too small to judge is INCONCLUSIVE, and an exit code says which failure

Found by running `gori run` the way a script does.

- **`Sequencer::Stats::Rating::Inconclusive`, below `SMALL_SAMPLE` (20).** A column credits at
  most log2(n) bits, so with few tokens the sample size, not the token, set the grade: one token
  read `CRITICAL (effective entropy 0.0b · all tests passed)`. The old clamp to MODERATE only
  capped the top; it could not stop a small sample reading CRITICAL. A duplicate or a
  sequential run still rates CRITICAL ahead of it: nineteen ids in arrival order are a
  counter. Inconclusive sits off the ordinal scale, so code tests it by name. The TUI does
  not file it as an issue and posts it as info, not success.
- **An exit code tells failure apart from a negative result.** `fuzz --fail-if-no-matches`
  exits 1, not 3, when every send errored: a dead target is not "nothing matched". `cookie`
  exits 1 when the payload it printed did not decode.
- **A pasted header value is read as its token**, by `Jwt.locate` and `Cookie.locate`, in
  `gori run jwt`/`cookie` and every MCP JWT and cookie tool alike.
- **A safety cap is judged on the strict bound.** `Authorize::Plan#total_sends` now counts
  only identities that change a request, which is what the run reports; MCP's cap stays on
  `send_bound` (flows × identities), because the engine re-decides each send.

### 2026-11-13: found by using it cold (a palette, a paging field, three hints, a name bridge)

Four evaluators used each surface from its own help and hints alone, then the top claims were
reproduced. Refines the palette order of 2026-09-25 and the `readOnlyHint` entry above.

- **The way back to where an issue was filed waits for the `esc` that leaves it.** The one-shot
  ran before the detail's own keys, so the NOTES editor's `esc` (INS saves) returned to History
  and dropped the note. `IssuesView#esc_closes_detail?` gates it; working in the issue does
  not disarm it, but closing the detail does (`detail_opens`): reopened from the list later,
  the same issue's `esc` is the ordinary one.
- **A palette row that says the query drops the rows that only scatter it.** Group order is
  unchanged (the tab's rows, then Global's). `Registry.strong?`: a run of the title or id, the
  start of a keyword, or every word of a several-word query one of those. With no such row the
  scattered ones stay, since that is how an abbreviation is typed, and the cursor starts on
  the first row that is not `:danger` or `:wipe`. A keyword still ranks under a title word.
- **The palette prints a chord as every footer does** (`Hotkeys.display_label`). `Chord#label`
  stays `ctrl-r`: it is the settings keymap's spelling and round-trips through `Chord.parse`.
- **An offset-paged list names its own continuation: `next_offset`,** null when nothing
  follows. A running job's result rows keep it set with `has_more:false`, because rows held
  behind `rows_pending` join the end. `list_history` keeps its cursor (`next_before_id`).
- **A writer states a hint only when the answer is the safe one.** `open_world: false`,
  `destructive: false` and `idempotent: true` are opt-in on `@[Tool]`, and the macro refuses the
  other value, so an unclassified tool keeps the spec's default and can only over-warn.
  `destructive: false` is not given to a row that widens or changes what gori may send or
  where it dials (`add_scope_rule`, `add_host_override`, `create_oast_provider`,
  `create_extract_rule`), and CRUD on a rule kind that runs a command stays unstated.
- **`gori run` answers an MCP tool name with its own command,** derived from the `-h` rows and
  only ever a path that is listed there: no suggestion beats a wrong one, so a subcommand's
  unknown verb is answered only with that subcommand's own. The verb registry stays TUI-only.
- **A not-found under `--json` prints the object `send` prints** (`Run.failure_json`), coded
  `NOT_FOUND` as MCP codes it. Single-document readers only: a usage error stays a stderr line
  and an empty list stays `[]`.

### 2026-11-14: a label says what the thing does, in the width it has

The wording half of the usability round: strings agreed from a before/after mock-up, then
two of them cut to fit. No key, menu letter or verb id moved.

- **Capture off is said as `proxy stopped`.** `c` closes the listener (`Session#toggle_capture`),
  and "capture off" read as "recording paused" while the browser lost its proxy. The agreed
  longer sentence did not fit: with the key note and READ's note the toast has 59 columns on
  an 80×24 tab bar (`unbound_key_hint_spec`). The verb, the footer's `c capture` and the
  header's `● OFF` keep their word.
- **One on/off form for a header chip: `scope:on(N)` / `scope:off(N)`,** as `intercept:on(N)`.
  A bare `scope:N` said neither on nor off and read as a count; it was the shape the comment
  above `Runner.scope_chip` had recorded.
- **`^P palette` is the palette; `space cmds` is the tab's menu.** One label had named both.
  `Chrome.fit_hints` anchors its escape-hatch tail on either, and on the tab bar `q projects`
  is the head's last segment, so it is the one an 80-column row drops.
- **`Upstream proxy` labels the protocol row** in both settings panes: under Bind IP and Bind
  Port, "Proxy port" read as gori's own. `Verify upstream TLS` still means the origin; the
  field descriptions tell the two apart.
- **A bind row shows the stored value and, when they differ, `· this run: PORT (-p)`.** The
  flag is named only when a CLI flag is what moved it; a busy-port fallback gets no guess.
- **The Scope legend says only what is exactly true:** the lens filters lists and the sandbox
  refuses the rest. "MCP sends stay in scope" was left out, since `allow_unscoped` waives it.
- **A recurring action has one title.** Probe and Evidence say `Send to Repeater` as History,
  Sitemap, Issues, Fuzzer and Miner do; a setting has one label in Project settings,
  Preferences and the palette (`Capture body limit (MiB)`, `Host overrides`).

### 2026-11-14: the leftovers that needed no decision

The rest of the usability round, each in its no-regret form: no key, menu letter, default, exit
code or layout changed. An item whose only fix needed one of those was left open.

- **`?` lands on the tab's own row.** A tab without a Shortcuts section opened at the top of
  OTHER TABS, ten rows above its own (`HelpView::TAB_ROW`, matched exactly, guarded like
  `TAB_SECTION`). The Sequencer's body declines `?` by name, as it does `E`: it still swallows
  the other bare Global letters, which is a key change and stays open.
- **The capture toasts pair: `proxy stopped` / `proxy listening`.**
- **One rule for the bind note,** `Settings.bind_run_note`, read by Project settings and
  Preferences. Preferences takes the live address as a Proc, since saving Network re-binds the
  listener while the modal is open.
- **A form's `↵` hint is read off the predicate its key uses** (`FormOverlay#enter_commits?`,
  passed to `text_row_key`): `↵ next` on a row where Enter moves on, `↵ save` where it saves,
  so the two cannot drift. What Enter does did not change.
- **A hint is never drawn over the operator's bytes.** The Fuzzer's chain-less marker hint sat
  on the row beside the caret and covered the next template line; it is on the pane's bottom
  border now. A real chain keeps its tooltip, which exists to show concealed bytes.
- **The first hold is announced once.** With another tab up, a held request looked like a hung
  client. One toast, then none until Intercept is opened or turned off: an agent or the reaper
  can empty and refill the queue many times a second. It is raised after the tick's other
  notices so none of them takes the row from it.
- **`NOT_FOUND` under `--json` is for any NAMED id that does not exist,** a parent id or a
  resend's flow or session included. `cache-deception` stays out: a missing id there is a
  skipped row of the one array it prints.
- **A refusal that an argument's shape invites says why.** `fuzz_start`, `mine_start` and
  `sequence_start` without a `url` name the template's `Host` (scrubbed to one printable line)
  and say it carries no scheme; `send --format raw` names the `--record-history` route.


### 2026-11-14: round two — what a task run end to end turned up

Four evaluators finished one job each instead of touring a surface. Eight findings needed no
decision; the ones that did (a `/` typed on the tab bar, a Miner value list, Note–Issue links)
stay open.

- **A preview is recomputed once per batch of keys, not once per key.** A rule form rescanned
  recent flows on every character, so a 5,000-character paste held the screen for seconds. The
  run loop marks the modal's keys of one tick, or of one bracketed paste, as a batch
  (`Overlay#batching?`), and `FormOverlay#after_key` refreshes when it ends. The keys still take
  the per-key path, so the field holds exactly what typing builds and `takes_pasted?` still cuts
  at ↵. Typing refreshes on every key as before.
- **`↵ save` is a claim the form checks.** A form that cannot save says `↵ fix`; Enter there
  moves to the row that blocks it (`FormOverlay#blocking_row`) and says what it needs. Only
  Enter is intercepted: Space and a click on Save still reach the commit site and its guard.
- **A duplicate is a refusal on every surface, and a refusal under `--json` is an object.**
  `project scope add` keeps exit 1, as MCP's `add_scope_rule` keeps `INVALID_ARGUMENT`: the
  write did not happen. The object carries the row already there as `existing_id`, which is
  what a script that meant "make sure this exists" needs. A busy store under `--json` still
  prints nothing on stdout; that is the next sweep.
- **A negative result says what it could not see.** The Miner sends every name with a random
  value, so a switch that acts on one value answers like the baseline. A run that tested every
  name and found nothing says so once (`Miner::NOTHING_FOUND_NOTE`), on all three surfaces; a
  run that was stopped, ran out of budget or never got a baseline did not look and says
  nothing more.

### 2026-11-14: the filter key is the one the tab bar lets through

The 2026-09-12 rule stands: a body key pressed on the tab bar is answered with directions
(`‹d› — press ↵ to enter the list, then d delete flow`), never run, because the bar is
app-level focus and its bare keys are Sidebar → Global.

`/` is the exception. It is the only body key followed by free text, and refusing it left that
text to run as the bar's own keys: an evaluator's `/orders` flipped the scope lens on its `s`,
the digits of `/127.0.0.1` changed tab, and `/cdn` stops the proxy on its `c` (reproduced). The
directions were on screen; the hand had typed the query before the eye read them.

- **`/` on the bar is `/` one level down.** The Runner moves focus to where the tab's filter
  is and hands the same key event down (`Runner.filter_below`): the sub-tab strip where it
  draws a filter, else the body where its scope binds a `:filter` verb that is available.
  Nothing new is drawn; the screen reached is the one `↵` `/` reached, or `↵` `↓` `/` on a tab
  whose strip has no filter of its own (Probe, Target, OAST), where the list's is the only one.
- **Letting it through is safe where running a body key is not.** It opens an input row that
  `esc` closes and changes nothing; every other body key acts on a row the operator has not
  entered.
- **A tab with no filter is unchanged,** and so are `c`, `i`, `s` and the digits. Text typed
  on the bar of such a tab still runs as keys. So is a tab whose body would not take the key
  as a filter: a pane left in a text editor (a held Intercept message in INS) would type it,
  and the Miner's findings filter is a pane's own key, not the tab's (`mine.filter` declares
  no `:filter` intent), so one session's bar still answers with directions.
- **A cancelled filter leaves focus where the keys above leave it,** on the list or the strip:
  `esc` goes one level at a time.


### 2026-11-15: exiting requires successful editor writes or explicit discard (#1886)

`TabController#commit` reports whether the editor writes committed. A project exit collects every outcome, including inactive Repeater, Fuzzer, Miner and Sequencer sessions; failed writes leave their buffers and Project settings baselines intact. The shared `ExitGuard` keeps the project open and offers a danger confirmation naming the failed editors before discarding them. Jobs stop only after saving succeeds or that discard is accepted: Fuzzer teardown closes its temporary spool, so it cannot precede a save attempt the operator may cancel. The existing explicit Issues peer-conflict warning and READ-mode writeup policy remain in effect.

### 2026-11-16: a message stream is buffered against a clock as well as a ceiling (#1901)

Refines: [P6](#p6). Extends "a declared length is not a deadline" (2026-08-17) to HTTP/1.1.

With a body rule, a body extract rule or the response intercept live for a host, the two
transports disagreed about a body that is a stream of messages. HTTP/2 left NDJSON, Connect
and gRPC-Web streaming by type and never ran the rule, silently. HTTP/1.1 buffered them like
any chunked body, so one that ended was rewritten and one that did not reached the client
only after 16 MiB.

Making them agree by type alone would have taken a working rewrite away from HTTP/1.1, and
the measure here is whether testing stays accurate and unobstructed. So the decisions are:

- **HTTP/1.1 keeps buffering, with a wait.** `SpillBuffer` spills a chunked message stream
  that has not ended after `STREAM_BODY_WAIT` exactly as it spills one past the ceiling: the
  origin's head and bytes, unmodified, and an advisory. Five seconds, the number
  `H2::StreamGate::HOLD_WAIT_DEADLINE` already is, and a wall from the head for the same
  reason that one is: a feed that never pauses would never trip an idle timer.
- **Only the buffer and the hold change.** `relax_for_streaming_response` is asked of every
  response the proxy streams, and a relaxed response gives up keep-alive. Its list stays SSE
  and a chunked `multipart/x-mixed-replace`, so a host with no rule sees no difference and a
  chunked gRPC-Web unary call does not cost a connection.
- **On HTTP/2, a declared length makes NDJSON or a mixed-replace push a document.** It is
  owned and rewritten like any other body, which is what HTTP/1.1 does with one that is not
  chunked. gRPC-Web and Connect stay streaming whatever they declare: each message carries a
  length prefix and only native gRPC has a path that re-frames it (`run_grpc_rule`). SSE
  stays streaming under any framing, on both.
- **A skip is said, in the same words on both.** `H2::StreamGate#left_streaming?` and
  `ClientConn#stream_rule_note` write one sentence, and a release writes its own.
- **A release is an event, not the end of the copy.** A stream that never ends has no other
  moment, so the intercept notice and a head-scoped extract rule's binding happen as the
  buffer goes out (`SpillBuffer#release_after`), as they would on the streaming path.
- **One list.** `MediaType::MESSAGE_STREAMS`, asked by the body-rule and hold paths of both
  transports. `H2::Extract#copies_body?` keeps its narrower test on purpose: it copies frames
  as they pass and stalls nothing, so it still reads an NDJSON body that ends.

Not done, and known:

- HTTP/1.1 still runs a body rule over a gRPC-Web or Connect body as raw bytes when it ends
  in time, prefix included. That is what it did before, and the rule is the operator's.
- An HTTP/2 message stream with no declared length gets no wait: it streams and the rule
  does not run. Owning it against a clock means a third deadline in `StreamGate`.
- A chunked stream of a type outside the list (a JSON watch feed) still waits for the ceiling.
- The outcome is timing-dependent for a stream that ends near the wait, and a stream that
  ends later than it is no longer rewritten or held on HTTP/1.1. The advisory is what makes
  that legible, which is why it is not optional. The wait is a constant: a setting for it
  is the next step if five seconds turns out wrong for real streams.

### 2026-11-16: an extended CONNECT offer is withheld only because the operator said so (#1896)

Refines: [P4](#p4), [P7](#p7). #1896.

A WebSocket over HTTP/2 is captured, but per-message intercept and Match & Replace cannot run
on it (#492 step 5). Which transport a browser picks is the origin's choice, made by offering
SETTINGS_ENABLE_CONNECT_PROTOCOL, and the only lever was `network.http2 = "off"`, which takes
the whole connection to HTTP/1.1. `network.strip_extended_connect` withholds just the offer. It
is off by default for the reason `strip_alt_svc` is (2026-08-22): an h2 socket costs no capture
fidelity, so moving it is the operator's call. The decisions:

1. **One seam, on the origin's leg.** `Relay#next_frame` is the one place gori rewrites a
   stream-0 frame, before the head pipeline, the gates, the frame log and the assembler see it,
   so all of them hold the frame gori wrote. A SETTINGS frame is not flow-controlled and
   removing a 6-octet entry changes only its own length, so the #492 step 5 objection (a
   length-changing DATA rewrite deadlocks against the peer's window) does not apply.
2. **Every SETTINGS frame, and only a non-zero value.** An origin may offer in a later frame.
   An entry carrying 0 is the initial value and changes nothing, so it stays, and a malformed
   frame goes out as read for the client's own error handling (`H2::ConnectOffer`).
3. **A client that sends an extended CONNECT anyway is relayed, not refused.** RFC 9113 §8.5
   would allow a stream error, but the bytes a client chooses to send are the payload (P7); the
   only real client that gets here is a browser offered the parameter before the switch was
   thrown, and refusing would fail its every reconnect until that connection dies; and the flow
   already says what gori could not do, now naming the switch.
4. **Never in silence.** A SETTINGS frame has no flow. The record is the raw frame log, one
   `gori.log` line per origin, and an advisory on each HTTP/1.1 WebSocket upgrade to that origin
   while the switch is on (`Settings.extended_connect_withheld?`).
5. **From the next connection.** gori sends no GOAWAY to recycle a connection, and RFC 8441 §3
   forbids sending 0 after 1, so there is no retraction inside one.
6. **Every extended CONNECT protocol goes, not only `websocket`.** The parameter is one bit for
   all of them, so `connect-udp` and `connect-ip` are withheld too.


### 2026-11-16: a dictionary offer is stripped, not a dictionary decoded (#1898)

Refines: [P4](#p4), [P7](#p7). #1898.

Compression Dictionary Transport (RFC 9842) lets a client name a dictionary it holds
(`Available-Dictionary`, `Dictionary-ID`) and get back `Content-Encoding: dcb` or `dcz`, a body
only that dictionary decodes. gori captured those bodies byte-exact and could read none of them,
so the detail view, the passive probe, extract rules and body rules all saw compressed bytes.
`network.strip_available_dictionary` removes the offer before the request leaves. It is off by
default for the reason `strip_alt_svc` is (2026-08-22): an opaque body costs no capture
fidelity, and what the switch costs (larger responses, and on HTTP/2 the request direction's
HPACK passthrough) is the operator's to spend. The decisions:

1. **A strip, not a decoder.** The dictionary is the body of an earlier response, possibly from
   before the capture or another session. Decoding would carry cross-flow, cross-session state
   for a derived view, and would still fail for a dictionary the browser cached before gori was
   in the path.
2. **Whole fields only; `Accept-Encoding` is untouched.** An origin cannot produce `dcb`/`dcz`
   without the hash the removed field carried, so the tokens left behind do nothing. Rewriting
   part of a field-value would put gori's spelling of a client-chosen field on the wire, which
   `AltSvc.strip_h3` already refuses: the field goes whole or stays whole.
3. **Before Match & Replace, and the advisory is decided from the head actually sent.** A head
   rule may put a field back for one host. The flow then names only the fields still gone, on
   both transports, so it never claims a removal the wire contradicts. An intercept edit lands
   later and is not reflected, as for the `Alt-Svc` kept-notice.
4. **On HTTP/2 the latch is the request direction's.** Removing a field re-encodes that request
   block, and HPACK makes that one-way for the rest of the connection (`HeadRewrite`'s class
   comment). Only a head carrying `:method` is stripped, so a trailer cannot close the latch.
   Every production relay runs the request pipeline because `Session` always wires an
   Interceptor (`Relay#gates`).
5. **Proxy path only.** A Repeater, Fuzzer or Miner send goes out with the operator's bytes
   (P7), so a replay of a captured request that carries the field can still get a `dcb` answer.
6. **The decode note names the cause with the switch in either position.** A `dcb`/`dcz` body's
   note says it needs the client's dictionary and names the setting. It is static, because the
   note is a view of a stored flow that may predate any setting, and it keeps the
   `compressed: ` prefix `ContentDecode.decode_failed?` reads.

On HTTP/1.1 the advisory rides on the request record (`ClientConn#capture_request`), so a
request recorded without a response from the origin (dial failure, sandbox block, framing
reject, intercept drop) carries it too. A response that writes its own advisory replaces the
request's (`Store#update_one`), so `response_advisory` repeats the sentence there; it never
writes one on its own account, which would erase a request-side body-rule advisory.

### 2026-11-16: an HTTP/1.1 response write carries the request's advisory (#1905)

`Store#update_one` writes `advisory = COALESCE(?, advisory)`, so a response record that carries
an advisory replaces what the request record wrote. On HTTP/1.1 that erased every request-side
sentence, a skipped body rule included, whenever the response had one of its own. HTTP/2 was
never affected: `Assembler#advisory_of` hands the accumulated set to both writes.

`ClientConn#capture_request` now remembers the advisory it recorded and
`ClientConn#capture_response` puts it in front of a non-nil response advisory. Those two are
the funnels every record site on the connection uses, including the ones that never call
`response_advisory`. A nil response advisory stays nil and leaves the column alone.

This supersedes the last paragraph of the #1898 entry above: `response_advisory` no longer
repeats the dictionary sentence. The store is unchanged, because appending there would
duplicate on HTTP/2.


### 2026-11-16: sending-side WebSocket compression is an explicit independent-message profile

Refines: P4, P6, P7. Issue #1897.

Scripted Repeater and Fuzzer sends may offer `permessage-deflate` with both no-context-takeover parameters. The server must accept `server_no_context_takeover`; omitting `client_no_context_takeover` is allowed because the client can still reset its compressor per message. Unsupported negotiation is reported with the answered handshake retained, never accepted with guessed state. A declined offer sends plain messages.

Only plain TEXT/BINARY messages are automatically compressed. Explicit frame shapes, including explicitly zero RSV bits, retain operator bytes. Transcript payloads are derived decoded views with wire RSV1 and compressed octets retained on the engine message. Inflation consumes the existing session receive-byte budget and has a per-message DEFLATE-stream work cap; it cannot turn a small reply into unbounded memory or empty-block work. This does not enable extensions on the proxy or persistent-session paths. The TUI Repeater exposes the per-tab scripted option; the TUI Fuzzer has no framed WebSocket script editor, while CLI and MCP use the shared Fuzzer plan.

### 2026-11-17 — Bound capture analysis keeps its catalogue small (#1916)

`@analysis` serves five capture readers and requires a project bound at startup. Unlike the
interactive profiles, it has no project movers or operator mailbox: a headless, fixed-capture
question should not pay those round-trips. Existing profiles keep their recovery workflow.
`list_history.fields` removes only opt-in metadata before the reply budget is applied; identity,
state, provenance, advisories, errors and requested columns always remain. New non-metadata
fields remain by default too, so a future advisory cannot disappear from a projected row.

### 2026-11-17: a project description is delivered at bind and informs without gating (#1911)

MCP `switch_project` and auto-binding `create_project` deliver up to 2,000 characters of the
bound project's description; `project_info` returns the full text through the same UTF-8-safe
emitter. A fixed note calls it engagement guidance from whoever set the project up, never an
authorization: scope, the Sandbox and server permissions remain the send gates. The handshake
points at `project_info` only when a description exists and that tool is advertised, without
caching the description itself. No author tracking or enforcement is inferred from free text.

### 2026-11-17: an LLM or MCP target is tested with the workbenches it already had (#1912)

Refines: P6, P7. gori reads LLM API calls and MCP traffic (`LlmCall`, `JsonRpc`); these are the
first steps toward testing such a target. None of them calls a model, and none touches the
bytes on the proxy path.

- **`llm:` reads the request only.** It is `rpc:`'s shape: a body regex at query time, no
  capture-time parse, no column (P6). `LlmCall` reads the reply to tell an embeddings request
  from a Responses call; the term does not, because a compressed reply would then hide a real
  call from a finder, and that is the worse miss. A value that is not a flag is a substring of
  the model name, the way `rewritten:` takes a flag or a rule.
- **The Fuzzer's regex reads a streamed reply automatically, and in addition.** A matcher
  dimension would have asked the operator to know, per target, that the reply streams, on three
  surfaces. The regex is put to the body and then to the reassembled reply on its own, so a
  pattern that matched the body before still does, an end anchor included. The reply is the
  model's bytes: tool-call arguments are not re-indented and no heading is added. Extractors
  read the body only. Only an event-stream response pays: 42 ns for the check elsewhere, about
  0.9 ms for a 400-delta stream (`bench/fuzz_llm_stream_bench.cr`). A reply that did not stream
  is not parsed; the issue kept that off the per-result path (P6), so its text is matched
  JSON-escaped, as it arrived.
- **A hit rate needed no code.** A null-payload sweep with a matcher already reports matched
  against sent on every surface. The guide says so.
- **A poisoned tool description is a third signal of `llm_prompt_injection`, not a rule.** It
  fires only inside a body carrying `inputSchema`, on text that hides itself from the user. A
  description naming another tool to call first, or one that says to ask the user or to keep a
  secret from them, is how honest servers write, so none of those is a signal. A definition
  that CHANGED between two captures needs state across flows that a passive rule does not have
  (`Probe::Passive::Context` is one flow); it is not built.
- **The transcript is a copy format, not part of the pane.** `LlmCall.transcript` is built for
  the copy menu or an export, so the pane's `from_flow` carries no message text on the History
  fiber. MCP gets no twin: `get_flow` already returns the body and the `llm` projection.

### 2026-11-17: an MCP session is a slot's refresh steps, and a repeat needs no position (#1912)

Refines: the 2026-09-25 refresh entry (#1233), #1350 and the entry above. Replaying a stateful
MCP call end to end left a list of gaps. Read against the log, most were decisions already
made, one was a bug, and one was friction worth removing.

- **The handshake is refresh steps, not a macro.** `initialize` mints the session, so it must
  not carry the one it replaces: that is #1233's refresh step (no overlay), not #1350's macro
  step (sent as the slot, on purpose, for a CSRF page that needs the session). A macro step
  keeps its overlay.
- **A `404` still starts nothing.** A dead `Mcp-Session-Id` is the same case as an expired
  token, and #1233's reasons hold unchanged: a retried row stands for two requests, and in
  Authorize the status is the verdict. `ttl=` set under the server's idle timeout is the answer.
- **An extract rule's condition reads the response on a deliberate send too.** The docs said
  `header:` and `body:` work in an extract-rule condition, and on the proxy path they did.
  `Bindings#observe` built its subject without the response it was holding, so the same rule
  never fired on a Repeater send, a refresh step or a macro step. A rule conditioned on
  `header:mcp-session-id` is what makes the handshake quiet on every other response.
- **Null sets alone need no position.** A null payload fills nothing, so the position was a
  throwaway header that changed the request it was meant to repeat. `Plan.build` now admits no
  position when every set is null, and the generator sends the request as it stands once per
  value of set 1, in any mode. Whatever would be dropped without a word is still refused with
  no position: another kind of set, a processor (it turns a null into a payload), and a mark or
  `--auto` that made no position. Auto-calibration is refused on such a run, since it samples
  a position and would otherwise switch itself off unsaid.
- **A changed tool definition is a comparison, not a rule.** `get_flow` and
  `gori run show --json` already carry the `tools/list` reply as indented JSON under
  `json_rpc`, whether it arrived as one body or a stream, so two captures diff with the
  operator's own tools. A passive rule would need state across flows for a check the operator
  runs on demand. The playbook has the two lines.
- **Left as they are:** `gori run` repeats the handshake per process (bindings are per
  process, #1233); a captured `Mcp-Session-Id` is copied by `session from-request`; a tool is
  found by name with `rpc:tools/call req.body:NAME`.


### 2026-11-17 — A prepared Fuzzer tab is data, not permission to send (#1910)

The 2026-10-11 decision that an agent may author steps but not arm them also applies to
a workbench: MCP `create_fuzzer` and `gori run fuzz create` validate a plan and persist a tab,
then discard the engine. They never run calibration, binding replays, macro steps or a sweep.
Preparation has no scope refusal; an operator's later run uses the current interactive
Outbound gate, including sandbox and excludes. MCP preparation belongs to `write`, and any
exec chain still passes the run's `exec` off/ask gate before validation evaluates payloads.

`Fuzz::SessionConfig` owns the persisted JSON for all three surfaces. Existing rows retain
their fields, defaults and serialized bytes. Prepared tabs add normalized `plan_options` for
processors, authored marking instructions, WebSocket frames and transport knobs. The TUI
restores these into the same `Plan.build` path and exposes them under Advanced's Options
(JSON); malformed or unknown options remain stored and refuse execution. Captured provenance
is persisted explicitly, including a capture seeded through a Repeater, and fractional
timeouts survive both persistence and Advanced edits. A prepared capture retains its wire
head endings, matching the authoring plan; the legacy TUI editor still owns newline promotion
for manually seeded tabs. Operator request and payload bytes
are not masked in storage; MCP masks its receipt. Binary payloads and frames use base64.

Project-derived payload values and merged presets are frozen at preparation, while lazy
generated sets remain lazy and file references retain their resolved absolute paths. A
scripted frame containing an exec chain joins the archive's existing executable-content
disclosure. Preparation creates the normal agent-action notification; it adds neither an
agent stamp nor an automatic run. Miner and Sequencer preparation remain separate decisions.


### 2026-11-18: project exits disclose temporary work (#1925)

Refines: [P4](#p4). JWT, Cookie and Comparer sessions remain in memory only. Leaving a project or quitting with nonempty temporary sessions requires a danger confirmation naming each tool and its session count, including inactive sessions and recoverable editor history. Blank sessions add no warning. The quit chord and palette share this policy even when the general quit-confirm preference is off; confirming still saves persistent editors before teardown, and declining leaves temporary work available to copy.

### 2026-11-19: result links resolve before changing tabs (#1927)

Extends the 2026-11-13 result-jump correction. A Notifications or Activity link carrying
an ID opens that session or History flow. If the target is gone, the current screen and
selection stay in place and show why. Discover results live in memory, so their IDs must
identify a run across windows and avoid the range used by old per-window counters in Activity.

### 2026-11-19: flow searches keep their selection and filter before limiting results

Refines [P4](#p4) and [P6](#p6). The Comparer and entity-link flow pickers match literal words
against method, host, path and status in the Store. They search before applying their existing
2,000- and 500-row display limits and say when more rows matched. Debounced, cancellable reads
keep the picker and capture responsive. The current filter must have a result before Enter can
pick one.

The project picker's cross-project search checks that the card fits before accepting a result.
Opening a hit stops the scan and retains its query, results and cursor for the return trip.
Typing a new query uses the current project roster.

### 2026-11-19: drafts survive READ navigation and overlapping note edits

An Issues writeup can be dirty in READ after the mode badge was clicked. A detail change returns
to INS so the operator can save or discard the draft. An exit with a READ draft uses the existing
unsaved-edits confirmation. Switching the tab alone retains the draft in memory.
The exit guard also checks for a peer edit when the operator confirms leaving, since a peer
can write while the initial confirmation is open.

Notes checks the edited note's baseline inside the Store write transaction. When that note was
changed or deleted by a peer, save the local version under a fresh id and notify the operator.
Links stay associated with their original note id. Closing a note that has links asks for
confirmation even when its text is blank.

### 2026-11-19: the smuggling detector reaches CL.0 and the HTTP/2 downgrade classes (#1931)

Extends the active request-smuggling rule (`probe/active/request_smuggling.cr`) past CL.TE/TE.CL/TE.TE.
The timing model — one framing tier blocks on an incomplete body the other considered complete, measured
against a fast, reproducible baseline — is the backbone, and each new class is placed by whether it fits it.

**H2.CL / H2.TE** fit it exactly, on the transport boundary. An h2 wire frames by DATA/END_STREAM and ignores
(or, per RFC 9113 §8.1.1/§8.2.2, rejects) a `Content-Length` or `Transfer-Encoding` header, so a pure-h2
origin answers fast; a front-end that downgrades to HTTP/1.1 forwards that header to a back-end that blocks
on the body the frame never carried. So an h2 flow is no longer declined — it is probed with H2.CL/H2.TE over
the sender's existing h2 path (`Fuzz::Sender`'s `http2` flag → `H2Engine.send`), which carries the smuggled
header verbatim and never re-syncs the length (P7 — the mismatch is the payload). A flow is probed with
exactly one variant set, chosen by its transport; the dedup key gains an `h1`/`h2` tag because ALPN can serve
both at one host:port. There is no differential confirm over h2: a same-socket poison needs h1 keep-alive, and
the h2 engine dials each member fresh.

**CL.0 does not fit the timing model and is differential-only.** A `Content-Length` a single server honours
blocks identically whether or not a front/back split exists, so a hang cannot tell CL.0 apart from an ordinary
incomplete body — unlike CL.TE/TE.CL, whose header *conflict* a conformant single server rejects fast. CL.0
therefore rides the aggressive+unsafe differential pipeline as a second same-socket `[smuggle, benign]` pair
(a complete POST whose Content-Length body is a self-attributed smuggled GET) and surfaces only as a confirmed
poison (Critical), never as a High timing lead. Its smuggle carries no framing conflict, so gori's codec
passes it through verbatim rather than rejecting it — which is why the h1 self-validation guards only the
conflict crafts, and a separate h2 self-check confirms the smuggled header survives h2 encoding.

The safety posture is unchanged: off by default, `allow_unsafe` required to plan at all, the front-end
pre-filter gates the intrusive probe, and the complete-prefix differential stays behind aggressive+unsafe. A
variant that is not safely sendable on a flow's transport is simply not offered for it — never a false clean.

### 2026-11-19: esc neither discards nor saves an edit without saying so (#1938)

Three places answered `esc` with something the operator had not asked for. A rule form or the issue form
closed over a filled-in edit; the Project settings card saved and applied the edit, a bind port included;
and a TARGET left in INS kept typing into the URL on the next visit.

- **A form asks once.** `DiscardGuard` (the hotkey editor's rule, now shared by `FormOverlay` and
  `IssueForm`): an untouched form closes on one `esc`, a changed one says `not saved yet — esc again
  discards`, and any other key withdraws the question. A click outside the card asks the same question
  (#1941). A pasted `esc` is neither the question nor its answer.
- **`esc` always gets out.** A modal may refuse the first `esc` (the Fuzzer payload card over a bound that is
  not a number), never the second: the runner yields ^C/^D to a modal on that premise (#1941).
- **Project settings cancels.** `esc` drops every unapplied edit in the card back to what is stored, pin
  state included, and nothing is rebound. `↵`, moving off the card, Tab and a click out still apply, as before.
- **INS is per visit.** A Repeater or Fuzzer TARGET returns to READ when focus leaves it by any route, which
  is the READ-on-entry rule (2026-11-07) applied to the way out. While it is in INS it takes the line keys
  (`LineEdit.action`) ahead of the tab's chords, as every `/` bar does (#1379).

Not done: a Fuzzer RESULTS filter on `/`. It collides with the strip filter behind `T` under the helix and vim
keysets, and R1 allows that only by an allowlist entry, which a new verb does not get to add for itself.

### 2026-11-19: a Find jump pans to its match only on a line it can pan cheaply (#1941)

With wrap off, a ^F jump seats the match mid-pane (`Wrap.find_xscroll`), so the whole match and context on
both sides are in view; caret-follow alone left a forward step's match on the right edge. Panning is O(column)
today — `Wrap.row_col` walks the line from char 0 and every frame's `Highlight.slice_left` re-walks the columns
scrolled off — so on a line longer than `Wrap::FIND_PAN_MAX_CHARS` (50,000 chars; a release-build step is about
20 ms there on a non-ASCII line, 610 ms at 1.6 M) the jump lands on the line start, as before #1938: the match
is counted and its line reached. The ceiling goes away once both walks resume from a checkpoint the way wrap
mode does with `ClusterMarks`.

### 2026-11-20: an installed MCP entry defaults to `@recon`

Refines: 2026-09-23 ("the full catalogue stays the default"). `gori mcp --install-*` with no
`--tools` writes `--tools=@recon` (`MCP::Install::DEFAULT_TOOLS`): every agent session pays the
whole catalogue's schemas before its first question, `@recon` is about a fifth of them, and the
common installed agent reads, maps and replays rather than driving the workbench. A hand-run `gori mcp`
still serves everything, so an agent never meets a narrower server it was not installed with, and
existing entries change only on reinstall. The install prints one line naming the profile and
`--tools='*'`, the spelling that installs every tool. `gori mcp` checks the default spec before it
writes, like a typed one, so `--read-only`, `--pin-project` and `--no-project` with the default all
start; `@recon` keeps both project pickers, and read tools belong to no Preferences group.

### 2026-11-20: a project opened over its retention cap says so, and still opens (#1943)

Opening a project holding more flows than `retention.max_flows` (a cap lowered later, a `0` capture, an archive
import) used to be told only by the sweep's gori.log line, after the rows were gone. The opening surface now says
how many flows are over the cap, once, at open: `Session#over_retention_on_open` (one `COUNT(*)` on the smallest
covering index, skipped with no cap), carried like `orphaned_on_open` to the TUI's toast and notification ring and
to `gori run capture`'s stderr. Nothing has been deleted by then, since the sweep is chunked (#1942), so the line
names the cap and says to raise it and reopen. The cap is read only at open.

Not done: a confirmation before opening, or any change to what retention keeps. The cap is the operator's own
setting, and a dialog would put a question in front of every open of a large project.

### 2026-11-20: race, timing and minimize take `background:true` (#1944)

Refines: "Tools run one at a time". `race_requests`, `timing_requests` and `minimize_repeater` are one call
per run, so a 250-send minimize or a long timing run held every other call (a read, a stop) behind it, and
nothing could cancel it but the client's own `notifications/cancelled`. With `background:true` the call runs
every refusal and gate as before, then answers a `bg_*` `job_id` and runs the rest on its own fiber. `get_job`
returns the synchronous call's own Result once the run ends, and `stop_job` is the cancel: the run polls it
where the synchronous call polls the cancel predicate (a race already on the wire finishes). A stopped run's
Result adds `incomplete_reason:"stopped"`, the field the other job kinds use, so a cut-short timing sample is
not read as a full verdict; a finished run's is unchanged. No
`*_start/_status/_stop` tools were added; the three declare `requires: get_job, stop_job` instead. The
synchronous default is unchanged, and a running background call blocks a project switch like any job.

### 2026-11-20: the regex budget is thread CPU time, not wall time (#1944)

Refines: 2026-10-11 ("operator- and agent-authored regexes are budgeted by time"). The budget,
50 ms plus 50 ms per MiB, now counts the CPU the thread spends. On a loaded host the OS kept
the thread off the CPU long enough to use up a wall-clock budget, so a trivial pattern on a
sub-KB subject was "treated as not matching" and `llm:` / `body~` listings dropped real
matches with only a gori.log line to show for it. The callout still reads the cheap wall clock
on its stride. A thread cannot spend CPU faster than the wall moves, so the thread CPU clock
is read only after the wall deadline passes. If the budget is not spent yet, the wall deadline
moves to the soonest instant it could be. Arming reuses a CPU reading under 1 ms old, which can
overcharge by less than that. It cannot undercharge. The clock is `CLOCK_THREAD_CPUTIME_ID` on
Linux and macOS and `GetThreadTimes` on Windows, which advances at the scheduler tick, so a trip
there can come one tick (~15.6 ms) late. Elsewhere the wall decides alone, as before.

The ReDoS bound is the same in CPU time, so an uncontended trip is unchanged. On a contended host
the wall time until a trip grows with the thread's lost share. CPU another fiber spends inside
an armed block still counts, as before, so blocks stay free of yields. A slower core (macOS
background QoS on efficiency cores) is real CPU and still trips a long legitimate Replace.

### 2026-11-20: OAST callbacks show the local time History shows (#1944)

The callbacks list has a `TIME` cell and the detail's meta line reads the same local `MM-DD HH:MM:SS`
(`LocalTime::LIST`, History's TIME column), where the detail printed UTC RFC 3339 and the list printed no time
at all, so matching a callback to the send that caused it took timezone arithmetic. TIME sits left of PROVIDER
and is served only from what the widest DESTINATION does not need: it is the first cell to go on a narrow pane,
and an 80-column pane keeps the destination width it had. Evidence keeps RFC 3339 (the issue notes'
`received:` line), and History's relative-time preference does not apply here.

### 2026-11-20: under `--json`, a bare `notes <n>` that is also another note's id is refused (#1944)

`gori run notes <n>` and `notes update|append|delete <n>` read `<n>` as a 1-based list position, the number the listing and
the TUI show, while `--json` prints each note's stable `id` first and every other `gori run` delete takes an id.
A script passing that id read or changed whichever note sat at the position. Under `--json`, the script contract,
`resolve_note_index` now refuses a bare `<n>` that is ALSO the id of a note at a different position, naming both
readings and the two explicit spellings, `--position N` and `--id N`. Without `--json` a bare `<n>` stays the
position, ambiguous or not: notes made from the CLI or MCP get sequential ids, so after one delete nearly every
position is another note's id, and refusing there punished the person typing the number they see, who is who
positions exist for. Their reply already names the note it touched. Past the end, either way, the not-found adds
"id N is note #k".

### 2026-11-20: the `gori run` commands that can sweep say a project is over the retention cap (#1944)

Refines the #1943 entry above. `CLI::Run.open_store` passes `Settings.retention_flows` on every writable open,
but the Store sweeps only after `Store::PRUNE_INTERVAL` (500) inserts within one process, so the commands that
can trim an over-cap project are the ones that add that many flows in one run: `import`, `discover` (unless
`--no-store`) and `fuzz --record-history`. Only gori.log recorded it. Those now say it once per process on
stderr, never on a `--json` stdout, through `CLI::Run.say_over_retention` and `App.over_retention_line`, the
sentence `gori run capture` prints, with "as flows are added" for "as capture runs" and no "stop". A `send`
(one flow, even `--record-history`, even in a loop of processes), `notes create`, or a read that opens writable
(`history --view`, a `body:` query) says nothing: it would warn of a deletion that never comes in that process.
A read-only open passes no cap and says nothing.

### 2026-11-20: cache-deception refuses missing flow ids before replay

Refines 2026-11-14 ("`NOT_FOUND` under `--json`"). A missing id is a bad selection, not an empty
cache result. `gori run cache-deception` validates every named flow before the first send; one
missing id refuses the whole run with `NOT_FOUND` in JSON mode. A present flow that cannot be
replayed still remains a per-flow skip or failure, so one bad backend does not hide later results.

### 2026-11-20: JWT wordlist cracking shares Cookie's cooperative search (#1946)

`Jwt.crack` parses a signed HS256/HS384/HS512 token once and searches literal inline or lazy
wordlist candidates offline. `SecretCrack` owns the first-match loop shared with Cookie: it
yields every 4,096 candidates or after 10 ms, checked between candidates, because a large JWT
makes even a short candidate stride expensive. Results count only signatures actually tried.
Both MCP crack tools poll cancellation between candidates and free the server for the next
call; like every cancelled request, they get no response. `stopped` stays internal to the
engine, outside CLI/MCP JSON. File and saved-name resolution remains in `Fuzz::WordlistFile`.

CLI `--crack` and MCP `jwt_crack` expose this separately from verification and attack payload
generation. It is pure read-only compute outside `@recon`. The TUI is intentionally deferred:
JWT's SECRET belongs to ENCODE, while Cookie's crack gesture operates on DECODE's visible
input and SECRET; adding that gesture honestly would need a layout decision.

### 2026-11-20: the smuggling detector reaches 0.CL via the Expect timing probe (#1945)

Extends the smuggling rule (`probe/active/request_smuggling.cr`) past the #1931 set with the
`Expect: 100-continue` desync from the 2025 research (PortSwigger, *HTTP/1.1 Must Die*; HTTP Request
Smuggler v3). The #1931 backbone decides it: the timing model is the spine, and a class is admitted
only if a *conformant single server produces a different observation than a front/back split* — the
test that made CL.0 differential-only.

**0.CL-by-Expect fits the timing backbone, so it ships as a High timing lead.** The research's
headline finding is that "simply sending a valid `Expect` header causes a 0.CL desync on numerous
servers": a front-end that forwards the request but withholds the body (waiting for a `100 Continue`
the back-end already consumed, or vice versa) deadlocks, while the back-end reads the body as the next
request. gori crafts a **complete, cleanly-framed** POST — `Content-Length: 1`, a one-byte body —
carrying `Expect: 100-continue` (and an obfuscated `Expect: y 100-continue`, which a front-end may pass
through un-normalised). A conformant *single* server has every byte and answers fast, whether it sends
an interim `100 Continue` first (skipped by `Repeater::Engine.read_response`'s 1xx loop) or ignores the
header — so it is not flagged; only a split that withholds the body hangs past the threshold, measured
2/2 against an **exact control**: the byte-for-byte same complete POST *without* the `Expect` header
(`expect_control`, at `EXPECT_CONTROL_IDX`). The leads are offered only when that control answered fast,
ok and complete, so a target merely slow on a body-bearing POST to `/` (an app, WAF or tarpit that
treats bodies differently) cannot read as a desync — the control, not the CL:0 baseline, is what makes
"only `Expect` can explain the hang" literally true. This clears the backbone test precisely because the
body is complete: unlike a withheld-body probe (which a single server honouring the `Content-Length`
would block on identically — the CL.0 problem), a hang here can only come from a tier that did not pass
the body on. It rests on gori writing the whole request body up front and never waiting for a `100`
itself (`Repeater::Engine.exchange`; P7 — the `Expect` bytes are the payload, not a client handshake),
and on the reader skipping interim 1xx. Two timing variants join `H1_VARIANTS`
(`request_smuggling_expect`, `request_smuggling_expect_obf`); the control and the `DIFF_*`/`CL0_*`
pipeline offsets are derived from `H1_VARIANTS.size`, so they shift with them. A self-check
(`expect_sendable?`) is the *inverse* of the CL/TE one — the Expect craft must **not** be framing-rejected
(it is sent verbatim) and must still carry the `Expect` header — and it is ANDed into the shared
`crafts_valid?`, so a codec that later stripped or rejected `Expect` makes the **whole h1 probe set**
decline (NO-OP), not the Expect variants alone. Severity is High and the lead never borrows the CL.TE
differential's confirm: an Expect hang proves a desync primitive, not an exploited poison, so its
evidence never says "differential confirmed".

One **residual false positive** survives the control and is deliberately accepted at this severity: a
front-end that waits past the threshold for an upstream `100 Continue` and then forwards the body anyway
is slow-*on-Expect*, not desynced, so its slowness is absent from the no-Expect control and `hung?`
cannot tell a late-but-arriving response from a true deadlock. Such a target can raise the High lead. The
evidence line reports a timing desync *primitive to verify*, never a confirmed or exploitable poison,
which is why it is High (a lead) rather than Critical (a confirmed differential).

**Declined, and why — so the question is not re-opened without new evidence.** A *standalone* 0.CL
(plain visible `Content-Length`, no `Expect`) is not added: the front-end sees the header, so there is
no 0.CL to detect; reaching it needs something that hides the length from the front-end — the
visible/hidden (V-H / H-V) parser-discrepancy scan, a different detection shape (header-spelling fuzz +
response diff) that is out of scope and belongs in its own issue — and the research's *reliable* 0.CL
confirmation then needs a target-specific early-response gadget plus a double desync, which gori's
synthetic `POST /` probe does not do and whose doubled connection state is a worse neighbour risk than a
single prefix. An `Expect`-prefixed **differential** (the existing `CL.0`/`CL.TE` smuggle with an
`Expect` prefix, for the Netlify-style CL.0-by-Expect case) is sound by construction (it fires only on a
confirmed poison) but is also deferred: its added coverage over the plain differential is entirely
target-dependent (only where `Expect` flips a framing the plain smuggle does not), nothing here can
demonstrate it without live targets, and on an Expect-induced *deadlock* the smuggle POST itself hangs so
its own confirm never arrives. It is a future issue, to be built against real evidence inside the
unchanged aggressive+unsafe differential gate.

The safety posture is unchanged: off by default, `allow_unsafe` required to plan at all, the front-end
pre-filter still gates the probe, the complete-prefix differential stays behind aggressive+unsafe, and
a variant not safely sendable on a flow's transport is not offered. The Expect probe is a self-damaging
timing probe on gori's own fresh socket (it rides `followups`), so it smuggles nothing into a
neighbour's request.

### 2026-11-22: `gori mcp` can record its own use, opt-in, and never a value

Refines: [P0](#p0), [P4](#p4).

Every MCP decision so far rested on made-up evidence: evaluator agents, the `eval/` tasks, an
audit round. Nothing recorded what an attached agent actually does. The project `events` feed
logs only the calls that send or write (`Tools#log_agent_action`), a `--read-only` server
cannot write it, and it is pruned; the presence marker is gone when the process is. So a read
call, an error code, a reply's size and a session that never called a tool left no trace.

`MCP::UsageLog` is that trace, and it is **off by default** (`mcp.usage_log`). The operator
chose opt-in over the recommended default-on: a security tool that starts keeping a file
about its use, unasked, has changed what it is, and the price of that choice — less evidence,
only from people who looked for the switch — is accepted. A server with it on says so on
stderr at start.

**What a line may hold is the design.** The summary has to be safe to paste into a public
issue, so a line carries text gori itself wrote: a tool's name, the NAMES of the declared
arguments that were passed, the outcome code, the declared argument an error blamed, the
reply's size (`result.text`, what the model reads) and the duration. Never a value, a reply,
a host, a URL or a project's name. Three peer-chosen strings are cleaned and capped before
they land: the client's name and version, and a tool name that does not exist, which is
reduced to `[a-z0-9_]` and 64 characters. The session line adds what decided the catalogue,
all of it the operator's or gori's own words: the `--tools` spec, `--read-only` and the
permission groups switched off, without which "advertised and never called" cannot be
computed. A failed send's code is read back out of the envelope gori answered with, and kept
only when it has a code's shape. An argument name the tool does not declare is the
model's free text, so it is counted and not written — which is also why the `field` of an
unknown-argument refusal is dropped (it is the caller's own spelling) while the `field` of
any other error is kept only when the tool declares it.

**One global file, not one per project.** `$GORI_HOME/mcp-usage.jsonl`, append-only, opened
and closed per line, rotated to `.1` past 4 MB under a sidecar lock that is never waited
for (the size is asked before every line, so a session that runs for days is bounded too). Beside the project
database it would have needed the archive, delete and prune paths to learn about it and
would have named a project by where it sat. Per-call JSONL rather than counters flushed at
exit, because a client that kills the server skips the exit and because the SEQUENCE is the
finding — an agent re-sending an argument it had spelled correctly is visible only in order.

**The hook is the transport, not `Tools#call`.** `gori run` reaches the same tools layer, and
only `Server#handle_tools_call` knows whether an answer left. A real tool the `--tools`
filter withheld is recorded as `NOT_SERVED`, apart from an invented name, though both are
the same -32602 on the wire: "the profile hid a tool the agent wanted" is the finding that
decides a profile's contents. A request cancelled before the worker reached it ran nothing
and records nothing.

**One reader, on one surface.** `gori mcp --usage [--since] [--json]` prints the summary and
starts no server. It is not an MCP tool (an agent does not need it, and it would cost
catalogue bytes in every session) and not a TUI readout yet: a Preferences row and a call
count in the Agents card are a layout decision that has not been made, so the setting is a
`settings.json` key for now, like `listeners`.

### 2026-11-22: the usage log gets its Preferences row; "Agent messaging" becomes "MCP server"

Refines: 2026-11-22, "`gori mcp` can record its own use, opt-in, and never a value".

The row that entry left undecided is in: Preferences › AI now has **Usage log** under
**Channel delivery**, and the section that holds them is renamed from "Agent messaging" to
"MCP server". One section, not a third beside "MCP permissions": the section already was
the `mcp` object of `settings.json`, one row per key, and a second section over the same
object would have been two one-row sections and three more lines for the same two switches.
Nothing forced it — a section resets and saves only its own rows, so either shape works; this
one is the smaller. The old name covered only the first row once the second joined it; it
stays a palette keyword. The row's hint says what is never written before it says how to read the
file. A call count in the Agents card is still not built.

### 2026-11-23: a response a lenient client frames shorter than gori is framed as that client frames it

Refines Invariant 1's response rule (`framing_ambiguous?`): still narrower than the request
rule, and changed only where a measured client disagrees with gori's reading. Chrome and curl
frame a non-chunked `Transfer-Encoding` with `Content-Length` by the length, and Chrome reads
`HTTP/1.1  204`, `http/1.1 204`, `HTTP/1.1 204<TAB>…` and `HTTP/1.1 0204` as a bodyless 204,
while gori read all of them to the connection's close. The client then reuses the socket, and
on a forward-proxy connection the origin's later bytes answered a request for another host.

Refusing such a response would hide from the operator a page their browser renders without
the proxy, so gori takes the client's reading instead (`Body.response_framing`): the length
for the first shape, no body for a status line read as 204 or 304. Nothing is rewritten.
`Body.lenient_framing?` then closes the client and the origin connection behind the response,
which is what makes a strict reader agree: read to the close, the body ends at the same byte.
What the origin sends past that point is not forwarded and not captured, and the flow carries
a note saying so. A scripted send reads the same way and retires the socket, so a Repeater
group ends at such a response instead of reading what follows as its next answer. A non-chunked
`Transfer-Encoding` alone stays close-delimited. A status line read as an interim 1xx is still
refused: that client waits for another head, and gori cannot follow one off a line it cannot
parse. The lenient reading (`Http1.lenient_status`) follows what Chrome was measured to accept
and errs wide: `http` in any case within the first 8 bytes of the line (Chrome's slop is 4, so
a leading SP, HTAB or `XXXX` reads as a status line), then the leading digit run, so `204x` is
a 204.

The backstop covers the shapes nobody has measured yet: during a CLOSE-DELIMITED response, a
client byte other than CR/LF means the client took the response as complete, so the exchange
ends there and the flow says why. A chunked or Content-Length stream keeps being watched as
before, and so does a PIPELINED exchange: client bytes already pending before the response head
is written (`SocketResidue.pending?`) were not sent in answer to it, and ending the stream for
them would hand that client a truncated body it reads as complete. Nor is it armed for a
client that still owes its request body (an `Expect: 100-continue` the origin answered with a
final head before the body was pumped): those bytes are the body, not a next request. The
pending check narrows the pipelining case without closing it; a client whose pipelined request
lands after the head went out is read as a disagreement.

A `101` answering a request that carried no `Upgrade` is refused for the same reason: the
client did not ask to leave HTTP, so what follows would pass uncaptured. When a rule or an
intercept edit changes the method, the upstream hop is framed by the sent method and the
client connection is closed after the response, held at intercept or not, since the client
frames by its own.

### 2026-11-23: live gates judge the dialled host, not a spelling the peer chose

Refines §3. Three ways a peer or an author picked the string a containment gate evaluated:
a request-target without a leading slash was glued onto the host (`127.0.0.1` + `0/` read as
`127.0.0.10`), an h2 client's `:scheme` was used as the URL's scheme, and a host spelled
`ACME.test` or `acme.test.` passed a `host` include while dodging a url-level exclude.

- `Url.gate_url` is what every live gate builds (`Outbound.scope_url`, the Interceptor's
  sandbox, scope and port-exclude tests): the target always follows a `/`.
- The h2 gates take the TRANSPORT's scheme (`https` in the TLS tunnel, `http` for h2c).
- An absolute-form target that does not name the resolved origin (`Interceptor.same_origin?`:
  scheme, folded host, port defaulted by the target's scheme) is reduced to its path and judged
  under that origin. A pinned listener dials its pin whatever the target says, and a request
  line the strict parse cannot read is dialled by `Host` while the tolerant gate reading still
  recovers the URL. One that does name the resolved origin keeps its verbatim spelling, so an
  include that names a port on plaintext forward-proxy traffic keeps matching.
- A string or regex EXCLUDE is also asked of the URL in canonical spelling (`Scope.canonical_url`:
  scheme lowercased, userinfo and a default port dropped, a zero-padded port rewritten to
  plain decimal, host folded as a `host` rule folds it). A port is ASCII digits only, as the
  forward dial's `URI.parse` reads it; `:+80` names no port, so that target is not same-origin.
  Includes keep matching the raw spelling, so no include changes meaning.
- An exclude is asked of both port spellings on a non-default port: origin form adds the
  port-bearing URL, and a same-origin absolute target, which already carries the port, adds
  the port-free one.
- The gate reads the first non-blank line's own target even where the parse calls that line a
  header under an empty request-line (`X:y /admin HTTP/1.1` behind a blank line): an origin
  that skips the blank line serves `/admin`, and none serves the `/` of an empty line.

`Url.request_url` and its SQL twin `QL::URL_EXPR_NO_PORT` are unchanged: History shows and
filters the stored spelling. So for these shapes a live gate refuses more than the lens hides,
on purpose; the lens is a view, the gate is containment.

### 2026-11-23: an env value is data in a `§…§` template; it may supply a step's argument, never the step

Refines P7's provenance axis and 2026-10-11 (an agent may author commands, not arm them).
Env expansion ran before the marker parse, so a value holding `§…§` added a position and one
holding a chain armed an `exec:` step after the exec gate had judged the template; `set_env_var`
needs only `write`. Values are now spliced as literals (`Fuzz::Template.literal_splice`, through
`Env.expand(splice:)`): the wire carries exactly the value. Env inside a chain stays a feature
for arguments (a key for a step the template names), so the second half is a comparison, not a
ban: a chain STEP that runs a command after expansion while its raw step does not is refused
(raised as `CommandsRefused`, which is now a `Gori::Error`).
The escape cannot win every case: the parser pairs `§§§` greedily, so a value that begins or
ends with `§` beside a delimiter merges with it. So the expanded parse is VERIFIED against the
raw one (`Plan.env_splice_refusal`): same positions, the same literal runs and defaults once
each raw fragment is expanded on its own, and a chain equal to its raw steps each expanded and
split in place, so a value may name a converter list (`base64|base64`) but no derived step may
run a command unless its raw step does. Anything else is refused before a byte is sent. `set_env_var` stays ungated. The same decision closes two neighbours: MCP `create_repeater`,
`update_repeater` and `create_repeaters` ask `exec` before storing a command-running chain,
and preparing a Fuzzer tab builds its plan with hooks off.

### 2026-11-23: an h2 head past the h1 head limit has no h1 text form

Refines P6. HPACK indexing decodes a few hundred wire bytes into a list of up to 16 MiB, and
the head pipeline synthesized its h1 text per block on the pump fiber, rules or not. A decoded
list past `Codec::Http1::MAX_HEAD_BYTES` now gets no `head`: no rule, no hold, no extract, and
the block is forwarded as a rules-less connection forwards it, with an advisory on the flow.
With the sandbox on, such an opening request is refused, since its URL cannot be judged; h1
refuses a head that size outright. On a direction that already re-encodes (a rule, a hold or a
strip engaged it) the block cannot go out verbatim, and writing 16 MiB of literals is the same
stall, so its stream is reset toward both peers and the connection carries on. The same holds
for a block the gate engages late (trailers behind an owned body, a block overtaking a head
held verbatim, a head held verbatim and re-encoded behind a rewritten one): `engage` and
`reencode` withhold it as unsendable.

A peer's HPACK table size update is owed per direction, not per block. The shared decoder has
applied it, so once the block that carried it stops going out as it arrived (re-encoded, held,
refused, stubbed or reset), it leads the next header block gori encodes on that direction
(`HeadRewrite#owe`, `#lead`), kept as its smallest and last value. It waits while a head held
verbatim is still to go out, because a shrink ahead of that head would evict entries its
indexed references name. Known limit, as before this change: a strict peer that requires the
update on the first block after its SETTINGS ACK can still fail when that block is a
verbatim-held head or one overtaking it.

Session-binding extract rules take the transport's scheme like the other h2 gates.

On the body-rule path nothing blocks the way TCP backpressure blocks the plain relay, so DATA
a sender pushed past its receiver's window was parked without bound. Parked bytes are held to
the receiver's window plus gori's debt plus one default window of slack; past that it is the
sender's FLOW_CONTROL_ERROR and the connection ends.

### 2026-11-23: a WebSocket hold bounds what queues behind it by count and by retained bytes

Refines P6 for the WebSocket message hold (`WS::MessageGate`). `MAX_DEFERRED_BYTES` summed payload sizes by walking the
queue on every message: zero-byte frames never reached it, and the walk was quadratic on a
fiber that never yields. Each queued message is now charged its retained bytes plus a fixed
overhead, kept as a running total; past 4096 messages the hold fails open as it does past
1 MiB. One direction of one socket holds at most 256 messages at once; a further match queues
behind them unheld, in order, with one note. A continuation frame with no message in progress
is its own opcode-0 message in all three reassemblers and is never rewritten, re-framed or
held: gori must not turn a frame the peer has to reject into one it accepts.

### 2026-11-23: scripted sends keep the connection's HPACK table, and bound the h1 head phase once

Every complete header block on a scripted h2 connection is decoded, whatever stream it rides
(a finished stream's trailers, PUSH_PROMISE); only the result is dropped. A block that cannot
be decoded means the table is lost: the exchange fails naming it and the connection is not
pooled. The same holds for a frame that arrives inside an open header block (RFC 9113 §6.10,
`H2Engine::HeaderBlockGate`): the blocks would decode out of order. The h1 response head phase has one deadline, interim 1xx heads included: the idle
timeout times `DEFAULT_BUDGET_FACTOR` (90 s at the defaults, what h2 gives an exchange), with
`HEAD_DEADLINE` still bounding a single head. Capping the phase at one `HEAD_DEADLINE` was
tried and dropped: an origin that sends `102 Processing` while it works would fail.

### 2026-11-23: unreadable top-level Fuzzer knobs stay stored and refuse the run

Widens 2026-11-17 ("A prepared Fuzzer tab is data, not permission to send", #1910), which said
this of `plan_options`. An unknown `mode`, a
`match_regex`/`filter_regex` that does not compile and a payload set of unknown kind were
dropped, so the tab ran as Sniper, matched everything or shifted its sets, and a re-save erased
them. `SessionConfig#unread` keeps them raw, `to_json` writes them back, and the TUI refuses to
run until the operator sets that knob again.

### 2026-11-24: a QL count refuses a dropped term; rows keep drop-and-warn

Refines §4's rule that a dropped term widens the query and is named. On MCP `list_history`,
`count_only` defaults `strict` on: a query with a dropped term is `QUERY_SYNTAX`, and
`strict:false` counts it anyway (#2019). A widened page is still rows the caller can read, and
the reply names the drop beside them. A count is the one number the caller asked for, and it
scopes what an agent sends next. The TUI and `gori run history --count` keep the published
rule: a person reads the warning beside the number, and a script asks with `--strict`.

### 2026-11-25: a letter the tab claims never reaches Global

Refines the 2026-09-12 scope-chain entry and the 2026-09-26 "no level-1 `c` or `i`" entry. That
entry said a tab binding the letter itself is safe "because the press never reaches Global".
That held only while the tab's verb was available. `Keymap#resolve` skipped an unavailable link,
so Evidence's `c` (compare) on an empty list stopped capture and its `i` (open linked issue) on
an orphaned snapshot held every request, under a footer reading "c compare · i issue". Authorize's
`i` (identities) did the same during a run. The R1 guard is static and cannot see an `available:`
lambda.

- **An unavailable tab verb holds its key.** If the tab scope binds the chord, the chord is live
  in the focused section, and `available?` is false, the walk stops. When Global would have
  fired something, `Keymap#held_from_global` names the verb and the Runner toasts
  "<title>: not available here", the palette's refusal wording. Otherwise the press stays
  unanswered, as before.
- **The pane gate still walks on.** A verb out of its `chord_sections` is not a claim in that
  pane: the declaration says the key belongs to another pane. The R1 guard already fails a pane
  gate on a letter Global binds, so this fall-through never reaches capture, intercept or the
  lens.
- **The Editor link still yields to the tab.** An unavailable Editor verb does not stop the
  walk. Its one Global overlap is `editor.insert` on `i`, which is unavailable only in INS,
  where the editor takes printables before the keymap sees them.
- **The strip and the tab bar are unchanged.** `resolve_global` (the strip) and Sidebar →
  Global (the bar) never consult the tab's scope.
- The scope lens is held too: Evidence's `s` with no source, and Issues' RELATED `s` with no row.
  A lens flip that cannot be seen from the tab helps no one, and one rule is easier to read
  than one rule with an exception. `spec/verb/keymap_spec.cr` sweeps every non-Global scope ×
  Global overlap under every OS profile × keyset.

### 2026-11-25: a held request can be sent to the Repeater without deciding the hold

Refines the 2026-10-01 "a held message is evidence" entry and the 2026-09-25 Send flow to… entry.
A held request is not in History until it is forwarded, so the Intercept queue had no way to hand
one to another tool: working a request in the Repeater meant letting it go first.

- **Repeater is the only member.** `intercept.repeater` joins Send flow to… (pinned, `r`) and
  takes the editor's message, else the marks, else the cursor row, the target rule forward and
  drop read. It decides nothing. It is untagged and registered after the catch controls, so
  Forward held stays the card's first row and a reflex `space ↵` still forwards. The Fuzzer and Miner seed from that Repeater tab, the Comparer
  needs a response, and Decoder is already Send selection to… over the held text.
- **The text as it stands, references unresolved.** The tab gets `InterceptView#current_text`:
  the unforwarded edit with its line terminators as typed, or the held bytes. Not
  `pending_edit`, which resolves the operator's `$` names and would write a project value into
  another tab's buffer.
- **Evidence, with the held bytes as the baseline.** `RepeaterView#load_held` keeps a name the
  client sent literal and a name the operator typed live, the #1416 rule carried across. A `§`
  the client sent stays inert. The Intercept editor's `^L` becomes the tab's auto Content-Length.
- **Session-only.** A restored Repeater row reads its provenance off `flow_id`, and a held
  request has none, so a saved tab would reopen as a draft: live `§`, every `$` resolved. The
  toast says the tab is not saved.
- **The transport is provenance.** `Interceptor::Item#http2?` is set by the HTTP/2 gate, not
  read off the `HTTP/2` token in the held bytes, which an HTTP/1.1 client can send.
- **Only a hold whose bytes are the request is sent.** A head-only HTTP/2 hold has its head
  alone in `raw` (the body streams past the gate), so the tab would send a bodyless request the
  client never sent, and auto-CL would set its `content-length` to 0. A hold with an
  `edit_refusal` has no exact HTTP/1.1 text form. Both are refused: forward them and send the
  flow from History, which has what went out.
- **A held response sends its recorded request** (`repeater_flow` on its `flow_id`). A response
  with no flow yet (an HTTP/2 upload still streaming) and a WebSocket message are refused with a
  toast. A batch confirms only the tabs that will open.
- **A seeded tab watches its hold.** With an agent attached, the reaper forwards a hold nobody
  has watched for `max_hold`, and leaving for the Repeater is what starts that clock. While a
  tab seeded from a hold is open, the reaper treats that hold as it treats the one being edited
  (`Runner.reap_exempt?`), so the toast's "still held" stays true. Closing the tab ends it.

### 2026-11-25: a mark the filter hides asks before a batch verb acts on it

Refines #442's "marks win over the cursor row". The rule held, but nothing said when the marks
were off screen. With one mark hidden by the filter (`1 marked ·1 hidden`), a bare `^R`, `y` or
`Space H` acted on that hidden flow and ignored the visible cursor row. A single id needs no
batch confirm, so nothing asked. Only a multi-flow delete named the split.

- **Hidden marks raise one card.** Every batch-capable History or Issues list verb checks first.
  If any mark is off the list, `TabController.hidden_marks_card?` asks "Open in Repeater
  N marked flows?", says "N marked · M not on the list.", and names the cursor row. `y`
  acts on the marks, `c` on the cursor row only, and esc/`n`/an outside click/a card too small
  to draw do nothing. With every mark on screen, the verb runs as before.
- **The answer re-runs the verb.** It does not thread new ids through each one.
  `Runner#history_hidden_marks_gate?` pins `history_target_flow_ids` (and `issues_target_ids`) to
  the chosen set for one synchronous re-run, as `@detail_pin` does for a detail close. A verb
  that reads the mark count as well as the ids (`y` copies URLs over marks, a raw request over
  the cursor; an issue's primary flow) checks `history_cursor_pick?`. Repeater and Fuzzer skip
  their own count confirm on that re-run, because the card already named the set.
- **"Not on the list", not "hidden by the filter".** `marked_hidden_count` also counts a mark
  that a capped window trimmed or a peer deleted, so the card can come up with no filter set.
- **Too many marks is refused first.** The 20-flow cap (`batch_within_cap`) and the Comparer's
  "mark exactly 2" are checked before the card, because its "all N" answer could only be
  refused. Its cursor-row answer would pass, but clearing the marks gets there in one press, and
  a card offering one live answer out of two reads as a trap.
- **Delete is the same card.** It is danger-styled, its default stays cancel, and it carries
  "This can't be undone." So the hidden split is no longer spelled in the plain delete confirm.
- **The third button is `c`, guarded on ctrl/alt** for the reason `y` is: a modal receives `^C`,
  and quitting must not answer "cursor row".
- **Not the Sitemap.** Its hidden count also covers marks folded under a collapsed ancestor, a
  deliberate tree state, so the card would fire after every fold. It needs a filter-only count
  first. Intercept's queue has no filter that can hide a mark.
- `spec/tui/hidden_marks_gate_spec.cr` fails when a Runner method reads
  `history_target_flow_ids` without the gate, unless it is named there with a reason.

### 2026-11-27: MCP features let operators toggle per-tab toolsets in Preferences

Refines 2026-09-27 (`mcp_permissions`). `MCP permissions` fences capabilities (`send`, `intercept`,
`write`, `scope`, `projects`, `exec`) with `on`/`ask`/`off` while keeping reads open. Operators also
want to narrow `gori mcp`'s 202-tool catalogue by workbench tab (e.g., turning off `Issues`, `JWT`,
`Cookie`, `Fuzzer`, `Colormarker`) from Preferences without hand-editing `--tools` specs across
every agent client.

- **Orthogonal fourth gate (`mcp_features`).** Stored as its own top-level section in
  `settings.json` (disabled keys only, omitted at factory defaults) so the 3-way merge reconciles it
  independently of `mcp` and `mcp_permissions`. Composes as an intersection with `--tools`,
  `--read-only` and `mcp_permissions` inside `Tools.serves?` and `Tools#advertises?`.
- **18 tabs 1:1 with `Chrome::TABS`, Core always on.** Declared next to each handler via
  `@[Tool(feature:)]` and validated at compile time against `Settings::MCP_FEATURE_KEYS`. Core tools
  (History/capture reading, QL, saved views, project/scope/env/host overrides/session slots/wordlists,
  GraphQL/gRPC schemas, shared job controls, entity links and operator messaging) carry no `feature:`
  and stay exposed. `spec/mcp/tool_features_spec.cr` holds every tool to either a feature or an
  explicit Core list, and verifies no `requires:` workflow splits across two features (except
  `get_current_context`, whose `selection_next_call` adapts to `serves?`).
- **Latched at startup and fail-closed on degraded loads.** `Settings.mcp_enforced_disabled_features`
  re-reads `"mcp_features"` on degraded loads and disables all optional tab features (leaving Core
  exposed) if the file cannot be read.
- **Inline checkboxes in Preferences › AI › MCP features.** Reuses `SettingsView`'s inline form
  engine (`bool: true, checkbox: true`) so both in-app Preferences and the ProjectPicker get it with
  zero extra modal plumbing, rendering `[✓] on` / `[ ] off` beside each tab's summary.

### 2026-11-29: a Repeater redirect is the operator's request with a target the response chose

Only the Fuzzer followed a 3xx (same origin, a minimal GET). The Repeater tab, `gori run send -L`
and MCP `send_request{follow_redirects}` now follow one through `Repeater::Redirect`, which also
holds the resolution helpers the Fuzzer's follower calls. The Fuzzer's own policy is unchanged.

- **One hop per operator action in the TUI.** `repeater.follow-redirect` builds one hop off the
  pane's 3xx, puts it in the tab as one undoable edit and sends it like `^R`, so Past sends…,
  History and the diff treat it as a send. The row has no `section:`, like Send: the focus is in
  the REQUEST pane when a 3xx lands. Undoing a hop that moved TARGET puts TARGET and the SNI
  override back with the request (`RepeaterView#retarget_undone`), because the editor's undo
  knows only the text and the old request, credentials and all, would otherwise sit under the
  other origin's TARGET. A Past sends… restore is the same kind of edit and is undone the same
  way. The tab has no automatic chain and no setting for
  one. The headless surfaces walk a bounded chain (`--max-redirs` / the argument, default 5,
  cap 20), and the last real response is the result.
- **The hop is the operator's request.** Every line is kept as written. Only the request line
  changes, plus `Host` when the authority moves and the body with its describing headers when the
  method table drops it (303, and a POST on 301/302, become a bodyless GET; 307/308 keep both).
- **Credentials do not cross origins.** A hop to another origin drops `Cookie`, `Authorization`
  and `Proxy-Authorization` (curl's rule), the SNI override when the host changes, and the active
  session slot's overlay (`Sender#slot_overlay?`), since a slot is the identity for the origin the
  operator named. An `http` → `https` upgrade on the default ports keeps them only when the
  `Location` names the host gori DIALS: a request pinned to an address (`http://10.0.0.5` with
  `Host: shop.example.com`) upgraded to `https://shop.example.com` dials another site. Once off,
  they stay off for the rest of the chain, and so does the slot across the TUI's presses while
  TARGET still names the origin the chain reached (a later hop inside it is same-origin to the
  one before, which is not the origin the slot is for). A plain `^R` overlays the slot as ever.
- **A scope waiver does not extend to an origin the response chose.** `--allow-unscoped` /
  `allow_unscoped` covers the target the caller gave. A hop anywhere else passes the surface's
  gate without it, and its remedy offers no waiver. A refused hop ends the chain as a note (the
  Fuzzer's `redirect hop refused:` prefix), never as the caller's request failing.
- **A chained hop is judged by the sweep rule; a pressed one is a send.** Layer 2 for a
  hand-authored send is `send_block` (Sandbox only) because a person chose the target. Nobody
  chose a headless chain's next target, the response did, so `Redirect.follow` asks
  `sweep_block`: an exclude rule stops a hop even on the origin the caller named and under their
  waiver. The TUI's single Follow press stays a hand-authored send: the operator read the
  `Location` in the pane and chose to send it.
- **Remote text is never expanded.** A `Location` is refused, not spliced, when it carries text
  the send seam would read as a token (`Env.may_contain_tokens?`, the seam's own gate, or a `§`),
  as well as when it would frame (`request_token_safe?`) or is not http(s). The TUI's hop is an
  editor draft that `^R` expands, so the refusal is the one rule that holds on all three
  surfaces. A headless chain resolves a relative reference against the WIRE's target, which is
  already expanded text the hop's seam would expand again (a consumed `$$`, a bound value that
  reads as a token), so there the resolved target is checked too. On the TUI the base is the
  draft, and the operator's own tokens in it resolve afresh on each hop.

### 2026-11-29: a request transform is an explicit rewrite of a draft that refuses rather than approximates

Changing a request between GET and POST, or re-encoding its body between form-urlencoded, JSON,
multipart and XML, was retyped by hand. It is now one engine, `Repeater::Transform`, behind the
Repeater tab's palette verbs (`repeater.change-method`, `repeater.body-to-*`) and behind
`Plan.build` (`PlanOptions#transform`) for `gori run send --change-method/--body-as` and MCP
`send_request{change_method, body_as}`.

- **Operator-invoked, never implicit.** It changes bytes because the operator asked, like
  pretty-print, so it is not the sanitizing P7 forbids. In the tab it is one undoable edit of the
  draft. Headless it runs once in `Plan.build`, ahead of that builder's env pass and the send
  seam's binding pass, and the surface reports it (`transformed`). With both asked, a request
  with a body converts first and then changes method; a bodyless one changes method first, so
  a GET can become a JSON POST in one call. `--verbatim` / `verbatim` is
  refused beside it, since "send these bytes exactly" and "rewrite them" cannot both hold.
- **Verbatim where the meaning does not change.** A query that becomes a body, or a form body
  that becomes a query, moves byte for byte, `%zz` included. Every header it does not have to
  touch keeps its line, spelling and terminator. `Content-Type` is rewritten on its own line.
  `Content-Length` follows the tab's auto-CL toggle for both rewrites, so with it off the method
  change leaves the header as the operator has it. Headless sends always frame it, and the plan
  recounts it after its env pass when the transform changed the request, since the transform
  wrote it before (a no-op leaves a hand-set length alone). Tokens and `§…§` markers are text the
  form codec copies through, so they still expand at send.
- **Marker provenance is an argument.** Whether `§…§` is a live marker is the caller's fact: the
  tab passes its `markers_live?`, headless always passes false (it renders no markers). A live
  marker is one payload position, opaque to the field splitter and the %-escape check; any other
  `§` is an ordinary byte, split, encoded and decoded like the rest, and never refused.
- **An escape stays data.** A source escape that decodes into something the send would act on (`%24ENV.X`,
  `\u0024ENV.X`, `&#36;ENV.X`) is refused, not written raw: the source said the sigil was data.
  A `$$` escape is not written either, because a path with no later expansion (evidence) would
  send it as two bytes. Only a real token counts: a namespaced reference, an escape, a live
  marker, or a bare `$name` that resolves to a value. A `$` that opens nothing (`price=%245`,
  `&#36;5`, an unknown bare `$ss`) is data both ways and converts. A literal token in the source
  stays a live token. Token liveness is provenance too, like a marker's: on a send that expands
  nothing (an evidence replay, read off the plan's own `evidence` / `expand_*` flags) no token
  counts, so a decoded `$id` is text there. The tab counts tokens on every tab, since even an
  evidence tab expands the names its capture did not arrive with; a headless path where only the
  seam pass is left (`gori run send`, MCP `url`/`raw`) still counts them, the refusing side. A
  multipart part NAME may hold neither, since it sits in a quoted string a value could close,
  and it is read as bytes, so a legacy-charset name stays byte-exact (JSON/XML refuse it).
- **A moved body is judged where it lands, headless only.** When the method change moves a body
  into the request-target, `Plan.build` checks it as it will go out: after its env pass,
  `request_token_safe?`, no raw `#` (the rest would become a fragment), and no token the send
  seam would still expand (`Transform.seam_token?`, the seam's own reader: a binding or a
  generator, not a bare `$5`). The TUI allows both, since the operator reads the new target in
  the editor before `^R`. On MCP a refusal is masked (`Env.mask_secrets`), because `url`/`raw`
  expanded the body before the transform quoted it. The CLI quotes it as its other refusals do.
- **Refuse, do not approximate.** The source encoding is the one `Content-Type` names, read with
  pretty-print's families but dispatched on the media type's essence, not a substring. A body it
  cannot convert faithfully is refused with a reason the surface shows as written: chunked or
  compressed, unparseable, non-object JSON, a multipart part whose Content-Disposition is more
  than `form-data` plus one plain `name` (a file, `filename*`, an escape, another parameter), a
  multipart preamble or epilogue (the stdlib parser discards both), XML attributes, namespaces, mixed content, comments, an empty
  object or array, a value JSON or XML cannot carry, a name XML cannot spell. XML's root name
  is dropped, mirroring the `<root>` it writes, and a whitespace-only leaf reads as `""`
  (`XmlMini`). A comment or processing instruction is looked for outside CDATA only. On a
  GraphQL split tab the decoded pane follows a converted body that still reads as GraphQL and
  the split ends when it does not, so a stale operation cannot be spliced back over it.
  Bracketed form names stay literal (no nesting is
  inferred from `user[name]`). The refusal is the new `PlanError::Reason::Transform`, since no
  existing reason meant "the operator's rewrite cannot be done".

### 2026-11-29: a Basic proxy login is gori's to consume, and names the client

A host that runs several agents or scripts against one capture needs to know which of them sent
a flow. The client already has a standard way to say who it is to a proxy: the proxy login in
`HTTPS_PROXY=http://<tag>:x@host:port`. gori reads its username as the flow's client tag
(`Gori::ClientTag`, `flow_clients`, V55, QL `client:`) and asks for no password.

- **The credential leaves the request on the forward-proxy hop.** A Basic `Proxy-Authorization`
  is addressed to the proxy that receives it (RFC 9110 §11.7.2), so it is removed from the head
  before the request is forwarded or recorded. P7 still holds: these are not operator bytes for
  the target, they are the client's word to gori, and keeping them would put the password half
  in the database and in front of the origin. Only Basic, and only where gori was addressed as a
  forward proxy (no `@fixed_host`): any other scheme, and every request inside a tunnel or on a
  reverse, transparent or SOCKS listener, keeps its bytes.
- **A tunnel carries its CONNECT's tag.** The inner requests of a `CONNECT` never repeat the
  login, so `ClientConn` wraps the tunnel's sink in a `TaggedSink`. That covers h1, h2, h2c and
  a WebSocket upgrade without the tunnel's connections knowing tags exist.
- **The tag is plain and bounded, and never repaired.** 1 to 64 of `A-Za-z0-9._-`, starting with
  a letter or digit. Anything else is not stored at all (the login is still consumed), so a tag
  is always something the client really sent and safe to print, query and export.
- **A side table, not a `flows` column.** A column every History page reads would have to join
  `idx_flows_list` (V37), which means rebuilding that index on large projects. A primary-key
  probe (`Store::CLIENT_TAG`) keeps the list on the index, and the migration is one CREATE.

### 2026-11-29: the Sandbox judges ports, contact and spellings, not only hosts

A host harness syncs an engagement's scope into gori and turns the Sandbox on, so a hole in the
gate is a hole in the engagement. Three were found by such a host.

- **A port is part of an include that names one.** Url-level includes are matched port-free
  (`port_excluded?`), which made `^https://h:8443/` match nothing at all. The allowlist now also
  sees the URL with its port on a non-default port (`Interceptor#gate_spellings`), so that rule
  admits 8443 and only 8443. A rule without a port matches as before.
- **No packet before a request is in scope.** The `CONNECT` gate let every host through when any
  url-level include existed, and the TLS tunnel's ALPN probe then dialled it. `Scope#connect_verdict`
  is now `:admitted` (a host rule, or an include whose text pins this origin and port,
  `Rule.pin_of`), `:blocked`, or `:undecided` (only an unpinned path rule might match). An
  undecided host gets no probe, no blind tunnel and no h2c relay. Its client stays on h1, whose
  per-request gate runs before the dial. The cost is h2 for such hosts, and the fix is a host rule.
- **Judge the spelling an origin resolves too.** `ScopeUrl.normal` folds dot segments, `%2e`,
  `//`, `;params`, `\`, userinfo, a default port, host case, trailing dots and IDN. An exclude
  matching either spelling blocks, and an include must admit both. This is judgement only: P7
  still sends the operator's or client's bytes as written. The History scope lens (SQL) still
  reads the stored spelling.

### 2026-11-29: bypass hosts are relayed blind, ahead of the Sandbox, and only by exact name

A host that points an AI agent's process at the capture puts the agent's own model API through
it: its API key lands in the project database, and under the Sandbox the agent stops working.
`NO_PROXY` cannot be relied on, because not every agent CLI honours it. TLS passthrough cannot
either: it is global, it is matched after the Sandbox, and its dialect (`acme.test` covers every
subdomain) is too loose for a list whose entries leave both capture and containment.

So a project has `bypass_hosts` (`Scope::SETTING_BYPASS`, set with `scope sync`). A `CONNECT` to
one is relayed as an opaque tunnel after the self-page and self-loop checks and before the
Sandbox gate. Nothing is stored: no flow, no head, no count, and one `gori.log` line per host.
An entry is an exact host or `*.domain` (subdomains only), validated on write and again on read,
so a loose pattern can never take a target out of scope. Only the forward proxy's `CONNECT` is
bypassed. Plain HTTP to such a host is captured and gated as before.

### 2026-11-29: the Sandbox holds a rule to what it names, under every spelling an origin reads

A review of the three entries above found the gate still narrower in its reading than the rules
and the origins behind them. The refinements, each judgement only (P7 still forwards the bytes):

- **An origin include means that origin.** A `string` rule is a substring match, so
  `http://in-scope.test/api/` admitted `http://evil.test/?u=http://in-scope.test/api/` on plain
  HTTP, the one transport whose `CONNECT` gate never ran. In the Sandbox an origin string is a
  prefix of the URL, and any rule with a `pin` admits its host and port only
  (`Rule#gate_admits?`). A regex is pinned only where the text after the host keeps it one name
  (`/`, `$`, end of pattern, a group opening on those), so a wrong pin can only refuse more. A path
  string and an unanchored regex still match anywhere; the docs say so. The History lens keeps
  `matches?`, since it describes rows rather than deciding what leaves.
- **More spellings, and not every one binds an include.** `ScopeUrl.judged` adds a literal
  resolution (dot segments resolved, segments kept as spelled), a `#`-as-path reading, and a fully
  decoded one (two rounds). Excludes are tested against all of them. An include must admit the
  request as sent, as resolved (folded or literal, so `/m;v=1/` and `/%7Euser/` includes keep
  matching), as `#`-as-path when there is a `#`, and as decoded only when decoding exposes dot
  segments the plain resolution did not see. Requiring the decoded form always would refuse every
  legitimate `%2F`.
- **An address is its quad.** `IpFold` folds `inet_aton` forms and IPv4-mapped IPv6 in
  `HostPattern.bare`, so every host matcher compares the address the resolver dials.
- **`Host` is judged on HTTP/1 as `:authority` is on h2**, on every listener, only with the
  Sandbox on.
- **A blind relay needs a host rule.** `:admitted` (`connect_verdict`) licenses contacting a host;
  relaying bytes no gate reads needs a host rule and no url-level exclude that could match there
  (`Scope#blind_relay_allowed?`).
- **Bypass entries carry a port** (443 unless named), refuse shared suffixes, dial without host
  overrides, and do not survive a project import.

### 2026-12-11: a soft-404 baseline is per shape, an echo is cut out, and `--ac` is not ffuf's `-ac`

Refines: [P4](#p4), the 2026-08-09 soft-404 entry and the 2026-09-24 "a fuzz run can end itself"
entry.

A round of measurement against local origins that each serve one hostile shape (the numbers are
found / false positives before the change). The refinements, each a judgement about a response
and never about the bytes sent (P7 is untouched):

- **A baseline belongs to a URL shape.** Calibration sent only plain 16-hex names, so a dotfile,
  an extension or a sub-path word was judged against an answer its shape never gets: an nginx
  dotfile deny reported 70 of 71, a `.php` front controller 29 of 31, and merging the
  `--extensions` probes into the one baseline hid both real pages. `Calibrate.shape` keys a word
  by its directory prefix, leading dot and extension. The plain shape is measured eagerly as
  before; any other shape is measured with 2 probes on its first hit, at most one measurement in
  flight per directory and shape, and cleared with the baseline's generation. The well-known
  fetches use the same lookup. A 404/410 status backstop was considered and declined: the shape
  baselines already cover those cases and it would drop a real signal.
- **An echo is excised, not tolerated.** The 2026-08-09 conjunction (`fp_novel && length_div`
  on an echoing baseline) assumed an echo changes content but not length. A page that quotes the
  path twice makes its length a function of the word: 141 of 315 built-in words were reported
  at depth 0 and an uncapped run passed 404,148 findings. `Engine#excised` now removes the
  request path (as sent, percent-decoded, HTML-escaped, and a bare last segment of 4+ bytes, cut
  only at a path boundary) before the body is measured, calibration included, and `WildcardOk`
  judges content alone.
- **A noisy 2xx soft-404 is judged on status.** All-2xx misses that are neither cohesive nor
  tight in length are `Uncalibratable`; non-cohesive misses with tight lengths stay `Normal`,
  because a fixed shell around a per-request token is the common case and length still
  separates there. For the same reason Discover's `Fingerprint.simhash` skips a 12+ character
  token carrying a digit. That wider rule is Discover's only: `Authorize::Verdict` and the
  active probe rules pass `skip_mixed_tokens: false`, since two identities whose bodies differ
  only in such a token must not read as the same content.
- **A limiter's answer is retried, and a drift is judged in dispatch order.** The 2026-08-09
  entry declined "429/503 are not evidence" as the whole answer to drift, and that stands. What
  is new is retry semantics for the one status that announces itself as transient: a 429, or a
  503 carrying `Retry-After`, waits one run-wide back-off (at most 30 s, stop-aware) and is
  retried; still limited after the last retry it is an error, never a score, and a
  re-calibration that got no answer is not adopted. Fuzz, miner and sequencer are untouched,
  since there a 429 is a row the operator reads. The drift run now ignores a miss dispatched
  before the run's first member (stale in-flight answers said nothing about recovery, and
  leaked 7 to 14 rows where one was claimed), and a run also extends on same status plus a
  length band, so a block page with a rotating id still counts as uniform.
- **A guess stays a guess until the origin confirms it.** An inferred script literal is graded
  against the baseline like a well-known guess and buys a wordlist sweep only once recorded (a
  SPA catch-all: 4144 requests and 17 false findings became 971 and 0). A declared link first
  met as a guess is re-crawled once with its declared source, so the guess's verdict cannot
  hide it.
- **Requests go where a directory could be.** At most two directories per folded template
  (`/users/<n>/`) are swept, counted in `RunStats#template_dirs_skipped`; a 2xx hit recurses
  only when its Content-Type is absent, HTML-like, JSON or XML; the directories between the
  seed's and a declared link's are swept, never above the seed's own. A probe's fingerprint is
  computed only when the verdict or a hit's confidence reads it, and a directory's calibration
  probes are individual tasks sent in parallel, never above `concurrency`. A calibration cut
  short by a stop or the cap builds no baseline ("no baseline, no claim"). Discover asks for
  `gzip, deflate` only, the codings every build inflates.
- **`--ac` is not ffuf's `-ac`.** ffuf turns calibration into filters, which also drop explicit
  matches. gori lets a sample veto a row only when the sample itself met the run's match
  dimensions, so a `--mt` row slower than every sample, or a `--mr`/`--mh`/`--mg` hit no sample
  carried, is kept; with no matcher set nothing changes. Samples take the sweep's shape: sniper
  keeps one set per position (6 samples each up to 4 positions, then 3), battering-ram one
  shared nonce, all through the sweep's own `emit` so processors, encoding and Content-Length
  apply. A row the raw comparison keeps is compared once more with its payload, and each
  sample's nonce, counted as one byte (`Shape.masked_metrics`, the shape key's own needles); it
  is noise if either comparison says so. The raw comparison stays because a server's
  percent-encoding can differ from gori's needle.
- **A run that cannot answer says so.** Refining 2026-09-24: a fuzz run also ends itself when
  its first `max(concurrency, 10)` results are all transport failures and nothing has ever
  answered; never on an HTTP status, never in a race. A known-zero request total is refused in
  `Fuzz::Plan.build` with the existing `NoPayloads` (a validation-only build is exempt, so a
  prepared tab stays data), and a payload the request cap stopped unsent makes no row.
  `--param` / `params` is a new knob, kept because value matching (`--mark`) cannot name one
  parameter without also hitting the request line's version and the `Host` header. Discover
  reports a scope-cut crawl as partial and a non-2xx seed on every surface, and `^R` with no run
  selected takes a typed URL: starting only from a Sitemap host or a History flow was where the
  rollout had stopped, not a decision.
- **The Runner polls fast only after a tick that drained a job event** (5 ms, else 50 ms). The
  50 ms idle poll capped a TUI Fuzzer near 2,300 results/s; keying the short wait on "a job is
  running" instead tripled the idle CPU of a live but quiet job.

Known gaps, each measured and left open:

- A block page whose incident id is shorter than 12 characters can still flood a directory
  calibrated after the block begins (about 1 run in 3 on the test origin).
- In an `Uncalibratable` directory a real 200 page is found by the crawl only.
- An origin that redirects every extension-less path to `path/` hides its real directories.
- `--ac` keeps about 5% of rows on a page whose length jitters by 1 to 3 bytes, because the band
  is never wider than the jitter the samples showed. Widening it trades a small-difference
  false negative and needs its own decision.
- A payload shorter than `MIN_NEEDLE` is never masked, so each short probe (`'`, `"`) on an
  echoing page is its own shape cluster.
- A saved fuzz run's cluster pass still walks every row's BLOB overflow chain to read `shape`;
  either fix needs a table walk the #1345 entry forbids on the open path.


### 2026-12-12 — Windows Terminal shortcuts (#2155)

Refines [P4](#p4). The Windows profile advertises Alt+V for transport in the Repeater
and Fuzzer because Windows Terminal takes Ctrl+V for Paste. Preferences accepts
Alt+comma in both the picker and the runner through the existing Ctrl+comma guard,
which Windows Terminal normally intercepts for its own Settings.

### 2026-12-13 — Adaptive footer shortcuts (#2172)

Refines [P4](#p4). Each structured footer supplies ordered key/action pairs and plain
text separately. Use the state that consumes the next key, including open suggestions,
READ selections and pending conflicts. A direct binding comes from `Hotkeys.binding_for`.
Only offer a menu fallback when Space opens the menu and the current
`ActionContext` includes the command through `Registry#for_view`.

Full and compact spellings belong to the renderer. They never change stored chords.
Fit whole pairs in terminal cells, reserve exits and related decisions together, then
expand key names before adding optional commands. Keep the original reading order.
Painting and pointer hit testing share badge and chip layout. Inline prompts reserve
12 cells for the input before allocating space to hints, and keep the painted scroll
offset for pointer input. Arbitrary status messages remain plain text.

The project picker uses the same fitted pairs for its centered footer and its
click targets. Gaps and instructions have no action. A modal that draws its own
completions resolves its footer after layout, so a resize changes the available
keys and their labels together.

### 2026-12-13 — Shortcut references outside the footer (#2172)

`Tui::Shortcut` projects one effective chord or route into full and compact labels.
A reference page can describe another tab. A live fallback must use the menu reached
from the indicated focus, including any step into the pane. Clear or displace a
binding and its former key stops being a valid example for that action.

The Help tab and its popup share logical rows for search and tab landings. Both
wrap shortcut descriptions at action boundaries and then by terminal cell width.
The unfiltered layout retains the reading position across a search and resize.

Keep structural commands separate from rebindable verbs. In a Space menu the left
letter is for the open menu and the right chord is for the underlying view. In
settings, the display label and the serialized chord are searchable independently.

Only an explicit `HintRow` gives status text shortcut semantics. The plain message
and its rich row share an identity for the lifetime of the notice. Arbitrary inputs,
paths and error strings keep their original text even if they look like bindings.

### 2026-12-13 — Footer priorities on small terminals (#2172)

For navigation, reserve the current action alongside the menu and exit when
the group fits. Keep the editor mode and active status indicators. An optional
companion or a redundant BODY, SUBTABS or TABS badge can yield to the group.
Use the same layout for hit testing, so a hidden companion has no click target.

Aim for six items on wide navigation rows. Remove trailing extras and secondary
items first, preserving primary actions, contextual instructions and decisions.
This budget applies to the main footer. Dialogs, inline hints and toasts retain
their own layouts. The Space menu and palette keep their full command sets.

### 2026-12-15 — "Change scope & sandbox" holds the send too, and an answer covers what it was asked

Supersedes the "It fences the fence, not the send" bullet of 2026-09-28 (#1348), and refines
2026-10-11 (OAST endpoints) and #1585 (approvals). That bullet left three ways around the group
on purpose, and ask had since closed the first of them, so off was weaker than ask. An agent
that may not write the scope now cannot work outside it either.

- **Off refuses the waiver.** `allow_unscoped` leaves every schema, a call that sets it is
  `TOOL_DISABLED`, and no remedy, hint or instruction names it (`Tools#waiver_spelling`).
  `agent_outbound` drops it as well, so a handler that reads the flag by another path gets none.
- **A writer that moves the fence is held to `scope` as well as its own group.** The host
  override writers decide which address an in-scope name is dialled at (`Tools::FENCE_TOOLS`),
  ANDed the way `exec` is, so no stored setting reads looser.
- **An import brings no fence the importer may not write.** With the group off or in ask,
  `import_project` registers the archive without its scope rules, lens flag and Sandbox flag
  (`import_into(fence: false)`): the archive is a file the agent chose. The CLI and the TUI keep
  them, and a project the agent creates has no rules, which fails closed.
- **An OAST endpoint the agent names is a host it chose.** Outside the scope it now passes
  Layer 1 like a waived send: lifted with the group on, a host card in ask, refused when off.
  A preset and an operator-saved provider are still operator configuration.
- **A card says what it asks, and its answer covers that.** A fence writer's card carries the
  call's declared arguments, each clipped on its own, and a waived per-call tool's card carries
  where it goes. They are the call the answer is bound to. A long host shows its tail on
  the question line, where its owner is. A host grant given on a card that named only Send
  traffic no longer answers a waiver (`Store::MCP_WAIVER_GRANTS_KEY`), and "Always (this
  server)" ends at a rebind, since the agent chooses where it rebinds.
- **`mcp_permissions` fails closed like `mcp_features`.** A section that is present and not an
  object denies every group.

- **The group asks by default.** On let an agent turn the Sandbox off or add an include in the
  default install, which made every rule above opt-in. `scope` is now the one group an absent
  key does not switch on (`Settings::DEFAULT_MCP_ASKED_PERMISSIONS`); on is written as
  `"scope": true`, which an older gori also reads as on. An install that never named the group
  moves to ask on upgrade, on purpose. A `write: false` written before the split still reads
  as scope off.

Not changed: an existing project the agent switches to keeps its own scope, and a provider
saved before the Sandbox was turned on is not judged again at dial.

### 2026-12-15 — the Sandbox judges what is dialled, after every rewrite

Refines 2026-11-29. Each of these judged a spelling or a moment other than the one dialled.

- **A released hold is judged again.** The pre-hold verdict covered the head that was held,
  under the scope as it was then. An edited head went out unjudged on h1 and h2, and so did an
  unedited one after the scope changed. Every forward from the intercept queue now meets the
  Sandbox before the dial, and a refused one is recorded as blocked.
- **An active send holds a port-naming include to its port.** `send_block` and `sweep_block`
  asked the port-free question, so an include for `:443` admitted any port on that host. Both
  now ask `sandbox_blocks_request?` with the dialled port, as the proxy does, and Discover's
  `StoreScope#allowed?` asks the same predicate.
- **An opaque upgrade is a blind relay.** A `101` that is not a WebSocket opened a byte tunnel
  no gate read (h2c names its own targets). It now opens only where a blind `CONNECT` would
  (`Scope#blind_relay_allowed?`); elsewhere the connection closes after the `101`.
- **A transparent connection takes no `CONNECT`.** It is pinned to the address the kernel
  reported, so a `CONNECT` dialled that address on a port the client picked, and a bypass name
  made it unrecorded. Refused as on a pinned listener.
- **A listener asks the CONNECT question before it dials.** The reverse TLS and h2c
  prior-knowledge paths asked the coarse host test and probed an origin `connect_verdict`
  blocks. Both now ask `sandbox_blocks_connect?`.
- **An IPv6 literal is one address.** `IpFold` folds every spelling to the canonical text, so an
  exclude written as `::1` also matches `0:0:0:0:0:0:0:1`, and the SQL lens routes a colon
  pattern through `gori_host_match`.

Not changed: a hand-authored raw send is judged on its first request line, so a second request
pipelined behind it is not (P7: the bytes are the operator's, and a smuggling probe is a
legitimate send). Transparent mode still judges the name the client claims and dials the
address the kernel reports, as the config reference says.

### 2026-12-15 — Tab navigation, recovery and empty filters

The palette can name another pane on a miss. Only the captured view and the app
supply executable rows. Navigation history follows the visited tabs and focus
levels in one project window. Back and forward leave Esc and the tab order alone.
At a normal exit only the tab name is written to a private preference keyed by
the database path. Ignore temporary projects and unavailable tabs.

A filter with no matching sub-tabs covers the editor. The filter owns input
until a match returns or the user clears it. Existing marks survive the search.
A closed note can supply text for a new note in the same window. Drop its id
and links and keep at most 12 text copies totalling 8 MiB in memory.

The notification center reads a live jobs overview and a filtered alerts page.
Opening a job detail never inserts a notification or changes the activity log.

### 2026-12-18 — the project picker counts the cursor project

The project picker shows the flow and issue counts of the project the cursor is on, in two
centred lines under the card (counts and creation date, then tags). Each row gains the
project's size. A wider card that put tags and counts in columns on every row was built and
dropped: it needed a second layout from 82 columns, took Miss Ring's place beside the card,
and let a long name or many tags crowd the row.

So the picker now opens project databases. The 2026-08-27 entry's "the project picker never
opens project databases (it stats files)" no longer holds. Its other two reasons against a
heartbeat row still do.

The count is `Store.project_census`: read-only, no migration, and mtimes put back. It runs
after the frame is painted, never in `render`, and only for the cursor project, one database
per loop pass. A count is taken again only once the project's `last_modified` has moved and
`CENSUS_REFRESH` (2 s) has passed, which bounds the rate for a project a live session is
writing. Size and idle time stay `stat`s on the existing 400 ms probe. Measured on a 1.3 GB,
300k-flow database: 1 to 7 ms per count, because `COUNT(*)` walks an index.

A project under the exclusive `OpenLock` (a compress, a delete) is not counted until the lock
is released. A census reads an empty WAL as no write and no activity: it is what a reader's
open leaves, and a picker that counts as soon as a time moves would otherwise take another
listing's empty WAL for the project's own activity.

The card is laid out with two rows under it for those lines, and the brand art needs two more
rows of terminal (`ART_MIN_H`), so the list keeps at least four rows wherever the art shows.
Miss Ring is dropped when her sprite would paint over those rows, as she is when she would
paint over the card.

The census puts the project directory's mtime back along with the database files. A project
with no `.id` sidecar takes its creation time from that mtime, and creating or removing the
WAL would otherwise move the date the picker shows.

### 2026-12-19 — HTTP/3 framing stays gori's

HTTP/3 is intercepted on a transparent or reverse listener with `http3` on, and sent from
Repeater, `gori run` and MCP. `proto:h3` selects those flows. QUIC is ngtcp2 1.26.0 with
`libngtcp2_crypto_ossl`, and QPACK is nghttp3 1.19.0. The HTTP/3 framing layer is gori's,
for the same reason the HTTP/2 one is (P7): `nghttp3_conn` drops a `host` it dislikes and
resets a stream over a duplicate `content-length`, and those are messages a proxy exists
to show.

The adapter calls `SSL_set_quic_tls_cbs`, which needs OpenSSL 3.5 or newer, and it has to
be the same libssl Crystal links. `scripts/build-quic-deps.sh` builds the two libraries,
static, against the OpenSSL pkg-config finds, and refuses an older one. `-Dwithout_http3`
leaves both unlinked; every HTTP/3 entry point then says so. The snap uses core26's
OpenSSL 3.5. The Windows build selects vcpkg's OpenSSL for Crystal and ngtcp2, so the
static exe links one libssl. Linux CI,
the release binaries and Docker link the pinned libraries when their OpenSSL is 3.5 or
newer. CI builds OpenSSL 3.5.4 into `.quic-deps` only when the runner's is older, and
keeps that copy on `LD_LIBRARY_PATH`. The Nix package links the ngtcp2 and nghttp3 from
the locked nixpkgs (1.23.0 and 1.16.0) against that nixpkgs' OpenSSL 3.6. The binding
passes callbacks V1 to a library older than 1.24, which is the layout every ngtcp2 1.x
understands.

The binding pins struct versions instead of taking the header's latest. Settings and the
first forty callbacks are V1, which every ngtcp2 1.x understands. Callbacks V4 adds
`recv_stop_sending` (ngtcp2 1.24). Passing a newer version than the linked library knows
aborts inside the library. `scripts/quic_abi_check.sh` reads the field names out of
`src/gori/proxy/quic/lib.cr` and compares their offsets to the installed headers.

### 2026-12-20 — Windows HTTP/3 uses one OpenSSL

The Windows package links vcpkg's pinned ngtcp2, nghttp3 and OpenSSL as static
libraries. The ngtcp2 adapter and Crystal's TLS bindings must use the same
OpenSSL. Crystal's Windows bindings read the first `openssl_VERSION` on
`CRYSTAL_LIBRARY_PATH` and link `ssl.lib` and `crypto.lib`; the build script
puts aliases of vcpkg's libraries and its version marker first in that path.
It checks the selected version before building the release binary. This keeps
the compiler's bundled OpenSSL out of the resulting executable.

### 2026-12-20 — Activity is a top-level tab

The event feed records actions across the project. It has its own controller and
view, reached through the tab picker or palette. It starts off the bar so saved
layouts and the nine default shortcuts keep their positions. The existing
`ProjectActivity` keymap scope stays valid for saved bindings.

Project keeps the strip in one place. Overview shares its space with the editable
description. Scope, Hosts, Env and Settings each use the full area below the strip.

### 2026-12-21 — Settings groups follow the scope of the edit

Appearance owns tab layout and display. Key Behavior selects the modifier and
editor keyset. Key Bindings edits individual shortcuts. Variables groups the
global Env, Prefix and User-Agents editors. The project picker omits groups
with no available editor.

The prefix applies to every project. The original `env.edit-prefix` command
now opens the prefix field in the global Env editor from any tab. Project
keeps only its own variable rows. Persisted setting names stay unchanged.

### 2026-12-21 — Settings names the global editor

The picker, toolbar, Help and command palette all lead to **Settings**.
The modal and palette share the title in `SettingsCatalog`. Preferences
remains a search alias, and existing command IDs still resolve saved bindings.

**Project → Settings** shows the selected row's saved source on the border.
A value can be pinned even when it equals the global default, so the label
uses the same saved override flags as the row markers. Project-only fields
have no global source. The Env and Hosts lists explain what deletion reveals
when a matching global entry exists.

### 2026-12-21 — Review edits across Settings groups

Ctrl+S opens the pending changes list. A second Ctrl+S saves the listed
forms together. Enter on a change goes back to its field. The review and
search use the same field coordinates and never create a second working copy.
Each form prepares its changes before any setter runs. A validation failure
keeps all edits pending. The host applies every changed section after the
single write attempt, including when only the in-memory update succeeded.

### 2026-12-21 — Empty panes show one available next step

Activity, Notes and Project centre first-use guidance in the pane. Drop the
illustration first on short screens and keep the action ahead of the detail.
Show the key that works at the current focus, including custom bindings.
Read-only panes can explain how the data arrives.

For an empty search, put the way back where the first row would appear.
Activity offers to search older events while more remain. A read failure
uses the warning colour and keeps any previously loaded events visible.
Retry older events from the same page. A successful refresh of newer events
does not mean the older page loaded.

Help and the tab pickers use the same layout for a search miss. Esc clears
a Help search but closes a picker. Offer Ctrl+U in the picker only when the
caret is at the end of the query. Empty Alerts and Jobs pages show their own
toggle key for returning to all notifications.

### 2026-12-21 — Activity preserves the reading position

Returning to Activity refreshes the head of the feed. Replacing it with the
first page loses selections below that page. Explicit refresh and filter
edits still start a fresh search. The detail reader holds a snapshot and
leaves Enter available for the event target. Esc closes one layer at a time.
A link from Notifications carries the originating page and row id, so a
return can restore both without marking intervening messages as read.

### 2026-12-21 — Notifications keeps new messages visible until close

The notification center records the latest ring ID when it opens. Closing
marks only messages through that ID as read. Detail cards, questions and
Activity carry that ID back with the original page and cursor. A new message
during any of those views stays unread for the next visit. The durable reply
watermark still tracks announcements independently of this local badge.

The separator occupies a display row only when the page has both new and
read messages. Keyboard selection counts notes. Clicks and the scroll gauge
translate display rows back to note indices. Jobs have no unread state.

### 2026-12-21 — Planted markers are a ledger, found by shape (#2273)

An active check reads its marker in the response to the request that carried
it, so a value the target stores and renders on another request went unseen.
`Probe::Planted` records each marker a sent request carried, and the passive
`second_order_reflection` rule looks up what a captured response holds.

A response is scanned once for the token shape, and the tokens its request
does not carry are read from the ledger in one keyed batch, so the cost does
not grow with the ledger (P6). There is one shape with one home,
`Miner::Canary`, the per-parameter canary the active rules already mint. A
plan marks the params it minted (`Active::Param#minted`). The shape alone is
not provenance: a captured Miner flow's value has it too. Miner's own
canaries are not recorded, since a run mints up to 1024 per request.

The cache poisoning canary is not recorded. A canary served back from a
poisoned cache under gori's own buster is the cache finding that check
already reports, not application storage.

A marker in the response to a request that carries it is ordinary
reflection, not a finding. The evidence label names the plant (insertion
point, check, flow) and not the per-send token, so re-probing one parameter
does not spend the grouped finding's label cap. Promotion reads the planting
flow back from the rendering response and the ledger, not from that text.

The ledger is a project table bounded by count and age, written after a
probe left. A response rendered while that probe is still in flight is
therefore missed once. The rule reaches the ledger through a Proc on the
passive `Context`, so `Passive` still names no Store. Nothing here
originates a request.

### 2026-12-22 — A field list is a tab of its own, held as its JSON document

The h1-text path cannot spell a reordered pseudo-header or a CR inside a
field, and a CRLF typed there silently becomes two headers. MCP `h2_fields`
and `gori run repeater h2` could send those shapes and the TUI could not.

**It opens a sub-tab, it is not a toggle.** A Protocol… member flips what
`^R` sends and flips back. A list can hold what the text cannot, so there is
no way back that keeps the request, and two buffers over one request leave
one of them stale. The action is palette-only, like the other draft rewrites
(2026-11-29), and the source tab is unchanged.

**The editor holds the document, not a form.** `Repeater::FieldList` is the
one reader and writer of the JSON `--fields` already took. JSON escapes are
what make CR, LF and NUL typeable, and undo, paste and `^E` come with the
text editor. The reader normalizes no field, and refuses a document that is
ambiguous about the request: an unknown key, a non-string body.

**Resolution happens once, when the list is opened.** The fields are the
ones the draft encodes to, `$ENV` and `§…§` chains applied. What the send
seam adds is not: a `$BIND` or `$GEN` stays as visible text, and no slot
overlay or length sync runs, as on `Sender#send_fields` everywhere else.

**Session-only.** `repeaters.request` is HTTP/1.1 text to every reader:
replay, race, minimize, the fuzz seed, exports, the drift digest. A document
there would be misread, and a projection there would be replayed as a
different request. A column would have to be passed or refused at each of
those sites, and any writer that updates `request` without it would leave a
stale list that wins. That is its own change. Until then the tab has no row,
and every reader of the tab's text gets one refusal
(`RepeaterView#field_list_refusal`) rather than the projection. The UI state
row names the tab and leaves the document out, since it holds `$ENV` values
where an ordinary tab's text holds the tokens.

### 2026-12-22 — A slot's added header is lowercase on a verbatim h2 or h3 send

`--verbatim` keeps every field name as written over h2 and h3, now in the
Fuzzer and minimize as in the Repeater. The active session slot still
applies to such a send, and its `Authorization` would make the request
malformed (RFC 9113 §8.2.1): the origin resets every stream, and the reset
hides the answer to the name the operator was probing.

So a header the slot ADDS goes out in lowercase there
(`Env.overlay_slot`, `lower_names`). The value is untouched, a header the
request already has keeps its name, and HTTP/1.1 keeps the slot's spelling.
This narrows the rule that a slot's header is the operator's own bytes: the
name on a slot is written for every transport, not as a probe of one.

### 2026-12-22 — gori does not sign requests

A session slot that signs each send with AWS SigV4 was merged (#2304) and
removed the same day, before any release. A signature has to be the last pass,
so it touched every send path: Repeater, Fuzzer, Miner, Discover, Authorize,
races and WebSocket handshakes. It served one kind of target and was never
checked against real AWS.

A signing proxy between gori and the API does the same job: point the target or
the upstream proxy at it. Reopen this for a scheme such a proxy cannot carry,
not for convenience. Two lines stay because they stand on their own:
`X-Amz-Security-Token` is redacted as a credential and dropped on a redirect to
another origin.

### 2026-12-22 — The JWT tab checks and finds a key on DECODE

Reverses the deferral of 2026-11-20 (#1946). The layout decision it waited for:
DECODE has its own KEY card between DECODED and ATTACKS. It is not ENCODE's
SECRET. That one signs, is cleared when the algorithm changes, and holds a
private key where KEY takes a public one.

KEY types like SECRET, so a held `j` or `k` passes over it rather than typing
into it, and `Enter` is its only command. It takes three rows, and none at all
in a body under 12. A key that cannot check the token is not a wrong key: the
card then gives the reason and no verdict. A secret a search finds goes into
KEY and never into a toast, which Activity keeps.

### 2026-12-22 — Authorize asks for another user's object id (#2308)

The ids are an argument of the run, not a field of a session slot. A slot says
who is asking and is shared by every send seam. Which order that user owns is
true of one endpoint.

Each id is its own comparison: its owner is the baseline and the others ask for
the same id. So a `Target` can hold several baselines, and a trial is read
against `Target#baseline_for`, never against the first one. One more request per
id goes out without credentials. It is a control: `Target#compared` leaves it
out, so it is never a finding.

Object tests add no verdict word and only ever lower one, `same` to `review`,
with a note that says why. `same` needs a value found in the owner's answer and
not in the asker's own, because two records of one shape are close enough for
the SimHash to call them equal.

Only `GET`, and only an id in the URL. A body id is a Fuzzer run under a slot.
In the TUI the test is a queue row of its own, so the ordinary result beside it
stays. Passive replay never sends one: guessing at another user's object is the
operator's decision each time.

### 2026-12-22 — A SAML variant is always built from the original

The Repeater's SAML picker (#2311) first planned to build the next variant from
DECODED whenever the operator had edited the last one. Changing the forged
NameID is the ordinary edit, and the next variant then carried two forged copies
with nothing on screen to say so. So while DECODED holds a variant, edited or
not, a pick starts from the document the first one was built from, and the card
says when that replaces hand edits. An undo to that document ends the rule. The
card takes the NameID itself, as `--name-id` does, so most tests need no edit.

Undo sends the captured parameter value, not an encoding of the same XML: two
DEFLATE encoders, or base64 in lines, give other bytes for one document. The
value is kept only where gori's encoder would write a different one.

### 2026-12-23 — Authorize never picks a baseline for the operator

`SessionSlots` used to flag the first saved slot, and to promote the first
survivor when the flagged one was deleted. With `bob` and `anon` saved, `bob`
became the baseline, so an endpoint that served bob alice's order compared bob
with anon and read `enforced`. A set that names no baseline is now anchored by
the request as captured (`SessionSlot.with_captured_baseline`), on every
surface. The cost is the safe direction: a slot for the identity that made the
capture reads `same` until it is marked.

### 2026-12-23 — A mine that writes reads the target back

Mining a `PUT` judged each probe on its own answer, so mass assignment on an
endpoint that answers `{"ok":true}` read `0 found` while gori's value sat in the
account. After the run a `GET` of the same URL looks for the canaries, which are
unique per name. When one is there, a last write carries only a made-up name and
a second `GET` follows: an endpoint that keeps that keeps anything, and no name
is reported. The calibration's own made-up names cannot stand in for it, since
an endpoint that replaces the object has dropped them by then.

Writing is said, not gated: the operator picked the request, and mass assignment
can only be mined by writing. The read comes after the run and not after each
bucket, so an endpoint that replaces the whole object keeps only the last
probe's names. That miss is documented rather than paid for on every run.

### 2026-12-23 — A clean scan says what it did not test

"No issues" from an active scan read as "safe" while the time-based rules were
off and a number had only been tested as a string. `Active::Coverage` collects
the gaps in the engine and each surface prints them. A rule states its own limits
in `Rule#limits`, next to the code that has them. A rule that does not apply to a
request is left out, because naming it would bury the gaps that matter.

### 2026-12-23 — An active finding keeps the exchange that proved it

A finding pointed at the captured flow, whose request does not hold the payload.
Its probe is now filed as a History flow (`src:probe`) and named by
`probe_issues.proof_flow_id` (V58), beside `sample_flow_id`, which still names
the request to test again. A flow, not a new table: every surface can already
open, send and link one.

One proof per finding, written only when a scan persists and replaced only when
the severity rises, so rescans do not grow History. Neither the passive feed nor
an active scan reads a proof: a probe built from one would grow a proof per
proof.

### 2026-12-23 — Store and Settings specs can load the library in parts

A test of a database fixture or a settings file used to compile the entire
application through the shared spec helper. Both modules use the same
`Gori::Error`, so its definition now lives in `src/gori/error.cr`. The library
entry point and the smaller spec helpers load that definition directly.
The helpers share the test home and syntax defaults so a mixed run initializes
them once.

### 2026-12-23 — A `flow_id` send takes the edits the call names

#906 refused every request argument beside a stored source, because the stored
request used to go out and the arguments were only reported as ignored. The
refusal also stopped the most common agent test, "this request with bob's
cookie", which `gori run repeater <flow-id> -H` always did. MCP
`send_request{flow_id}` now merges `method`, `path`, `headers`,
`remove_headers` and `body` through the merge the CLI uses
(`Repeater::RequestEdit`), so what goes out is what the call describes. The
capture's own tokens stay literal and only the caller's expand.

`url` stays refused. It can name another origin, and the capture's cookies would
go there. `repeater_id` stays refused too: a session has `update_repeater`.

### 2026-12-23 — A diff of one-line JSON is laid out first, by whitespace only

A line diff of two minified bodies showed the whole body removed and added, so
the one changed field had to be found by eye. `Repeater::MessageDiff` re-indents
both bodies when both are JSON and at least one is on a single line. It uses
`RawJson.reindent` and never a parse and pretty-print: duplicate keys, key order,
number and escape spelling are what the comparison is for (P7).

The layout may not hide anything. A pair that differs only in whitespace goes
back to its raw lines. So does one whose changed part passes the line cap where
the raw lines fit. Every surface says which happened (`json_layout`), and
`--raw-lines` / `raw_lines` turns it off. Redaction runs before the re-indent, on
the body its rules were written for, and the count and the verdict still come
from the captured bytes.

### 2026-12-23 — Auto-calibration keeps a raw markup echo

`--ac` masks the payload's echo so its own words are not an anomaly, which made a
page that reflects `<script>` unescaped equal to one that reflects a nonce. A row
it is about to drop now stays when a payload holding `<` or `"` comes back byte
for byte in a response a browser parses as markup. A payload the row's own
calibration pages already hold, or one under three bytes, is no evidence. A lone
`'` and an echo in JSON or plain text stay noise. The run says how many rows went
and how many stayed, counting only rows its other rules had accepted.

### 2026-12-23 — A shape is one response or one echo, never both

Masking a payload also masks the page's own copy of the word, so `admin` got a
shape of its own on a page that echoes nothing. A row now joins the rows whose
response was the same unmasked (`Shape::Ids`). Passing ids along both relations
would merge different answers: "Welcome admin" for `admin` is the same response
as for `foo` and the same echo as "Welcome guest" for `guest`. So a cluster keeps
to one relation. The cost is that an id can depend on arrival order, so it names
a cluster within its run only.

### 2026-12-23 — The slowest row is a fact, not a finding

One 25 s answer among 40 ms ones was on a line nobody reads. `Fuzz::Timing` names
the slowest row when it is a second and five times over the run's median, from a
fixed histogram, so a long run keeps nothing per row. A timed-out send counts; a
refused one does not. The line gives numbers and the payload and no verdict,
since a slow hop looks the same.

### 2026-12-23 — Help search ends with the actions it did not explain

Help's sheet is written by hand and holds the keys worth learning, so a search
for an action outside it said "no matching entries" for something gori does. A
word search now ends with an ACTIONS section built from the registry: keys,
title, tab. The sheet at rest is unchanged. An action is matched on its title and
keywords only, since its keys or tab name would put most of a tab under any short
word. A search for a key or a section name lists none, and an action a shown row
already names is left out.

### 2026-12-23 — Encoding a selection is a palette action

Encode selection is on the Repeater and the Fuzzer as `menu: :palette` verbs, not
in `Scope::Editor`, whose verbs the palette does not list. `ReadEdit` replays
keystrokes, and a paste has no CR, so this one edits the buffer itself
(`SelectionEdit`): it encodes the bytes the selection is sent as, a CRLF as two
and an escaped `§§` as one `§`, and writes one undo step. It replaces only when
the selection is still what the picker was opened on. Both it and Insert marker
refuse a selection that takes part of a marker, and never repair one.

### 2026-12-23 — Similar is not the same

Authorize called two bodies the same when their SimHash was close. The hash skips
numbers, so two users' own order lists read BYPASS, exactly like a real IDOR.
`same` now needs identical decoded bodies. A similar pair is `review`, with the
number of values that differ. That also lowers a leaked page with a fresh token
in it, which is the price: such a page and a per-user page cannot be told apart
from two responses. So every summary counts what is left to review.

A caller with evidence of its own still takes similar as a match
(`Judge.verdict`'s `similar:`). Object id tests look for the owner's values in
the answer, and the cache deception check needs a cache hit and a control.

### 2026-12-23 — An active scan that tested nothing fails

`gori run probe --active` exits 1 when no active probe got an answer, as the other
sweeps do. The reason does not matter to a CI job: no scope, a scope for another
host, no selected flow and a dead target all printed an empty result and passed.
An issue at `--fail-on` still exits 3, since the passive half did find it.

### 2026-12-23 — An approval is for a request the operator can see

The card for a send named the tool and the host, so an agent's `DELETE` looked
like its `GET`. It now starts with the method and path, read from the flow, the
session or the call itself, and lists what the call changes. Names only: the card
is stored, and a header value is often a credential. The bytes are the agent's
choice, so a control character is drawn as a dot and cannot start a line that
reads as gori's own.

The answer is bound to what the card showed. A call that sends stored sessions (by
`repeater_id`, or as macro, retest or refresh steps) digests all that shapes their
send as well as its arguments: target, request, transport and outbound WebSocket
messages. The same call sends something else once one of them is rewritten.

### 2026-12-23 — gori's own mask is never saved over a credential

`update_repeater` took only a whole request, and every read masks credentials, so
an agent that changed one path wrote `Cookie: [REDACTED]` into the session. It now
takes the edits `send_request{flow_id}` takes, through the same merge, and refuses
a whole `request` that puts the mask where the session holds a real value.

This does not sanitize operator bytes (P7). Only a value the row still holds is
protected, `request_base64` writes the mask on purpose, and a send that carries it
goes out as written with a warning in the reply.

### 2026-12-23 — Quitting asks about results nothing on disk keeps

A Fuzzer, Miner or Sequencer session comes back with its project, but its unsaved
results do not, and quitting said so only for running jobs. An Authorize queue is
not kept at all. Fuzzer matches, mined parameters, collected tokens and requests
Authorize flagged now count as temporary work, so they take the modal that already
guards the temporary tabs. A run that found nothing does not ask.

### 2026-12-23 — An open Repeater tab takes a peer's answer once

Peer sync carried the request alone, so a peer's resend could not replace the
answer on screen. It also left a session an agent had created and sent reading
"not sent yet", which invites a second send. A tab that never held an answer now
takes the stored one, unless the request was rewritten after it was sent. A tab that
has one keeps it.

### 2026-12-23 — DOM hooks change the page, so the operator turns them on

DOM XSS leaves nothing in a response, so gori puts a script in the page
(`Gori::Dom`). That is the one place gori edits traffic to observe it. Four rules
keep it honest. The hooks are off on every project open and need a scope include.
No MCP tool turns them on. History records the origin's own response (P7), and a
note on the flow says the browser got another. An edited response held at
Intercept goes out as written, unhooked.

The script reports to a random path on the page's own origin, which gori answers
and never forwards. A CSP hash allows the script and a path source allows the
report, so the page's policy stays in force for everything else. A nonce or
`'unsafe-inline'` would have changed what the page itself may run.

The hook wraps the native setters and changes no value. `eval` is not wrapped,
since a wrapped `eval` runs in another scope, and `location` cannot be redefined.

### 2026-12-23 — A DOM row is a lead, and the list starts with the matched ones

A page writes to `innerHTML` all day. The list shows a write only when its value
holds something the page received (query, hash, message, `window.name`,
referrer), and `u` shows the rest. No row becomes a Probe finding: a value that
reached a sink may be escaped, and a page can send reports of its own. The host
is taken from the request that carried the report, never from its body.

`Dom::OriginCheck` reads a listener's source and reports the comparison it saw,
not a verdict. A handler that passes the event on reads `none seen`.

### 2026-12-23 — A side prefix on a one-sided field is that field

`resp.status:404` was refused with "did you mean `status:`", and `response.status:404`
was searched as text and found nothing. An agent writes both, because every HTTP
library spells them so. The prefix of the only side a field has adds no meaning, so
both now read as the bare field. The wrong side (`req.status:`) is still refused: it
asks for something that does not exist.

### 2026-12-23 — A resend keeps the reader's place

The Repeater opened every new answer at its first row, so watching one field across
payloads meant searching again after each send. The pane now stays on its row and is
only pulled back inside a shorter answer. An error or an event stream is a new
document and still opens at its top. `Ctrl-F` reopens with the last query selected.
It highlights and does not move, since in an editor a jump would take the caret away
before anything was typed.

### 2026-12-23 — A group is marked sub-tabs, and `^R` asks how

The Repeater had three ways to send several requests and two ways to say which
ones: `%%%` lines inside a pane for one connection, marked sub-tabs for a race and
a timing run. Each had a menu letter of its own, and the answers were stacked in
one pane while the tabs that sent them read "not sent yet".

Marks are now the only way to say which. `^R` on two or more opens one card with
the four ways to send, and a way the set cannot use is dimmed with its reason. One
tab or none sends as before, with no card. Every answer goes to the tab that sent
it, so its diff, Probe scan and stored response work as for a single send, and the
strip shows the statuses side by side. The transcript of all answers in one pane is
gone, which is the price.

`repeater.send-group`, `repeater.send-race` and `repeater.timing-analysis` are not
aliased: they took no keys of their own, and an old binding would skip the card.
The engines are unchanged, and so are `gori run repeater race|timing` and their MCP
tools. `%%%` is recognized only to split an old session (`Repeater::LegacyGroup`):
a request line must follow it, so a body that holds the line stays one request.

### 2026-12-23 — A mixed group is refused only when a capture's bytes would change

Refines the 2026-10-21 rule (#1666, #1670) that a race or timing group mixing untouched
seeds with drafts is refused. It also stopped the most common race there is: a captured
request beside a copy with one id changed. A group goes out one way, as evidence or as
drafts, and for most captures the two ways give the same octets. So the refusal now
compares them. An untouched seed that carries no token and is already in wire form joins
a draft group; one whose bytes would change (`$BIND`, `$GEN`, a bare LF) is still refused,
by session id. A group of seeds alone stays evidence, and `verbatim` changes nothing.

### 2026-12-23 — A saved run says whether it had a match rule

With no match or filter rule every response passes, so `matched` equals `sent`. The live
Fuzzer already says `no match rule` there, but a reopened run called every row a hit.
`fuzz_runs.match_rules` (V60) records it. Older rows stay NULL and keep reading as hits:
a rule every response met leaves the same counters, so nothing can be filled in.

### 2026-12-23 — Steps reports what changed, and says nothing about whether it is a flaw

Some flaws need the whole flow: pay left out, a coupon sent three times, another
user confirming the order. Nothing in gori sent a flow and then the same flow with
one thing changed. A retest replays a finding that is already known, a macro runs
before each candidate of a sweep, and marked sub-tabs go out together (the entry
above). Steps is a tab of its own (`Gori::Steps`), and the group send stays as it is.

The normal flow goes out twice. What differs between those two runs (an order
number, a clock) is left out of every comparison and listed, so a `≠` is about the
variant. What was learnt about a value holds for that value alone, its JSON path or its
line: an order total must not pass for another order number. It is still a lead: the same
mark is a flaw in one flow and a correct error in another, and only the operator knows
what the target promised (P4). So there is no pass or fail, `gori run steps run` exits 0
whatever differed, and an Issue is filed by hand from one cell, with a retest that carries
the expectation. A cell equal to the normal run can be filed as well, since "the same
answer without paying" is the usual form of the flaw. Where a retest would send something
else (a step as another slot, a flow without the session it logs in to), the Issue says so
and has none.

Each pass starts from the bindings the run began with, less the names the flow sets
before it first uses them. Without that, the variant that skips the login would go out
with the project's live session and look like a bypass. A name the flow only renews, such
as a sliding session cookie, starts from its old value in every pass, and a variant that
goes on with it says so. The run writes to a table of its own, so the project's live
bindings are the same after it.

A step points at a Repeater session and sends what it holds at run time, as a retest
step does. The variants are not sent when the normal flow is refused with a 4xx or
5xx, since a login refused five times over is also how an account gets locked.

Left out: steps sent at the same instant (the race does that), dropping a parameter
from a step, and suggesting the extract rules a flow needs.

### 2026-12-23: a race takes the payloads, N at a time

Refines: the 2026-08-16 entry "a race is a count on the plan, not a fifth attack Mode", and
[P4](#p4). PR #2338.

A race was N copies of one request and ignored the payload sets. The limits worth racing are
often per value (a one-time code, a coupon list), so the copies answered only half the
question, and `--race 20 -w codes.txt` sent the marker's default 20 times. A race now draws
from `Mode` and `Generator` whenever there is something to place, and the count is the size of
each group. It is still a count and not a Mode: what combines the payloads and how many leave
together are separate choices. With nothing to place, a race is one group of copies as before.
`Fuzz::Engine#grouped?` tells the two apart, from whether the plan gave the generator any set.

A group is dialled whole, released, and answered in full before the next one goes. So what the
sweep decides per request is decided per group here: a stop condition, the delay, the end of an
unanswered run, and what `max_requests` still has room for. Redirects, retries and the 429 wait
stay off, because a request sent again is not in its group any more.

A row's group is `index / size + 1`, and the saved run's label (`sniper · 20 at once`) carries
the size, so nothing new is stored. A macro's cadence must still be at least the group size.
Running the steps once per group on our own would share one value between requests the cadence
says get one each, and a one-time token spent 20 times reads as a guarded endpoint.

Left out: several endpoints in one group (the Repeater's marked sub-tabs do that), WebSocket
sessions, and a script engine.

### 2026-12-23 — A flow opened from another tab is a guest on History

Most tabs open a flow in History's detail, and leaving it dropped the operator on the
History list with the row and `follow` moved. The detail now remembers who opened it
(`Runner::DetailOrigin`), names that tab in its crumb and returns to it, reopening the
Probe or Issues detail it came from. History's cursor and `follow` are not touched, since
the flow is not a choice made in that list. Every way out does the same: `Esc`, `q`, `↑`
off the top, `←` off the first pane and a click on the crumb. Going to another tab by hand
forgets the way back, because by then it would be a surprise. Go to flow… is such a move: it
goes to History and selects the row there.

A verb that only asks something first (Mine parameters, Send to Sequencer, Send to Steps)
leaves the detail up under its card, so `Esc` on the card lands on the flow. The flow shared
with an agent (`selected_flow_id`) is the one the detail shows, not the list's cursor.

### 2026-12-23 — Authorize results become History flows only when an issue needs them

A result could be read a few lines at a time and handed to nothing. It now opens over the
tab, and the selected identity's exchange goes to the Repeater, the Fuzzer, the Comparer
and an issue. A run still records nothing: a queue under four identities would write four
flows a request, and most results say "enforced". Evidence has to outlive the session, so
filing an issue writes exactly the two exchanges it is about (`src:authorize`, the identity
in `source_ref`) and links both. A cancelled form writes nothing, and a retry after a busy
store does not write them twice. The rows carry the time each request was sent, and a request
gori refused to send is not an exchange, so it is never filed.

The request handed to the Repeater or the Fuzzer is a capture's bytes under another identity,
so the tab is evidence, linked to that capture: `$NAME` and `§` in it stay literal.

Add issue takes the lexicon's `a`, so Run all moves to `A` in the space menu. `⇧R` is
unchanged. Send to Repeater is in the family only: `r` and `⇧R` both run this tab.

### 2026-12-23: a smuggling confirm on one connection is High

Refines: the 2026-11-19 entry on CL.0 and the downgrade classes (#1931). PR #2340.

The differential sent a smuggle and a `GET /` on one connection and called an odd answer to the
second one Critical. Two things were wrong with that. It judged the answer without knowing the
normal one, so a follow-up that plainly got the smuggled path's 404 did not count. The rule
now asks for `/` and for a canary path on their own first, and confirms when the follow-up
gets the canary path's status in place of its own. A site that answers every path alike
cannot show it.

And one connection cannot tell a back-end shared by every client from one held per client. The
first is an attack on other users, the second reaches only the sender. The rule therefore says
"confirmed on one connection" and stays High. Asking on a second connection is a separate,
operator-started check, because a hit there may land on someone else.

### 2026-12-23: a smuggling finding is confirmed on a second connection, and only when asked

Refines: the entry above. PR #2341.

`SmugglingConfirm` answers the question the Probe rule leaves open: does the desync reach other
users? It is an action on a finding, not a tab. A tab would need its own target, request and
result list for a check that takes one finding and returns one verdict.

- **It asks every time.** A hit may land on a visitor instead of on gori, and that cannot be
  taken back. The hidden request is a `GET` for a path that does not exist, so the visitor gets
  a `404` and nothing is written.
- **Controls come first, and again after.** The same rounds run with a harmless twin of the
  attack. An answer that names the hidden path settles it at once. One that only matches its
  status needs a second hit and then clean harmless rounds, because a site may answer that
  status now and then on its own. On scripted sites that did so for 1 to 15% of requests, that
  cut false confirmations from 16% at worst to 3.4%. Four attack rounds instead of six paid for
  it, so the bound stays at 48 requests.
- **Another connection is asked before the same one.** A hit there makes the second question
  pointless. Pipelining is judged last, because only a hit on the same connection can be
  pipelining.
- **Pipelining is told apart by who finds the request, not by a wait.** A mirrored request hides
  one that only a front-end reading the other way would find. Waiting for a body does not tell:
  a back-end that answers early looks like a server on its own.
- **The verdict replaces the finding's severity, up or down**, and a later lead from the same
  origin does not raise it again. A finding covers a host, so a lead from another port still
  may. A check that shows nothing leaves the finding alone: it is not proof of safety.
- **A send gori refuses ends the check as `inconclusive`.** Reading it as "no answer" made a
  spent request budget look like a target that is safe.
- **CLI and MCP save by default**, unlike the TUI's card, because running it a second time to
  save would repeat the risk.

Left out: 0.CL through `Expect` (a hit needs a page that answers early, which differs per
server), attacks that do more than show the flaw, and a script engine.

### 2026-12-23 — Link… in the Fuzzer means the selected result

Extends the Authorize entry above to the Fuzzer, whose results are not History rows either.
Link… attached the session, a template plus a run, so an issue filed from a hit had no host and
no evidence. With RESULTS or a result's detail focused it now attaches the row: its exchange is
written to History (`src:fuzzer`, the session and row in `source_ref`) when an issue or a note
takes it, never before, and once per row while the run is open. An issue freezes a copy, as it does for any flow, and
the session is linked beside it. From the other panes, the sub-tab strip and the tab bar Link…
is about the session, as before, and the card's title says which of the two it is.

It is not a second verb: Link… is already where an issue is filed on this tab. A request
rebuilt from the template, one gori held back, and a WebSocket session link the session alone
with the reason. A send that failed on the network is filed with its error, as Authorize does.

A row that followed redirects pairs the payload's request with the last hop's response. That is
what History records for a sweep, but frozen evidence is one exchange, so the pair is not left
to be read as one: `HistoryRecord` writes it as the flow's advisory, on every surface, and the
issue's notes repeat it. The row also keeps its send time, one for a whole group. A saved run
stores neither that time, nor the hops, nor whether its HTTP/2 header names went out verbatim:
a reopened run's rows are filed under the time the run started and say nothing of the rest.

### 2026-12-23: captured bytes keep their provenance when they change tools

Refines P7's provenance axis and the 2026-10-21 evidence entry (#1670). PR #2343.

A security review of gori itself found roads that carried a capture into another tool as text
alone: a frozen Evidence row, a Fuzzer or Miner result, a JavaScript endpoint in the Sitemap, and
the Repeater's send to the Fuzzer, the Miner and the Sequencer. The receiving tab read it as a
draft, so a page's own `$ENV.X` was filled in, and its own `§…¦exec:…§` ran, on the operator's
next `^R`.

- The text that arrives carries the names it came with (`RepeaterView#captured_seed`), and the
  receiving tab holds them as its evidence baseline. The rule is still per NAME, so what the
  operator typed into the source tab resolves in the next one as it did before.
- In a source-map fetch the page wrote the URL, so it takes no `$ENV` or `$BIND`, and a slot's
  headers go along only when the map is on the flow's own origin.
- A reopened tab reads its provenance off the row, and a deleted flow used to clear it. The row of
  a capture with no flow now holds `flow_id` 0 (`Store::CAPTURED`): no schema change, and an older
  gori reads it as a capture whose flow is missing. It is written only when a draft would send the
  captured bytes differently (a token, a `§`, a bare LF in the head), and only while the tab holds
  no name or `§` the capture did not bring (`Store.typed_over?`). Which names were typed is not
  stored, so a mark would leave the operator's own `$ENV.TOKEN` unfilled after a restart, with
  nothing on the screen to say so. A tab with both is a draft once its flow is gone, as before.

The same review closed roads around decisions already made here. MCP asks `exec` on every call
that stores a command chain (`create_steps`, `save_as_repeater`, each part of a `%%%` text). An
env var is part of what an armed refresh step sends and of what an approval card showed, so
changing one disarms the slot or asks again: `set_env_var` itself stays ungated. A rule that
answers with a local file or folder reads the operator's disk for whoever asks the proxy, so MCP
asks `exec` to write or enable one, and `list_rules` masks credentials as every other MCP read
does (`gori run rewriter` prints them: its reader owns the project). And QUIC follows the
2026-11-29 rule that an `:undecided` host is not contacted before a request is judged.

On Windows the system looks for a bare program name in the current directory before `PATH`, so a
project folder could supply the `code` or `python` gori runs. `ProgramPath` resolves every bare
name from `PATH` first, and refuses one that only the current directory has. A name found in
neither place still goes to Windows, which can start a Microsoft Store alias that a `PATH` walk
cannot open. A name with a path in it is run as written.

### 2026-12-24 — Reflected values: a view, not a finding

`Space Z r` marks where a response repeats a value its request sent, in the Repeater's response
and the History detail. One engine (`src/gori/reflections.cr`) answers for the TUI,
`gori run show --reflected` and MCP `get_flow reflected:true`.

- **It observes.** Probe decides what is a vulnerability; this says where a value landed and
  which special characters came back as sent, and leaves the judgment to the operator. It files
  nothing and has no severity.
- **A value is matched through its escapes, one character at a time**, so a half-escaped value is
  one hit that says which half. Matching a list of encoded spellings misses exactly that case,
  which is the one worth testing.
- **The verdict is always read from the original bytes.** The pretty and `\u`-decoded views only
  decide where a mark is drawn: a view that decodes `\u0022` shows a quote the response never sent.
- **The request is the one on the wire** for that response, not the editor's text, which is
  already the next request. Each earlier send keeps its own.
- **No chord and no new level-1 letter.** It is a Display… member with a saved state. Stepping
  reuses `^F`: an empty query used to match nothing, and now lists the marks while they are on.
- **Bounded, not backgrounded** (P6). It runs once per response opened, over 256 KiB, 64 values
  and a fixed count of comparisons, and says `partial` when a bound stopped it.
- **The headless output is opt-in and never holds the value**, only the input's name and the
  position, so a redaction profile has nothing to hide in it.

Left out: path segments (short and everywhere, so mostly noise), values whose case the server
changed, and the hex, diff, whitespace and transcript views, which draw other lines.

### 2026-12-24 — A masked header says which value it hides

Every credential header read `[REDACTED]`, so an agent comparing two users' requests, or
looking for the login that set a cookie, could not tell one value from another without
`include_sensitive`, which is the exposure the mask exists to avoid. `Redact.mask` now writes
the tag body redaction already used (`[REDACTED:<8 hex>]`, an HMAC under the install's key)
wherever a header's value is masked. Env values, provider tokens, proxy passwords and the
samples of a parameter listing keep the plain mask, since each stands beside the name that
identifies it.

A tag is a claim that two values are equal, so a value gori does not hold whole gets none: one
cut by a reply cap or kept short by a Fuzzer extract, and one that is not valid UTF-8. A cap
the caller chooses would also let them read a tag for each prefix. A History column cell is
masked before it is cut.

The key is needed the first time a mask is printed, and that is a read. It lives in
`redaction.key`, not in `settings.json`. Saving settings from a read replaced a file with a
typo in it by the factory defaults, brought back a section another process had removed, and
wrote the secret into a `--config` a team shares. `redaction.salt` in an install that has one
still wins, so its old tags keep their meaning, and it stays where it is. When the key cannot
be written the mask carries no tag, because a tag from a key that dies with the process would
say "different" about equal values in the next one.

### 2026-12-24: a tab's digit, pressed again on the bar, enters its body (#2350)

A digit selects a tab and stops on the bar (#19), and `↵` stops again on the sub-tab strip, so
six of the nine default tabs took three keys to reach a pane: `5 ↵ ↵`.

- **The second press is the one that enters.** `Runner.digit_enters?`: only on the bar, only on
  the tab the digit names. One press still selects and nothing more, and from the strip, the body
  or the `0:Tabs` stop the digit still lands on the bar. It resumes the pane `↵ ↵` would, in the
  mode that would find it in.
- **Accepted: a doubled digit in text typed on the bar goes in too,** and the letters after it are
  then the tab's keys, not refused with directions (2026-11-14). Pasted text is dropped there as before.
- **`↵` keeps stopping on the strip.** Sending it straight to the body would turn the `↵ ↵` hands
  already know into "enter, then edit the request".
- **Said where it saves a key.** The tab bar's footer and the "press … to enter the body" toast
  name the digit on a tab with a strip. Without one, `↵` is as short and already named.
- **A saved Repeater session opens on REQUEST**, as one sent from History does. TARGET stays the
  start of a `^N` session only, whose URL is a placeholder.

### 2026-12-24 — An archive's description is data, not the operator's guidance (#2352)

Refines: 2026-11-17 (#1911). A project description reaches an agent as guidance from whoever set
the project up, and an imported archive's was written by whoever packed it. Import keeps the text
for the operator and stores its digest beside it (`Project::IMPORTED_DESCRIPTION_KEY`); while the
two match, the handshake and `description_note` call it data from an archive. A digest rather than
a flag, so a write from any surface, or from an older gori, ends the mark with nothing to clear.

### 2026-12-24 — A captured chain runs once the operator has opened it (#2352)

Refines: 2026-12-23 (captured bytes keep their provenance). A capture's `§` is inert until the
operator marks something in that tab, and then every `§` in the buffer is live, a page's own
`§x¦exec:…§` included. The send is now refused, naming the command, until the operator opens that
marker's chain and saves it. Pasted curl text asks with a second `Enter`, since the paste is
where the marker comes in. `gori run repeater create` prints a note and does not refuse, because
nothing there renders a marker.

- Every command waits in a tab whose capture holds a `¦`, raw or behind an escape
  (`CapturedText`), the operator's own included until they save it once. Comparing the text of
  the two did not hold: a page can leave `x¦exec:…` for the operator's `§` to close over, and
  **Convert body to…** decodes, joins and re-escapes what it wrote. Counting how many escapes a
  conversion had used up did not hold either: a page adds escapes of escapes, and an operator who
  types over an escaped value looks the same. The row of such a tab stays a capture once its flow
  is deleted.
- A source map on another origin than its script is a URL the page chose, so it is judged like a
  redirect hop: only a configured scope that includes it lets it through, and `--allow-unscoped`,
  which the operator gave for the script, does not. MCP asks for the map's host by name.

### 2026-12-24: redo, and undo in every input (#2356)

Refines: the 2026-09-12 keyset entry and the R1 exemption for READ-mode edits (2026-10-02).

- **`⇧U` in READ under both keysets, `^⇧Z` wherever it arrives.** `^R` is vim's redo and gori's
  send, so it was never a candidate. `^⇧Z` alone would not do: many terminals send it as `^Z`,
  which undoes one step more. They are two verbs, because `^⇧Z` answers in INSERT too and a
  letter cannot.
- **Redo joins `EDITOR_EDITS`.** The Repeater's menu spells Paste cURL `U`. A dropped `space`
  redoes an edit the operator had undone, in the focused buffer, and undo takes it back.
- **An undone step is kept as its inverse, not as a copy of the buffer** (`UndoState#restore`),
  so redo costs what undo did and the two stacks have the same byte cap.
- **One-line inputs share `LineUndo`.** The owner keeps the text. A value loaded over it from
  elsewhere drops the history, so undo never brings back another session's TARGET.
- **A retarget moves with its request, both ways.** Redoing a followed redirect brings back the
  hop's request and its TARGET together, so neither step can leave the credentials of one origin
  under the address of the other.

### 2026-12-24 — A fuzz archive waits for the disk, and a queue is bounded by bytes (#2363)

Refines: P6. A result append used to refuse the row when four batches were waiting for SQLite, so
that nothing on the way from the socket waited for a disk. The effect was that 100 answers of 2 MB
kept 32 rows and failed the save, while the confirm card promised that every result is spooled.

- **The append waits.** Its caller is the fiber that drains one run, so what slows down is that
  sweep. The proxy, the Store writer's other callers and the render fiber never append. A refusal
  is now a real failure: the disk is full, the byte budget is spent, or the writer died.
- **Waiting needs a bound upstream.** Every queue of results is limited by bytes as well as by
  rows (`Fuzz::ByteGate`), since 256 rows of a 2 MB response are half a gigabyte.
- **The TUI spool runs with `synchronous=off`** (`Store.open(durable: false)`). SQLite's fsyncs run
  on the one scheduler thread, and once the spool kept up with large responses they held the
  proxy. The file dies with the process, so it has nothing to make durable. A project database, and
  a run saved into one, keep `synchronous=normal`.
- **Progress is a value, not an event in the queue.** A droppable event in a full queue keeps the
  oldest snapshot, so the consumer now asks for the counters when it is about to wait, and at most
  every 50 ms while it is not.

### 2026-12-24 — An active scan is parallel across hosts, never within one (#2373)

Refines: 2026-12-24 (#2359), where one silent host still cost every other host its turn.

- **The host is the unit** (`Probe::Active::HostQueue`): one worker per host at a time, so a host
  sees the requests it saw before, in the same order, and rate-limit, lockout and timing checks
  keep the quiet target they assume. A host is the machine gori dials. Its ports share a turn, and
  so do names a host override sends to one address. Names that DNS sends to one address do not: a
  CDN would fold a whole project into one turn.
- **Four, up to 16** (`probe.concurrency`). What grows with it is what a shared front end sees.
- **A request smuggling pipeline goes out alone** (`WireSender`). It may leave half a request
  behind a front end other hosts share, and one of gori's own requests would be answered for it.
- **The number changes how long a headless scan takes, not what it reports.** The cap is charged
  in capture order, a skipped flow's unit goes to the next in line, and the coverage samples name
  the first endpoint of the scan rather than the first to fail.
- **The live queue has a share per host**, so one busy or silent host cannot fill it. The manual
  run keeps its own fiber and only shares the pipeline's lock.

### 2026-12-24 — Notes are saved while they are typed (#2375)

Refines: P6, and the rule that an issue's notes left through the READ/INS chip were not stored
until the operator came back and pressed `esc`. A note used to reach the project only on leaving
its editor, and in the Notes tab the first `esc` was not leaving, so a closed terminal or a
dropped SSH session took everything since. Now a pause of two seconds saves, and typing without a
pause saves every fifteen (`Tui::Autosave`). `esc` in Notes saves on the first press, as it does on
an issue.

- **It never decides a conflict.** Where another session changed the same text, an explicit save
  adds a copy of the note or asks which version of an issue's notes to keep. Neither may happen to
  somebody in the middle of a word, so the autosave writes nothing, stops, and shows `● unsaved`
  until the operator saves.
- **It never waits for a lock.** SQLite's busy handler stops the one scheduler thread for up to
  five seconds, the proxy included (`exec_task_ok(wait: false)`). A refusal is tried again, a second
  later and then less often, and is not counted as lost capture.
- **Nothing on screen moves**: not the mode, the caret, the undo history or a note's id. An issue's
  notes are stored with secrets masked, as before, and the editor takes the masked text at `esc`.
- **A READ draft is stored too**, by the autosave and on every way out. Which of the two came first
  must not decide whether text is kept.
- **Not on a signal.** `SignalGuard` still makes no store call, for the reason written there, so
  the seconds since the last save are what a closed terminal costs.
- **The cost, accepted:** agents and other sessions read half-written text, and text typed and
  deleted again may have reached the database file.

### 2026-12-24 — A peer's answer follows the request it answers (#2376)

Refines: 2026-12-23, "An open Repeater tab takes a peer's answer once", where a tab that had an
answer kept it even after a peer rewrote the request.

- **The pair stays honest.** Once a peer rewrites a tab's request, the tab follows that peer: the
  answer it stores for the new request replaces the one on screen. A peer's edit alone keeps the
  old answer, as an edit made here does.
- **The operator's own answer still wins.** A resend of the same request replaces nothing, and a
  send from the tab ends the following.

### 2026-12-24 — A sweep says which `$BIND` went out as text (#2376)

Refines: 2026-10-25 (#525), where only a single send reported it. The token still goes out
literally: this is a report, not a refusal.

- **It is recorded where the bytes leave** (`Fuzz::Sender#unresolved_bind`), so fuzz, mine,
  sequence and minimize share one answer. A payload that spells `$BIND.X` is a test case and never
  counts, and neither does a request that never connected.
- **A minimize that sent one saves nothing.** Its probes were anonymous, so the header that carries
  the session looked removable. `Report#applicable?` decides this for all three surfaces.
- **Not covered:** Discover's headers and the race and timing sends.

### 2026-12-24 — A refused request costs nothing of `max_requests` (#2379)

Refines: 2026-12-24 (#2376) and the budget rule of request macros, where the cap was charged before
the scope gate answered.

- **The cap counts what left gori.** `Fuzz::CappedBackend` hands back the charge of a send the gate
  or the project budget refused, so Fuzzer, Miner and Sequencer agree with the project's own
  budget. Two excluded payloads used to end a `max_requests: 2` run that had sent nothing.
- **`sent` still means payloads tried**, refused ones included. `requests` is the wire count, and
  MCP `fuzz_status` says so when a run has refused payloads.
- **The dispatcher waits before it calls the cap spent**, because a payload in flight may still
  hand its charge back.
- **A capped run ends after `max(max_requests, 10,000)` refused payloads.** The cap is what admits a
  candidate set of any size, so a run whose every payload is refused needs an end of its own. It
  reports `budget_exhausted`, as its payloads are left untried.

### 2026-12-24 — A live condition that cannot match is refused (#2379)

An extract rule's `when` and the intercept filter share `InterceptFilter`. There `status:>=foo`
matched no message, `-status:>=foo` matched every one, and both were saved as working rules.

- **`InterceptFilter.refusal` names the term** for every surface that stores or applies a finished
  condition: an unknown field, a `status` or `port` that is not a number, a `proto` other than `ws`
  or `http`.
- **Typing in the TUI's intercept bar is not refused.** A half-typed condition there is normal.

### 2026-12-24 — A Repeater save never overwrites a peer's edit (#2385)

A tab with unsaved edits does not take a peer's rewrite of its row, so that nothing the operator
typed is lost. Its next save then wrote over the peer's version without a word.

- **Both are kept, and nobody is asked.** The save compares the row with the version the tab last
  read, inside its own write (`Store#update_repeater(expected:)`). When they differ, the peer's
  version keeps the row and the operator's becomes a new tab right after it, as a note does.
- **Every save path does the same**, leaving the tab, the project or the program included, since
  the save on the way out is the one nobody watches.
- **Only the request side counts.** A peer's stored answer is no conflict.

### 2026-12-24 — Run history lists the runs no session owns (#2385)

An agent's `save_results` and `gori run fuzz save` store runs under no Fuzzer session, and the TUI
listed only the active session's own. The operator could not open what the agent had saved.

- **They are listed on every tab, and on an empty one**, with who saved them and their target.
- **One opens in a tab of its own**, on the first request it kept. Loaded into the tab in front, its
  answers would stand under a template that never sent them.
- **The run stays unowned.** A tab that claimed it would delete it on closing, as a tab does with its
  own runs. So reopening the project does not restore it: only a session's own latest run is.

### 2026-12-24 — `5 5` ends in the body wherever it starts (#2387)

Refines: 2026-12-24 (#2350). Pressed on that tab's own chip, the first `5` already went in and the
second climbed back to the bar, where the next key is the app's: `i` holds all traffic.

- **A second press within 500 ms of the one that entered is spent** (`Runner::DigitPress`), ahead
  of the text gate, since the body may resume in a field. Any key in between parts the two.
- **A later digit still climbs to the bar.** Without the time limit it would do nothing once.

### 2026-12-24 — A held message edited back to its own bytes is not edited (#2387)

Refines: [P7](#p7). The intercept editor remembered that a key had changed something, so a message
undone to its start was still guarded as edited, and went out with its Content-Length recomputed.

- **The buffer is compared with the held bytes** after every edit, and before the Content-Length is
  brought in line: on a message held with a wrong length, the reflection would undo the undo.
- **Equal bytes mean the untouched forward**, the one an unopened message gets.

### 2026-12-24 — `body:` reads a chunked body reassembled (#2389)

Refines: [P7](#p7), whose derived projections include the search index. gori stores the wire form, and
the index tokenized it as it was, so a word on a chunk boundary matched neither half.

- **Only well-formed chunk-size lines come out** (`ContentDecode.unframed`). What follows the last
  chunk stays searchable, since a smuggled tail is what an operator looks for, and a body stored
  without the framing its head declares is indexed as it is.
- **`body~` and the index-free `body:` of a colour rule still read the stored bytes.** They run in
  SQL over the BLOB, and `body~` is the way to search the framing itself.
- **Flows indexed before keep their entries.** Re-indexing a large project on upgrade costs more
  than the few words it would recover.

### 2026-12-25 — Authorize asks the baseline twice, and names an answer that decides nothing (#2390)

Refines: 2026-12-23 (Similar is not the same), 2026-09-02 (a denied baseline). Two responses cannot
tell a leaked page with a fresh token from a per-user one. A third can: the baseline's own second
answer shows which values change on every request.

- **One more send, for a `GET`, and only when an answer has the baseline's shape** (`BodyDiff`: the
  same separators in the same places, most of it equal). It goes last, so a timestamp the others got
  lies between the baseline's two. `Target#sent_count` holds it, and so does `Plan#send_bound`.
- **`same` needs every difference to be such a value.** One that keeps a part which stands still
  (`/u/5/x1`, `/u/5/x2`) covers only a value that shares it.
- **A baseline can be denied at 2xx or 3xx.** A redirect to a sign-in page, a JSON refusal at 200, or
  a redirect or sign-in form where the capture holds a page. 3xx used to be left to the Location rule,
  which called two trips to `/login` a bypass.
- **`different` means refused.** A busy server, the baseline's page under a 3xx or 4xx and a redirect
  back to the same URL are another status class and no refusal, so they are `review` with the reason.
  So are matches that hold for everybody: an app shell, `OPTIONS`, a slash or HTTPS redirect.
- **A retained credential is a note, not a verdict.** gori cannot tell an app-wide `X-Api-Key` from
  the one that let the identity in.
- **Public files are passed over only when nobody named them**, and only on the response's own word:
  a private upload looks like a logo from its URL.
- The cache checks and object id tests pass `similar: Same` and check a match themselves. They get the
  summary rules, and not the second send.

### 2026-12-25 — `--ac` compares what an answer says, not only its size (#2392)

Refines: 2026-12-11 ("`--ac` is not ffuf's `-ac`"). Status, length and words were all a row was held
against, so an answer that swapped one word for another of its length was noise, and so was anything
a page that echoes the payload had to add, since such a page's length was not compared at all. Over
generated targets with four odd answers each, 88% of those were dropped.

- **A row of a sampled size is held against what the samples agree on** (`SampleAgreement`): the
  words all of them have, header and cookie names, the media type, the fixed ends of a `Location`,
  and `grpc-status`. Values never count, and neither do the payload's own words.
- **What they do not agree on is not judged.** A word or header that all samples but one share turns
  that check off: the next row may be the next to differ. A sniper run pools this over its positions,
  whose three samples each agree by chance too often.
- **One header keeps at most five rows.** Six samples miss what one server in ten adds, and a long
  sweep then reports a tenth of its rows. Words and redirects have no such cap, because a hit list
  cut short without a word is worse than a long one, and a new cookie is what a login sweep wants.
- **An echo has to account for the length** (`Matcher#echo_accounts?`). The samples say how often
  the page repeats the payload, and a row may be as long as that many copies of it, in any spelling.
- **The band stays as wide as the jitter shown, except where the page says why it varies.** A row
  that differs from a sample only in a value the samples varied is noise at any length of that value
  (`Drift`), as is one within 16 bytes on a page that echoes and jitters. This closes most of the gap
  2026-12-11 left open without widening the band for everyone.
- **Samples go out in parallel and wait a rate limit out**, as the sweep does. A grouped race still
  takes one at a time: it is timed against a target nothing else is talking to.

On those targets missed answers fall from 88% to 13–17%, and false rows stay near 1% for one position
and 2.4% for six. What is left: a page that rotates between texts of one length, all six samples on
the same one, reports the other; and a target whose own words vary hides a word that is new.

### 2026-12-25 — Authorize replays four flows at once, on connections no two identities share (#2394)

Refines: `Engine.live`'s rule of a connection per send. Its reason is that NTLM and Negotiate sign in
the connection, so one identity must not ride another's. Between flows of ONE identity it cost two
round trips out of three.

- **`Lane` holds one worker's connections, keyed by identity** as well as origin, transport and SNI.
  A request with an NTLM or Negotiate credential, and an unsafe method, take a new one. Only a run
  over many flows has lanes. A cache check still dials for each send.
- **Flows run side by side (`Sweep`), identities do not.** The baseline comes first in each flow, and
  results are handed over in selection order. An unsafe method waits for all before it and runs alone.
  So does every flow while an identity's slot refreshes itself: the login can end the session another
  flow is about to send, and its 401 would read as enforced.
- **Four, and no setting.** A browser opens six connections to a host. `WINDOW` bounds how far the
  others get ahead of a slow flow, since their answers wait in memory.
- **A captured response body over 256 KB is not kept.** Only the sign-in form check needs it, and its
  answer is taken first (`Round.lean`).

### 2026-12-25 — Authorize reads a refusal at 200, and what a baseline lost since its capture (#2405)

Refines: 2026-12-25 (#2390). Over 109 generated situations with a known answer, 37% of the verdicts
that should have been open were `same` or `different`, and most refusals at 200 were left at `review`.

- **An answer is read for what it says before it is compared.** `Envelope` (a JSON error, or JSON
  without data), `Bounce` (a page that only sends the browser on), `Refusal.denies?` (a sentence) and
  the gRPC status. A field nobody listed counts as data, so an unknown shape stays `review`.
- **No body is a refusal while it holds what the baseline got.** Every `different` that rests on a 2xx
  body goes through `Round#holding`. A share is not enough: the longer the baseline's list, the more of a
  record may stand beside the denial (a GraphQL answer with one field refused). So one value that names
  something is (`Told#gives`): a whole value of the data in JSON, a number or a mail address on a page.
  What every answer has is left out first: the site's footer, an envelope's code, time and paging, the URL.
  Two reviews that wrote their own leaks found 49 of 150 and 242 of 432 read as `different` before this.
  The cost is `review` for a refusal that repeats a support number outside the footer.
- **An action is judged by less.** For a method that is not safe, an empty answer, a script that moves on
  or a 404 is `review`: it may have been carried out, or have failed because the baseline had just done it.
- **`Barrier` is a third thing, neither served nor refused:** a busy server, a bot check, a CSRF token
  that is the baseline's. For the baseline it is a denial, for anybody else `review`.
- **Another user's record stays `review`.** Same keys with other values can be a function that should
  not have answered at all. Only a page that shares neither values nor markup with a baseline that
  stands still since its capture is `different` without saying why.
- **The capture is a free earlier answer from the baseline.** It settles most per-user pages without the
  second send, and shows a baseline that is turned away now. It cannot say that a value changes on
  every request, so `same` still takes the send.
- **No baseline answer, no other sends.** They had nothing to be compared with, and a dead host held each
  for a timeout.

### 2026-12-25 — Authorize waits for a server that asks it to, and asks a question once (#2405)

Refines: 2026-12-25 (#2394). Four flows at once trip a small rate limit, and every answer after that is a
429, which decides nothing. The run was over in seconds and had to be done again.

- **`Patience` belongs to the origin, not to a worker.** All of them wait out the pause one was told of, and
  a safe request is sent again, twice at most. Three waits in a row that did not help end the waiting: the
  origin means it, and the operator gets the 429s. One identity or one page that is refused while the rest is
  answered gets six, or a limit on anonymous clients held a run of 100 flows for 38 minutes. It takes
  `Pacing` from the other sweeps.
- **A host that does not answer is left alone for a minute** once five different pages got nothing. More
  than are in flight at once, and none counts while another page is answered: three slow reports side by side
  must not write off the pages behind them, which may be the bypass. By path, since one that holds every
  request open is a poll. The rows read `error` and name the reason.
- **A query replays a request once.** The question is the URL, the session, the body and every header that is
  not a `Referer` or a cache validator, and the captured status. Flows named by id are always replayed.
- **An identity that is only ever asked to sign in gets a hint, not a verdict** (`SignedOut`). `different` is
  right for each row, and a run whose second session ran out still proves nothing about that user.
- **The passive replay reads a flow without its bodies first.** Most are passed over for what the row and
  the head say.

### 2026-12-25 — The Miner reads the page, and doubts the target before the name (#2407)

Refines: the Miner's rule that a size outside the calibrated band nominates and a same-width control
confirms. On generated targets that vary the way real pages do, it missed half of the hidden names,
since 1% of a 60 KB page is 600 bytes. When a session ended mid-run it confirmed most of the list.

- **What the calibration pages all say is a baseline too** (`Miner::Content`): the words and numbers
  each of them has, and every word any of them used. Header values and cookie names count the same
  way (`Fingerprint.header_facts`). A value only counts by going missing, never by being new.
- **A quiet difference is a nomination, never a finding.** A control sent after the probe has to
  lack it, the first one at a location is asked twice, and three confirm rounds have to agree with
  each other. What a control shows is learned as the page's own, so both sets only narrow.
- **An allowance is measured, never assumed.** A page that writes "Page Size" for `pageSize` returns
  words the control does not (`Reference#apart`). Granting that to every page that prints names hid
  small effects on each pagination link, and sizes nobody could compare are not judged at all.
- **One control serves every probe sent before it** (`control_after`). Buckets that differ because
  the page changed do so together, and one answer settles them all.
- **A size has to stand apart from the control as well as from the band**, and be the same size each
  time. A change that only half of the rounds repeat is dropped: a parameter does it every time.
- **Before a status the baseline never had is held against a name, the untouched request is asked**
  (`turned_away`). If its answer changed too, everything asked since the last good answer is asked
  again after a wait. A run that cannot get the old answer back stops, because each further probe is
  one more request at a login page or a WAF. If the page changed under the same status, the run is
  calibrated again, at most eight times.
- **A name can be the reason the target turned.** Names that were out at two turns are asked one task
  at a time, first in the queue and in eighths, and one that is alone when it happens again is left
  out by name (`logout`).
- **What a control cannot settle is untested, not clean and not learned.** A trial with a hit and an
  unanswered round goes on. A made-up name that comes back beside a candidate is a suspicion, and a
  control without the candidate decides whether the page prints everything (`debug` does that too).
- **A status that comes and goes for the same request is a property of the location** (`Report#loose`):
  such an answer is asked again, up to three times, before it counts. The baseline is the page the
  target serves when it works, not its first answer, which could be the error page.
- **A location where three controls in a row are refused is given up**, and its names are untested:
  something in front of the target now refuses whatever carries an unknown name.
- **The built-in list has 816 names instead of 434**, at about five more requests per run. It had no
  camelCase and almost no proxy headers. The header names go to every location: a second list would
  need its own accounting in every surface to save less than one request.

On those targets, both versions given the same names, recall rises from 47% to 97%, and from 21% to
96% where one request in five fails. False findings fall from 792 to 9 over 10,000 runs with nothing
hidden, and from 118,000 to none over 3,000 runs where the target changes on the way. A run with nothing
hidden takes 14 requests instead of 16, and 19 with the longer list. Not covered: a small effect on a
large page whose every response has new words, a block of text the page already has, and a parameter
that only reacts to a value such as `1` or `true`, which every run still says.

### 2026-12-25 — a body index that can only say no, so `body:` is never short (#2402)

Supersedes the FTS5 trigram table (V1, V4) and the `FTS_BACKLOG` refusal. That table held the first
8 KiB of each uncompressed text body, so `body:` missed most of what a modern page carries: a word
deep in a script, anything behind gzip or br, `é` where JSON says `\u00e9`. `body~` read the stored
bytes instead, found other flows for the same word, and ran a regex over every body to do it.

- **The index answers "no" or "maybe", and the body answers the rest.** `body_signatures` holds one
  Bloom filter per flow over the three-character runs of its decoded bodies, about one byte per
  distinct run. A query asks it for the runs any match must contain, then `gori_body_match` reads the
  flows left. A flow that has no signature yet is a maybe. So a result does not depend on how far the
  indexer is, and the refusals and "still indexing" notes that said it might be short are gone.
- **One reader.** `BodyText` says what a search sees of a body: decompressed, unframed, and whether it
  is text. The index and the match both use it. A change there needs a migration that empties `sig`.
- **`body~` uses it too**, when its pattern has a literal it cannot match without
  (`SafeRegexp.required`). So do `rpc:` and `llm:`.
- **What it costs.** Indexing whole decoded bodies takes about four times the CPU the first 8 KiB took,
  still in the idle writer, a batch at a time. FTS5 over the same text took 7 to 10 times what this
  does. A word found nowhere takes 5 ms over 12,000 flows where the table took 0.1. A word shorter
  than three characters has no run to look up, so it reads every body.
- **The queue moved out of `flows`.** A NULL `sig` is a flow to index; clearing `fts_dirty` rewrote the
  flow's whole row, its body with it. V63 drops `flows_fts`, leaves that column at 0 and queues every
  flow, so an upgraded project is searched correctly at once, and slower until its writer has been
  idle for a while.
- **A read of bodies yields whoever asks (P6).** It can decompress every flow in the project, and most
  callers brought no `QueryControl`. `Store#controlled_query` gives such a query one of its own.
- **Only `/` and characters outside ASCII match their escaped spellings.** An escaped ASCII character
  (`%40`, `\u003c`) matches as typed: every `@` and `"` in a needle would cost its literal scan.

The same round made three terms agree with the screen. `dur:12` and `size:3.4k` match what the column
shows, rounded. `status:<400` leaves out a flow that failed with no response, whose stored 0 was never
a status. An address (`localhost:3000`, a pasted URL) is looked for across the columns it spans.

### 2026-12-25 — The Miner reads a refusal, and waits out an outage (#2413)

Refines: 2026-12-25 "The Miner reads the page, and doubts the target before the name (#2407)". A
location that refused every width was left with reflections only, and an API with a strict schema
refuses every name it does not know: on such targets the Miner found nothing.

- **A refusal is a baseline** (`Report#gates`). Where one made-up name by itself is refused with a
  4xx or a 500 while the untouched request is fine, an answer that is not that refusal is the
  signal. 401, 403, 407, 408 and 429 are about who asks or how often, so they stay as they were.
- **A name is known when it is not answered as a made-up one of the same shape is**
  (`confirm_known`). Three times in a row each is sent by itself, one after the other, and the two
  answers are compared with each other, never with calibration: the clock in the refusal, a server
  error now and then and what is said to any name with a dot in it are in both. It takes another
  status, a name that only one of them mentions, or a phrase of the refusal that is missing. A
  phrase more does not count (`did you mean [sort]?`), and neither does the size.
- **The width follows what the refusal says.** One that prints every unknown name is mined in
  buckets, and the name it does not print is the find. One that prints the first name, or none,
  says only that some name was unknown, so each name takes a request. No bisection can do better.
- **A page that prints every name it does not know is read for the one it leaves out**
  (`Miner::Listing`), also at a 200. The find needs a made-up name of the same shape beside it to be
  printed, since a page may drop long names or write `page_size` in its own way. A word the page
  also says by itself has to be missing from a control's page as well.
- **A page that leaves out most of a bucket is another page**, not a list of finds: a permalink is
  gone with the page it stood on. It is judged and bisected like any other difference.
- **A location that stops naming names is given up**, and its names are untested.
- **No answer is doubted like a wrong one** (`gone?`). Before a failed request is held against its
  names, the untouched request is asked. If that gets no answer either, the run waits and asks
  again, up to six times with doubled pauses, and then stops. It also stops at the ninth outage with
  no name tested in between. Before, the first one switched the search for a hanging parameter off
  and wrote off every bucket that failed after it.
- **A name that showed a signal is asked once more when its confirmation is cut off.** It is the
  last one to write off for a broken connection.
- **A target seen to drop requests has to do it four times for a name**, and a 5xx has to come three
  times in a row. A control that is dropped there is asked again, and its round does not count.
- **A page served for a moment is not the page's own movement.** When a control gets another page,
  a second one is asked before it is learned, and a second calibration is dropped when the first
  page is back.
- **A word every page said equally often counts when it comes more often** (`Content::Moved#more`).
  It finds a repeated block on a long page, which the size cannot show.
- **A `content` find needs a made-up name of the same shape to leave the page alone.** A page that
  cuts names at 12 characters says a new word for each long one, and 45 of the built-in names were
  reported there.

On generated targets, both versions given the same names, recall rises from about 24% to 99.7% on
APIs that refuse or list unknown names, from 37% to 99% where the target is down for a moment, from
85% to 94% where it drops one request in five, and from 97.3% to 98.9% elsewhere, with no more false
findings. A run takes about 5% more requests, and one per name at a refusal that does not list them.
Not covered: a small effect on a page whose every response has new words, which would take each
bucket twice, and a parameter that only reacts to a value such as `1` or `true`.

### 2026-12-25 — text is searched as it reads, and `header:` is the header lines (#2411)

Refines the body index (#2402), which undid escapes only for `/` and for characters outside ASCII.
`body:user@example.com` missed every login form that posted it (`user%40example.com`), `path:검색`
missed every browser request for it, and `header:https://evil.test` missed the `Location` that
carried it encoded.

- **One home for how text is spelled.** `Spelling` turns a needle into the pattern of its encodings:
  percent-encoding for a target and a header, and JSON escapes and HTML entities as well for a body
  and a WebSocket message. `QL` and `InterceptFilter` both use it, so a condition tried in History
  holds the same messages.
- **A letter, a digit, `-`, `.` and `_` have one spelling.** No encoder touches them, so `%61` is a
  payload rather than an encoding, and `~` compares bytes as sent for whoever is looking for one.
- **The literal is tried first.** A target with no `%` in it, or a body with nothing that starts an
  escape, never reaches the pattern. A target that has one costs a regex on every miss: over 20,000
  flows, half of them escaped, `path:` went from 1 ms to 7.
- **A pattern has a size, and a cost.** PCRE2 refuses one past 64 KiB, which a kilobyte of pasted JSON
  reaches, so a longer needle has the one spelling it was typed in. A run of backslashes is one thing
  to match, read from its first one: as separate characters, seven of them before a quote spent the
  match limit on a 159-byte message, and a limit reads as "no match".
- **The index holds a body's text twice**, as it is and with every escape undone, and `lookup` leaves
  out the runs of a needle that a match could spell half one way and half the other. V64 empties the
  signatures V63 wrote. They would answer "no" for a body that matches.
- **Two characters are a word in Korean, Chinese and Japanese.** The index holds those runs too, so
  `body:검색` no longer reads every body. Two ASCII characters still do.
- **`header:` starts below the start line.** With it, `header:ok` was every 200 and `header:login`
  every request to `/login`. `path:`, `method:` and `status:` read that line, and `header~` reads the
  whole head.
- **`ttfb` stays out of the list index.** In it, `ttfb:>390` over 860 MB took 2 ms and not 60. But
  building that index reads past every body: 1.3 s from disk under the write lock, on a project a peer
  waits 5 s for, and one damaged body would keep the project from opening.

### 2026-12-25 — The Miner sends a name again with the values a switch waits for (#2417)

Refines: 2026-12-25 "The Miner reads a refusal, and waits out an outage (#2413)". Every name went out
with a random value, so `debug=1` and `admin=true` answered like the untouched page and the run said
only that it could not see them.

- **The random value goes first, and alone.** It is the only one a reflection can be told by, it finds
  most parameters, and its findings do not wait. Then each of `Config#values` is one pass over the
  names that were not found. Several values cannot share a request: they would need the name twice.
- **`1` and then `true`.** On generated targets the two find 98% of the switches that take any truthy
  value, 92% that take only `1` and 98% that take only `true`. `0` and `false` are a choice in the
  popup, since they find what is switched off. A word (`role=admin`) has to be named.
- **The controls carry the value too** (`Inject::Seed#carrying`). A page that reacts to a `1` wherever
  it stands does so for the made-up names, so it is not a find.
- **In JSON a literal goes as itself.** `"1"` is another type than `1`, and strict schemas refuse it.
  Every other value goes out with the bytes it was given, a line break in a header included (P7).
- **A method that writes gets none unless they are asked for.** A random value is not a valid flag,
  and `true` is: `PUT {"admin": true}` would switch it on. `values` is therefore nil until somebody
  chooses, the request decides, and the popup's choice is not remembered for the next mine.
- **One calibration does for all.** When the untouched request is still answered as at the start,
  only the controls are sent again, and what the run learned of the page's own movement is taken
  over (`Content#recall`). With nothing hidden, taking it over brought the two passes from 34
  requests to 27, and their false finds over 4,800 runs from 11 to 1.
- **Where each name takes a request of its own, the values are the operator's to choose.** A refusal
  that says only "invalid request" may be about the value, but there every pass costs as much as the
  first, 800 requests and more. By default the run leaves such a location out and says so, and no
  surface claims that it was asked (`Engine#values_sent`). The popup's row says `(auto)` until it is
  moved. A refusal that lists the names is read a bucket at a time and gets the passes.
- **`names_total` counts a name once per pass,** so a run cut short cannot look finished. The surfaces
  call them checks when there is more than one.
- **The read-back comes before the second pass.** It recognises a stored field by its random value,
  which the next pass writes over. A field that is stored only when it is `true`, and never shown,
  is still missed, so the note about what was left says that the values went out after it.

With nothing hidden, 816 names cost 22 requests with a random value alone and 49 with both passes.

### 2026-12-25 — A page nobody fetched is a route, and never a flow (#2422)

Refines: [P3](#p3), [P4](#p4), [P6](#p6), and 2026-12-23 "DOM hooks change the page, so the operator
turns them on". A single-page app moves with `history.pushState`, which sends nothing, so the Sitemap
showed such an app as one document and its API. `PageRoutes` brings the pages back from two sources.

- **`Referer` first, because it costs nothing.** The next request a page makes names it. That needs
  nothing in the page, no switch, and works on a project captured last month. It misses a page that
  asked for nothing, a hash route, and a site whose `Referrer-Policy` hides the path.
- **The DOM hooks for those three.** They change what the browser is served, so they stay the
  operator's switch and gain no second one. The script listens to `navigation`'s
  `currententrychange` and wraps nothing: a wrapped `pushState` is one the page can see. A browser
  without `navigation` reports what `popstate` and `hashchange` say, and misses a `pushState`.
- **No query is reported or stored, and no fragment that is not a path.** An OAuth answer comes back
  in the fragment, and a hash router rewrites it to `#/access_token=…`, which reads as a path. So a
  route loses its parameters, and one that still gives a value to a name is none. A rare route such
  as `#/tag/a=b` is lost with it, which is the cheaper mistake.
- **Only what a client sent.** The Referer of a Repeater or Fuzzer request is somebody's payload.
- **A derived row, like a JavaScript reference.** No method, in no count, and History, QL and the
  exports never see it. Unlike one it needs no scan and no toggle: each is a page a client was on.
  A hooked page can report what it likes, so the origin is the one the report was sent to.
- **A hash route hangs from its document** (`/app/#/orders`), so ids fold and tags stick as they do
  on a path. That is no URL and no request target: the copy, the scope rule and the crawl use the
  address or the document, and there is no request to write for one.
- **It says "no request fetched it", so that is asked of the flows** and not of the tree, whose own
  read stops at `SITEMAP_MAX`. A page from the browser's cache fits the words too, and is listed.
- **The `Referer` half is not stored.** The answer is memoized on a reading of both tables (newest id, row
  count, and for the reports their times), and only added flows are read (`bench/page_routes_bench.cr`). `source` comes off
  `idx_flows_list`, since in the row it sits behind the bodies.

### 2026-12-25: The Miner asks for the names the page itself uses (#2423)

No list has `shipTo` or `order[ref]`, however long it is, and a name that is not in the list is never
found. The answer to the untouched request is read anyway, and it often spells them out: in its forms,
in the queries of its links, and in the keys of its scripts and its JSON.

- **The engine reads them, so there is no option.** `Engine#take_page_names` runs once, after the first
  calibration. It costs no request to learn them, and all three surfaces get the same names. This is
  not a read of the project's captures, which stays opt-in on the CLI and MCP (#1352): the page is the
  run's own answer. Script files are not fetched, since the run was allowed one URL.
- **Behind the names somebody asked for, before the list** (`Engine#asked`: `--name` and `--payload-from`).
  A run that is cut short has asked for the likeliest first. `names_total` grows by what is new, and the
  run's note says how many and names three.
- **A listing is told of its candidates last.** `Listing#watch` keeps the counts of the names it is given
  and drops the rest, and nearly every one of these names stands on the page. Told of the old list first,
  a page that prints what it ignores looked as if it had listed them all.
- **The target chose these bytes.** Only what is shaped like a field's name is taken
  (`Params.field_name?`, the rule for JSON fields), 200 at most, two of a numbered family, and nothing
  that `Env` reads as a token: a finding called `x$ENV.API_KEY`, sent on to the Repeater, would hand the
  operator's secret to the page that made the name up. ASP.NET's `ctl00$user` is lost to that.
- **A name that takes something away is not sent on a guess.** `?delete=1` may well do it, and the value
  passes send exactly that. `PageNames::TAKES_AWAY` is a list of words, so another word for it gets
  through, and `--name` still sends any of them. The built-in list is not filtered: it was the operator's
  to read before the run. `__proto__` and its like are left out for the same reason: what they do to a
  JavaScript server stays done.
- **The width is settled before the names are known.** A name so long that a full probe of its like would
  not fit is left out (`Engine#fits?`), because a short probe is padded up to that width.

### 2026-12-26: The Miner sends a name with the value it suggests (#2423)

`format` waits for `json` and `role` for `admin`. A random value, `1` and `true` do nothing for either, and
a pass over every name for each such value would cost more than the run. The name itself says which one to
send.

- **One more pass, with a value per name** (`LikelyValues`, spelled `@likely` on every surface). The last
  word of a name decides, or all of its words. About 200 of the 816 built-in names suggest something, and the
  others are not sent again. `Engine#total_names` counts what each value is for.
- **A value has to differ from what the application takes by itself:** page 2 and not 1, `false` for what is
  on already, `xml` where the page is JSON, English where the page says that it is in another language.
- **A finding says what was sent,** `format=json`, so the Repeater and the CLI repeat just that.
- **The controls carry the same values, but not beside the same names.** A made-up name gets the values of
  the table in turn, so a page that reacts to `admin` wherever it stands does so in the control too, where the
  target takes that many parameters. Where it does not, a finding has to survive one more request:
  a made-up name with the value the finding was made with (`Engine#named`). It falls when two of those do
  the same: one stray answer had cost 3 finds in 100 on a target that fails now and then.
- **What a page says about the values is not its constant text.** A strict API quotes each value it refuses,
  so all of its refusals said `json` seven times, and each bucket with a real name in it seemed to lack one:
  800 requests instead of 50 (`Content#disregard`).
- **One value may be what a filter refuses.** Where it drops the connection, the names of that value are
  reported as not tested, once one of them has shown it, and the others go on
  (`Engine#unanswered_value?`). The width that such a value forces is not kept for the values after it.
- **Left out on purpose:** `method`, `action` and `impersonate`, whose likely values do something, names such
  as `delete_user`, and names that take their last word back (`no_cache`, `skip_validation`).
- **Known limits.** A server that keeps the value in its session (`lang=fr`) answers the control with the new
  page too, so that name is missed and the session stays that way. A page that prints values without their
  names costs up to a few hundred requests more, since `echo` is measured on names.

Against made-up servers of which each waits for the value in the table, such names went from 0% found to
86%, for 6 requests more when nothing is hidden (52 to 57 on average) and no more false finds in 4,800
runs. How often a real service waits for just that value was not measured.

### 2026-12-26: The Miner compares a page piece by piece (#2430)

A page was read as a bag of words. A parameter that sorts the list the other way round changes no word and
no count, so it was never found. And one advertisement that is another one each time spoiled the whole
page: every page had a new word, so new words said nothing any more, wherever they stood.

- **Landmarks take the page apart** (`Miner::Content`). They are the words and values every calibration page
  says equally often and in the same order. Two of them the wrong way round are a list in another order. What
  is between two neighbours is a sum of its words and values, and a sum that no page had is a change there,
  also where the word itself says nothing: a number, a word the page says elsewhere, or any word at all on a
  page that writes new ones.
- **It only nominates, like the rest of `Content`.** What a control moves is the page's own from then on. A gap
  that varied is not read again, and landmarks that moved are none. A control that moved the page by itself is
  followed by another one before the find is dropped, twice a pass at most: where a label comes and goes, the
  next is likely calm.
- **A page that puts something new anywhere is told by its calibration.** When each page changed a gap that
  the ones before had not, the next request will too, so gaps are not read there. Nor are repeated words when
  every other page repeated yet another one. Such a page used to be bisected down to single names with nothing
  hidden, 140 requests instead of 50.
- **A gap is known by its two landmarks, never by their numbers.** An answer can be judged after the target has
  turned and another page has been calibrated, where the numbers mean other places or none at all.
- **Made-up names stand where real ones would.** They all began with `zz`. In a list in alphabetical order that
  is behind the last row, so no control ever moved a row, and each real name moved every row below it. Now they
  begin with any two letters.
- **The two that vouch for a single name stand right beside it** (`Canary.near`). `accessToken` becomes
  `accetxKvqzr`: the same row in a sorted list, the same first letters where a page cuts names or groups them.
  They part from it within its first word, or its second after a separator, since a target may take any
  `x-forwarded-…`. And they have to move the page where the name did: a label that came with them does not count.
  Each is one the page has said no cut piece of (`Content#said_piece?`). Two that differ only behind the cut
  come back as one word, so the second seemed to change nothing, and a page that cuts names at 12 characters
  had `authorization` reported in one run of four.
- **A gap that holds a printed name says nothing, once the page is known to print names.** Taking the name
  out of the sum was not enough. A page that lists what it was sent in alphabetical order puts the markup
  around each name in another place, so no control was in the same gap and single names were confirmed.
- **The work grows with the page and not with its square.** `Content#changed?` compares two running totals,
  since a shuffled page has thousands of gaps that each span most of it, and the scan must not hold up the
  proxy (P6). Pages near the 1 MiB window have no landmarks: what the window cuts off is another tail for
  each request.
- **The built-in list has both spellings of a name** (`user_role` and `userRole`) and more names for access,
  plans, storage and listings: 1,018 instead of 816, one or two requests more per pass.
- **The run's own `__gcb` is not a name the page uses,** though a page that writes its query down shows it.

On 60,000 made-up runs, each page with up to three kinds of noise, finds went from 65-86% to 83-99% on the
noisy pages, with 55 false finds instead of 82. Reading a 20 KB page takes about 50 microseconds instead of 18
to 40. **Known limit:** on a page with something new in another place each time, a parameter that only adds words
the page never said is still missed, and a number often is where a label comes and goes.

### 2026-12-26: The Miner tries names inside the request's own fields (#2434)

A made-up corpus of pages was nearly used up, so the engine was run against servers that read requests the
way frameworks do. It missed most of what was hidden there and reported fields of the request itself.

- **`user[role]` beside `user[name]`.** PHP, Rails, Express and ASP.NET read such names into one object, so a
  field they do not mention is inside it (`Inject.containers`: brackets and dots, in the query and in form
  bodies). Every name goes there too, in a pass with its own calibration, since the inside of an object may
  refuse unknown names where the outside takes any. Two places at most, each costs what the outside does.
  Items of a list (`items[0]`, `items[1]`) are one place. A `user[role]` that the page or the list has goes out
  in that pass and not in the one outside, where an answer about the names beside it would hide it.
- **What holds a field is in the request too.** `user=x` beside `user[name]` replaces the object, and was
  reported as a find on most of these pages. The same goes for `id` beside `Id` where a target reads names in
  any case: a third spelling is sent, and when it acts as well, the find is another name for what is there.
  Those names go out by themselves, so no other name is suspected for them.
- **No conditional headers on a request that reads** (`FlowRequest.unconditional`, the list Authorize drops).
  A browser's capture often has `If-None-Match`, and `304` for everything has no differences in it. A write
  keeps them, and `Range` stays: both are part of what was asked.
- **Names from complaints** (`Missing required parameter: reportKind`, `"loc":["query","tenant_ref"]`). They
  come first. Prose gives 40 names at most, and a word of a sentence counts only when it is spelled like code
  or stands where a name would. A wrong one costs a place in a bucket.
- **Values from the page.** `tab` takes the value the links of the page give it least often, and `sort` a field
  its JSON list is not in the order of. Only names of what a page shows do so: `?add-to-cart=12` stays the
  operator's. A built-in value that a link has as well stands, since the last link of `?lang=fr`, `?lang=en`
  is the page as it is. The page is remote: what it says goes out only when it is shaped like a name and
  holds no token of the operator's.
- **What one pass learns stays with it.** A width of one inside a strict object was kept for the passes
  outside, which sent 6,151 requests instead of 1,138. The words that come and go in the answers of one place
  were forgotten in the other as well, and `sort=name` was missed. They are carried over only where a made-up
  name gets the same page in both.
- **The words of a printed name are not the page's.** A refusal that says `user_id is not allowed` is a word
  longer than one of `kqzx`, so every name of two words was asked twice: 1,411 requests to 1,037 where each
  name is asked by itself.
- **Left out:** names that only show once a parameter that was found is set. The page with that parameter is
  another request, and mining it reads its names. Fields of a JSON object that refuses unknown ones only there.

### 2026-12-26: A query about the address covers the page routes (#2422)

Refines: 2026-12-25 "A page nobody fetched is a route, and never a flow". No `/` query but one of `tag:`
terms drew a route, so `path:/orders` hid the one row that was called that. MCP had the opposite fault:
`include_routes` listed every host's pages whatever the query said.

- **A route has an address and nothing else, so that is what a query may ask.** `PageRoutes::QUERY_FIELDS`
  are host, port, path, url, scheme and scope, and plain text goes with them. One term about anything else
  leaves out every route, a negated one too: nobody got an answer other than 404 from a page nobody asked
  for. The CLI and MCP name the field. The tree does not, since the entries it draws are the answer. A term
  QL drops is dropped here as well, or the pages would answer another query than the requests beside them.
- **The SQL the flows are matched by judges them too** (`Store#matching_routes`), on a row made of each
  address. A second reading of the grammar would drift from the first, and with this the rows of a page and
  of a request for it come and go together. `scope:` alone is asked of the rules first, because they judge
  a hash route on its document, as the lens does.
- **A host with a page that matches and no request that does keeps its row,** and says `0 paths`. The count is
  of requests and stays so.
- **A query does not bring back a host that something else hides.** A lens or Untested may hide it, or the read
  may have stopped short of it, and then a request there may well match. The tree under a query cannot tell
  why a host is missing, so `PageRoutes.pick` asks. It also asks which folders on the way to a page a request
  did reach: `/app` is not "never requested" because the query was for `/app/users`. Both are index seeks,
  because the tree is read again at every poll. Reading those origins whole held the screen for 0.2 s with
  twenty of 10,000 endpoints. The `routes` of MCP are a list beside the endpoints and no tree, so only the
  query and its `tag:` terms filter them.
- **`-tag:` takes the folders and the host it empties with it.** A bare host row now says `0 paths`, and one with
  nothing below it would say that of a host the filter had excluded.
- **JavaScript references stay hidden under a query.** A reference is a guess at an address, often with a
  hole in it (`/users/{expr}`), and a filter that is right about those is another question.

### 2026-12-26: An application that needs the DOM hooks is told so (#2422)

Refines: 2026-12-25 "A page nobody fetched is a route, and never a flow". A request to another origin
carries only the origin in its `Referer`, so an application with its API there has no route without the
hooks, and an empty tree looked like an application without screens.

- **The host row says it, in front of its count** (`screens need DOM hooks`). It takes no row and no key, and
  it goes when the hooks are on for the host or one page is known. The CLI and MCP write a sentence. gori does
  not turn them on by itself: they change what the browser is served, so they stay the operator's switch.
- **What the application is told by is a guess, so it is a narrow one** (`PageRoutes.unseen?`): no route, at least
  five JSON answers to a `GET` on another origin for each page the origin answered, and pages at fewer than four
  addresses. A `POST` is most often telemetry. A site that answers its screens itself has nothing unseen, however
  much it reads: StackBlitz loads its editor as JSON from a CDN. Of 38 public sites, 14 of them not used to
  choose the rule, it named one, and that one was right. **Known limit:** an application is missed when it reads
  by `POST` (GraphQL), or when a chunk of it that was loaded late has named one screen.
- **It is not judged under a query that hides the routes.** Nobody expects them there.
- **`#users/5` is a route as well.** Backbone and Ext JS write one so. Without the slash in front it has to start
  with a name and hold no `=`, which leaves out a token, a URL and the coordinates of a map. Headings are left
  out by the page, the only one that can: an element called `Input/output` makes it a place. One word stays a
  place, because most are. **Known limit:** the page is asked once it is parsed, so a heading a script adds later
  is taken for a route. Asking later would lose the screen a guard turned away in the meantime.
- **`pushState` is still not wrapped,** for a browser without `navigation` either. The page could see it, and
  Chrome 102, Firefox 147 and Safari 26.2 all have `navigation`. **A service worker** that answers the page keeps
  the script out of it, and nothing gori does can change that. Both are in the guide.

### 2026-12-26: A rate-limited run settles at the rate it is allowed (#2444)

Against a server that took ten requests a second, a Fuzzer run of 300 payloads tested 40 and called the rest
"rate-limited". Each payload was sent again twice and then kept its 429, and the run gave up for good after five
refusals in a row. The Miner had learned to wait for as long as something got through (#2362), but only for itself.

- **One gate for every sender of a run** (`LimitGate`). The Fuzzer, the Miner and the steps of a request-time macro
  wait on the same clock. A step answered 429 is one more thing the target said about its rate, so it is waited out
  and sent again. This refines 2026-09-29 (#1350), where a failed macro was never retried: any other failure still is not.
- **A learned gap, not only a wait.** Twenty workers released at once spend a small allowance at once, and most of
  what they sent is wasted. So the run remembers how many answers came in the time since it was last told off, sends
  no faster than that, and speeds up while it is left alone. A named `Retry-After` is a floor for the wait.
- **Out of patience is five waits and a full minute, both in a row without one answer.** Five waits alone were
  7.5 seconds, less than one window of a per-minute quota that names no `Retry-After`. The Miner keeps five waits:
  it splits a refused group, so a target that stays shut costs it more.
- **A payload refused for what it says does not slow the run.** A locked account gets 429 at any rate, and holding
  the run for each of those left less than one request a second when one payload in twenty was refused. So a request
  refused a second time waits by itself, and the next new request tells: a limiter refuses that one as well, for it
  came even later. After three such payloads, with none sent again and answered, the run takes every 429 for one of
  them (six on a target that was seen to limit the rate too), until a payload that was refused is answered after all or
  ten new ones in a row are refused. When such a stretch turns out to be about the payloads, the run waits for one
  twice as long before it stops again.
- **One payload is sent again up to eight times, counting only the refusals that came while others were answered**,
  and three times once the run knows that refusals are about the payloads. When everything is refused it says nothing
  about this one.
- **In doubt, one payload is given up after a quarter of the minute.** With one connection, or at the end of a list,
  nobody else is asked while a refused payload waits, so a locked account and a locked-out client look the same. The
  run gives up that one and asks the next. It does this once until the target answers again, and on a target that was
  seen to limit the rate only for a payload that was found to be the matter before.
- **A race never waits**, and `--no-backoff` keeps every 429 as its row, as before.

Known limits: a WebSocket handshake answered 429 is not waited out. A single payload refused for its content costs about
15 seconds when nobody else is answered meanwhile, and a stretch of ten or more in a row costs about a minute, once or
twice in a run. A target that refuses payloads and limits the rate as well is slow to tell apart: 1,000 payloads against
50 a second took one to four minutes. `--no-backoff` or `--mc 429` avoids the waits. A limiter that lets very little
through (one request in two seconds, or a window of 20 seconds with a single connection) can still leave a payload or
two untested, and the run counts them as such.

### 2026-12-26: What a Fuzzer run holds, and what it leaves (#2444)

- **A random token is one value, whatever its pieces look like.** A base64 or JWT value holds `+ / - _`, and the
  response shape judged each piece between them alone, so a login page with a fresh nonce was a new cluster in every
  second row. A run of 20 to 2,048 such characters that reads as random is now one placeholder (`Shape#find_blob`).
  A path of plain names stays as it is, and the words beside a token stay readable. A labelled id (`requestId-<hex>`)
  and a code made of names (`Auth2-Errors-UserNotFound`) are not random text, though on some draws they change between
  cases and digits as often: the first keeps one case for 8 characters or more, and in the second near half of the
  letters stand in a row, or its pieces are shorter than five characters on average. A piece of 12 characters or more
  with a digit, or of 24, is judged by itself, whatever label it has.
  `Shape::VERSION` is 2, so a cluster id from an older run does not match a new one.
  **Accepted:** some codes made of names are folded too (`IsAdminTrue_CanWrite1`, or `E1001-UserNotFound-V2-Api` with
  `E1002-BadPassword-V2-Api`), and a short token with a label is still a cluster of its own in about one row of ten.
- **A deleted run is gone at once, and its rows follow in batches.** One statement for 500,000 rows held the writer,
  and capture behind it, for half a second. The run's row and the count of its results are one transaction, and
  `reap_fuzz_results` then deletes at most 1,024 rows or 8 MB at a time. Nothing lists rows without a run, and
  `fuzz_runs.id` is never used again. A store that closes finishes the job first. What a killed process leaves goes
  with the next delete, or when a session that captures opens the project. An archive leaves such rows out of
  its copy: deleted responses must not reach whoever it is handed to. An index for matched rows was considered and
  left out: it needs a migration of every project.
- **MCP keeps 256 MB of rows for all finished fuzz jobs together.** Each job may hold 64 MB and a hundred are kept.
  Past the total, the jobs that ended first lose their rows and keep their counters and clusters, and `results_emptied`
  says where the rows are.
- **Four GC markers at most** (`gc_markers.cr`). The collector starts one per core, and on a heap of a few MB fourteen
  of them spent their time waiting for each other: a collection took 2.2 ms with fourteen and 0.4 ms with four. A
  number the operator set in `GC_MARKERS` stands. This is for the whole program.
- **The open-file limit is raised at start** to 10,240 or the hard limit. A program that launchd starts gets 256, and
  300 connections against a healthy target failed. When the limit is still met, the error says so instead of calling
  the target unreachable.
- **`gori run fuzz save` ends in order.** A closed terminal, a second `Ctrl-C` and a reader that went away
  (`| head`) used to leave the saved run at `running` without its last rows. Now the run stops, prints nothing more
  and keeps every answer to what it had sent (`FuzzReader`). A closed terminal answers a write with EIO, as a failing
  disk does, so the terminal is asked again. `nohup` still keeps a run going.
- **A POST that got part of an answer is not sent again by `--retries`.** The target had acted on it. A retry also
  takes a rate slot like any other request.

### 2026-12-27 — Project selection and the MCP catalogue at startup

`gori run --project` and `gori mcp --project` share the registry's lookup order. An exact ID wins
even when another project has that slug. Lookup reads each candidate's ID first and loads only the
winning display name on a hit. A copied ID or two slugs that differ only in case still need the
listing's activity order, as do the names in an ambiguity error. Only those matches need timestamps.

The catalogue measurement recorded on 2026-09-23 now uses the serving `Tools` instance. Each
instance keeps its own `tools` array for its lifetime, since the startup filters and permissions
stay fixed across project switches. The banner, `tools/list` and usage log share those bytes.
Argument validation uses the property names collected as the filtered schemas are emitted,
including aliases. A call before the first listing builds the same catalogue. Request IDs and
protocol-specific cache hints are written separately for every response.

### 2027-01-02: A Fuzzer response is read where it differs from the ones before it (#2546)

- **A page like the last one is fingerprinted around its difference.** `ResponsePages` already knew how far two
  responses agree at each end, and the response shape was still folded over the whole body, twice when the page echoed
  the payload: half of the run's processor time on pages of 60 KB. `Shape::PageFolds` keeps marks of the first page's
  plain fold, 256 bytes or more apart, and a later page is folded from the last mark before its difference to the first
  mark after it where both passes stand alike. For that the hash is a polynomial, so a known stretch is added in a few
  steps (`Sink#splice`). Around a place where the payload is masked the page is folded too. A run whose pages share
  nothing keeps fewer and fewer of them, and `spec/fuzz/page_folds_spec.cr` holds every key against the plain fold.
- **A long run of letters that reads as a name is kept.** `UserNotConfirmedException` and another exception of 24
  letters or more folded to one value and shared a cluster. Of random texts of letters alone, one or two in a hundred
  read as a name and stand apart. `Shape::VERSION` is 3, so a cluster id from an older run does not match a new one.
- **Every request takes a rate slot.** A keep-alive request sent again on a fresh connection, and the warm-ups of a
  race, went out beside `--rate`. They are in it now, and a stop ends the wait.
- **A live run is paged up to the lowest index still out, saved or not** (`Fuzz::DonePrefix`). `get_fuzz_run` paged the
  stored rows of a run still going by offset while rows landed below. A run another process writes cannot be known that
  way, and `paging_note` says so. A row is stored a second after it came at the latest (`Persistence::BATCH_AGE`).
- **Probe scans a sweep's rows for 25 ms of a tick.** What is left goes first in the next tick, before more results are
  taken, so the run waits and the keys do not.
- **A restore nobody asked for does not move the focus** once the operator has moved or types.

Known limits: the chunk sizes of a chunked body go out as written, and gori says so instead of changing them. A run whose
last write meets a database locked for more than five seconds stays `running`. `--auto` marks nothing in a multipart body.
