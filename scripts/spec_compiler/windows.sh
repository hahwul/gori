#!/usr/bin/env bash
# Prepare the CI-only native driver with the exact LLVM and GC from Crystal.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $(crystal env CRYSTAL_VERSION) == 1.22.3 ]]
root=$(cygpath -u "$(crystal env CRYSTAL_EXEC_PATH)")
mkdir -p bin
tmp=$(mktemp -d bin/win-compiler.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
cp -R "$root/src/compiler" "$root/src/VERSION" "$tmp/src/"
git apply --unidiff-zero --directory="$tmp/src" scripts/spec_compiler/bindings.patch

CRYSTAL_PATH=$(crystal env CRYSTAL_PATH)
CRYSTAL_LIBRARY_PATH=$(crystal env CRYSTAL_LIBRARY_PATH)
export CRYSTAL_PATH CRYSTAL_LIBRARY_PATH
export GC_FREE_SPACE_DIVISOR=8 GC_MARKERS=4
# Keep the stock compiler's modules so LLVM can optimize them in parallel.
CRYSTAL_PATH="$(cygpath -aw "$tmp/src");$CRYSTAL_PATH" \
  crystal build scripts/spec_compiler/compiler.cr --no-debug --threads 4 -O2 \
    -Dwithout_playground -Dwithout_interpreter -o "$tmp/gori-crystal.exe"

# Cache only the executable. Verify it without the DLLs copied into the
# build directory, using the installed Crystal distribution on PATH.
mv "$tmp/gori-crystal.exe" bin/gori-crystal.exe
echo '<%= value %>' >"$tmp/value.ecr"
cat >"$tmp/test.cr" <<CRYSTAL
require "ecr"
{% raise "Expected a static build" unless flag?(:static) %}
def render(value : T) forall T
  ECR.render "$tmp/value.ecr"
end
print render(42).strip
CRYSTAL
bin/gori-crystal.exe "$tmp/test.exe" "$tmp/test.cr"
[[ $("$tmp/test.exe") == 42 ]]

# A frontend error must end the build before the linker can run.
echo '{% raise "invalid fixture" %}' >"$tmp/fail.cr"
if bin/gori-crystal.exe "$tmp/fail.exe" "$tmp/fail.cr" 2>"$tmp/error"; then
  echo 'Windows compiler accepted an invalid fixture' >&2
  exit 1
fi
grep -q 'invalid fixture' "$tmp/error"
[[ ! -e $tmp/fail.exe ]]
