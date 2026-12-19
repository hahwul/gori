# Contributing to gori

Thanks for helping improve gori. This is a security tool for **authorized** testing
only — please keep contributions aligned with that purpose.

## Reporting bugs and ideas

Open an [issue](https://github.com/hahwul/gori/issues) — a bug report is most useful with
the gori version (`gori --version`), your OS, and the steps that reproduce it. For a
feature, say what you were trying to do, not only what to build. Small fixes are welcome
as a PR without an issue first; for anything that adds a subsystem or changes behaviour,
open an issue so the design can be settled before you write it.

## Getting set up

Requires [Crystal](https://crystal-lang.org) `>= 1.21.0` and the native libraries used
for HTTP body decode:

- macOS: `brew install crystal brotli zstd sqlite`
- Debian/Ubuntu: `apt install crystal pkg-config libbrotli-dev libzstd-dev libsqlite3-dev`
- Nix: `nix develop` sets all of it up, pinned to the compiler CI builds with

HTTP/3 also links **ngtcp2** (with its OpenSSL adapter `libngtcp2_crypto_ossl`) and
**nghttp3**, which need **OpenSSL 3.5 or newer**. `just quic-deps` (or
`scripts/build-quic-deps.sh [PREFIX]`) builds the pinned versions (ngtcp2 1.26.0,
nghttp3 1.19.0) as static libraries into `.quic-deps` against the OpenSSL pkg-config
finds. A later `just build` or `just test` picks that directory up. `just quic-deps build`
as one invocation does not: just reads `PKG_CONFIG_PATH` when it starts. A raw
`crystal build` still needs the `PKG_CONFIG_PATH` line the script prints. On macOS,
`brew install libngtcp2 libnghttp3` also works when Crystal links the same OpenSSL
those were built against. The Windows build and the snap leave HTTP/3 out
(`-Dwithout_http3`): Crystal's Windows OpenSSL is not the one a second ngtcp2
would link, and the snap base ships OpenSSL 3.0.

Use [just](https://just.systems/) 1.45 or newer for task argument validation.

```sh
shards install   # fetch dependencies (incl. ameba, into lib/)
just build       # → bin/gori
just test        # run the spec suite
```

`just --list` shows every task. Build without the native codecs (gzip/deflate still
work via stdlib) with `crystal build -Dwithout_native_codecs`, and without HTTP/3 (neither
QUIC library linked; every HTTP/3 entry point says it is not built in) with
`-Dwithout_http3`.

## Choosing a task

| Task | Examples |
| --- | --- |
| Run a test area | `just test tui` or `just t store` runs the specs under `spec/tui/` or `spec/store/`. |
| Select tests by change, file or shard | `just test-changed HEAD` checks uncommitted changes. `just test-file spec/gori_spec.cr` keeps debug info. `just test-shard 0` runs the first CI shard. |
| Build and run a local image | `just image-build` and `just image-run` use Docker and `gori:dev`. For Apple container, use `just image-build container` and `just image-run container`. |
| Choose a tag and pass arguments | `just image-build docker gori:local` (or `just db gori:local`), then `just image-run docker gori:local --version`. |
| Refresh docs screenshots | `just docs-shots` captures both themes. Use `just docs-shots dark` or `just docs-shots light` for one theme. |

## Before you open a PR

- **`crystal tool format --check src spec bench scripts eval`** must pass, and no file you
  changed may gain ameba findings (`just lint`, the diff gate CI runs; a full ameba
  run carries a pre-existing backlog). `just check` runs the format check, the
  `shards.nix` drift check and that diff gate. Both `just check REF` and `just lint gate REF`
  accept a base ref (default `origin/main`). `just lint all` reports the full backlog and
  exits nonzero while findings remain; dependencies and generated `eval/out/` are excluded.
  Format only the files you changed (`crystal tool format <files>`); never run a whole-tree
  format (it reformats dozens of unrelated files due to Crystal version drift).
- Run `just typecheck` for both CI type checks. Use `just typecheck bench` for `bench/`
  or `just typecheck scripts` for `scripts/` and `eval/`.
- **`just test`** must be green. Add or update specs under `spec/` mirroring the source
  you touched. Use `just test AREA` for a single subdirectory while iterating.
- Never build or benchmark with `-Dpreview_mt` — gori assumes the single-threaded fiber
  scheduler.
- If you change `shard.lock`, regenerate the Nix dependency set in the same commit:
  `just nix-shards` runs `crystal2nix` and puts the result at `packaging/nix/shards.nix`,
  and `just nix-shards-check` (which CI also runs) confirms the two agree — forget the
  regeneration and the flake goes on building the old revisions without complaining.
  `just vu` keeps `flake.nix`'s version in step with `shard.yml`.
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
