#!/usr/bin/env bash
# Build the two C libraries gori's HTTP/3 links (#825) as static archives, at pinned versions:
#
#   ngtcp2   the QUIC transport, with libngtcp2_crypto_ossl (its OpenSSL adapter)
#   nghttp3  used for its QPACK codec only (src/gori/proxy/quic/lib.cr says why)
#
# They are built against the OpenSSL that pkg-config finds, which is the one Crystal links, so
# the adapter and gori agree on one libssl. That OpenSSL must be 3.5 or newer: the adapter
# uses SSL_set_quic_tls_cbs. On an older one, build gori with -Dwithout_http3 instead.
#
# usage: scripts/build-quic-deps.sh [PREFIX]     (default: .quic-deps in the repo)
#        scripts/build-quic-deps.sh --if-needed  (just build, with PKG_CONFIG_PATH set)
#
# Then put PREFIX/lib/pkgconfig on PKG_CONFIG_PATH (the last line printed says how; the
# justfile does it by itself when .quic-deps exists).
#
# pkg-config is always required. A local build also needs cmake, curl, and tar with xz.
set -euo pipefail

NGTCP2_VERSION=1.26.0
NGTCP2_SHA256=7804aa0fa1c39942ba322a90805824c37231f7675b08d0c3cc4332858a7b085e
NGHTTP3_VERSION=1.19.0
NGHTTP3_SHA256=228e17f5cc3d4de7bfced9912bd09de30e7f45741cc47503cf88d3fa9209e155

cd "$(dirname "$0")/.."
auto=false
if [ "${1:-}" = --if-needed ]; then
  auto=true
  shift
fi
prefix=${1:-$PWD/.quic-deps}
command -v pkg-config >/dev/null 2>&1 || { echo "build-quic-deps: pkg-config is required" >&2; exit 1; }
libs=(libngtcp2 libngtcp2_crypto_ossl libnghttp3)
# Keep system installs (including Nix) usable offline. Once a local build
# exists, check its stamp even if pkg-config can still see the old versions.
if $auto && [ ! -d "$prefix/lib/pkgconfig" ] && pkg-config --exists "${libs[@]}"; then
  exit 0
fi
mkdir -p "$prefix"
prefix=$(cd "$prefix" && pwd)
pc="$prefix/lib/pkgconfig"
stamp="$prefix/.versions"
want="ngtcp2 $NGTCP2_VERSION nghttp3 $NGHTTP3_VERSION openssl $(pkg-config --modversion openssl 2>/dev/null || echo none)"

if ! pkg-config --atleast-version=3.5 openssl; then
  echo "build-quic-deps: HTTP/3 needs OpenSSL 3.5 or newer; pkg-config finds" \
    "$(pkg-config --modversion openssl 2>/dev/null || echo none)." \
    "Run shards build -Dwithout_http3 to leave HTTP/3 out." >&2
  exit 1
fi

installed() {
  local lib
  for lib in "${libs[@]}"; do
    [ -s "$pc/$lib.pc" ] && [ -s "$prefix/lib/$lib.a" ] || return 1
  done
}

if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ] && installed; then
  if ! $auto; then echo "build-quic-deps: $prefix is up to date ($want)"; fi
else
  for tool in cmake curl tar; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "build-quic-deps: $tool is required to build ngtcp2 and nghttp3." \
        "macOS: brew install cmake. Debian/Ubuntu: apt install cmake curl xz-utils." >&2
      exit 1
    }
  done
  echo "build-quic-deps: fetching and building nghttp3 $NGHTTP3_VERSION and ngtcp2 $NGTCP2_VERSION"
  ssl=$(pkg-config --variable=prefix openssl)
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

  build() { # name version sha256 [cmake args...]
    local name=$1 version=$2 digest=$3
    shift 3
    local pkg="$name-$version"
    curl -fsSL --retry 3 "https://github.com/ngtcp2/$name/releases/download/v$version/$pkg.tar.xz" \
      -o "$work/$pkg.tar.xz"
    local got
    got=$(sha256 "$work/$pkg.tar.xz")
    if [ "$got" != "$digest" ]; then
      echo "build-quic-deps: $pkg.tar.xz has sha256 $got, expected $digest" >&2
      exit 1
    fi
    tar -xf "$work/$pkg.tar.xz" -C "$work"
    cmake -S "$work/$pkg" -B "$work/$pkg/build" \
      -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
      -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DENABLE_LIB_ONLY=ON -DBUILD_TESTING=OFF \
      -DENABLE_STATIC_LIB=ON -DENABLE_SHARED_LIB=OFF "$@" >"$work/$pkg.log" 2>&1 ||
      { cat "$work/$pkg.log" >&2; exit 1; }
    cmake --build "$work/$pkg/build" --parallel "$jobs" --target install >>"$work/$pkg.log" 2>&1 ||
      { cat "$work/$pkg.log" >&2; exit 1; }
    echo "build-quic-deps: built $pkg"
  }

  build nghttp3 "$NGHTTP3_VERSION" "$NGHTTP3_SHA256"
  build ngtcp2 "$NGTCP2_VERSION" "$NGTCP2_SHA256" -DENABLE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$ssl"
  installed || { echo "build-quic-deps: missing archives or pkg-config files in $prefix/lib" >&2; exit 1; }
  echo "$want" >"$stamp"
fi

if $auto; then exit 0; fi
# In GitHub Actions, later steps of the job pick it up from here.
if [ -n "${GITHUB_ENV:-}" ]; then
  echo "PKG_CONFIG_PATH=$pc${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" >>"$GITHUB_ENV"
fi
echo "export PKG_CONFIG_PATH=\"$pc\${PKG_CONFIG_PATH:+:\$PKG_CONFIG_PATH}\""
