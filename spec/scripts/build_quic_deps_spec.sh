#!/usr/bin/env bash
# Run from the repo root. Exercise Ruto's first-build environment without a
# compiler or network access. A download attempt stops at the curl stub.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{bin,scripts/spec_compiler,system}
cp Rutofile "$tmp/"
cp scripts/quic-env.sh "$tmp/scripts/"
cp scripts/build-{quic-deps,light}.sh "$tmp/scripts/"
cd "$tmp"
export PATH="$PWD/bin:$PATH" PKG_CONFIG_PATH="$PWD/system" PKG_CONFIG_LIBDIR="$PWD/system"
unset GITHUB_ENV GC_FREE_SPACE_DIVISOR GC_MARKERS MALLOC_CONF GORI_SPEC_COMPILER CRYSTAL_OPTS
printf '#!/bin/sh\nexit 0\n' > scripts/spec_compiler/build.sh
chmod +x scripts/spec_compiler/build.sh

cat >bin/shards <<'SH'
#!/bin/sh
set -eu
case "$1" in
  check) test -n "${DEPS_READY:-}" ;;
  install) test -z "${DEPS_READY:-}" ;;
  build) ;;
  *) exit 1 ;;
esac
test "$PKG_CONFIG_PATH" = "$PWD/.quic-deps/lib/pkgconfig:$PWD/system"
printf '%s|%s|%s\n' "$*" "${GC_FREE_SPACE_DIVISOR:-}" "${GC_MARKERS:-}" > built
SH
printf '#!/bin/sh\ntouch fetched\nexit 42\n' >bin/curl
printf '#!/bin/sh\nexit 1\n' >bin/cmake
chmod +x bin/*

package() {
  printf 'prefix=%s\nName: %s\nDescription: fixture\nVersion: 3.5.0\n' "$PWD" "$1" >"system/$1.pc"
}

expect_fetch() {
  rm -f built fetched
  if ruto build -- >log 2>&1 || [[ ! -f fetched || -f built ]]; then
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
ruto build
[[ -f built && ! -d .quic-deps/lib ]]
[[ $(cat built) == 'build||' ]]

# The light profile uses the same library setup. Preserve user GC settings
# and the production-only, frozen dependency policy of the CI build.
ruto build -- light
[[ $(cat built) == 'build --no-debug --single-module|8|4' ]]
GC_FREE_SPACE_DIVISOR=12 GC_MARKERS=2 ruto build -- light
[[ $(cat built) == 'build --no-debug --single-module|12|2' ]]
PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig:$PWD/system" scripts/build-light.sh --production
[[ $(cat built) == 'build --no-debug --single-module --production|8|4' ]]
# The alias should forward the light profile through the build dependency.
printf '#!/bin/sh\ntest -s built && touch launched\n' >bin/gori
chmod +x bin/gori
ruto d -- light
[[ -f launched && $(cat built) == 'build --no-debug --single-module|8|4' ]]

# Missing dependencies would trigger the curl stub if validation happened late.
rm -f built fetched launched system/libngtcp2_crypto_ossl.pc
if ruto dev -- unknown >log 2>&1; then exit 1; fi
[[ ! -f built && ! -f fetched ]]
if ruto build -- unknown >log 2>&1; then exit 1; fi
if ruto build -- debug extra >log 2>&1; then exit 1; fi
[[ ! -f built && ! -f fetched && ! -f launched ]]
package libngtcp2_crypto_ossl

# A prepared compiler gets the application entry point in a temporary
# directory. Never replace the previous binary after a failed compile.
mkdir -p bin/spec-compiler scripts/spec_compiler
cat > scripts/spec_compiler/build.sh <<'SH'
#!/bin/sh
set -eu
test "$1" = --if-supported
if [ -z "${STALE:-}" ]; then echo bin/spec-compiler/fixture; fi
SH
cat > bin/crystal <<'SH'
#!/bin/sh
set -eu
test "$1" = env
echo "test-$2"
SH
cat > bin/spec-compiler/fixture <<'SH'
#!/bin/sh
set -eu
if [ "$1" = --codegen-gc ]; then
  test "$GC_FREE_SPACE_DIVISOR" = 4
  test "$2" = 12
  shift 2
else
  test "$GC_FREE_SPACE_DIVISOR" = 14
fi
test "$#" = 2
test "$2" = src/main.cr
test "$CRYSTAL_PATH" = test-CRYSTAL_PATH
test "$CRYSTAL_LIBRARY_PATH" = test-CRYSTAL_LIBRARY_PATH
touch "$1.o.bc"
printf '%s|%s|%s\n' "$GC_FREE_SPACE_DIVISOR" "$GC_MARKERS" "$MALLOC_CONF" > "$1"
test -z "${FAIL:-}"
SH
chmod +x bin/crystal bin/spec-compiler/fixture scripts/spec_compiler/build.sh
ruto build -- light
[[ $(cat built) == 'install||4' && $(cat bin/gori) == '4|4|dirty_decay_ms:0,muzzy_decay_ms:0,narenas:1' ]]
DEPS_READY=1 ruto build -- light
[[ $(cat built) == 'check||4' ]]
PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig:$PWD/system" GC_FREE_SPACE_DIVISOR=14 GC_MARKERS=2 MALLOC_CONF=narenas:2 scripts/build-light.sh --production
[[ $(cat built) == 'install --production|14|2' && $(cat bin/gori) == '14|2|narenas:2' ]]
if FAIL=1 ruto build -- light >log 2>&1; then exit 1; fi
[[ $(cat bin/gori) == '14|2|narenas:2' && -z $(find bin -name 'build.*') ]]
for flag in STALE=1 GORI_SPEC_COMPILER=0 CRYSTAL_OPTS=-Dexample; do
  env "$flag" ruto build -- light
  [[ $(cat built) == 'build --no-debug --single-module|8|4' ]]
done

# Local pins take precedence, even if pkg-config still sees all three.
mkdir -p .quic-deps/lib/pkgconfig
for lib in libngtcp2 libngtcp2_crypto_ossl libnghttp3; do
  cp "system/$lib.pc" .quic-deps/lib/pkgconfig/
  echo archive >".quic-deps/lib/$lib.a"
done
pin() { sed -n "s/^$1_VERSION=//p" scripts/build-quic-deps.sh; }
echo "ngtcp2 $(pin NGTCP2) nghttp3 $(pin NGHTTP3) openssl 3.5.0" >.quic-deps/.versions
rm -f built fetched
ruto build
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
