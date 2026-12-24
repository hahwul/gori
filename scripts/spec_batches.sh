#!/usr/bin/env bash
# Run one compiler at a time. Keep small specs separate from files that
# would pull the application into the same Crystal program.
set -euo pipefail
cd "$(dirname "$0")/.."

export CRYSTAL_WORKERS=1
run_specs() {
  if [[ ${GORI_SPEC_CACHE:-1} == 1 && -z ${CI:-} ]] && command -v python3 >/dev/null; then
    case ${group:-$mode} in
      files) python3 scripts/spec_cache.py --batch "$@" ;;
      unit:*|settings:*|store:*) python3 scripts/spec_cache.py --isolated "$@" ;;
      *) python3 scripts/spec_cache.py "$@" ;;
    esac
  else
    scripts/run_specs.sh batch "$@"
  fi
}

mode=${1:?expected all, isolated or files}
if [[ $mode == files ]]; then
  shift
  (( $# > 0 && $# <= 20 )) || exit 2
  run_specs "$@"
  exit
fi
area=${2:?expected a spec area, root or all}
limit=${3:-20}
[[ $mode == all || $mode == isolated ]] || exit 2
[[ $limit =~ ^([1-9]|1[0-9]|20)$ ]] || { echo 'Expected 1 to 20 files per batch' >&2; exit 2; }
[[ $area =~ ^[a-z0-9_-]+$ ]] || exit 2

# 'root' covers top-level specs only. Keep the existing top-level settings
# specs in 'test-isolated settings' as well. Always select each file once.
inventory() {
  case "$area" in
    all) find spec -type f -name '*_spec.cr' ;;
    root) find spec -maxdepth 1 -type f -name '*_spec.cr' ;;
    *)
      find "spec/$area" -type f -name '*_spec.cr' || return 1
      if [[ $mode == isolated && $area == settings ]]; then
        find spec -maxdepth 1 -type f -name 'settings*_spec.cr'
      fi ;;
  esac
}

# Only explicit imports opt a file into isolated runs. The first such
# import owns a spec needing both settings and a database fixture.
plan=$(inventory | awk -v mode="$mode" '
  {
    path = $0
    kind = "integration"
    while ((status = getline line < path) > 0) {
      if (line ~ /^require "([.][.]?\/)+support\/(unit|settings|store)"$/) {
        n = split(line, parts, "/")
        kind = parts[n]
        sub(/"$/, "", kind)
        break
      }
    }
    close(path)
    if (status < 0) exit 1
    if (mode == "all" || kind != "integration") print kind, path
  }' | LC_ALL=C sort)
[[ -n $plan ]] || { echo "No $mode specs found for $area" >&2; exit 1; }

if command -v python3 >/dev/null; then
  plan=$(python3 scripts/spec_order.py "$limit" <<< "$plan")
fi

batch=()
group=""
run_batch() {
  echo "$area (${group%:*}): ${#batch[@]} files starting at ${batch[0]}"
  run_specs "${batch[@]}"
  batch=()
}

while read -r kind file; do
  if (( ${#batch[@]} > 0 )) && [[ $kind != "$group" || ${#batch[@]} -eq $limit ]]; then
    run_batch
  fi
  group=$kind
  batch+=("$file")
done <<< "$plan"
run_batch
