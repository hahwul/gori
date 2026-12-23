alias b := build
alias d := dev
alias t := test
alias vc := version-check
alias vu := version-update
alias bm := benchmark
alias ds := docs-serve

# just evaluates exports before running recipes. Include the path even on the
# first build, when the directory will only exist by the time shards runs.
export PKG_CONFIG_PATH := `printf '%s' "$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"`

[private]
default:
    @just --list

[doc('Build and launch the TUI.')]
[group('build')]
dev: build
    ./bin/gori

[doc('Build bin/gori. Builds missing HTTP/3 libraries with cmake.')]
[group('build')]
build:
    @scripts/build-quic-deps.sh --if-needed
    shards build

# Build pinned ngtcp2 1.26.0 and nghttp3 1.19.0 into .quic-deps (#825). Then `just build`.
[doc('Build pinned ngtcp2 and nghttp3 for HTTP/3. Needs cmake.')]
[group('build')]
quic-deps:
    scripts/build-quic-deps.sh

# Pack a Claude Desktop .mcpb around a release binary. macOS input is the
# tarball from scripts/package-macos.sh (the binary plus lib/), not the raw
# executable. Version comes from shard.yml.
[doc('Pack a release binary or macOS tarball for Claude Desktop.')]
[group('build')]
package-mcpb os arch input output:
    crystal run scripts/package_mcpb.cr -- --os {{os}} --arch {{arch}} --input {{input}} --output {{output}}

[doc('Build gori with the Nix flake.')]
[group('build')]
nix-build:
    nix build .#gori

# Regenerate packaging/nix/shards.nix from shard.lock (run it alongside any dependency
# change). crystal2nix takes no path arguments: it reads ./shard.lock and writes
# ./shards.nix, so the file is moved into packaging/nix/ afterwards — that is where
# flake.nix reads it from.
[doc('Regenerate packaging/nix/shards.nix from shard.lock.')]
[group('build')]
nix-shards:
    nix run nixpkgs#crystal2nix
    mv shards.nix packaging/nix/shards.nix

# Verify packaging/nix/shards.nix still pins what shard.lock does — the check that makes
# the recipe above mandatory rather than customary. Forgetting it is silent: the flake
# keeps building the OLD revisions and `nix build` stays green. Reads the two files
# directly, so unlike `nix-build` it needs neither Nix nor the network, which is why
# CI can afford to run it on every PR.
[doc('Check Nix dependency pins against shard.lock.')]
[group('build')]
nix-shards-check:
    crystal run scripts/nix_shards_check.cr

# Nothing builds the image on a PR any more — ci.yml dropped its `build-docker`
# job, and publish-ghcr.yml only runs on a push to `main` — so this recipe is the
# pre-merge check that packaging/docker/Dockerfile still compiles.
#
# BuildKit is pinned because the ignore list lives at
# `packaging/docker/Dockerfile.dockerignore`: only BuildKit reads a Dockerfile-adjacent
# one. The classic builder looks for `.dockerignore` in the context root, finds
# none, and ships `bin/`, `lib/` and `.git/` into the build context instead.

# Apple's container builder runs in its own VM (macOS 26+, Apple Silicon).
# It does not inherit HTTP_PROXY. For release builds, consider increasing its
# default 2 CPUs / 2048 MB with `container builder start --cpus 8 --memory 8g`.
[doc('Build with docker (just db [tag]) or Apple container.')]
[group('docker')]
[arg('engine', pattern='docker|container')]
image-build engine="docker" tag="gori:dev":
    {{if engine == "docker" { "DOCKER_BUILDKIT=1 " } else { "" }}}{{engine}} build -f packaging/docker/Dockerfile -t {{quote(tag)}} .

# Keep the original `just db [tag]` shorthand with Docker as the engine.
[private]
db tag="gori:dev": (image-build "docker" tag)

# The TUI needs a TTY and the named volume keeps state across runs.
# Drop engine and tag from the positional arguments, preserving each trailing argument.
[doc('Run the TUI or pass a command after the engine and tag.')]
[group('docker')]
[arg('engine', pattern='docker|container')]
[positional-arguments]
image-run engine="docker" tag="gori:dev" *args:
    shift 2; {{engine}} run --rm -it -v gori:/data {{quote(tag)}} "$@"

# Run all tests. `--no-debug` because the suite is one ~17,700-example binary whose compile the
# object cache barely helps (~35 s warm), and skipping DWARF takes ~17% off that. What it
# costs: an UNEXPECTED exception's backtrace shows mangled names without file:line —
# assertion failures still print `# spec/x_spec.cr:LINE`. CI keeps debug info (ci.yml).
# For the backtrace of a crashing example, rerun that file: `just test-file spec/x_spec.cr`,
# the one spec recipe that keeps debug info. Every other one passes the flag too: the object
# cache keys on bitcode, debug metadata is part of it, and alternating debug and no-debug
# runs re-emits every unit both ways.
[doc('Run all specs or one area, e.g. just test tui.')]
[group('development')]
[arg('area', pattern='[a-z0-9_-]*')]
test area="":
    @test -d "spec/{{area}}" || { echo "Unknown spec area: {{area}}" >&2; exit 1; }
    crystal spec --no-debug{{if area == "" { "" } else { " spec/" + area }}}

# Run the specs that mirror what changed against BASE (scripts/spec_for_changes.sh) —
# the fast path used before `just test` and by CI for localized pull requests. A change's
# own specs compile in 3–9 s where the whole suite takes ~35 s. `just test-changed HEAD`
# covers uncommitted edits only; shared-source changes deliberately return the whole suite.
[doc('Run specs for changes against a Git ref.')]
[group('development')]
test-changed base="origin/main":
    #!/usr/bin/env bash
    set -euo pipefail
    files=$(scripts/spec_for_changes.sh {{base}})
    if [ -z "$files" ]; then echo "test-changed: no spec mirrors what changed against {{base}}"; exit 0; fi
    echo "$files" | sed 's/^/  /'
    crystal spec --no-debug $files

# Keep the local compiler input small. The selector may return a directory
# or the entire suite, so count actual spec files before starting Crystal.
[doc('Run up to 20 changed specs or one small spec path with one compiler thread.')]
[group('development')]
test-light target="origin/main":
    #!/usr/bin/env bash
    set -euo pipefail
    target={{quote(target)}}
    if [[ "$target" == spec/* ]]; then
      selection=$target
    else
      selection=$(scripts/spec_for_changes.sh "$target")
      if [[ -z "$selection" ]]; then
        echo "test-light: no spec mirrors what changed against $target"
        exit 0
      fi
    fi
    roots=()
    while IFS= read -r path; do roots+=("$path"); done <<< "$selection"
    files=$(find "${roots[@]}" -type f -name '*_spec.cr' | sort -u)
    if [[ -z "$files" ]]; then echo "test-light: no spec files found" >&2; exit 1; fi
    specs=()
    while IFS= read -r file; do specs+=("$file"); done <<< "$files"
    if (( ${#specs[@]} > 20 )); then
      echo "test-light: selected ${#specs[@]} files (limit 20). No tests ran." >&2
      echo "Choose a smaller path with just test-light spec/path/to/file_spec.cr" >&2
      exit 1
    fi
    exec scripts/spec_batches.sh files "${specs[@]}"

[doc('Run all specs in an area, root or all in batches of 1 to 20 files.')]
[group('development')]
test-batched area size="20":
    @scripts/spec_batches.sh all {{quote(area)}} {{quote(size)}}

[doc('Run only specs using a unit, settings or store helper in an area, root or all.')]
[group('development')]
test-isolated area size="20":
    @scripts/spec_batches.sh isolated {{quote(area)}} {{quote(size)}}

# Run one full-suite spec shard locally, e.g. `just test-shard 2` for the third of four.
# CI's full path calls the same tree-derived partition script. Localized PRs use
# `just test-changed` instead and do not enter this matrix.

[doc('Run one CI test shard by zero-based index.')]
[group('development')]
[arg('index', pattern='0|[1-9][0-9]*')]
[arg('total', pattern='[1-9][0-9]*')]
test-shard index total="4":
    #!/usr/bin/env bash
    set -euo pipefail
    # An empty argument list would run the entire suite.
    files=$(scripts/spec_shard.sh {{index}} {{total}})
    if [[ -z "$files" ]]; then echo "test-shard: empty shard" >&2; exit 1; fi
    crystal spec --no-debug $files

[doc('Run a spec file or directory with debug info.')]
[group('development')]
test-file path:
    crystal spec {{quote(path)}}

# Check code format and lint without changing files, plus the shards.nix drift gate —
# the point of that gate is that forgetting `just nix-shards` is silent, and a
# pre-commit check a contributor runs is where silence has to end, not CI.
# Paths are explicit and must stay in step with ci.yml's `format` job: bare
# `crystal tool format` walks the whole working directory, so once `shards install`
# has run it reformats `lib/` too — third-party code that is not ours to change.
# Lint follows CI's diff gate; pass the target ref when it is not origin/main.
[doc('Check formatting, Nix pins, and new lint findings.')]
[group('development')]
check base="origin/main":
    crystal tool format --check src spec bench scripts eval
    crystal run scripts/nix_shards_check.cr
    scripts/ameba_gate.sh {{quote(base)}}

# Only gate mode compares against a base. Full lint includes existing findings.
[doc('Check new lint findings (gate) or list all findings (all).')]
[group('development')]
[arg('mode', pattern='gate|all')]
lint mode="gate" base="origin/main":
    {{if mode == "gate" { "scripts/ameba_gate.sh " + quote(base) } else { "lib/ameba/bin/ameba.cr" }}}

[doc('Format code and apply automatic lint fixes.')]
[group('development')]
fix:
    crystal tool format src spec bench scripts eval
    lib/ameba/bin/ameba.cr --fix

# Check that every version-bearing file agrees: shard.yml, src/gori.cr,
# snap/snapcraft.yaml, packaging/aur/PKGBUILD, flake.nix and the spec assertion.
[doc('Check that version numbers agree across files.')]
[group('version')]
version-check:
    crystal run scripts/version.cr

# Show the current version, then prompt for a new one (blank keeps it).
# Writes every version-bearing file and resets the PKGBUILD pkgrel to 1.
[doc('Prompt for a version and update all version markers.')]
[group('version')]
version-update:
    crystal run scripts/version.cr -- update

# CI runs the same two scripts. The second includes eval/ as well as scripts/.
[doc('Type-check all, bench, or scripts (including eval).')]
[group('development')]
[arg('target', pattern='all|bench|scripts')]
typecheck target="all":
    @case "{{target}}" in all|bench) scripts/bench_check.sh ;; esac
    @case "{{target}}" in all|scripts) scripts/script_check.sh ;; esac

[doc('Build and run the release proxy benchmark.')]
[group('benchmark')]
benchmark:
    crystal build bench/proxy_bench.cr -o bin/proxy_bench --release
    ./bin/proxy_bench

[doc('Populate the local demo project.')]
[group('demo')]
seed-demo:
    crystal run scripts/seed_demo.cr

[doc('Build evaluation databases and answer keys.')]
[group('eval')]
eval-fixtures:
    GORI_HOME="$(mktemp -d)" crystal run eval/fixtures.cr

[doc('Run the agent evaluation with Claude Code or Codex (paid).')]
[group('eval')]
eval *ARGS: build
    crystal run eval/run.cr -- {{ARGS}}

# Local mock GitHub releases server for testing `gori update` download progress.
# In another terminal:
#   GORI_UPDATE_API_URL=http://127.0.0.1:8765/repos/hahwul/gori/releases/latest ./bin/gori update
[doc('Start a local mock release server for update tests.')]
[group('development')]
update-mock port="8765" size="4M" throttle="400k":
    crystal run scripts/mock_update_server.cr -- --port {{port}} --size {{size}} --throttle {{throttle}}

[doc('Serve the docs at http://localhost:3000.')]
[group('documents')]
docs-serve:
    hwaro serve -i docs --base-url="http://localhost:3000"

[doc('Capture TUI screenshots for all themes, dark, or light.')]
[group('documents')]
[arg('theme', pattern='all|dark|light')]
docs-shots theme="all": build
    {{if theme == "dark" { "SHOTS=goridark:" } else if theme == "light" { "SHOTS=goriday:light" } else { "" }}} docs/tools/tui-capture/capture.sh
