#!/usr/bin/env bash
set -euo pipefail
task="${1:?Missing task}"
shift
export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
case "$task" in
dev) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto dev -- mode" >&2; exit 2; }
    mode="${1-debug}"
    [[ "$mode" =~ ^(debug|light)$ ]] || { echo "Invalid mode" >&2; exit 2; }
    ruto build -- "$mode"
    ./bin/gori
) ;;
build) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto build -- mode" >&2; exit 2; }
    mode="${1-debug}"
    [[ "$mode" =~ ^(debug|light)$ ]] || { echo "Invalid mode" >&2; exit 2; }
    scripts/build-quic-deps.sh --if-needed
    if [ "$mode" = light ]; then scripts/build-light.sh; else shards build; fi
) ;;
quic-deps) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto quic-deps -- " >&2; exit 2; }
    scripts/build-quic-deps.sh
) ;;
package-mcpb) (
    [ "$#" -ge 4 ] && [ "$#" -le 4 ] || { echo "Usage: ruto package-mcpb -- os arch input output" >&2; exit 2; }
    os="${1}"
    arch="${2}"
    input="${3}"
    output="${4}"
    crystal run scripts/package_mcpb.cr -- --os "${os}" --arch "${arch}" --input "${input}" --output "${output}"
) ;;
nix-build) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto nix-build -- " >&2; exit 2; }
    nix build .#gori
) ;;
nix-shards) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto nix-shards -- " >&2; exit 2; }
    nix run nixpkgs#crystal2nix
    mv shards.nix packaging/nix/shards.nix
) ;;
nix-shards-check) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto nix-shards-check -- " >&2; exit 2; }
    crystal run scripts/nix_shards_check.cr
) ;;
image-build) (
    [ "$#" -ge 0 ] && [ "$#" -le 2 ] || { echo "Usage: ruto image-build -- engine tag" >&2; exit 2; }
    engine="${1-docker}"
    [[ "$engine" =~ ^(docker|container)$ ]] || { echo "Invalid engine" >&2; exit 2; }
    tag="${2-gori:dev}"
    if [ "$engine" = docker ]; then export DOCKER_BUILDKIT=1; fi
    "$engine" build -f packaging/docker/Dockerfile -t "$tag" .
) ;;
db) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto db -- tag" >&2; exit 2; }
    tag="${1-gori:dev}"
    ruto image-build -- docker "$tag"
) ;;
image-run) (
    [ "$#" -ge 0 ] || { echo "Usage: ruto image-run -- engine tag args" >&2; exit 2; }
    engine="${1-docker}"
    [[ "$engine" =~ ^(docker|container)$ ]] || { echo "Invalid engine" >&2; exit 2; }
    tag="${2-gori:dev}"
    shift "$(( $# < 2 ? $# : 2 ))"
    set -- "$engine" "$tag" "$@"
    shift 2; "$engine" run --rm -it -v gori:/data "$tag" "$@"
) ;;
test) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto test -- area" >&2; exit 2; }
    area="${1-}"
    [[ "$area" =~ ^([a-z0-9_-]*)$ ]] || { echo "Invalid area" >&2; exit 2; }
    test -d "spec/${area}" || { echo "Unknown spec area: ${area}" >&2; exit 1; }
    scripts/run_specs.sh local "spec/${area}"
) ;;
spec-compiler) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto spec-compiler -- " >&2; exit 2; }
    scripts/spec_compiler/build.sh
) ;;
test-changed) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto test-changed -- base" >&2; exit 2; }
    base="${1-origin/main}"
    scripts/run_specs.sh local changed "$base"
) ;;
test-light) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto test-light -- target" >&2; exit 2; }
    target="${1-origin/main}"
    set -euo pipefail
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
      echo "Choose a smaller path with ruto test-light spec/path/to/file_spec.cr" >&2
      exit 1
    fi
    exec scripts/spec_batches.sh files "${specs[@]}"
) ;;
test-batched) (
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "Usage: ruto test-batched -- area size" >&2; exit 2; }
    area="${1}"
    size="${2-20}"
    scripts/spec_batches.sh all "$area" "$size"
) ;;
test-isolated) (
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "Usage: ruto test-isolated -- area size" >&2; exit 2; }
    area="${1}"
    size="${2-20}"
    scripts/spec_batches.sh isolated "$area" "$size"
) ;;
test-shard) (
    [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "Usage: ruto test-shard -- index total" >&2; exit 2; }
    index="${1}"
    [[ "$index" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "Invalid index" >&2; exit 2; }
    total="${2-9}"
    [[ "$total" =~ ^([1-9][0-9]*)$ ]] || { echo "Invalid total" >&2; exit 2; }
    scripts/run_specs.sh local shard "${index}" "${total}"
) ;;
test-file) (
    [ "$#" -ge 1 ] && [ "$#" -le 1 ] || { echo "Usage: ruto test-file -- path" >&2; exit 2; }
    path="${1}"
    scripts/run_specs.sh debug "$path"
) ;;
check) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto check -- base" >&2; exit 2; }
    base="${1-origin/main}"
    crystal tool format --check src spec bench scripts eval
    crystal run scripts/nix_shards_check.cr
    scripts/ameba_gate.sh "$base"
) ;;
lint) (
    [ "$#" -ge 0 ] && [ "$#" -le 2 ] || { echo "Usage: ruto lint -- mode base" >&2; exit 2; }
    mode="${1-gate}"
    [[ "$mode" =~ ^(gate|all)$ ]] || { echo "Invalid mode" >&2; exit 2; }
    base="${2-origin/main}"
    if [ "$mode" = gate ]; then scripts/ameba_gate.sh "$base"; else lib/ameba/bin/ameba.cr; fi
) ;;
fix) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto fix -- " >&2; exit 2; }
    crystal tool format src spec bench scripts eval
    lib/ameba/bin/ameba.cr --fix
) ;;
version-check) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto version-check -- " >&2; exit 2; }
    crystal run scripts/version.cr
) ;;
version-update) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto version-update -- " >&2; exit 2; }
    crystal run scripts/version.cr -- update
) ;;
typecheck) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto typecheck -- target" >&2; exit 2; }
    target="${1-all}"
    [[ "$target" =~ ^(all|bench|scripts)$ ]] || { echo "Invalid target" >&2; exit 2; }
    case "${target}" in all|bench) scripts/bench_check.sh ;; esac
    case "${target}" in all|scripts) scripts/script_check.sh ;; esac
) ;;
benchmark) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto benchmark -- " >&2; exit 2; }
    crystal build bench/proxy_bench.cr -o bin/proxy_bench --release
    ./bin/proxy_bench
) ;;
seed-demo) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto seed-demo -- " >&2; exit 2; }
    crystal run scripts/seed_demo.cr
) ;;
eval-fixtures) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto eval-fixtures -- " >&2; exit 2; }
    GORI_HOME="$(mktemp -d)" crystal run eval/fixtures.cr
) ;;
eval) (
    [ "$#" -ge 0 ] || { echo "Usage: ruto eval -- ARGS" >&2; exit 2; }
    ruto build
    crystal run eval/run.cr -- "$@"
) ;;
update-mock) (
    [ "$#" -ge 0 ] && [ "$#" -le 3 ] || { echo "Usage: ruto update-mock -- port size throttle" >&2; exit 2; }
    port="${1-8765}"
    size="${2-4M}"
    throttle="${3-400k}"
    crystal run scripts/mock_update_server.cr -- --port "${port}" --size "${size}" --throttle "${throttle}"
) ;;
docs-serve) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto docs-serve -- " >&2; exit 2; }
    hwaro serve -i docs --base-url="http://localhost:3000"
) ;;
docs-shots) (
    [ "$#" -ge 0 ] && [ "$#" -le 1 ] || { echo "Usage: ruto docs-shots -- theme" >&2; exit 2; }
    theme="${1-all}"
    [[ "$theme" =~ ^(all|dark|light)$ ]] || { echo "Invalid theme" >&2; exit 2; }
    ruto build
    case "$theme" in dark) export SHOTS=goridark: ;; light) export SHOTS=goriday:light ;; esac
    docs/tools/tui-capture/capture.sh
) ;;
docs-samples) (
    [ "$#" -ge 0 ] && [ "$#" -le 0 ] || { echo "Usage: ruto docs-samples -- " >&2; exit 2; }
    TZ=UTC crystal run --no-debug -Dwithout_http3 scripts/export_theme_samples.cr
) ;;
*) echo "Unknown task: $task" >&2; exit 2 ;;
esac
