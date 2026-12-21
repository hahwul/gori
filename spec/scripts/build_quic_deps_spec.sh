#!/usr/bin/env bash
# Run from the repo root. Exercise just's first-build environment without a
# compiler or network access. A download attempt stops at the curl stub.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{bin,scripts,system}
cp justfile "$tmp/"
cp scripts/build-quic-deps.sh "$tmp/scripts/"
cd "$tmp"
export PATH="$PWD/bin:$PATH" PKG_CONFIG_PATH="$PWD/system" PKG_CONFIG_LIBDIR="$PWD/system"
unset GITHUB_ENV

cat >bin/shards <<'SH'
#!/bin/sh
set -eu
test "$1" = build
test "$PKG_CONFIG_PATH" = "$PWD/.quic-deps/lib/pkgconfig:$PWD/system"
touch built
SH
printf '#!/bin/sh\ntouch fetched\nexit 42\n' >bin/curl
printf '#!/bin/sh\nexit 1\n' >bin/cmake
chmod +x bin/*

package() {
  printf 'prefix=%s\nName: %s\nDescription: fixture\nVersion: 3.5.0\n' "$PWD" "$1" >"system/$1.pc"
}

expect_fetch() {
  rm -f built fetched
  if just build >log 2>&1 || [[ ! -f fetched || -f built ]]; then
    cat log >&2
    echo 'expected an attempted download and no shards build' >&2
    exit 1
  fi
}

# Two libraries without the adapter are insufficient. All three suffice.
package openssl
package libngtcp2
package libnghttp3
expect_fetch
package libngtcp2_crypto_ossl
just build
[[ -f built && ! -d .quic-deps/lib ]]

# Local pins take precedence, even if pkg-config still sees all three.
mkdir -p .quic-deps/lib/pkgconfig
for lib in libngtcp2 libngtcp2_crypto_ossl libnghttp3; do
  cp "system/$lib.pc" .quic-deps/lib/pkgconfig/
  echo archive >".quic-deps/lib/$lib.a"
done
pin() { sed -n "s/^$1_VERSION=//p" scripts/build-quic-deps.sh; }
echo "ngtcp2 $(pin NGTCP2) nghttp3 $(pin NGHTTP3) openssl 3.5.0" >.quic-deps/.versions
rm -f built fetched
just build
[[ -f built && ! -f fetched ]]
rm .quic-deps/lib/libnghttp3.a
expect_fetch
echo archive >.quic-deps/lib/libnghttp3.a
echo stale >.quic-deps/.versions
expect_fetch

# A missing cmake names the install command and does not download.
# PATH for the script is only the stub bin, so a system cmake cannot satisfy it.
pkg_config=$(command -v pkg-config)
rm -f bin/cmake fetched
cp "$pkg_config" bin/pkg-config
ln -sf /bin/bash bin/bash
ln -sf "$(command -v dirname)" bin/dirname
ln -sf "$(command -v mkdir)" bin/mkdir
ln -sf /bin/pwd bin/pwd
chmod +x bin/pkg-config
if PATH="$PWD/bin" scripts/build-quic-deps.sh >log 2>&1; then
  cat log >&2
  echo 'expected a missing-cmake failure' >&2
  exit 1
fi
grep -q 'brew install cmake' log
grep -q 'apt install cmake curl xz-utils' log
[[ ! -f fetched ]]
