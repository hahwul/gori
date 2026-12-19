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
vcpkg install --triplet "$triplet" \
  --x-manifest-root="packaging/windows" \
  --x-install-root="C:/vcpkg/installed"
export CRYSTAL_LIBRARY_PATH="$(crystal env CRYSTAL_LIBRARY_PATH);C:\\vcpkg\\installed\\$triplet\\lib"
shards install --production
mkdir -p "$(dirname "$out")"
crystal build "$src" -o "$out" --static -Dwithout_http3 "$@"
