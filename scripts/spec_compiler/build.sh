#!/usr/bin/env bash
# Build only the compiler. Neither the application nor its shards are inputs.
set -euo pipefail
cd "$(dirname "$0")/../.."

unsupported() {
  if [[ $query == 1 ]]; then exit 0; fi
  echo 'Needs Linux x86-64, Crystal 1.22.0, llvm-19 and libjemalloc2.' >&2
  exit 1
}

query=0
if [[ ${1:-} == --path ]]; then query=1; fi
[[ $(uname -sm) == 'Linux x86_64' && $(crystal env CRYSTAL_VERSION) == 1.22.0 ]] || unsupported
command -v llc-19 >/dev/null || unsupported
llvm=$(llvm-config-19 --version 2>/dev/null) || unsupported
jemalloc=$(dpkg-query -W -f='${Version}' libjemalloc2 2>/dev/null) || unsupported
[[ $llvm =~ (19\.[0-9]+\.[0-9]+) && -n $jemalloc ]] || unsupported
export LLVM_VERSION=${BASH_REMATCH[1]}

# A stale installation should have the same effect as no installation.
key=$(
  {
    printf '%s\n' "$llvm" "$jemalloc"
    sha256sum scripts/spec_compiler/{build.sh,compiler.cr}
  } | sha256sum
)
target=bin/spec-compiler/${key%% *}
if [[ -x $target ]]; then echo "$target"; exit 0; fi
if (( query )); then exit 0; fi

mkdir -p bin/spec-compiler
tmp=$(mktemp -d bin/spec-compiler/build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
# LLVM 19 exposes the functions used here through its shared C API.
export LLVM_CONFIG=llvm-config-19 LLVM_LDFLAGS=-lLLVM-19 LLVM_TARGETS=X86
export GC_FREE_SPACE_DIVISOR=${GC_FREE_SPACE_DIVISOR:-8}
crystal build scripts/spec_compiler/compiler.cr --no-debug --threads 4 -O2 \
  -Dwithout_playground -Dwithout_interpreter \
  --link-flags="-Wl,--no-as-needed -l:libjemalloc.so.2 -Wl,--as-needed" -o "$tmp/compiler"
mv "$tmp/compiler" "$target"
echo "$target"
