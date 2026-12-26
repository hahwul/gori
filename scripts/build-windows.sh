#!/usr/bin/env bash
# Build a static gori binary (or spec runner) on a GitHub windows runner, under Git Bash.
# vcpkg supplies ngtcp2, nghttp3, OpenSSL, and the other native dependencies as
# static libraries; `--static` then links the static CRT, so the .exe needs no DLL
# and no Visual C++ redistributable. The store's full-text index needs sqlite3's FTS5, which
# vcpkg leaves out by default.
#
# usage: scripts/build-windows.sh SOURCE.cr OUT.exe [crystal build flags...]
#        scripts/build-windows.sh --smoke OUT.exe
#        scripts/build-windows.sh --specs (changed BASE | shard INDEX TOTAL)
#
# ngtcp2's OpenSSL adapter and Crystal must use one libssl. Crystal's Windows
# bindings read openssl_VERSION and link ssl.lib/crypto.lib from the first
# library path; the overlay below makes those names point to vcpkg's OpenSSL.
set -euo pipefail
usage='usage: build-windows.sh SOURCE.cr OUT.exe [flags...] | --smoke OUT.exe | --specs SELECTOR ...'
src=${1:?"$usage"}
out=${2:?"$usage"}

triplet=x64-windows-static
# Classic mode cannot pin a port (`sqlite3@3.53.4` is rejected: versioning is
# manifest-only). A fresh install resolved sqlite 3.55.0, and the spec process
# then exited during the exhausted-id archive example with no assertion. The
# last green Windows run linked 3.53.4, which is what this manifest overrides to.
# `--x-install-root` keeps the tree the workflow caches and Crystal links.
#
# The image clones vcpkg when the image is built, so a baseline committed after
# that is not in the object database: `git show <baseline>:versions/baseline.json`
# fails before install. vcpkg then reads versions/*.json from the working tree,
# so the checkout has to be that same commit or the override is resolved against
# a stale database.
vcpkg_root=${VCPKG_ROOT:-C:/vcpkg}
vcpkg_root=${vcpkg_root//\\//}
baseline=$(sed -n 's/^[[:space:]]*"builtin-baseline"[[:space:]]*:[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' packaging/windows/vcpkg.json)
if [[ -z "$baseline" ]]; then
  echo "build-windows: packaging/windows/vcpkg.json has no builtin-baseline" >&2
  exit 1
fi
installed=C:/vcpkg/installed
libdir="$installed/$triplet/lib"
# Only setup-windows supplies an exact hit for the same hosted image,
# manifest and installer. Partial restores, local and release builds still
# use vcpkg. Always check the selected OpenSSL version below.
if [[ ${GORI_VCPKG_CACHE_HIT:-} == true && -s $installed/vcpkg/status && -d $libdir ]]; then
  echo "Using cached $triplet libraries for vcpkg baseline $baseline"
else
  # VCPKG_ROOT may be a developer checkout. Never switch a parent repository
  # or carry local port edits into the pinned build.
  if [[ ! -e "$vcpkg_root/.git" ]]; then
    echo "build-windows: expected a vcpkg checkout at $vcpkg_root" >&2
    exit 1
  fi
  changes=$(git -C "$vcpkg_root" status --porcelain --untracked-files=no)
  if [[ -n "$changes" ]]; then
    echo "build-windows: refusing to switch $vcpkg_root with local changes" >&2
    exit 1
  fi
  if ! git -C "$vcpkg_root" cat-file -e "${baseline}^{commit}" 2>/dev/null; then
    git -C "$vcpkg_root" fetch --no-tags origin "$baseline" \
      || git -C "$vcpkg_root" fetch --no-tags origin master
  fi
  git -C "$vcpkg_root" checkout --detach --no-overwrite-ignore "$baseline"
  echo "vcpkg baseline ${baseline}"
  vcpkg install --triplet "$triplet" \
    --x-manifest-root="packaging/windows" \
    --x-install-root="$installed"
fi
overlay="$PWD/.windows-openssl"
mkdir -p "$overlay"
for name in ssl crypto; do
  if [[ -s "$libdir/lib$name.lib" ]]; then
    cp "$libdir/lib$name.lib" "$overlay/$name.lib"
  elif [[ -s "$libdir/$name.lib" ]]; then
    cp "$libdir/$name.lib" "$overlay/$name.lib"
  else
    echo "build-windows: vcpkg is missing $name.lib" >&2
    exit 1
  fi
done
openssl_version=$(sed -n '/"name": "openssl"/{n;s/.*"version": "\([^"]*\)".*/\1/p;}' packaging/windows/vcpkg.json)
if [[ -z "$openssl_version" ]]; then
  echo "build-windows: packaging/windows/vcpkg.json needs an OpenSSL version override" >&2
  exit 1
fi
printf '%s\n' "$openssl_version" >"$overlay/openssl_VERSION"
CRYSTAL_LIBRARY_PATH="$(cygpath -w "$overlay");$(crystal env CRYSTAL_LIBRARY_PATH);$(cygpath -w "$libdir")"
export CRYSTAL_LIBRARY_PATH
# Crystal resolves the version when it expands the bindings. Check that
# same constant without linking and starting a throwaway executable.
actual=$(crystal build --no-codegen --stdin-filename check_openssl.cr \
  <<< 'require "openssl"; {{ print LibSSL::OPENSSL_VERSION }}')
if [[ "$actual" != "$openssl_version" ]]; then
  echo "build-windows: Crystal selected OpenSSL $actual, expected $openssl_version" >&2
  exit 1
fi
shards install --production
if [[ $src == --specs ]]; then
  # Reuse this checkout, library overlay and dependency install for every
  # sequential build on the runner. Each batch still gets its own executable.
  shift
  exec scripts/run_specs.sh windows "$@"
fi
if [[ -n ${GORI_WINDOWS_SMOKE_SHARD:-} && -n ${GITHUB_OUTPUT:-} ]]; then
  # The full suite reuses the verified overlay and dependencies after smoke.
  echo "library-path=$CRYSTAL_LIBRARY_PATH" >> "$GITHUB_OUTPUT"
fi
shift 2
mkdir -p "$(dirname "$out")"
if [[ $src == --smoke ]]; then
  # Only the CI smoke build opts in. Keep release and custom builds on
  # the stock compiler regardless of the cache or environment.
  src=src/main.cr
  if [[ -n ${GORI_WINDOWS_COMPILER:-} && -z ${CRYSTAL_OPTS:-} && ${GORI_SPEC_COMPILER:-1} == 1 ]]; then
    tmp=$(mktemp -d "$(dirname "$out")/win-smoke.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    CRYSTAL_PATH=$(crystal env CRYSTAL_PATH)
    export CRYSTAL_PATH
    GC_MARKERS=4 GC_FREE_SPACE_DIVISOR=8 "$GORI_WINDOWS_COMPILER" --codegen-gc 12 "$tmp/gori.exe" "$src"
    mv "$tmp/gori.exe" "$out"
    exit 0
  fi
  set -- --no-debug --single-module --threads 1
fi
crystal build "$src" -o "$out" --static "$@"
