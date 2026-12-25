#!/usr/bin/env bash
# Build only the compiler. Neither the application nor its shards are inputs.
set -euo pipefail
cd "$(dirname "$0")/../.."

mode=${1:-}
unsupported() {
  if [[ $mode == --path || $mode == --if-supported ]]; then exit 0; fi
  echo 'Needs Linux x86-64, Crystal 1.22.3, llvm-19, libjemalloc2 and patch.' >&2
  exit 1
}

[[ $(uname -sm) == 'Linux x86_64' && $(crystal env CRYSTAL_VERSION) == 1.22.3 ]] || unsupported
command -v llc-19 >/dev/null || unsupported
llvm=$(llvm-config-19 --version 2>/dev/null) || unsupported
jemalloc=$(dpkg-query -W -f='${Version}' libjemalloc2 2>/dev/null) || unsupported
[[ $llvm =~ (19\.[0-9]+\.[0-9]+) && -n $jemalloc ]] || unsupported
export LLVM_VERSION=${BASH_REMATCH[1]}

# A stale installation should have the same effect as no installation.
key=$(
  {
    printf '%s\n' "$llvm" "$jemalloc"
    sha256sum scripts/spec_compiler/{build.sh,compiler.cr,compact_nodes.cr,bindings.patch}
  } | sha256sum
)
target=bin/spec-compiler/${key%% *}
if [[ -x $target ]]; then echo "$target"; exit 0; fi
# Test runs only query the cache. A light app build can prepare it once.
if [[ $mode == --path ]]; then exit 0; fi

mkdir -p bin/spec-compiler
tmp=$(mktemp -d bin/spec-compiler/build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT

# Apply layout changes only to a private copy of the pinned compiler.
# This frontend never enables wants_doc. Variables, arguments, calls and
# assignments can inherit ASTNode's empty doc accessors. Explicitly typing
# visibility puts it beside the global flag on calls and paths in 1.22.3.
# config.cr reads VERSION relative to the compiler source tree.
command -v patch >/dev/null || unsupported
crystal_path=$(crystal env CRYSTAL_PATH)
IFS=: read -ra roots <<< "$crystal_path"
for root in "${roots[@]}"; do
  [[ -f $root/compiler/crystal/semantic/bindings.cr && -f $root/VERSION ]] || continue
  mkdir "$tmp/src"
  cp -RL --no-preserve=mode "$root/compiler" "$root/VERSION" "$tmp/src/"
  break
done
[[ -d $tmp/src ]] || unsupported
patch --batch --forward --fuzz=0 -s -p1 -d "$tmp/src" < scripts/spec_compiler/bindings.patch >&2 || unsupported
export CRYSTAL_PATH="$PWD/$tmp/src:$crystal_path"

# LLVM 19 exposes the functions used here through its shared C API.
export LLVM_CONFIG=llvm-config-19 LLVM_LDFLAGS=-lLLVM-19 LLVM_TARGETS=X86
export GC_FREE_SPACE_DIVISOR=${GC_FREE_SPACE_DIVISOR:-8}
echo 'Preparing the local Crystal compiler (cached for subsequent builds and tests)' >&2
crystal build scripts/spec_compiler/compiler.cr --no-debug --threads 4 -O2 \
  -Dwithout_playground -Dwithout_interpreter \
  --link-flags="-Wl,--no-as-needed -l:libjemalloc.so.2 -Wl,--as-needed" -o "$tmp/compiler" >&2
mv "$tmp/compiler" "$target"
echo "$target"
