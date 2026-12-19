#!/usr/bin/env bash
# Build a static gori binary (or spec runner) on a GitHub windows runner, under Git Bash.
# Crystal's Windows install ships every library gori links except these three, taken from
# vcpkg as static libraries; `--static` then links the static CRT, so the .exe needs no DLL
# and no Visual C++ redistributable. The store's full-text index needs sqlite3's FTS5, which
# vcpkg leaves out by default.
#
# usage: scripts/build-windows.sh SOURCE.cr OUT.exe [crystal build flags...]
#
# HTTP/3 is left out on purpose. ngtcp2's OpenSSL adapter needs OpenSSL 3.5
# (SSL_set_quic_tls_cbs) and it has to be the same libssl Crystal links.
# Crystal's Windows compiler reads its own openssl_VERSION, not a vcpkg tree,
# and a second libssl inside one `--static` exe crashes. The snap makes the
# same choice: core24 ships OpenSSL 3.0. `-Dwithout_http3` is inside this
# script so every caller (windows.yml, the release workflow) gets it.
set -euo pipefail
src=${1:?usage: build-windows.sh SOURCE.cr OUT.exe [flags...]}
out=${2:?usage: build-windows.sh SOURCE.cr OUT.exe [flags...]}
shift 2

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
  --x-install-root="C:/vcpkg/installed"
CRYSTAL_LIBRARY_PATH="$(crystal env CRYSTAL_LIBRARY_PATH);C:\\vcpkg\\installed\\$triplet\\lib"
export CRYSTAL_LIBRARY_PATH
shards install --production
mkdir -p "$(dirname "$out")"
crystal build "$src" -o "$out" --static -Dwithout_http3 "$@"
