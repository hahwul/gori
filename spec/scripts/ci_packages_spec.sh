#!/usr/bin/env bash
# Exercise package handoff without touching the host's APT state.
set -euo pipefail
script=$PWD/.github/actions/setup-build/packages.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export RUNNER_TEMP="$tmp/runner temp" GITHUB_OUTPUT="$tmp/output" ImageVersion=one
mkdir bin
export PATH="$tmp/bin:$PATH"
cat >bin/sudo <<'SH'
#!/usr/bin/env bash
set -eu
if [[ $1 == dpkg ]]; then
  [[ $# == 4 && $2 == --install ]]
  [[ $3 == "$RUNNER_TEMP/gori-debs/llvm-19_1%3a19_amd64.deb" ]]
  [[ $4 == "$RUNNER_TEMP/gori-debs/time.deb" ]]
  echo offline
  exit "${INSTALL_STATUS:-0}"
fi
[[ $1 == apt-get ]]
case " $* " in
  *' update '*) echo update ;;
  *' --download-only '*)
    [[ $* == *--no-remove* ]]
    echo download
    for flag in "$@"; do
      if [[ $flag == Dir::Cache::archives=* ]]; then
        dir=${flag#*=}
        echo llvm > "$dir/llvm-19_1%3a19_amd64.deb"
        echo time > "$dir/time.deb"
      fi
    done ;;
  *' install '*) [[ $* == *llvm-19* && $* == *libjemalloc2* ]]; echo install ;;
  *) exit 1 ;;
esac
SH
cat >bin/date <<'SH'
#!/usr/bin/env bash
echo "${WEEK:-202601}"
SH
cat >bin/apt-cache <<'SH'
#!/usr/bin/env bash
[[ $* == "policy llvm-19 libjemalloc2" ]] || exit 1
printf '  Candidate: 19\n  Candidate: 5\n'
SH
cat >bin/gh <<'SH'
#!/usr/bin/env bash
set -eu
[[ $* == *"repos/project/repo/actions/caches"* && $* == *"ref=refs/heads/main"* ]]
[[ $* == *"key=noble-debs-$ImageVersion-"* ]]
echo "${MAIN_KEY:-}"
exit "${API_STATUS:-0}"
SH
chmod +x bin/{sudo,date,apt-cache,gh}
export GH_TOKEN=fixture GITHUB_REPOSITORY=project/repo
bash "$script" prepare >steps
diff -u <(printf 'update\ndownload\n') steps
export PACKAGES_KEY
PACKAGES_KEY=$(sed -n 's/^packages-key=//p' "$GITHUB_OUTPUT")
versions=$(printf '19\n5\n' | sha256sum | cut -d' ' -f1)
[[ $PACKAGES_KEY == noble-debs-one-202601-*-$versions-* ]]
# A trusted lookup reproduces both keys without APT or local archives.
mv "$GITHUB_OUTPUT" cold
mv "$RUNNER_TEMP/gori-debs" downloaded
MAIN_KEY=$PACKAGES_KEY bash "$script" prepare >steps
diff -u <(cat cold; echo reused=true) "$GITHUB_OUTPUT"
grep -qx 'Reusing the verified package manifest from main' steps
[[ ! -e "$RUNNER_TEMP/gori-debs" ]]
mv downloaded "$RUNNER_TEMP/gori-debs"
# A failed lookup must not use partial output. Reject stale and malformed keys.
cold_prepare() {
  : > "$GITHUB_OUTPUT"
  bash "$script" prepare >steps
  diff -u <(printf 'update\ndownload\n') steps
  grep -qx "versions=$versions" "$GITHUB_OUTPUT"
  if grep -q 'reused=' "$GITHUB_OUTPUT"; then exit 1; fi
}
MAIN_KEY=$PACKAGES_KEY API_STATUS=1 cold_prepare
MAIN_KEY=$PACKAGES_KEY WEEK=202602 cold_prepare
MAIN_KEY=$PACKAGES_KEY ImageVersion=two cold_prepare
MAIN_KEY=${PACKAGES_KEY%?} cold_prepare
MAIN_KEY="${PACKAGES_KEY}-extra" cold_prepare
# The digest of the resolver itself is part of the key.
cp "$script" updated.sh
echo '# recipe change' >>updated.sh
script=$PWD/updated.sh MAIN_KEY=$PACKAGES_KEY cold_prepare
MAIN_KEY=$PACKAGES_KEY GH_TOKEN='' cold_prepare
ImageVersion='' cold_prepare
diff -u <(echo "versions=$versions") "$GITHUB_OUTPUT"
bash "$script" install >steps
[[ $(tail -1 steps) == offline ]]
status=0
INSTALL_STATUS=7 bash "$script" install >steps || status=$?
[[ $status == 7 ]]

# Do not trust an image mismatch, a changed file, extra packages or a miss.
fallback() {
  bash "$script" install >steps
  diff -u <(printf 'update\ninstall\n') steps
}
# Even correct partial output from a failed checksum command is unusable.
REAL_SUM=$(command -v sha256sum)
export REAL_SUM
cat >bin/sha256sum <<'SH'
#!/usr/bin/env bash
"$REAL_SUM" "$@" || exit 1
if [[ ${1:-} == -- ]]; then exit 1; fi
SH
chmod +x bin/sha256sum
fallback
mv bin/sha256sum disabled
ImageVersion=two fallback
WEEK=202602 fallback
PACKAGES_KEY="${PACKAGES_KEY}-extra" fallback
PACKAGES_KEY='' fallback
echo other > "$RUNNER_TEMP/gori-debs/time.deb"
fallback
echo time > "$RUNNER_TEMP/gori-debs/time.deb"
mv "$RUNNER_TEMP/gori-debs/time.deb" real
ln -s "$PWD/real" "$RUNNER_TEMP/gori-debs/time.deb"
fallback
mv -f real "$RUNNER_TEMP/gori-debs/time.deb"
echo extra > "$RUNNER_TEMP/gori-debs/other.deb"
fallback
mv "$RUNNER_TEMP/gori-debs" previous
fallback
