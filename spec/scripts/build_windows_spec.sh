#!/usr/bin/env bash
# Exercise the Windows baseline checkout with a disposable git repo. Stand-ins
# for the native tools let a Linux runner check both build paths.
set -euo pipefail
script="$PWD/scripts/build-windows.sh"
unset GORI_VCPKG_CACHE_HIT GORI_WINDOWS_SMOKE_SHARD GORI_WINDOWS_COMPILER
unset GC_USE_ENTIRE_HEAP GC_INITIAL_HEAP_SIZE
unset GORI_SPEC_COMPILER CRYSTAL_OPTS GC_FREE_SPACE_DIVISOR GC_MARKERS GC_UNMAP_THRESHOLD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The CI memory probe must preserve argument boundaries and build failures.
if command -v pwsh >/dev/null; then
  status=0
  pwsh -NoProfile -File .github/actions/setup-windows/measure.ps1 "$BASH" \
    -c 'printf "%s\n" "$@"; exit 37' bash --specs changed 'HEAD^1' 'with spaces' \
    > "$tmp/arguments" || status=$?
  [[ $status == 37 ]]
  diff -u <(printf '%s\n' --specs changed 'HEAD^1' 'with spaces') "$tmp/arguments"
  # Check simultaneous residency separately from the per-process peaks.
  # Process names and working sets on a Linux host vary across images.
  cat >"$tmp/workers.ps1" <<'PS'
# Exercise the hosted guard in this disposable shell. A finished worker
# can still have a peak reading, but no handle for the Win32 call.
Set-Variable -Scope Local -Name IsWindows -Value $true -Force
$env:RUNNER_ENVIRONMENT = 'github-hosted'
function Get-Process {
    param([string[]] $Name)
    if ('crystal' -notin $Name -or 'gori-crystal' -notin $Name) { throw "Missing compiler" }
    if ('spec' -notin $Name) { throw "Missing test processes" }
    foreach ($size in 2KB, 9KB) {
        [pscustomobject]@{
            ProcessName = 'spec'
            StartTime = [DateTime]::Now
            WorkingSet64 = $size
            PeakWorkingSet64 = 1GB
        }
    }
    [pscustomobject]@{
        ProcessName = 'spec'
        StartTime = [DateTime]::MinValue
        WorkingSet64 = 1GB
    }
    foreach ($size in 3KB, 4KB) {
        [pscustomobject]@{
            ProcessName = 'gori-crystal'
            StartTime = [DateTime]::Now
            WorkingSet64 = $size
            PeakWorkingSet64 = $size + 1KB
            PrivateMemorySize64 = $size + 2KB
        }
    }
    if ('gori' -in $Name) {
        [pscustomobject]@{
            ProcessName = 'gori'
            StartTime = [DateTime]::Now
            WorkingSet64 = 13KB
        }
    }
    [pscustomobject]@{
        ProcessName = 'crystal'
        Id = 42
        StartTime = [DateTime]::Now
        PeakWorkingSet64 = 512MB
        WorkingSet64 = 0
        PrivateMemorySize64 = 0
        Handle = $null
    }
}
& ./.github/actions/setup-windows/measure.ps1 -WithTui $args[0] -c 'sleep 1'
exit $LASTEXITCODE
PS
  pwsh -NoProfile -File "$tmp/workers.ps1" "$BASH" 2>"$tmp/metrics" || { cat "$tmp/metrics"; exit 1; }
  diff -u <(printf 'Windows compiler: %s\n' 'peak working set 524288 KiB' \
    'sampled private bytes 6 KiB' 'sampled combined working set 7 KiB'
    echo 'Windows tests: sampled combined working set 11 KiB'
    echo 'Windows smoke: sampled combined working set 31 KiB') "$tmp/metrics"
fi

# The TUI and shard must both start before either exits. A FIFO rendezvous
# would deadlock a serial implementation, so bound each run of the stub.
(
  mkdir -p "$tmp/smoke"/{bin,scripts}
  smoke="$PWD/.github/actions/setup-windows/smoke.sh"
  cd "$tmp/smoke"
  export PATH="$PWD/bin:$PATH" GORI_WINDOWS_SMOKE_SHARD=9 CRYSTAL_LIBRARY_PATH=libs
  mkfifo ready
  cat > bin/python <<'TUI'
#!/usr/bin/env bash
set -eu
[[ $* == '-X utf8 .github/actions/setup-windows/tui.py' ]]
if [[ $MODE == full ]]; then read -r message <ready; fi
echo tui >> steps
exit "${TUI_STATUS:-0}"
TUI
  cat > scripts/run_specs.sh <<'SPECS'
#!/usr/bin/env bash
set -eu
[[ $* == 'windows shard 9 10' && $CRYSTAL_LIBRARY_PATH == libs ]]
echo specs >> steps
echo ready >ready
exit "${SPEC_STATUS:-0}"
SPECS
  chmod +x bin/python scripts/run_specs.sh
  for mode in changed none; do
    : >steps
    MODE=$mode timeout 10 bash "$smoke"
    [[ $(cat steps) == tui ]]
  done
  for result in 0 17 29; do
    : >steps
    status=0
    MODE=full TUI_STATUS=$((result == 17 ? result : 0)) SPEC_STATUS=$((result == 29 ? result : 0)) \
      timeout 10 bash "$smoke" || status=$?
    [[ $status == "$result" ]]
    diff -u <(printf 'specs\ntui\n') steps
  done
)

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

# A shard installs dependencies and checks the overlay once across builds.
mkdir -p scripts spec 'C:/vcpkg/installed/x64-windows-static/lib'
cp "$(dirname "$script")"/{run_specs,spec_shard}.sh scripts/
printf '{\n  "builtin-baseline": "%s",\n  "overrides": [{ "name": "openssl",\n    "version": "3.5.4" }]\n}\n' \
  "$baseline" >packaging/windows/vcpkg.json
for name in ssl crypto; do echo stub >"C:/vcpkg/installed/x64-windows-static/lib/$name.lib"; done
touch spec/{a,b}_spec.cr
printf '#!/bin/sh\necho vcpkg >> steps\n' >bin/vcpkg
printf '#!/bin/sh\necho shards >> steps\n' >bin/shards
printf "#!/bin/sh\necho \"\$2\"\n" >bin/cygpath
printf '#!/bin/sh\necho run >> steps\n' >scripts/windows_specs.sh
cat >bin/crystal <<'EOF'
#!/usr/bin/env bash
set -eu
case "$1" in
  env) echo libs ;;
  build)
    [[ $CRYSTAL_LIBRARY_PATH == *'.windows-openssl;libs;C:/vcpkg/installed/x64-windows-static/lib' ]]
    if [[ $2 == --no-codegen ]]; then
      [[ $3 == --stdin-filename && $(cat) == 'require "openssl"; {{ print LibSSL::OPENSSL_VERSION }}' ]]
      echo check >> steps
      echo "${SELECTED_VERSION:-3.5.4}"
      exit
    fi
    [[ $3 == -o && $5 == --static ]]
    echo "build ${6:-}" >> steps ;;
  *) exit 1 ;;
esac
EOF
chmod +x bin/* scripts/windows_specs.sh
GORI_SPEC_BATCH_FILES=1 bash "$script" --specs shard 0 1
diff -u <(printf 'vcpkg\ncheck\nshards\nbuild --no-debug\nrun\nbuild --no-debug\nrun\n') steps
: >steps
bash "$script" dummy.cr bin/dummy.exe --release
diff -u <(printf 'vcpkg\ncheck\nshards\nbuild --release\n') steps

# Missing install metadata and partial hits still take the install path.
: >steps
GORI_VCPKG_CACHE_HIT=true bash "$script" dummy.cr bin/dummy.exe --no-debug
diff -u <(printf 'vcpkg\ncheck\nshards\nbuild --no-debug\n') steps
mkdir -p C:/vcpkg/installed/vcpkg
echo installed > C:/vcpkg/installed/vcpkg/status
: >steps
GORI_VCPKG_CACHE_HIT=false bash "$script" dummy.cr bin/dummy.exe --no-debug
diff -u <(printf 'vcpkg\ncheck\nshards\nbuild --no-debug\n') steps

# An exact hit skips only vcpkg. Both builds still verify the overlay.
: >steps
export GITHUB_OUTPUT="$tmp/outputs"
GORI_WINDOWS_SMOKE_SHARD=6 GORI_VCPKG_CACHE_HIT=true bash "$script" dummy.cr bin/dummy.exe --no-debug
GORI_VCPKG_CACHE_HIT=true bash "$script" --specs shard 0 1
diff -u <(printf 'check\nshards\nbuild --no-debug\ncheck\nshards\nbuild --no-debug\nrun\n') steps
[[ $(cat "$GITHUB_OUTPUT") == "library-path=$PWD/.windows-openssl;libs;C:/vcpkg/installed/x64-windows-static/lib" ]]
: >steps
if GORI_VCPKG_CACHE_HIT=true SELECTED_VERSION=wrong bash "$script" dummy.cr bin/dummy.exe; then exit 1; fi
diff -u <(printf 'check\n') steps

# A cold smoke run and a custom build must keep stock Crystal. With the
# verified driver, preserve the library overlay and set GC by phase.
export GORI_VCPKG_CACHE_HIT=true
: >steps
bash "$script" --smoke bin/dummy.exe
diff -u <(printf 'check\nshards\nbuild --no-debug\n') steps
cat >'bin/native driver' <<'DRIVER'
#!/usr/bin/env bash
set -eu
[[ $CRYSTAL_PATH == libs && $GC_MARKERS == 4 && -z ${GC_UNMAP_THRESHOLD:-} ]]
[[ $CRYSTAL_LIBRARY_PATH == *'.windows-openssl;libs;C:/vcpkg/installed/x64-windows-static/lib' ]]
[[ $1 == --codegen-gc ]]
if [[ $3 == */spec.exe ]]; then
  count=$(grep -c '^require ' "$4")
  case $count in
    33) [[ $2 == 16 && $GC_FREE_SPACE_DIVISOR == 12 ]] ;;
    25|108|129)
      if [[ $RUNNER_ENVIRONMENT == github-hosted ]]; then
        [[ $2 == 12 && $GC_FREE_SPACE_DIVISOR == 8 ]]
        [[ ${GC_USE_ENTIRE_HEAP:-unset} == "${EXPECTED_ENTIRE:-1}" ]]
      elif [[ $count == 129 ]]; then
        [[ -z ${GC_USE_ENTIRE_HEAP:-} ]]
        [[ $2 == 22 && $GC_FREE_SPACE_DIVISOR == 8 ]]
      else
        [[ $2 == 30 && $GC_FREE_SPACE_DIVISOR == 20 ]]
      fi ;;
    *) exit 1 ;;
  esac
  echo specs >> steps
  exit "${DRIVER_STATUS:-0}"
fi
[[ $2 == 12 && $3 == */gori.exe && $4 == src/main.cr && $GC_FREE_SPACE_DIVISOR == 8 ]]
echo smoke >> steps
echo native >"$3"
DRIVER
chmod +x 'bin/native driver'
export GORI_WINDOWS_COMPILER='bin/native driver'
touch spec/fixture{01..31}_spec.cr
: >steps
bash "$script" --smoke bin/dummy.exe
[[ $(cat bin/dummy.exe) == native ]]
bash "$script" --specs shard 0 1
diff -u <(printf 'check\nshards\nsmoke\ncheck\nshards\nspecs\nrun\n') steps
mkdir ui
touch ui/{001..108}_spec.cr
for runner in github-hosted self-hosted; do
  : >steps
  RUNNER_ENVIRONMENT=$runner bash "$script" --specs ui/{001..025}_spec.cr
  RUNNER_ENVIRONMENT=$runner bash "$script" --specs ui
  diff -u <(printf 'check\nshards\nspecs\nrun\ncheck\nshards\nspecs\nrun\n') steps
done
RUNNER_ENVIRONMENT=github-hosted GC_USE_ENTIRE_HEAP=0 EXPECTED_ENTIRE=0 bash "$script" --specs ui
RUNNER_ENVIRONMENT=github-hosted GC_INITIAL_HEAP_SIZE=32M EXPECTED_ENTIRE=unset bash "$script" --specs ui
touch ui/{109..129}_spec.cr
for runner in github-hosted self-hosted; do
  : >steps
  RUNNER_ENVIRONMENT=$runner bash "$script" --specs ui
  diff -u <(printf 'check\nshards\nspecs\nrun\n') steps
done
: >steps
bash "$script" dummy.cr bin/dummy.exe --release
GORI_SPEC_COMPILER=0 bash "$script" --specs shard 0 1
CRYSTAL_OPTS=--error-trace bash "$script" --smoke bin/dummy.exe
diff -u <(printf 'check\nshards\nbuild --release\ncheck\nshards\nbuild --no-debug\nrun\ncheck\nshards\nbuild --no-debug\n') steps
: >steps
status=0
DRIVER_STATUS=32 bash "$script" --specs shard 0 1 || status=$?
[[ $status == 32 ]]
diff -u <(printf 'check\nshards\nspecs\n') steps
