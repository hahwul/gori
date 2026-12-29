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
chmod +x bin/sudo
bash "$script" prepare >steps
diff -u <(printf 'update\ndownload\n') steps
export PACKAGES_KEY
PACKAGES_KEY=$(sed -n 's/^packages-key=//p' "$GITHUB_OUTPUT")
[[ -n $PACKAGES_KEY ]]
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
ImageVersion=two fallback
PACKAGES_KEY='' fallback
echo other > "$RUNNER_TEMP/gori-debs/time.deb"
fallback
echo time > "$RUNNER_TEMP/gori-debs/time.deb"
echo extra > "$RUNNER_TEMP/gori-debs/other.deb"
fallback
mv "$RUNNER_TEMP/gori-debs" previous
fallback
