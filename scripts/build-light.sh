#!/usr/bin/env bash
# Use the prepared compiler for local and CI builds without debug info.
set -euo pipefail
cd "$(dirname "$0")/.."

driver=
if [[ ${GORI_SPEC_COMPILER:-1} == 1 && -z ${CRYSTAL_OPTS:-} ]] &&
   { (( $# == 0 )) || [[ $# == 1 && $1 == --production ]]; }; then
  driver=$(scripts/spec_compiler/build.sh --if-supported)
fi

export GC_MARKERS=${GC_MARKERS:-4}
if [[ -z $driver ]]; then
  # Keep custom flags and unsupported toolchains on stock Crystal.
  export GC_FREE_SPACE_DIVISOR=${GC_FREE_SPACE_DIVISOR:-8}
  exec shards build --no-debug --single-module "$@"
fi

# Mirror the dependency step of shards build, including CI's frozen lock.
shards check "$@" || shards install "$@"
tmp=$(mktemp -d bin/build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
# Type inference can grow the heap more freely before LLVM starts
# allocating IR. An explicit divisor applies to both phases.
driver_flags=()
if [[ -z ${GC_FREE_SPACE_DIVISOR:-} ]]; then
  export GC_FREE_SPACE_DIVISOR=4
  driver_flags=(--codegen-gc 12)
fi
export MALLOC_CONF=${MALLOC_CONF:-dirty_decay_ms:0,muzzy_decay_ms:0,narenas:1}
CRYSTAL_PATH=$(crystal env CRYSTAL_PATH)
CRYSTAL_LIBRARY_PATH=$(crystal env CRYSTAL_LIBRARY_PATH)
export CRYSTAL_PATH CRYSTAL_LIBRARY_PATH
"$driver" "${driver_flags[@]}" "$tmp/gori" src/main.cr
mv "$tmp/gori" bin/gori
