#!/usr/bin/env bash
# Exercise the Windows baseline checkout with a disposable git repo. Stop at
# the install boundary so this runs on the Linux scope runner without vcpkg.
set -euo pipefail
script="$PWD/scripts/build-windows.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export VCPKG_ROOT="$tmp/vcpkg root"
mkdir -p packaging/windows bin
printf '#!/bin/sh\nexit 42\n' >bin/vcpkg
chmod +x bin/vcpkg
export PATH="$tmp/bin:$PATH"

export GIT_CONFIG_GLOBAL=/dev/null
git init -q "$VCPKG_ROOT"
git -C "$VCPKG_ROOT" config user.name test
git -C "$VCPKG_ROOT" config user.email test@example.org
port="$VCPKG_ROOT/port"
echo pinned >"$port"
echo tracked >"$VCPKG_ROOT/extra"
git -C "$VCPKG_ROOT" add port extra
git -C "$VCPKG_ROOT" commit -qm baseline
baseline=$(git -C "$VCPKG_ROOT" rev-parse HEAD)
printf '{\n  "builtin-baseline": "%s"\n}\n' "$baseline" >packaging/windows/vcpkg.json
echo newer >"$port"
git -C "$VCPKG_ROOT" rm -q extra
git -C "$VCPKG_ROOT" commit -qam newer

run_build() {
  status=0
  bash "$script" dummy.cr dummy.exe || status=$?
}

echo local >"$port"
run_build
[[ $(cat "$port") == local ]] || { echo "build overwrote local changes" >&2; exit 1; }
[[ $status == 1 ]]

git -C "$VCPKG_ROOT" restore port

# A clean git status can still hide an ignored file the baseline tracks.
echo extra >>"$VCPKG_ROOT/.git/info/exclude"
echo local >"$VCPKG_ROOT/extra"
run_build
[[ $status != 0 && $status != 42 && $(cat "$VCPKG_ROOT/extra") == local ]]

rm "$VCPKG_ROOT/extra"
run_build
[[ $status == 42 && $(git -C "$VCPKG_ROOT" rev-parse HEAD) == "$baseline" ]]
