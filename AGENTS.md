# AGENTS.md: working on gori

gori is an intercepting proxy and workbench for **authorized** security testing, written in
Crystal and shipped as one binary. It sits in the loop between a client and its target,
capturing every request and response as a *flow* you can intercept, replay, fuzz, and scan
across HTTP/1.1, HTTP/2, WebSocket, gRPC, and SSE.

Three entry points, one engine layer underneath: `gori` (TUI), `gori mcp` (stdio JSON-RPC for
agents), `gori run <sub>` (headless, for scripts).

This file is the short version, and it is the whole contract for a change that stays inside
one subsystem. [DESIGN.md](.github/DESIGN.md) is the long one, and its numbering is
load-bearing: source comments cite principles as `(P4)`, `(P6/P7)` and sections as
`DESIGN.md §4`.

- Changing behavior? Read **Invariants** below first — those three are what changes get wrong.
- Adding or moving a TUI key or space-menu row? **TUI keys** lists the rules the boot checks and
  guard specs hold you to.
- Committing? **House rules** has the commit, CHANGELOG and pre-commit checklist.
- Adding a subsystem? DESIGN.md, then back here.

## Invariants: three things not to get wrong

### 1. Malformed input is the payload (P7)

A security proxy that sanitizes its operator's bytes is broken. The captured wire bytes are
canonical; parsed columns and pretty views are derived projections.

- There is **no** stdlib `HTTP::Request` parsing anywhere on the proxy path.
  `src/gori/proxy/codec/http1.cr` is a byte-exact sans-IO codec: it flags `malformed?` and
  keeps the octets rather than rejecting. `serialize_head` is the identity function.
- **The axis is provenance, not byte values.** The same octet gets three different answers:
  - **operator bytes** (imported HAR, an MCP `raw` request, a replay) go out verbatim, never
    sanitized. See the comment at `src/gori/import/builder.cr:105-112` and
    `src/gori/repeater/url_request.cr` (`raw` / `normalize_raw`, shared by MCP `send_request`
    and `gori run send`).
  - **page-authored bytes** (a crawled `<a href>`) get percent-encoded where they merely
    break, and refused where they *frame*. See `src/gori/discover/url.cr` (`encode_unsafe`).
  - **remote-chosen bytes** (a redirect `Location`) are refused outright, not repaired. See
    `src/gori/fuzz/engine.cr` (redirect following).
- The predicate has **one home**: `Codec::Http1.request_token_safe?`. Do not re-derive it next
  to a new caller; that exact shape has already recurred three times (#390, #394, #397).
- Scripted WebSocket compression (`Repeater::WsDeflate`) is opt-in and never runs on the
  proxy path. Compress only unshaped TEXT/BINARY messages; explicit neutral shapes such as
  `rsv=0` still mean verbatim. Decoding charges the session budget for the larger of the decoded view
  and retained wire bytes, and bounds empty-block work as well as output size (#1897).
- Request framing rejects any obfuscation (`obfuscated_header?`); response framing is
  deliberately narrower (`framing_ambiguous?`, and read the comment above it). Do not
  "symmetrize" them: a request's peer is the operator's own browser, a response's peer is the
  whole internet.

### 2. Three surfaces, one engine layer

The TUI is the center of gravity. `gori mcp` and `gori run` are expected to stay at near
parity with it, and every parity gap found so far has been in a surface, not an engine.

- The shared seam is **`Plan.build(options, outbound) : Plan`**, one per tool:
  `src/gori/{fuzz,miner,discover,sequencer,repeater}/plan.cr`. Option *parsing* is
  surface-specific (an `OptionParser` on the CLI, the args hash on MCP, view state in the
  TUI); everything downstream of the normalized options has exactly one implementation.
- Adding a feature means: engine + `Plan.build` path once, then a thin adapter in each of
  `src/gori/tui/`, `src/gori/cli/run/`, `src/gori/mcp/tools/`. Parity is a convention held by
  each surface calling the same engines, not by a shared dispatcher ([DESIGN.md §2](.github/DESIGN.md)).
- Unknown Rewriter labels read from settings or a project database stay raw and inert; enum
  fallback values are projections for listing, never permission to rewrite. `MatchRule#inert?`
  gates both replacement and short-circuit selection. Surfaces may list and delete such rows,
  but must not enable, edit, duplicate, move or reorder them.
- Fuzzer session JSON belongs to `Fuzz::SessionConfig`, including prepared `plan_options`;
  unknown or malformed options must remain stored and refuse execution. Preparing a tab
  validates with `Plan.build` but never calls run, calibration, or binding replay.
- The seam is **not** the `Verb` registry. Its 792 verbs are TUI-only by decision: a verb reads
  its target from TUI selection state instead of naming it, and the missing argument schema is
  the blocker, not registry wiring (`src/gori/verb.cr`, DESIGN.md §7). Do not "fix" parity by
  wiring CLI or MCP into the registry.
- **Layering contract:** core subsystems must not know a surface exists. Enforced by
  `spec/layering_spec.cr`, which scans these directories plus `sitemap/` and a few top-level
  engine files (`bindings`, `session_slot(s)`, `project_search`, `js_refs`, `browser`, `android`, `smuggling_confirm`, `reflections`) and fails on any hit
  that is not a comment line. The quick manual form covers the core of that set:

  ```sh
  grep -rnE '\b(Tui|CLI|MCP)::' \
    src/gori/{store,proxy,probe,fuzz,miner,discover,sequencer,oast,authorize}/ \
    src/gori/{store,probe,fuzz,miner,discover,sequencer,oast}.cr
  ```

  Today every hit it returns is a comment (there is no `src/gori/authorize.cr`, and `proxy` is
  directory-only). A comment may point at a caller;
  code may not — so the check is "every hit is a comment", not a hit count. (The count drifts
  as those comments are edited; that is fine, and is why it is not the check.)
- Every gori-originated request goes through the `Gori::Outbound` chokepoint
  (`src/gori/outbound.cr`). It is a required constructor argument on `Fuzz::Sender` and
  `Repeater::Sender`, so an ungated sender is a compile error. Layer 1 (`check`) is the only
  per-surface variance: `Outbound.agent` (MCP, strict), `Outbound.cli` (permissive when
  unconfigured), `Outbound.interactive` (TUI, no up-front gate). Layer 2 (`sweep_block`:
  sandbox + explicit excludes, for an automated sweep; `send_block`: sandbox only, since a
  hand-authored send passes an exclude as the proxy does) is identical everywhere and applies
  even when Layer 1 was waived. Judge the host actually dialled via `Outbound.scope_url`, never the
  request line.

### 3. Never stall the data path (P6), and don't crash

The proxy and the Store writer are hot paths. The proxy plus the HTTP/1.1 codec add only
~25µs per request (`src/gori/store/schema.cr:573-577`); capture, not proxying, has been the
bottleneck every time.

- gori runs on Crystal's **single-threaded** cooperative fiber scheduler. **Never** build or
  benchmark with `-Dpreview_mt`: `Store`, `Fuzz::Engine`, `Miner::Engine`, and
  `Gori::SafeRegexp` all depend on it.
- All writes funnel through one writer fiber fed by a buffered `Channel`, batched into one
  transaction to amortize fsync. Replies and events fire only **after** commit, and a failed
  batch must not kill the writer fiber or every blocked caller deadlocks (`Store#writer_loop`).
- Measure, don't guess. 28 harnesses live in `bench/` and are cited back from the source they
  justify. Allocation-shaped wins are real; CPU micro-optimizations usually are not.
  `bench/proxy_bench.cr` has ±40% run-to-run noise, so use `bench/capture_bench.cr` for
  allocation deltas.
- Read the comment before touching these; each one is a crash or a DoS that already happened:
  TLS `sync_close: true` (`src/gori/proxy/tls/tunnel.cr:224`, SIGSEGV under a browser's h2
  connections), cross-close on tunnel teardown (`src/gori/proxy/pump.cr:28`, fd exhaustion),
  `TeardownLatch` must stay a reference type (`src/gori/proxy/conn/client_conn.cr:296`), no
  loop-variable capture in `spawn do…end` (`src/gori/proxy/server.cr`).

## TUI keys: the space menu and its letters

Every letter the operator presses is checked at boot or by a guard spec. A new or moved verb
passes these; it does not work around them. The reasoning is in DESIGN.md §7 (the 2026-09-12
key grammar, the 2026-09-25 #1274 entries and the 2026-09-26 #1295 entries).

- **One letter, one meaning per tab (R1).** A space-menu letter may differ from the verb's
  chord, but it must never be a key the same tab answers with a different action. That covers
  the tab's scope under every OS profile × keyset, the Editor scope in an editor pane, the
  sub-tab strip's raw keys, the Global fallback (`c` stops capture and `i` holds all traffic on
  a dropped `space`) and the tab bar, whose bare keys go Sidebar → Global.
  `spec/tui/menu_letter_meaning_spec.cr` sweeps all five. Its
  `MENU_LETTER_ALLOWED` names exact verb pairs with a reason and fails when an entry stops
  violating, so a fix deletes its own line. Never add an entry just to let a new verb pass.
  So a level-1 `c` or `i` is allowed only on a tab that binds that letter itself: anywhere else a
  dropped `space` reaches Global and stops capture or holds all traffic, and the guard fails.
  The tab bar is the exception by design: it is app-level focus, so Global wins there even over
  the tab's own `c`/`i` loop letter (Probe's `c` Dismiss), and those pairs are allowlisted by name.
  Three exemptions are rule-based: the Global scope lens (`HARMLESS_GLOBALS`, a view filter the
  next `s` undoes), the `vim` keyset's motions (`VIM_MOTIONS`: append, top, bottom, find,
  select line), which only move or select, and the editor's READ-mode edits (`EDITOR_EDITS`:
  delete, paste, `dd`, `yy`, redo), which touch only the focused buffer and can be undone. Never
  widen the first two to a verb that writes or sends, or the third to one that leaves the pane.
- **A recurring intent takes its letter from the lexicon.** Declare `intent:`
  (`src/gori/verb/lexicon.cr`), never a `mnemonic:` beside it (`validate_intents!` raises).
  The same intent has the same letter on every tab, and a verb whose id names an intent
  (`*.filter`, `*.export`, `*.copy`, the strip ids, …) must declare it
  (`spec/verb/lexicon_spec.cr`). Only a one-off action spells a local `mnemonic:`.
- **Reserved letters.** Menu `X` / `⇧X` is wipe and nothing else. On a tab with a sub-tab
  strip, the strip's nine (`n w d e t f / T N`) are never a COMMON verb's letter: COMMON shares
  the strip-focused card, where the SUB-TABS bucket is drawn expanded. In a pane view the bucket
  is one row, `T` **Sub-tabs…** (`Registry::SUBTABS_FOLD`), so a pane verb may use the other
  eight but never `T`; `pinned:` keeps a strip verb at level 1 in the panes too (Paste cURL).
  Reassign a freed pane letter in its own change.
- **No menu letter is `h`/`j`/`k`/`l`**, at either space-menu level: not a row's letter (a
  chord-derived one included), a pinned member's, a family key or a level-2 letter. Inside the
  menu those four always move the selection; the Runner's fallback stays.
  `Registry#validate_intents!` and `Verb::Family#validate!` raise at boot
  (`Family::NAV_LETTERS`). The **Send selection to…** picker (`Space` `S`) is not a menu level:
  it letters JWT `j` and Cookie `k` from `TOOL_LETTERS` and moves with the arrows.
- **A variation of one intent joins a family instead of taking a letter.** Every cross-tool
  send is a member of `Send flow to…` (`>`), every view toggle of `Display…` (`Z`) and every
  Repeater/Fuzzer transport toggle of `Protocol…` (`P`), all in `src/gori/verbs/families.cr`.
  - Members are keyed by `intent:`. Their second-level letters come only from the family table
    (`Verb::Family`, `TOOL_LETTERS` for sends) and are the same on every tab.
  - A toggle family is `sticky:`: its card comes back after a member runs and draws each row's
    `ExecContext#menu_state` (●/○ or a value). A new toggle member needs its arm in the tab's
    `TabController#menu_state` (`spec/tui/toggle_family_state_spec.cr` checks). A member that
    opens something instead of flipping it closes the card through `SpaceMenu.resume_sticky?`
    (an overlay, or a pane that takes the keys: `TabController#pane_captures_keys?`). A
    member is never a write-back to the request.
  - `pinned: true` keeps a loop action one keypress away as well.
  - A family row is static: it is drawn whenever the view registers a member. It is never gated
    on `available?` and never collapsed into its lone member.
- **A bare key that belongs to one pane declares `chord_sections:`.** Do not hide that gate in
  `available:`, because the R1 guard reads the declaration. Never pane-gate a letter that Global
  binds: outside the pane, the press falls through to Global. An `available:` gate is the
  opposite: a tab verb that is unavailable holds its key with a "not available here" toast and
  never hands it to Global (`Keymap#held_from_global`, DESIGN.md §7 2026-11-25).
- **The space menu is for the frequent; the palette takes the long tail.** A row that only
  repeats a direct chord for an editing or navigation convenience, or a once-a-session
  configuration action, is placed `menu: :palette` (`Verb::Placement`): no row at either level,
  found by `Ctrl-P`'s typed search from its tab, chords unchanged. It spells no `mnemonic:`, is
  never a family member, pinned or hidden (`validate_intents!` raises), and the letter rules
  ignore it. Name it in UI text with `{space:verb.id}` like any row: `Hotkeys.route` prints its
  chord, or `^P → <title>` when it has none. Move a row by that criterion, never by a row count.
- **Never spell a menu letter in UI text.** Help rows, hints and toasts use `{space:verb.id}` or
  `Hotkeys.menu_path` (which prints `space → > f` for a member; `Hotkeys.route` also covers a
  palette-only verb). A chip, a border badge or a tight hint uses `Hotkeys.menu_chip` (`␣Pr`).
  `spec/verb/hint_token_expands_spec.cr` fails on a literal `space → X`, an arrowless `space X`
  or `Space X`, `␣X`, or a spaced `␣ X` chip in any non-comment source line.
- **A pane that owns its keys has its own scope.** Help and the Project NETWORK settings pane
  are `Scope::Help` / `Scope::ProjectSettings`, with no verbs. Never let such a pane borrow
  another tab's scope: it would draw that tab's static family rows and answer its bare family
  keys (`>`).
- **`chord_of:` names its owner, never a chain.** A row that shows another verb's chord declares
  none itself; the owner is in the same scope, has a chord live in the row's section and no
  `chord_of:` of its own (`Registry#check_chord_of!` raises at boot).
- **`Space` and `Ctrl-P` share one context.** `ActionContext.capture` + `Registry#for_view` is
  the only answer to "what can I do here", and the palette's typed search finds the focused
  tab's actions through it. Do not compute that a second way.
- A key change runs the boot validators (`validate_chords!`, `validate_menu_keys!`,
  `validate_intents!`). Run `spec/verbs/registry_reach_spec.cr` and the guard specs above
  before the full suite.

## Commands

Use Ruto 0.2.0 or newer. Ruto validates task arguments before execution. Run `ruto` or `ruto --list` to see the available tasks.

| Task | Command |
| --- | --- |
| Build (debug, → `bin/gori`) | `ruto build` (prepares missing HTTP/3 libraries with cmake, then runs `shards build`) |
| Build with less memory | `ruto build -- light` omits debug info and prepares the shared compiler on supported Linux hosts. `ruto dev -- light` also launches the TUI. |
| QUIC libraries for HTTP/3 | `ruto quic-deps` (`scripts/build-quic-deps.sh` into `.quic-deps`; needs cmake, curl, and tar with xz; a later `ruto build` or `ruto test` sees it) |
| Full suite | `ruto test` uses sequential batches. Rerun a crashing file with `ruto test-file` for a line-numbered backtrace. |
| Local iteration with limited memory | `ruto test-light` selects changes against `origin/main`. Use `ruto test-light -- HEAD` for uncommitted edits or `ruto test-light -- spec/local_time_spec.cr` for one file. |
| Isolated specs only | `ruto test-isolated -- store`, `ruto test-isolated -- settings` or `ruto test-isolated -- all` selects specs that directly require a unit, store or settings helper. |
| Include integration specs in batches | `ruto test-batched -- tui 10` runs up to 10 files at a time. Use `root` for top-level specs or `all` for the whole tree. |
| Specs mirroring your change | `ruto test-changed` uses the same change selector as `ruto test-light` without the file limit. Shared files can select the entire suite. |
| One file or dir with debug info | `ruto test-file -- spec/gori_spec.cr` |
| One area | `ruto test -- AREA` runs `spec/AREA/`, e.g. `ruto test -- tui` or `ruto t -- store` |
| One CI shard | `ruto test-shard -- 2` runs the third of nine Linux shards |
| Format + lint check | `ruto check` (`crystal tool format --check src spec bench scripts eval`, `scripts/nix_shards_check.cr`, then the ameba diff gate; `ruto check -- REF` selects the base) |
| Full lint report (includes existing findings) | `ruto lint -- all` |
| Lint diff gate | `ruto lint` (`scripts/ameba_gate.sh`, fails when a changed file gained ameba findings) |
| Format + autofix | `ruto fix` |
| All type checks | `ruto typecheck` runs both checks below |
| Type-check `bench/` | `ruto typecheck -- bench` (`scripts/bench_check.sh`) |
| Type-check `scripts/` and `eval/` | `ruto typecheck -- scripts` (`scripts/script_check.sh`) |
| Local image | `ruto image-build` and `ruto image-run` default to Docker and `gori:dev`. Pass `container` for Apple container, then an optional tag. |
| Docs screenshots | `ruto docs-shots` captures both themes. Pass `dark` or `light` to select one. |
| Proxy benchmark | `ruto benchmark` |
| Seed a demo project | `ruto seed-demo` (`scripts/seed_demo.cr`) |
| Agent eval (by hand, costs money) | `ruto eval-fixtures`, then `ruto eval` (`eval/README.md`) |
| Version consistency | `ruto vc` |
| packaging/nix/shards.nix drift | `ruto nix-shards-check` (`scripts/nix_shards_check.cr`) |

`ruto test`, `ruto test-changed` and `ruto test-shard` use the CI runner.
Builds under `spec/tui/` normally take up to 88 files or 1.75 MiB of spec source.
When combining controllers with other TUI integrations saves a build across
three or more batches, each can take 120 files. With controllers in a
separate batch of at most 44 files, the other integrations can take 108.
Separate isolated batches can take 192 files under the same 1.75 MiB limit.
Other builds take up to 176 files or 3.5 MiB. Oversized files build alone.
Use `GORI_SPEC_BATCH_FILES=64 ruto test` to reduce compiler load further.
Stock builds use `--no-debug --single-module --threads 1`. Linux CI
and x86-64 Linux checkouts prepared with `ruto build -- light` or `ruto spec-compiler` use up to four
LLVM workers for batches over 20 files. See `.github/CONTRIBUTING.md` for
setup and use `GORI_SPEC_COMPILER=0` to compare with stock Crystal.
The compiler exits before the tests run. A direct `crystal spec` bypasses these limits.

On memory-constrained machines, start with `ruto test-light`. It stops before compilation
if more than 20 files match. Narrow the path or use `test-isolated` or `test-batched`.
Both batch commands run sequentially with one compiler thread and accept a batch size
of 1–20 files (default 20). Smaller batches can save memory but repeat compilation.
Even one integration spec can load the full application.
With Python 3, batches group shared dependencies and run lighter groups first.
Locally, all test commands except `test-file` can reuse compiled binaries
and execute every selected example on each run. For repeated edits under `src/`,
keep the same area and batch size. Isolated batches use Crystal's dependency list
to reuse binaries unaffected by a source edit. Use `GORI_SPEC_CACHE=0` to bypass
the binary cache. See the [test guide](.github/CONTRIBUTING.md#keeping-individual-specs-small)
for cache invalidation and cleanup.

Use `with_store` or `with_store_env` for a fresh copy of the empty migrated database.
Open a new database directly when testing initial creation or schema migration.

What CI gates, and what it does not:

- **Gated:** `scripts/build-light.sh --production`, `scripts/run_specs.sh`,
  `crystal tool format --check src spec bench scripts eval`,
  `scripts/bench_check.sh` and `scripts/script_check.sh` (both run by `ruto typecheck`),
  `scripts/nix_shards_check.cr` (packaging/nix/shards.nix against
  shard.lock), and the native Windows build in `windows.yml`. On a pull request CI
  runs only the specs mirroring your change (`test-scope` → `changed-tests`) unless the change
  touches the selector, shard machinery, dependency set or a shared file; the full eight-shard
  suite runs on push to `main`. `windows.yml` scopes its specs the same way (plus its own
  workflow and scripts). Each Windows shard builds one static runner per batch.
  `ci.yml` and `windows.yml` have `paths:` filters, so a
  docs-only PR may get no checks at all.
  Format, bench, scripts and the shards gate are real gates — `ruto test` touches none of them, so a green
  suite is not a green CI.
- **Gated as a diff, on pull requests:** ameba. The full run is not a gate — it carries a
  large pre-existing backlog, mostly `Metrics/CyclomaticComplexity` in the TUI (the
  reasoning is in `.ameba.yml` and above the `lint-gate` job in `ci.yml`) — but
  `scripts/ameba_gate.sh` fails when any file you changed has MORE findings than it had on
  `main`, and a new file starts from zero. `ruto check` includes that gate; `ruto lint`
  runs it alone. Use `ruto check -- REF` or `ruto lint -- gate REF` to override `origin/main`.
  `ruto lint -- all` reports the full backlog and exits nonzero while findings remain; dependencies and generated
  `eval/out/` files are excluded.
- On `pull_request` CI checks out `refs/pull/N/merge`, so it tests the merge result (the
  `merge_group` trigger is what stays inert until a merge queue is enabled). A local run on your
  branch is not that: re-run the build and the suite after every rebase.
- ameba runs as the source file in `lib/ameba/bin/ameba.cr`, not a `bin/ameba` binary.
- Two checkouts compiling at once share `~/.cache/crystal`. In a second worktree, set
  `CRYSTAL_CACHE_DIR` to something local before building.

## Repo map

`src/main.cr` → `src/gori.cr` → `src/gori/`. Specs under `spec/` mirror the source tree:
`spec/<dir>/<name>_spec.cr` covers `src/gori/<dir>/<name>.cr`. The root of `spec/` holds two
kinds of file and nothing else — the spec for a top-level source file (`spec/scope_spec.cr` ↔
`src/gori/scope.cr`), and a cross-cutting **seam** spec that asserts a property of several
subsystems at once and so mirrors no single file (`layering_spec.cr`, `send_seam_provenance_spec.cr`).

| Path | What |
| --- | --- |
| `proxy/` | the MITM proxy: codec, conn, h2, h3, quic, tls, ws (directory-only, there is no `proxy.cr`); `h2/stream_gate/` is a class-reopen slice pair |
| `store.cr` + `store/` | SQLite persistence, migrations, reads |
| `tui/` | terminal UI: views, `controllers/`, and the class-reopen slices in `runner/`, `repeater_view/` + `intercept_view/` |
| `verb.cr` + `verb/` + `verbs/` | the TUI command system (definitions, keymap, `ExecContext`) |
| `cli/` | the `gori run` suite |
| `mcp/` | the MCP server and its tools |
| `scope.cr`, `outbound.cr` | scope model and the active-traffic chokepoint |
| `ql.cr`, `filter_ast.cr` | the query language behind every filter |
| one dir per tool | `repeater/`, `fuzz/`, `miner/`, `discover/`, `sequencer/`, `probe/`, `oast/`, `decoder/`, `import/`, `jwt/` |

Outside `src/`, distribution recipes live under `packaging/` (`aur/`, `chocolatey/`, `docker/`,
`nix/shards.nix`). Two stay at the root because their tool only looks there: `flake.nix` +
`flake.lock` (a flake must sit at the repo root) and `snap/snapcraft.yaml` (snapcraft finds its
project file only inside the directory it packs).

## House rules

### Commit messages

```
type(scope): what changed, imperative (#123)
```

- One subject line, under ~72 characters, ending with the issue or PR number.
- `type` is `feat`, `fix`, `refactor`, `docs`, `style` or `chore`. `scope` is the subsystem
  (`proxy`, `store`, `tui`, `cli`, `mcp`, …), comma-joined only when a change really spans two.
- A body is optional, and a few lines when there is one: what changed, plus the *why* the diff
  cannot show. The investigation that produced the change belongs in the PR body; a decision
  that refines a principle belongs in DESIGN.md §7. `git log` has multi-page bodies — those are
  history, not a template.
- One theme per commit. A drive-by format or rename of unrelated files goes in its own commit.
- **No AI attribution anywhere** — commit, PR body or issue. End after the content and any real
  human `Co-authored-by:` trailer.

### CHANGELOG

`CHANGELOG.md` is the source for release notes, so an entry has to be liftable exactly as written.

- One line under `## Unreleased` for anything a user would notice. A refactor, a spec or an
  internal cleanup gets none.
- **One line per theme**, plain prose, one or two sentences, issue/PR numbers in parentheses at
  the end. If it has to be read twice, it is too long (#709).
- Join the existing theme line instead of adding another bullet about the same area.
- Fixing something still under `## Unreleased` means **editing the line already there**, not
  appending "…and then fixed it". The section says what will ship, not what happened.
- The reasoning that justifies a change is not a changelog entry. PR body, or DESIGN.md §7.

### Branches and PRs

- Branch off `main` as `hahwul/<topic>` — `fix-729-expect-continue`, `feat-733-ws-over-h2`,
  `audit-miner-defects`, `docs-…`. `main` takes merges, not direct commits.
- Keep a change scoped and behavior-preserving unless it is explicitly a behavior change; call
  out any intentional behavior change in the PR description.
- The PR body is where the long form goes: what you measured, what you ruled out, why this
  shape. That is the one place length pays for itself.

### Before you commit

- Use `ruto test-light` or `ruto test-changed` while iterating. Before committing, ensure
  `ruto check`, `ruto test` and `ruto typecheck -- bench` are green.
  If you touched `scripts/`, use `ruto typecheck` to cover both benchmarks and scripts.
- **Format only the files you changed** (`crystal tool format <files>`). A whole-tree format
  rewrites 100+ unrelated files due to Crystal version drift.
- Add or update specs mirroring the source you touched. For isolated units, require
  `spec/support/unit.cr` first, then the source under test. Use `spec/support/settings.cr`
  for settings files and `spec/support/store.cr` for database fixtures. Both load the unit
  helper, which isolates `GORI_HOME` and installs the watchdog. Run the file on its own
  to catch missing imports.
- Use `spec/spec_helper.cr` for full application integration. Engine specs that are not exercising the
  scope gate use the `ungated_outbound` helper rather than inventing a decision. A
  store-backed example uses its `with_store` (and MCP examples `tools_for`) rather than
  pasting a copy — a file that genuinely needs a different shape keeps a file-private one,
  which shadows the shared helper inside that file only.
- A user-visible change gets its CHANGELOG line, in the shape above.
- If your change makes a `DESIGN.md` section wrong, fix that section in the same PR, and
  append to the §7 decision log instead of quietly widening a principle to fit.
- Changing `shard.lock` means regenerating `packaging/nix/shards.nix` (`ruto nix-shards`) in the same commit. CI enforces it (`ruto nix-shards-check`); skipping it is otherwise silent, since the flake keeps building the old revisions.

## Traps

- Running a whole-tree `crystal tool format` and burying your diff.
- Building or benchmarking with `-Dpreview_mt`.
- Re-deriving a request-line safety check next to a new caller instead of calling
  `request_token_safe?`.
- "Sanitizing" bytes the operator handed gori to replay. That is the payload.
- Making the response framing rule as strict as the request rule.
- Wiring the verb registry into CLI or MCP to close a parity gap.
- Adding a `PlanError::Reason` member: three surfaces `case` it exhaustively.
- Crystal has no `override`, so a subclass silently shadows a base-class contract method.
  Audit overlay and controller subclasses for accidental shadowing.
- Shipping a green `ruto test` without `ruto check` and `ruto typecheck -- bench`: CI gates both.
- Picking a free-looking menu letter by hand, or copying one from an issue's "free letters" list
  (those go stale within days). Use the lexicon or a family, and let the boot checks and the R1
  guard decide.

## Where to read next

[DESIGN.md](.github/DESIGN.md) §1 (principles P0–P8) → §2 (architecture) → §2.1 (layering) → §3
(scope) → §7 (decision log, append-only, dated).
[CONTRIBUTING.md](.github/CONTRIBUTING.md) for setup and PR rules. [README.md](README.md) for the
product surface.
