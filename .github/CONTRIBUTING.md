# Contributing to gori

Thanks for helping improve gori. This is a security tool for **authorized** testing
only — please keep contributions aligned with that purpose.

## Reporting bugs and ideas

Run `gori doctor --report` in the affected terminal to print a Markdown bug report
draft. It includes the gori and SQLite versions, OS, architecture and terminal
details. Fill in the steps to reproduce, what you expected and what happened.
Review the draft for sensitive details before pasting it into an
[issue](https://github.com/hahwul/gori/issues). The command works offline, leaves
`GORI_HOME` untouched and submits nothing.

For a feature, describe what you were trying to do. Small fixes are welcome as a PR
without an issue first. For anything that adds a subsystem or changes behaviour,
open an issue so the design can be settled before you write it.

## Getting set up

Install [Crystal](https://crystal-lang.org) `>= 1.21.0`, the native libraries and the build tools for your platform.

- macOS: `brew install crystal pkg-config cmake brotli zstd sqlite`
- Debian/Ubuntu: `apt install crystal pkg-config cmake curl xz-utils libssl-dev libbrotli-dev libzstd-dev libsqlite3-dev`
- Nix: `nix develop` sets all of it up, pinned to the compiler CI builds with

HTTP/3 also links **ngtcp2** (with its OpenSSL adapter `libngtcp2_crypto_ossl`) and
**nghttp3**, which need **OpenSSL 3.5 or newer**. On a fresh checkout, `ruto build`
uses the system libraries if `pkg-config` finds all three. Otherwise it downloads,
verifies and builds ngtcp2 1.26.0 and nghttp3 1.19.0 in `.quic-deps`. Later builds
reuse that directory until the pins or OpenSSL version change.

Run `ruto quic-deps` to prepare the pinned libraries separately, for example before
running `ruto test` on a fresh checkout without system libraries.
For `shards build` or `crystal build`, repeat the `export PKG_CONFIG_PATH=…` line
printed by `ruto quic-deps` in each new shell. On macOS,
`brew install libngtcp2 libnghttp3` also works when Crystal links the same OpenSSL
those were built against. The snap uses core26's OpenSSL 3.5, and the Windows
build selects one vcpkg OpenSSL for Crystal and ngtcp2. Both include HTTP/3.

Use [Ruto](https://github.com/hahwul/ruto/) 0.2.0 or newer for task argument validation and dependency arguments.

```sh
shards install   # fetch dependencies (incl. ameba, into lib/)
ruto build       # → bin/gori
ruto test        # run the spec suite
```

`ruto --list` shows every task. Build without the native codecs (gzip/deflate still
work via stdlib) with `crystal build -Dwithout_native_codecs`, and without HTTP/3 (neither
QUIC library linked; every HTTP/3 entry point says it is not built in) with
`-Dwithout_http3`.

## Choosing a task

| Task | Examples |
| --- | --- |
| Build with less memory | `ruto build -- light` writes `bin/gori`. Use `ruto dev -- light` to build and launch it. |
| Limit local compiler load | `ruto test-light` selects changes against `origin/main`. Use `ruto test-light -- HEAD` for uncommitted changes or `ruto test-light -- spec/local_time_spec.cr` for one file. |
| Run isolated specs | `ruto test-isolated -- tui`, `ruto test-isolated -- settings`, or `ruto test-isolated -- all` includes only files using the smaller test helpers. |
| Bound the number of files per compile | `ruto test-batched -- store 10` includes integration specs. Use `root` for the files directly under `spec/`, or `all` for the whole tree. |
| Run a test area | `ruto test -- tui` or `ruto t -- store` runs the specs under `spec/tui/` or `spec/store/`. |
| Select tests by change, file or shard | `ruto test-changed -- HEAD` checks uncommitted changes. `ruto test-file -- spec/gori_spec.cr` keeps debug info. `ruto test-shard -- 0` runs the first Linux CI shard. |
| Build and run a local image | `ruto image-build` and `ruto image-run` use Docker and `gori:dev`. For Apple container, use `ruto image-build -- container` and `ruto image-run -- container`. |
| Choose a tag and pass arguments | `ruto image-build -- docker gori:local` (or `ruto db -- gori:local`), then `ruto image-run -- docker gori:local --version`. |
| Refresh docs screenshots | `ruto docs-shots` captures both themes. Use `ruto docs-shots -- dark` or `ruto docs-shots -- light` for one theme. |

### Build memory

On x86-64 Debian or Ubuntu with Crystal 1.22.3, install `llvm-19`,
`libjemalloc2` and `patch` for the low-memory compiler. Use `ruto build -- light` to build
`bin/gori` or `ruto dev -- light` to build and launch it. Both keep the same
HTTP/3 libraries as `ruto build` and omit debug info.

The first light build spends a few minutes preparing a compiler from a
temporary copy of the installed Crystal sources. It patches that copy to
store empty and single-entry type inference lists more compactly. The
installed toolchain stays unchanged. The compiler is cached under `bin/spec-compiler` for later
builds and large test batches. Run `ruto spec-compiler` to do only this setup.
The compiler writes up to four bitcode files, then releases the typed program
before LLVM compiles them in parallel. The temporary files are removed after
linking. Linux CI shares this compiler and the native libraries across jobs.

With other toolchains, custom `CRYSTAL_OPTS`, or `GORI_SPEC_COMPILER=0`,
a light build falls back to `shards build --no-debug --single-module`.
Its peak memory can be higher. Light builds use four GC markers.
The prepared compiler uses `GC_FREE_SPACE_DIVISOR=4` for type inference
and raises it to 12 when LLVM starts generating code. Stock Crystal uses 8.
An explicit divisor applies to the whole build.

Use the default `ruto build` for line numbers in backtraces or to reuse
unchanged object files between source edits. Both modes write `bin/gori`.

### Full runs and compiler memory

`ruto test`, `ruto test -- AREA`, `ruto test-changed` and `ruto test-shard` use the same
runner as CI. It expands directories, removes duplicate paths and groups
neighbouring files by path. TUI specs compile more shared UI code, so larger
selections normally build them separately. A mixed selection that fits the TUI
limits still builds once.

| Spec paths | Maximum files per build | Maximum spec source per build |
| --- | ---: | ---: |
| Combined TUI integrations including controllers | 120 | 1.75 MiB |
| Other batches with TUI controller integrations | 44 | 1.75 MiB |
| TUI integration specs after reserving controllers | 108 | 1.75 MiB |
| Isolated specs in separate TUI builds | 192 | 1.75 MiB |
| Other `spec/tui/` batches | 88 | 1.75 MiB |
| Other specs | 176 | 3.5 MiB |

Integration specs use a short `pretty_print` for live resources such as
the TUI execution context, overlays, engines, streams and database handles.
The default diagnostic shows the concrete type and object ID. This keeps Crystal from generating recursive
printers for the entire application through a single field. Values such as
arrays and records still show their contents. See
[`spec/support/resource_identity.cr`](../spec/support/resource_identity.cr).

When the planner separates isolated TUI specs, it tries to include up to
28 controller integrations in the other integration builds. It uses the
120-file limit only for three or more batches, when it saves a build,
respects the byte cap and leaves work for every requested runner.

Otherwise, batches with controller integrations use the 44-file limit.
When there are multiple integration batches and up to 28 controllers, the
planner can reserve 24 files for them. It grows that batch to 28 files
to fit more controllers or avoid an extra integration build. It fills spare
slots with the smallest remaining UI integrations by source size and checks
the byte limit. It tries the 108-file limit for the remaining batches only
when that saves a build and meets the byte and runner limits.
Controller specs marked as isolated in
`scripts/spec_weights.tsv` do not trigger the extra split. A single file over
its byte limit builds alone. Imports and generated code also affect peak
memory, so these limits cannot guarantee a particular RAM usage.

For a smaller build, set `GORI_SPEC_BATCH_FILES` to a number from 1 to 256.
The path-specific limits still apply.
For example, `GORI_SPEC_BATCH_FILES=64 ruto test-shard -- 2` still runs every file
in shard 2. The runner applies the lower limit after assigning batches to CI.
Use `scripts/spec_shard.sh --batches spec` to see the local plan without compiling.
Inspect the third Linux shard with `scripts/spec_shard.sh --plan 2 9` or the third
Windows CI shard with
`RUNNER_ENVIRONMENT=github-hosted scripts/spec_shard.sh --windows --plan 2 10`.

Batches over 20 files can use the compiler prepared by `ruto build -- light`
or `ruto spec-compiler`. Test runs only look for an existing installation.
Run the setup again after changes to the tool or its dependencies.
Use `GORI_SPEC_COMPILER=0 ruto test` to compare against stock Crystal.

Small batches, debug builds, custom `CRYSTAL_OPTS` and machines
without a matching installation use `--single-module --threads 1`. Stock
builds use `GC_FREE_SPACE_DIVISOR=8` and raise it to `16` above 128 files.
The prepared compiler uses four GC markers. A lower divisor during type
inference saves time scanning the heap. Code generation needs more frequent
collections because LLVM IR shares memory with the typed program. An explicit
`GC_FREE_SPACE_DIVISOR` applies to both phases.

| Files per batch | Type inference | Code generation |
| --- | ---: | ---: |
| 21–23 | 8 | 8 |
| 24–28 (reserved for controllers) | 18 | 80 |
| 29–88 | 12 | 16 |
| 89–120, TUI only, including runner and controller specs | 8 | 22 |
| Other batches of 89–128 | 22 | 64 |
| 129 or more, including `spec/cli_spec.cr`, `spec/cli/` or `spec/env_send_paths_spec.cr` | 12 | 64 |
| Other batches of 129 or more | 10 | 32 |

The 8/22 budget for dense TUI batches applies when every file is
under `spec/tui/`. A selection of 89–128 files that includes other
paths or exceeds 120 files keeps the 22/64 budget. Cache misses and
CI use the same file list to make this choice.

The 12/64 builds use `GC_USE_ENTIRE_HEAP=1` so the compiler can reuse
available space before collecting. Setting `GC_INITIAL_HEAP_SIZE` or
`GC_USE_ENTIRE_HEAP` keeps your setting and the previous 16/64 divisors.
An explicit `GC_FREE_SPACE_DIVISOR` overrides both phases as usual.

For the controller range and batches above 88 files the prepared compiler
also defaults to `GC_UNMAP_THRESHOLD=1` to return free pages sooner.
An explicit `GC_FREE_SPACE_DIVISOR` bypasses this default too.

The native Windows compiler leaves the unmap threshold alone. On GitHub-hosted
Windows runners, batches of 24–28 files and batches above 88 files use the
smoke build's divisors of 8 for inference and 12 for code generation.
Both hosted builds use `GC_USE_ENTIRE_HEAP=1` with the prepared compiler
unless you set the initial heap size or heap reuse policy. The test
processes inherit the caller's GC settings.
Other Windows runners use 20 and 30 for the 24–28 and 89–128 ranges,
and 8 and 22 above 128 files.

The Linux compiler job looks up a native package bundle published by
`main` for the same Ubuntu image, package script and UTC week. The cache key
records the LLVM and jemalloc version digest and a checksum covering all
package names and contents. On a hit the job can select the compiler cache
without contacting an Ubuntu mirror. A lookup failure or cache miss runs
APT to refresh the index and download the packages. A PR can use its own
bundle within the run. Only `main` supplies keys for subsequent runs.

The compiler, application and test jobs verify the bundle before installing
with `dpkg`. Missing or mismatched packages fall back to APT. A
failed installation fails the job. To force a refresh before the weekly
rollover, evict the matching `noble-debs-` cache on `main` or update
`.github/actions/setup-build/packages.sh` when dependencies change.

All compiler processes exit before the tests start. Batches run sequentially
on each machine. Full CI uses nine Linux runners. For batches over 20 files,
`GORI_SPEC_WORKERS=auto` starts with four processes per runner. Each file
with a Linux estimate of at least 15 seconds adds one slot, up to six.
A dry run lists the current examples. The runner keeps whole files together, runs
files with tight timing checks first on their own and uses the Linux timing
weights to balance the rest. Each worker gets its own temporary directory.
The batch fails if any worker reports a different number of examples at
any file and line, including repeated locations.

Local execution defaults to one process. On Linux with Python 3, use
`GORI_SPEC_WORKERS=4 ruto test` or `GORI_SPEC_WORKERS=2 ruto test-shard -- 2` to
opt in. This works on cache hits and misses. Debug and small batches stay
serial. When GNU time is installed the runner logs the sum of the parallel
workers' individual peak RSS values, which can occur at different times.

Windows selects a test scope only for pull requests. Pushes and manual
runs start the full suite immediately. The checkout and build script
checks run independently and must pass for the Windows build to pass.

Full runs start ten test runners alongside the static app build. The
application runner runs the HTTP and ConPTY smoke checks without waiting
for the test shards. Windows prepares native dependencies once per runner
and builds one static executable per batch. The workflow reuses installed
vcpkg libraries on an exact cache hit for the runner image, architecture,
manifest and build script. A partial hit seeds a normal install. Every
build checks the OpenSSL version.

Windows CI caches a native version of the same compiler for the smoke
application and batches over 20 files. Its frontend writes up to four
bitcode files and exits. Each worker uses the LLVM library shipped with
Crystal to generate an object file. The parent waits for all workers
before invoking Crystal's static MSVC link command. Release builds and
local Windows builds continue to use stock Crystal.

On a cache miss, Windows shard 9 of a full run builds the compiler with
four threads using the pinned toolchain. It runs a static executable with
an ECR macro and checks that a compile error propagates before saving the
compiler executable. Other runners start with stock Crystal immediately.
The first push to `main` can repeat this setup because caches created on a
pull request are scoped to its merge ref.

The Windows cache key covers the architecture, setup action and Windows
compiler inputs. Changes to the shared frontend invalidate both platforms'
caches. Each platform ignores the other platform's setup scripts.
When comparing CI runs, check the `Restore the native CI compiler` step on
each Windows runner. A full cache hit lets all runners use the same driver.

After compilation, Windows uses Python 3 to run one process per file.
GitHub-hosted runners start with five slots. Each file with a recorded
Windows time of at least 10 seconds adds one slot, up to twelve per batch.
This lets shorter files run while longer files wait on I/O. Local and
self-hosted runs keep four slots.
The two files listed in `SERIAL` in `scripts/windows_specs.py` run alone
before the pool starts. This protects a 20 ms check and a frame deadline
that have failed under contention. The remaining files start longest first,
with ties in source order. Failed files run once more, one at a time, after
the initial queue finishes. Both attempts inherit the caller's GC settings.

Crystal evaluates every `describe` block before it applies the file filter.
Use `before_all` for expensive fixtures shared by a group, such as building
and validating the verb registry. This keeps the fixture local to the group
and avoids repeating the work when Windows runs an unrelated file.

When separating isolated TUI specs saves a full application compile, the
planner gives them their own batches of up to 192 files. These specs omit
the application entry point and keep the TUI byte limit. The planner
shifts the boundaries between neighbouring integration specs to reduce
the largest TUI batch. Above 88 files per integration batch, the planner
scores the batch containing `spec/tui/runner_spec.cr` as 70% larger because
it compiles every controller. It can then trade large files from that batch
for smaller ones in other batches. Runner specs stay in place. Each batch
keeps its file count, sorted paths and byte limit on actual source sizes.

If regular specs just exceed a multiple of 176, the planner can save another
build by moving that many regular specs without the application entry point
into the isolated batches. It checks the combined batches against the stricter TUI
limits, the remaining regular batches against their byte limit, and keeps
enough batches for all requested runners. When a single isolated batch has
room left, it can also take isolated files from the last full regular batch.
The planner checks both limits and preserves earlier batch boundaries.

The planner assigns whole batches to runners. It estimates the fixed
compilation cost in seconds using recent full runs.

| Batch | Linux | Windows |
| --- | ---: | ---: |
| Isolated | 0 | 0 |
| Regular application build | 90 | 100 |
| Over 128 files with the 12/64 Linux GC budget | 115 | 100 |
| TUI integration above 88 files with controllers spread across builds | 95 | 115 |
| TUI integration above 88 files with a separate controller build | 135 | 115 |
| Reserved controller build | 170 | 155 |

The planner adds one second per 64 KiB of weighted source. TUI and mixed
batches count bytes twice. Each platform uses its own recorded example
times to estimate execution. The estimate is the greater of the longest
file time and the total divided by the CI worker count. Linux uses four to six
for planning even if the local run uses fewer workers. On GitHub-hosted
Windows runners the planner adds 0.16 seconds per file before dividing
by the batch's slot count to account for work outside the JUnit timer.
The on-disk file list determines which specs run.

Compiling shared code several times can take longer. To diagnose an unexpected
exception, use `ruto test-file -- spec/path/to/file_spec.cr` for debug info. Normal
local and CI builds skip it. Failed assertions still report their source line.
A bare `crystal spec` compiles the entire suite at once.

On machines with limited memory, start with `ruto test-light`. It uses one compiler
thread and stops before compiling if the selection exceeds 20 spec files, including
files under selected directories. Pick a smaller path if it stops. A single file can
still pull in many dependencies, so this does not guarantee a memory limit.
`ruto test-changed` can select the entire suite when a shared file changes.

### Keeping individual specs small

For an isolated spec, load `spec/support/unit.cr` first, then the source it tests.
For example, `spec/local_time_spec.cr` starts with

```crystal
require "./support/unit"
require "../src/gori/local_time"
```

The unit helper sets up a temporary `GORI_HOME`, cleans the environment and runs
the example watchdog. Source checks can use it alone.

Use `spec/support/settings.cr` for settings files and `spec/support/store.cr`
for database fixtures such as `with_store`. A spec that needs both can require
both. Each helper shares the test home and the default environment syntax.
The production modules still reference each other. These helpers keep the
application entry point out of the build.

`with_store`, `with_store_env` and `TuiContract.with_session` each copy a closed,
migrated database image into a separate file per call. Use `with_store_env`
when changing project variables or the environment layer. For TUI controllers,
`TuiContract.with_session` yields a fresh session and its temporary root.
Open a new database directly to test initial creation or migrations.

`ruto test-isolated -- AREA` selects files that directly require the unit, settings
or store helper. `ruto test-isolated -- settings` also includes the top-level
settings specs that use those helpers. `ruto test-batched -- AREA` includes all
spec files under the chosen directory. Both accept `root` and `all`.

The two commands group files by helper and run one compiler at a time, stopping
on the first failed batch. The optional second argument sets the batch size
from 1 to 20 files (default 20). Smaller batches can lower peak memory and
increase total time because Crystal recompiles shared code. Use `ruto test -- AREA`
to pick the batch count automatically.

With Python 3 installed, the batch commands use shared imports and source sizes
to group files within each helper and start with lighter batches. This estimate
only affects grouping. Without Python 3 they use alphabetical order within each
helper. The compiler still exits before each batch runs.

Run each new unit spec on its own with `ruto test-light` to catch missing imports.
Crystal compiles all selected files together, so including an integration spec
also loads the full application.

### Local spec cache

All local test commands except `test-file` use Python 3 when available to cache
compiled executables. Every invocation runs the tests, including after failures.
The cache key includes the ordered file list, checkout path, Crystal environment,
shard manifests and file contents under `src`, `spec`, `lib`, `scripts`, `eval`
(excluding `eval/out`), the embedded playbooks and local QUIC libraries.

Repeat the same command and batch size to reuse executables. On a cache miss
the runner can ask `crystal tool dependencies` which files each batch imports.

- `ruto test-light` and multi-batch runs of `ruto test`, `test-changed` and
  `test-shard` can reuse a binary after edits to unrelated `*_spec.cr` files.
  When Crystal lists `spec/support/unit.cr` and omits `src/gori.cr`, edits
  to unrelated `src/**/*.cr` files can also reuse the binary. This decision
  uses the compiler's import list independently of the scheduling hints.
- The isolated unit, store and settings groups in `test-batched` and
  `test-isolated` can reuse executables after edits to unrelated `src/**/*.cr`
  and `*_spec.cr` files.

Both paths check the full tree when the query fails or a macro may read
other sources. Adding or removing a file can change wildcard imports and
invalidates all batches. So do changes to shared helpers, shards, embedded assets
and programs under `scripts/` or `eval/`.

CI bypasses this cache. To compare against a regular compile, run
`GORI_SPEC_CACHE=0 ruto test-isolated -- tui 10`. After replacing system libraries or
editing a toolchain in place, clear `${XDG_CACHE_HOME:-$HOME/.cache}/gori/spec`.
The disk cache retains up to 640 MiB of compressed binaries and dependency lists.
The runner unpacks one executable at a time and removes it after the run.

### Spec dependencies and timings

Run `python3 scripts/spec_profile.py` from the repo root to list each spec's
direct and transitive imports under `src`, `spec` and `lib`. The report excludes
the standard library. The `full_app` column flags imports of `src/gori.cr`.

To include example timings, collect one run in a fresh directory.

```sh
out=$(mktemp -d)
GORI_SPEC_TIMINGS_DIR="$out/batches" scripts/run_specs.sh ci spec/tui/text_field_spec.cr
python3 scripts/spec_profile.py "$out"/batches/*.tsv > "$out/inventory.tsv"
```

Each full Linux and Windows CI shard saves `spec-times-*` artifacts for seven days.
At the matching revision, pass the TSVs from one platform and run attempt
to the same command. Keep each shard in its own directory since batch
filenames repeat.
The rows contain a spec path, source line and seconds from Crystal's JUnit
report. Generated cases may share a line. Missing times stay blank. File
totals exclude compilation and process startup. With timings enabled, a
reported Linux assertion failure still fails the shard after the remaining
batches run. Windows records the last attempt when a file is retried.
Other runs still stop at the first failed batch. Full Linux builds log the
compiler wall time and maximum individual process RSS in KiB. On hosted
Windows runners the build step asks Windows to cap each large Crystal
compiler process at a 4,288 MiB resident working set. This leaves 64 MiB
of the 4.25 GiB budget for the waiting driver and sampling overhead.
Private memory can be larger and Windows may page it out. Twice a second
the step checks individual process peaks and samples private bytes and
the sum of the current compiler working sets. It records the test processes
separately. During the ConPTY step it also samples the combined working set
of the application and console helpers. These sums can
count shared pages more than once and exclude other programs on the runner.

To refresh `scripts/spec_weights.tsv`, generate an inventory for each full
run as above, then pass the Linux inventories in chronological order. For
example, with three runs per platform, use

```sh
python3 scripts/spec_profile.py --weights linux-{1,2,3}.tsv \
  --windows windows-1.tsv --windows windows-2.tsv --windows windows-3.tsv > weights.tsv
mv weights.tsv scripts/spec_weights.tsv
```

The latest Linux inventory marks specs that avoid the application entry point
with `light=1`. The generator takes the median file duration on each platform
and rounds times of at least two seconds to whole seconds. If you omit
`--windows`, both platforms use the Linux estimates. Faster or unmeasured files contribute
only to the compile estimate. New files follow the normal path and byte limits until the next
refresh. Updating the snapshot triggers full CI on both platforms.

## Before you open a PR

- **`crystal tool format --check src spec bench scripts eval`** must pass, and no file you
  changed may gain ameba findings (`ruto lint`, the diff gate CI runs; a full ameba
  run carries a pre-existing backlog). `ruto check` runs the format check, the
  `shards.nix` drift check and that diff gate. Both `ruto check -- REF` and `ruto lint -- gate REF`
  accept a base ref (default `origin/main`). `ruto lint -- all` reports the full backlog and
  exits nonzero while findings remain; dependencies and generated `eval/out/` are excluded.
  Format only the files you changed (`crystal tool format <files>`); never run a whole-tree
  format (it reformats dozens of unrelated files due to Crystal version drift).
- Run `ruto typecheck` for both CI type checks. Use `ruto typecheck -- bench` for `bench/`
  or `ruto typecheck -- scripts` for `scripts/` and `eval/`.
- **`ruto test`** must be green. Add or update specs under `spec/` mirroring the source
  you touched. Use `ruto test -- AREA` for a single subdirectory while iterating.
- Never build or benchmark with `-Dpreview_mt` — gori assumes the single-threaded fiber
  scheduler.
- If you change `shard.lock`, regenerate the Nix dependency set in the same commit:
  `ruto nix-shards` runs `crystal2nix` and puts the result at `packaging/nix/shards.nix`,
  and `ruto nix-shards-check` (which CI also runs) confirms the two agree — forget the
  regeneration and the flake goes on building the old revisions without complaining.
  `ruto vu` keeps `flake.nix`'s version in step with `shard.yml`.
- Keep changes scoped and behavior-preserving unless the PR is explicitly a behavior
  change; note any intentional behavior change in the PR description.
- Add a `CHANGELOG.md` line under `## Unreleased` for anything a user would notice, in
  the shape the released sections use: **one line per theme, plain, with the issue or PR
  numbers in parentheses at the end**. Join an existing theme line rather than adding a
  fourth bullet about the same area.

  The reasoning that justifies the change does not belong there. It belongs in the PR
  body — which the issue number already points at — or, when it settles a design
  question, in [DESIGN.md §7](DESIGN.md). A changelog entry that has to be read twice is
  one nobody can lift into release notes (#709).

## Sending the pull request

1. Fork it (<https://github.com/hahwul/gori/fork>)
2. Create your branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Open a pull request against `main`, describing what changed and why

One PR per concern. A review that has to separate an unrelated rename from the fix it
travels with is a slower review, and a revert takes the innocent half with it.

## Where things live

`src/gori/` is organized by subsystem: `proxy/` (the MITM proxy), `store.cr` + `store/`
(SQLite persistence), `tui/` (terminal UI), `verb.cr` + `verbs/` (the command system),
`mcp/` (MCP server), `cli/` (the `gori run` suite), and one directory per tool
(`repeater`, `fuzz`, `miner`, `sequencer`, `discover`, `oast`, `probe`, `decoder`).
Specs under `spec/` mirror the source tree: `spec/<dir>/<name>_spec.cr` covers
`src/gori/<dir>/<name>.cr`. The root of `spec/` holds two kinds of file and nothing else —
the spec for a top-level source file (`spec/scope_spec.cr` ↔ `src/gori/scope.cr`), and a
cross-cutting *seam* spec that asserts a property of several subsystems at once and so
mirrors no single file (`layering_spec.cr`, `send_seam_provenance_spec.cr`).

[DESIGN.md](DESIGN.md) covers the *why*: the P0 to P8 principles that source comments
cite inline (`(P4)`, `(P6/P7)`), the layering contract those directories have to honour,
and the Scope / QL / rendering / data-model sections that comments cite as `DESIGN.md §N`.
Read it before adding a subsystem, and if your change makes a section wrong, fix the
section in the same PR.

## Licensing

By contributing you agree that your contributions are licensed under the project's
[Apache-2.0](../LICENSE) license.
