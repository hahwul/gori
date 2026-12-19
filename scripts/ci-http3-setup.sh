#!/usr/bin/env bash
# Put pinned ngtcp2 and nghttp3 where a CI or container build can link them (#825).
#
# The OpenSSL pkg-config finds is the one Crystal links. It has to be 3.5 or
# newer (SSL_set_quic_tls_cbs). When it is, this runs scripts/build-quic-deps.sh
# against it. When it is older, this first builds OpenSSL 3.5.4, shared, into
# the same prefix, and points pkg-config at that copy so the adapter and gori
# still agree on one libssl. A private libssl is recorded in
# PREFIX/.private-openssl; later steps must keep it on LD_LIBRARY_PATH or the
# loader binds the system 3.0 instead.
#
# Writes PKG_CONFIG_PATH, and LD_LIBRARY_PATH when the private libssl is in
# use, to $GITHUB_ENV when that file is set. A cache hit still exports both:
# the prefix is reused, not rebuilt.
#
# usage: scripts/ci-http3-setup.sh [PREFIX]     (default: .quic-deps in the repo)
set -euo pipefail

cd "$(dirname "$0")/.."
prefix=${1:-$PWD/.quic-deps}
mkdir -p "$prefix"
prefix=$(cd "$prefix" && pwd)

OPENSSL_VERSION=3.5.4
OPENSSL_SHA256=967311f84955316969bdb1d8d4b983718ef42338639c621ec4c34fddef355e99

for tool in cmake curl tar pkg-config; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ci-http3-setup: $tool is required" >&2; exit 1; }
done

# A restored cache already holds the private OpenSSL. Put it on pkg-config
# before the version check, or a system 3.0 hides it and the build starts over.
if [ -f "$prefix/.private-openssl" ]; then
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi

if ! pkg-config --atleast-version=3.5 openssl; then
  command -v perl >/dev/null 2>&1 || { echo "ci-http3-setup: perl is required to build OpenSSL" >&2; exit 1; }
  stamp="$prefix/.openssl-version"
  if [ "$(cat "$stamp" 2>/dev/null || true)" != "$OPENSSL_VERSION" ]; then
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    echo "ci-http3-setup: system OpenSSL is $(pkg-config --modversion openssl 2>/dev/null || echo none); building $OPENSSL_VERSION"
    curl -fsSL --retry 3 \
      "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" \
      -o "$work/openssl.tar.gz"
    got=$(if command -v sha256sum >/dev/null 2>&1; then sha256sum "$work/openssl.tar.gz"; else shasum -a 256 "$work/openssl.tar.gz"; fi | cut -d' ' -f1)
    if [ "$got" != "$OPENSSL_SHA256" ]; then
      echo "ci-http3-setup: openssl tarball sha256 $got, expected $OPENSSL_SHA256" >&2
      exit 1
    fi
    tar -xf "$work/openssl.tar.gz" -C "$work"
    jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
    (
      cd "$work/openssl-$OPENSSL_VERSION"
      ./config --prefix="$prefix" --libdir=lib shared -fPIC no-tests >"$work/openssl.log" 2>&1
      make -j"$jobs" >>"$work/openssl.log" 2>&1
      make install_sw >>"$work/openssl.log" 2>&1
    ) || {
      cat "$work/openssl.log" >&2
      exit 1
    }
    echo "$OPENSSL_VERSION" >"$stamp"
    rm -rf "$work"
    trap - EXIT
  fi
  printf '%s\n' "$OPENSSL_VERSION" >"$prefix/.private-openssl"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  pkg-config --atleast-version=3.5 openssl || {
    echo "ci-http3-setup: OpenSSL $OPENSSL_VERSION installed but pkg-config still finds $(pkg-config --modversion openssl 2>/dev/null || echo none)" >&2
    exit 1
  }
fi

scripts/build-quic-deps.sh "$prefix"

pc="$prefix/lib/pkgconfig"
# build-quic-deps.sh prepends $pc onto the path it writes. Do not prepend
# again here when that path is already current for this process.
case :${PKG_CONFIG_PATH:-}: in
  *:"$pc":*) ;;
  *) export PKG_CONFIG_PATH="$pc${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" ;;
esac

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "PKG_CONFIG_PATH=$PKG_CONFIG_PATH" >>"$GITHUB_ENV"
  if [ -f "$prefix/.private-openssl" ]; then
    echo "LD_LIBRARY_PATH=$prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" >>"$GITHUB_ENV"
  fi
fi

echo "ci-http3-setup: PKG_CONFIG_PATH=$PKG_CONFIG_PATH"
if [ -f "$prefix/.private-openssl" ]; then
  echo "ci-http3-setup: private OpenSSL $(cat "$prefix/.private-openssl") on LD_LIBRARY_PATH=$prefix/lib"
fi
