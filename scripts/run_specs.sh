#!/usr/bin/env bash
# Build and run each batch in separate processes. "crystal spec" holds the
# compiler heap for the lifetime of the test binary, including on CI.
# Usage: run_specs.sh local|debug|ci (PATH... | changed BASE | shard INDEX TOTAL)
#        run_specs.sh windows ...     (internal, called by build-windows.sh --specs)
#        run_specs.sh batch FILE...   (internal, already ordered, uncached)
#        run_specs.sh compile OUT EXPECTED_DRIVER FILE... (internal, source on stdin)
set -euo pipefail
cd "$(dirname "$0")/.."

mode=${1:?expected a spec runner mode}
shift

workers=1
if [[ $OSTYPE == linux* && ( $mode == ci || $mode == local || $mode == batch ) ]]; then
  workers=${GORI_SPEC_WORKERS:-1}
  case $workers in
    1|2|3|4) ;;
    auto) [[ $mode == ci ]] || { echo 'Automatic spec workers require CI mode' >&2; exit 2; } ;;
    *) echo 'GORI_SPEC_WORKERS must be 1, 2, 3 or 4' >&2; exit 2 ;;
  esac
fi

# Locate the prepared compiler without ever building it on a test run.
# The small-batch commands promise a single compiler thread.
spec_compiler() {
  if (( $1 > 20 )) && [[ ${GORI_SPEC_COMPILER:-1} == 1 && -z ${CRYSTAL_OPTS:-} && $mode != debug ]]; then
    if [[ $mode == windows ]]; then
      printf '%s' "${GORI_WINDOWS_COMPILER:-}"
    elif [[ -d bin/spec-compiler ]]; then
      scripts/spec_compiler/build.sh --path
    fi
  fi
}

# Full Linux CI records compilation separately from the examples. GNU
# time reports the maximum RSS of an individual process in the build.
exec_compiler() {
  if [[ $mode == ci && -n ${GORI_SPEC_TIMINGS_DIR:-} && $OSTYPE == linux* && -x /usr/bin/time ]]; then
    exec /usr/bin/time -f "Spec compiler: %e s, peak RSS %M KiB" "$@"
  fi
  exec "$@"
}

# Only the planner's TUI batches have a measured budget at this size.
# A mixed selection may bring in another part of the application.
dense_ui_batch() {
  local file
  (( ${#files[@]} <= 120 )) || return 1
  for file in "${files[@]}"; do
    [[ $file == spec/tui/* ]] || return 1
  done
}

needs_large_batch_gc() {
  local file
  for file in "${files[@]}"; do
    case $file in
      spec/cli_spec.cr|spec/cli/*|spec/env_send_paths_spec.cr) return 0 ;;
    esac
  done
  return 1
}

# Keep the compiler flags and GC policy identical on cache misses and CI.
# Set GC and allocator options only on the compiler process.
compile_specs() (
  local count=${#files[@]} output=$1 divisor=8 driver
  local flags=(--single-module --threads 1) driver_flags=()
  driver=$(spec_compiler "$count")
  # A concurrent tool installation must not populate a cache entry for
  # a different compiler. The empty string identifies stock Crystal.
  if [[ $# == 2 && $2 != "$driver" ]]; then
    echo "Spec compiler changed after cache lookup. Rerun the specs." >&2
    exit 1
  fi
  if [[ -n $driver ]]; then
    # Save the tightest GC budget for when LLVM starts growing its IR.
    # An explicit user setting applies to the whole build.
    if [[ -z ${GC_FREE_SPACE_DIVISOR:-} ]]; then
      if (( count > 88 || (count >= 24 && count <= 28) )); then
        if [[ $mode == windows ]]; then
          # On hosted Windows use the smoke compiler's GC settings.
          # The workflow caps the resident working set separately.
          if [[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]]; then
            if [[ -z ${GC_INITIAL_HEAP_SIZE:-} ]]; then
              export GC_USE_ENTIRE_HEAP=${GC_USE_ENTIRE_HEAP:-1}
            fi
            driver_flags=(--codegen-gc 12)
          elif (( count > 128 )); then
            driver_flags=(--codegen-gc 22)
          else
            divisor=20
            driver_flags=(--codegen-gc 30)
          fi
        else
          # Return free pages sooner as LLVM grows alongside the typed AST.
          export GC_UNMAP_THRESHOLD=${GC_UNMAP_THRESHOLD:-1}
          if (( count > 128 )); then
            # The CLI and the send-path test that imports TUI probes
            # both bring large builds close to 4.5 GiB.
            if needs_large_batch_gc; then
              divisor=16
              if [[ -z ${GC_INITIAL_HEAP_SIZE:-} && -z ${GC_USE_ENTIRE_HEAP:-} ]]; then
                # Reuse free pages in the growing heap before another
                # collection. Keep expansion tight when LLVM starts.
                export GC_USE_ENTIRE_HEAP=1
                divisor=12
              fi
              driver_flags=(--codegen-gc 64)
            else
              divisor=10
              driver_flags=(--codegen-gc 32)
            fi
          elif (( count > 88 )); then
            if dense_ui_batch; then
              # Short resource diagnostics leave room for less
              # frequent collections even with controllers.
              driver_flags=(--codegen-gc 22)
            else
              divisor=22
              driver_flags=(--codegen-gc 64)
            fi
          else
            # The reserved controller batch also reaches most of the UI.
            divisor=18
            driver_flags=(--codegen-gc 80)
          fi
        fi
      elif (( count > 28 )); then
        # UI integration batches retain more of the inference heap.
        divisor=12
        driver_flags=(--codegen-gc 16)
      fi
    fi
    export GC_FREE_SPACE_DIVISOR=${GC_FREE_SPACE_DIVISOR:-$divisor}
    export GC_MARKERS=${GC_MARKERS:-4}
    CRYSTAL_PATH=$(crystal env CRYSTAL_PATH)
    export CRYSTAL_PATH
    if [[ $mode == windows ]]; then
      # The setup script already selected and verified the static library path.
      exec "$driver" "${driver_flags[@]}" "$output" "$tmp/main.cr"
    fi
    export MALLOC_CONF=${MALLOC_CONF:-dirty_decay_ms:0,muzzy_decay_ms:0,narenas:1}
    CRYSTAL_LIBRARY_PATH=$(crystal env CRYSTAL_LIBRARY_PATH)
    export CRYSTAL_LIBRARY_PATH
    exec_compiler "$driver" "${driver_flags[@]}" "$output"
  fi
  if (( count > 128 )); then divisor=16; fi
  export GC_FREE_SPACE_DIVISOR=${GC_FREE_SPACE_DIVISOR:-$divisor}
  if [[ $mode != debug ]]; then flags=(--no-debug "${flags[@]}"); fi
  if [[ $mode == windows ]]; then
    exec crystal build "$tmp/main.cr" -o "$output" --static "${flags[@]}"
  fi
  exec_compiler crystal build "${flags[@]}" --stdin-filename spec -o "$output"
)

line=
case $mode in
  compile)
    (( $# >= 3 )) || exit 2
    files=("${@:3}")
    compile_specs "$1" "$2"
    exit ;;
  batch)
    # The small-batch planner or a cache fallback already selected and
    # ordered these files. Keep the same imports as the cached build.
    (( $# )) || exit 2
    plan=$(printf '0\t%s\n' "$@") ;;
  debug)
    path=${1:?expected a spec file or directory}
    path=${path#"$PWD"/}
    # Crystal can also resolve a source outside this checkout.
    if [[ $path == /* ]]; then exec crystal spec --single-module --threads 1 "$path"; fi
    if [[ -d $path ]]; then
      plan=$(scripts/spec_shard.sh --batches "$path")
    else
      if [[ $path =~ ^(.+):([0-9]+)$ ]]; then
        path=${BASH_REMATCH[1]}
        line=${BASH_REMATCH[2]}
      fi
      [[ -f $path ]] || { echo "Unknown spec file: $path" >&2; exit 1; }
      plan=$(printf '0\t%s\n' "$path")
    fi ;;
  local|ci|windows)
    case ${1:?expected spec paths, changed or shard} in
      shard)
        plan_args=(--plan "${2:?expected index}" "${3:?expected total}")
        if [[ $mode == windows ]]; then plan_args=(--windows "${plan_args[@]}"); fi
        plan=$(scripts/spec_shard.sh "${plan_args[@]}") ;;
      changed)
        selected=$(scripts/spec_for_changes.sh "${2:?expected base ref}")
        if [[ -z $selected ]]; then
          if [[ $mode != local ]]; then echo 'Empty spec selection' >&2; exit 1; fi
          echo "test-changed: no spec mirrors what changed against $2"
          exit 0
        fi
        roots=()
        while IFS= read -r path; do roots+=("$path"); done <<< "$selected"
        plan=$(scripts/spec_shard.sh --batches "${roots[@]}") ;;
      *)
        plan=$(scripts/spec_shard.sh --batches "$@") ;;
    esac
    ;;
  *) exit 2 ;;
esac
[[ -n $plan ]] || { echo 'Empty spec plan' >&2; exit 1; }

# Windows needs a real source file for the static build. Elsewhere use
# the same virtual "spec" source as the local cache.
mkdir -p bin
tmp=$(mktemp -d bin/spec.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT

requires() {
  printf '%s\n' "${files[@]}" | sed -e 's/[\\"]/\\&/g' -e 's/#{/\\#{/g' |
    sed "s|^|require \"$1/|; s|$|\"|"
}

run_batch() {
  if [[ $mode != batch ]]; then
    echo "Spec batch $((batch + 1)): ${#files[@]} files starting at ${files[0]}"
  fi
  local report="" status=0 count=$workers
  if (( ${#files[@]} <= 20 )); then count=1; fi
  if [[ ( $mode == ci || $mode == windows ) && -n ${GORI_SPEC_TIMINGS_DIR:-} ]]; then
    report="$tmp/junit-$batch"
  fi
  if [[ $mode == windows ]]; then
    requires ../.. > "$tmp/main.cr"
    compile_specs "$tmp/spec.exe"
    GORI_SPEC_JUNIT_DIR="$report" scripts/windows_specs.sh "$tmp/spec.exe" "${files[@]}" || status=$?
  elif [[ $mode == local && ${GORI_SPEC_CACHE:-1} == 1 && -z ${CI:-} ]] && command -v python3 >/dev/null; then
    # Pay for a dependency query only when there are other batches to reuse.
    if [[ $plan == *$'\n1\t'* ]]; then set -- --batch; fi
    local driver
    driver=$(spec_compiler "${#files[@]}")
    if (( count > 1 )); then set -- --workers "$count" "$@"; fi
    GORI_SPEC_COMPILER_KEY="$driver" python3 scripts/spec_cache.py "$@" "${files[@]}"
  else
    requires . | compile_specs "$tmp/spec"
    set -- "$tmp/spec"
    if [[ $count == auto ]] || (( count > 1 )); then
      set -- python3 scripts/linux_specs.py "$tmp/spec" "$count" "$report"
    elif [[ -n $line ]]; then
      set -- "$@" -l "$line"
    elif [[ -n $report ]]; then
      set -- "$@" --junit_output "$report"
    fi
    CRYSTAL_SPEC_COMPILER_BIN=${CRYSTAL_SPEC_COMPILER_BIN:-$(command -v crystal)} "$@" || status=$?
  fi

  # Keep reports in the temporary build directory. Only publish complete
  # timing files. A failed export must not change the test result.
  if [[ -n $report && -d $report ]]; then
    local python=python3
    if [[ $mode == windows ]]; then python=python; fi
    if ! "$python" scripts/spec_profile.py --junit "$report" > "$report/times.tsv" ||
       ! mkdir -p "$GORI_SPEC_TIMINGS_DIR" ||
       ! mv "$report/times.tsv" "$GORI_SPEC_TIMINGS_DIR/$batch.tsv"; then
      echo "Could not export timings for batch $((batch + 1))" >&2
    elif [[ $mode == ci && $status == 1 ]]; then
      # Collect remaining Linux batches after a reported assertion failure.
      # Fail the shard at the end. Build failures and crashes still stop it.
      profile_status=$status
      return 0
    fi
  fi
  return "$status"
}

files=()
batch=0
profile_status=0
# Keep the plan off stdin so a spec reading stdin cannot consume the next batch.
while IFS=$'\t' read -r index path <&3; do
  if [[ $index != "$batch" ]]; then
    run_batch
    files=()
    batch=$index
  fi
  files+=("$path")
done 3<<< "$plan"
run_batch
exit "$profile_status"
