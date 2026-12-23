#!/usr/bin/env bash
# Exercise the runners with recording stand-ins. No native dependencies needed.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{bin,scripts,spec/demo/nested}
cp scripts/{spec_batches,spec_shard,run_specs,windows_specs}.sh "$tmp/scripts/"
cp scripts/spec_{cache,order,profile}.py "$tmp/scripts/"
cd "$tmp"
unset GORI_SPEC_BATCH_FILES GC_FREE_SPACE_DIVISOR GORI_SPEC_COMPILER CRYSTAL_OPTS MALLOC_CONF GC_MARKERS
unset GORI_SPEC_TIMINGS_DIR GORI_SPEC_JUNIT_DIR
export GORI_SPEC_CACHE=0
export PATH="$tmp/bin:$PATH"

cat > bin/crystal <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $* == 'build --no-debug --single-module --threads 1 --stdin-filename spec -o '* && $CRYSTAL_WORKERS == 1 ]]
[[ $GC_FREE_SPACE_DIVISOR == 8 ]]
sed -e 's|^require "./||' -e 's|"$||' > "$9.files"
count=$(wc -l < "$9.files")
(( count > 0 && count <= 2 ))
echo "$count" >> counts
cat > "$9" <<'RUN'
#!/usr/bin/env bash
set -eu
cat "$0.files" >> ran
[[ -z ${GC_FREE_SPACE_DIVISOR:-} ]]
[[ -z ${FAIL:-} ]]
RUN
chmod +x "$9"
EOF
chmod +x bin/crystal
for name in a b 'nested/c d'; do
  echo 'require "../support/unit"' > "spec/demo/${name}_spec.cr"
done
echo 'require "../spec_helper"' > spec/demo/integration_spec.cr
echo 'require "./support/settings"' > spec/settings_spec.cr
echo 'require "../support/store"' > spec/demo/db_spec.cr

scripts/spec_batches.sh all all 2
diff -u <(find spec -name '*_spec.cr' | sort) <(sort ran)
# Separate programs for integration, settings, store and two unit batches.
[[ $(wc -l < counts) == 5 ]]
: > ran
scripts/spec_batches.sh isolated demo 2
diff -u <(find spec/demo -name '*_spec.cr' ! -name integration_spec.cr | sort) <(sort ran)
: > ran
scripts/spec_batches.sh all root 2
[[ $(cat ran) == spec/settings_spec.cr ]]
: > ran
for args in 'all all 0' 'all all 21' 'all missing 2'; do
  read -r -a flags <<< "$args"
  if scripts/spec_batches.sh "${flags[@]}" 2>expected-error.log; then exit 1; fi
done
[[ ! -s ran ]]
if FAIL=1 scripts/spec_batches.sh all all 2; then exit 1; fi
[[ $(wc -l < ran) == 1 ]]

# Interleaved specs importing the same transitive dependency belong together.
# Keep the original require order within the batch, and tolerate cycles.
mkdir -p src spec/order lib/demo/src
echo 'require "./shared"' > src/nested.cr
echo 'require "./nested"' > src/shared.cr
for name in a b c d; do
  echo 'require "../support/unit"' > "spec/order/${name}_spec.cr"
done
echo 'require "../../src/nested"' >> spec/order/a_spec.cr
echo 'require "../../src/shared"' >> spec/order/c_spec.cr
: > ran
scripts/spec_batches.sh isolated order 2
diff -u <(printf 'spec/order/%s_spec.cr\n' b d a c) ran

# Even a cache directory that cannot be created must use a separate build.
unset CI
touch blocked
: > ran
GORI_SPEC_CACHE=1 XDG_CACHE_HOME="$tmp/blocked" scripts/spec_batches.sh files \
  'spec/demo/nested/c d_spec.cr' spec/demo/a_spec.cr
diff -u <(printf '%s\n' 'spec/demo/nested/c d_spec.cr' spec/demo/a_spec.cr) ran

# Cache hits still execute the binary.
export GORI_SPEC_CACHE=1 XDG_CACHE_HOME="$tmp/cache"
touch shard.yml shard.lock
ln -s .. lib/demo/lib
cat > bin/crystal <<'EOF_CRYSTAL'
#!/usr/bin/env bash
set -eu
if [[ $1 == env ]]; then echo "${CRYSTAL_OPTS:-}"; exit; fi
if [[ $1 == tool && $2 == dependencies ]]; then
  [[ -z ${NO_GRAPH:-} ]] || exit 1
  # Match the virtual source built immediately before this query.
  cmp - requires
  sed -e 's|^require "./||' -e 's|"$||' requires
  echo
  if grep -q a_spec requires; then
    printf '%s\n' src/nested.cr src/shared.cr
    if grep -q extra src/nested.cr; then echo src/extra.cr; fi
  fi
  exit
fi
[[ $* == 'build --no-debug --single-module --threads 1 --stdin-filename spec -o '* && $CRYSTAL_WORKERS == 1 ]]
[[ $GC_FREE_SPACE_DIVISOR == 8 ]]
echo build >> builds
cat > requires
echo '#!/usr/bin/env bash' > "$9"
echo '[[ -z ${GC_FREE_SPACE_DIVISOR:-} ]] || exit 1' >> "$9"
echo 'echo run >> executions' >> "$9"
echo '[[ -z ${TEST_FAIL:-} ]]' >> "$9"
chmod +x "$9"
if [[ -n ${EDIT:-} ]]; then echo edit >> src/nested.cr; fi
[[ -z ${BUILD_FAIL:-} ]]
EOF_CRYSTAL
cached() {
  scripts/spec_batches.sh files spec/demo/a_spec.cr 'spec/demo/nested/c d_spec.cr'
}
cached
diff -u <(printf '%s\n' 'require "./spec/demo/a_spec.cr"' 'require "./spec/demo/nested/c d_spec.cr"') <(cat requires; echo)
cached
if TEST_FAIL=1 cached; then exit 1; fi
[[ $(wc -l < builds) == 1 && $(wc -l < executions) == 3 ]]
echo 'require "./change"' > src/shared.cr
cached
echo update >> spec/demo/a_spec.cr
cached
echo update >> shard.lock
cached
echo update >> lib/demo/src/demo.cr
cached
CRYSTAL_OPTS=-Dexample cached
scripts/spec_batches.sh files spec/demo/a_spec.cr
[[ $(wc -l < builds) == 7 && $(wc -l < executions) == 9 ]]
echo invalidate >> shard.lock
if BUILD_FAIL=1 cached; then exit 1; fi
if EDIT=1 cached; then exit 1; fi
cached
[[ $(wc -l < builds) == 10 && $(wc -l < executions) == 10 ]]

# One source edit rebuilds just its dependent batch. Re-run every binary.
: > builds
: > executions
touch src/extra.cr
ordered() {
  scripts/spec_batches.sh isolated order 2
}
ordered
echo changed >> src/shared.cr
ordered
[[ $(wc -l < builds) == 3 && $(wc -l < executions) == 4 ]]
echo 'require "./extra"' >> src/nested.cr
ordered
echo changed >> src/extra.cr
ordered
[[ $(wc -l < builds) == 5 && $(wc -l < executions) == 8 ]]
# Creating a file can change a wildcard import. A failed dependency query
# must also leave a usable cache that invalidates on every source change.
touch src/added.cr
NO_GRAPH=1 ordered
echo changed >> src/added.cr
ordered
[[ $(wc -l < builds) == 9 && $(wc -l < executions) == 12 ]]
# A macro may read a source outside its require graph.
echo '{{ read_file("src/added.cr") }}' >> src/nested.cr
ordered
echo changed >> src/added.cr
ordered
[[ $(wc -l < builds) == 11 && $(wc -l < executions) == 16 ]]

# A change to a sibling spec preserves an isolated batch. A manifest
# missing a selected spec must fall back to hashing all inputs.
: > builds
: > executions
isolated_pair() {
  GORI_SPEC_CACHE=1 python3 scripts/spec_cache.py --isolated spec/order/b_spec.cr spec/order/d_spec.cr
}
export XDG_CACHE_HOME="$tmp/isolated-cache" CRYSTAL_WORKERS=1
isolated_pair
echo edit >> spec/order/c_spec.cr
isolated_pair
[[ $(wc -l < builds) == 1 && $(wc -l < executions) == 2 ]]
echo edit >> spec/order/b_spec.cr
isolated_pair
[[ $(wc -l < builds) == 2 ]]
echo spec/order/b_spec.cr > "$XDG_CACHE_HOME"/gori/spec/*.deps
isolated_pair
[[ $(wc -l < builds) == 3 && $(wc -l < executions) == 4 ]]
unset CRYSTAL_WORKERS

cat > bin/runner <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == --verbose && $# -gt 1 ]]
shift
file=${2%:*}
while (( $# )); do
  if [[ $1 == --junit_output ]]; then
    [[ $2 == "$GORI_SPEC_JUNIT_DIR/$file.xml" ]]
    mkdir -p "$(dirname "$2")"
    count=$(wc -l < "$file.lines")
    echo "<testsuite><testcase file='spec/$file' line='1' time='$count'/></testsuite>" > "$2"
    shift 2
    continue
  fi
  [[ $1 == --location && ${2%:*} == "$file" ]]
  echo "${2##*:}" >> "$file.lines"
  shift 2
done
if [[ $file == retry.cr && ! -e retried ]]; then touch retried; exit 1; fi
[[ $file != fail.cr ]]
EOF
chmod +x bin/runner
cat > 'sample tests.cr' <<'EOF'
describe "sample" do
  it "first" do
  it name do
  it("computed") do
  it = iterator
end
EOF
echo 'it "retry" do' > retry.cr
cp retry.cr fail.cr
GORI_SPEC_JUNIT_DIR=reports scripts/windows_specs.sh runner 'sample tests.cr' retry.cr > retry.log
diff -u <(printf '2\n3\n4\n') 'sample tests.cr.lines'
[[ $(cat retry.txt) == retry.cr && $(wc -l < retry.cr.lines) == 2 ]]
# One report per file, even after a retry. Keep only the final attempt.
python3 scripts/spec_profile.py --junit reports > reports.tsv
diff -u <(printf 'file\tline\tseconds\nspec/retry.cr\t1\t2\nspec/sample tests.cr\t1\t3\n') reports.tsv
if scripts/windows_specs.sh runner fail.cr > failure.log; then exit 1; fi
[[ $(wc -l < fail.cr.lines) == 2 ]]
if scripts/windows_specs.sh runner missing.cr 2>missing.log; then exit 1; fi
echo 'describe "no matching declarations" do' > empty.cr
if scripts/windows_specs.sh runner empty.cr 2>empty.log; then exit 1; fi
grep -q 'No example locations in empty.cr' empty.log

# Local reruns reuse the existing cache and execute again, CI always builds.
export XDG_CACHE_HOME="$tmp/local-cache"
: > builds
: > executions
CRYSTAL_WORKERS=1 scripts/run_specs.sh local spec/demo
CRYSTAL_WORKERS=1 scripts/run_specs.sh local spec/demo
[[ $(wc -l < builds) == 1 && $(wc -l < executions) == 2 ]]

# A cache hit unpacks only the current executable. A truncated archive
# must trigger a rebuild and must never run its partially restored bytes.
archives=("$XDG_CACHE_HOME"/gori/spec/*.bin.gz)
[[ ${#archives[@]} == 1 && -s ${archives[0]} ]]
python3 - "${archives[0]}" <<'PY'
import gzip
from pathlib import Path
import sys
archive = Path(sys.argv[1])
assert gzip.decompress(archive.read_bytes()).startswith(b"#!")
archive.write_bytes(archive.read_bytes()[:-3])
PY
CRYSTAL_WORKERS=1 scripts/run_specs.sh local spec/demo
CRYSTAL_WORKERS=1 scripts/run_specs.sh local spec/demo
[[ $(wc -l < builds) == 2 && $(wc -l < executions) == 4 ]]
[[ -z $(find "$XDG_CACHE_HOME/gori/spec" -name spec -type f) ]]

# A test-only edit recompiles just its batch. An application edit still
# rebuilds both batches, as does a change after a failed dependency query.
: > builds
: > executions
split_demo() {
  GORI_SPEC_BATCH_FILES=1 CRYSTAL_WORKERS=1 scripts/run_specs.sh local \
    spec/demo/db_spec.cr spec/demo/integration_spec.cr
}
echo '# The macro read_file only appears in this comment.' >> spec/demo/db_spec.cr
split_demo
echo changed >> spec/demo/integration_spec.cr
split_demo
[[ $(wc -l < builds) == 3 && $(wc -l < executions) == 4 ]]
echo changed >> src/shared.cr
NO_GRAPH=1 split_demo
echo changed >> spec/demo/db_spec.cr
split_demo
[[ $(wc -l < builds) == 7 && $(wc -l < executions) == 8 ]]

# The normal runner must exit the compiler before running the binary.
# Record the imports consumed at execution, including paths with spaces.
cat > bin/crystal <<'EOF_CRYSTAL'
#!/usr/bin/env bash
set -eu
if [[ $1 == env ]]; then exit 0; fi
if [[ $1 == tool && $2 == dependencies ]]; then
  [[ $* == *--verbose* ]]
  cat >/dev/null
  cat <<'GRAPH'
digraph G {
  "spec/demo/a_spec.cr" -> "spec/support/unit.cr"
  "spec/demo/nested/c d_spec.cr" -> "spec/support/unit.cr" [label="duplicate skipped"]
  "spec/support/unit.cr" -> "src/gori.cr"
  "src/gori.cr" -> "src/shared.cr"
  "src/shared.cr" -> "src/gori.cr" [label="duplicate skipped"]
  "spec/support/unit.cr" -> "../crystal/src/spec.cr" [label="filtered"]
}
GRAPH
  exit 0
fi
[[ $* == 'build --no-debug --single-module --threads 1 --stdin-filename spec -o '* ]]
echo build >> steps
cat > "$9.files"
if (( $(awk 'END { print NR }' "$9.files") > 128 )); then
  [[ $GC_FREE_SPACE_DIVISOR == 16 ]]
else
  [[ $GC_FREE_SPACE_DIVISOR == 8 ]]
fi
[[ -z ${BUILD_FAIL:-} ]]
cat > "$9" <<'RUN'
#!/usr/bin/env bash
set -eu
[[ -x $CRYSTAL_SPEC_COMPILER_BIN && -z ${GC_FREE_SPACE_DIVISOR:-} ]]
echo run >> steps
sed -e 's|^require "./||' -e 's|"$||' "$0.files" >> executed
if [[ ${1:-} == --junit_output ]]; then
  mkdir -p "$2"
  path=$(tail -1 executed)
  cat > "$2/output.xml" <<XML
<testsuite>
  <testcase file="$PWD/$path" name="private" line="8" time="0.125"/>
  <testcase file="/private/elsewhere.cr" line="10" time="0.25"/>
  <testcase file="$PWD/$path" name="pending" line="9"><skipped/></testcase>
</testsuite>
XML
fi
if [[ -n ${TEST_FAIL:-} && ( $TEST_FAIL == 1 || $TEST_FAIL == "$path" ) ]]; then exit 1; fi
RUN
chmod +x "$9"
EOF_CRYSTAL
cat > scripts/spec_for_changes.sh <<'EOF_CHANGED'
#!/usr/bin/env bash
case "$1" in
  demo) printf '%s\n' spec/demo spec/demo/a_spec.cr ;;
  none) ;;
  *) echo spec/demo; exit 1 ;;
esac
EOF_CHANGED
chmod +x scripts/spec_for_changes.sh
export GORI_SPEC_CACHE=0
scripts/run_specs.sh local changed demo
diff -u <(find spec/demo -name '*_spec.cr' | sort) <(sort executed)
scripts/run_specs.sh local changed none
if scripts/run_specs.sh ci changed none; then exit 1; fi
if scripts/run_specs.sh local changed broken; then exit 1; fi
if scripts/run_specs.sh ci shard 2 2; then exit 1; fi
if scripts/run_specs.sh ci shard 99 100; then exit 1; fi
[[ $(wc -l < steps) == 2 ]]

# Preserve spaces, separate batches and leave unmeasured durations blank.
GORI_SPEC_TIMINGS_DIR=timings GORI_SPEC_BATCH_FILES=1 scripts/run_specs.sh ci spec/demo
[[ -f timings/0.tsv && -f timings/1.tsv ]]
if grep -q 'private' timings/*.tsv; then exit 1; fi
python3 scripts/spec_profile.py timings/*.tsv > profile
for file in 'spec/demo/a_spec.cr' 'spec/demo/nested/c d_spec.cr'; do
  grep -Fxq "$(printf '%s\t1\t3\t2\t1\t1\t0.125000000' "$file")" profile
done
grep -Fxq $'spec/order/a_spec.cr\t0\t0\t0\t0\t0\t' profile
if GORI_SPEC_TIMINGS_DIR=failed GORI_SPEC_BATCH_FILES=1 TEST_FAIL=spec/demo/a_spec.cr scripts/run_specs.sh ci spec/demo; then exit 1; fi
[[ -s failed/0.tsv && -s failed/1.tsv ]]

# Oversized files each get a private build before the small files.
for file in a b; do
  dd if=/dev/zero of="spec/${file}_spec.cr" bs=1048576 count=0 seek=5 2>/dev/null
done
: > steps
: > executed
scripts/run_specs.sh local spec
diff -u <(printf 'build\nrun\n%.0s' 1 2 3) steps
diff -u <(find spec -name '*_spec.cr' | sort) <(sort executed)
: > executed
for i in 0 1 2 3; do scripts/run_specs.sh ci shard "$i" 4; done
diff -u <(find spec -name '*_spec.cr' | sort) <(sort executed)
: > steps
if BUILD_FAIL=1 scripts/run_specs.sh local spec; then exit 1; fi
if TEST_FAIL=1 scripts/run_specs.sh ci spec; then exit 1; fi
diff -u <(printf 'build\nbuild\nrun\n') steps
[[ -z $(find bin -name 'spec.*') ]]

# The file that crosses the byte budget must start the next batch.
mkdir -p spec/size spec/tui/size
for file in a b; do
  dd if=/dev/zero of="spec/size/${file}_spec.cr" bs=1048576 count=0 seek=2 2>/dev/null
  dd if=/dev/zero of="spec/tui/size/${file}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
done
echo tiny > spec/size/c_spec.cr
echo tiny > spec/tui/size/c_spec.cr
diff -u <(printf '0\t%s\n' spec/size/{a,b}_spec.cr; printf '1\tspec/size/c_spec.cr\n') \
  <(scripts/spec_shard.sh --batches spec/size)
diff -u <(printf '0\t%s\n' spec/tui/size/{a,b}_spec.cr; printf '1\tspec/tui/size/c_spec.cr\n') \
  <(scripts/spec_shard.sh --batches spec/tui/size)

# Mixed changes that fit the stricter budget still pay for just one build.
diff -u <(printf '0\t%s\n' spec/{size,tui/size}/c_spec.cr) \
  <(scripts/spec_shard.sh --batches spec/{size,tui/size}/c_spec.cr)

# A directory of tiny specs should still split, independently of byte size.
# Every CI batch must match a complete local batch, including import order.
mkdir -p spec/many spec/tui/many
for ((i=0; i<257; i++)); do : > "spec/many/$i test_spec.cr"; done
for ((i=0; i<129; i++)); do : > "spec/tui/many/$i test_spec.cr"; done
scripts/spec_shard.sh --batches spec/many spec/many > tiny
[[ $(wc -l < tiny) == 257 ]]
# Avoid an extra application build for just one file at the boundary.
awk -F '\t' '{ if ($1 != (NR > 129)) exit 1 }' tiny
# Exercise both sides of the compiler GC threshold and a large cache miss.
: > steps
scripts/run_specs.sh ci spec/many
many=(spec/many/*)
GORI_SPEC_CACHE=1 scripts/run_specs.sh local "${many[@]:0:129}"
diff -u <(printf 'build\nrun\n%.0s' 1 2 3) steps
scripts/spec_shard.sh --batches ./spec/tui/many "$PWD"/spec/tui/many > tiny
[[ $(wc -l < tiny) == 129 ]]
awk -F '\t' '{ if ($1 != (NR > 65)) exit 1 }' tiny
scripts/spec_shard.sh --batches spec > local-plan
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 local-plan | sort)
awk -F '\t' '$2 ~ /^spec\/tui\// { ui[$1]++ ; next } { regular[$1]++ }
             END { for (batch in ui) if (regular[batch]) exit 1 }' local-plan
groups() {
  awk -F '\t' '{ paths[$1] = paths[$1] "|" $2 } END { for (i in paths) print paths[i] }'
}
for i in 0 1 2 3; do
  scripts/spec_shard.sh --plan "$i" 4 > "shard-$i"
  diff -u <(cut -f2 "shard-$i") <(scripts/spec_shard.sh "$i" 4)
  GORI_SPEC_BATCH_FILES=37 scripts/spec_shard.sh --plan "$i" 4 > smaller
  diff -u <(cut -f2 "shard-$i") <(cut -f2 smaller)
  awk -F '\t' '{ if (++n[$1] > 37) exit 1 }' smaller
  groups < "shard-$i"
done > ci-groups
diff -u <(groups < local-plan | sort) <(sort ci-groups)
for size in 0 257 invalid; do
  if GORI_SPEC_BATCH_FILES=$size scripts/run_specs.sh local spec/demo; then exit 1; fi
done

# Installing the optional compiler must invalidate a cached stock build.
# Debug, Windows, custom compiler flags and small batches still use Crystal.
mkdir -p scripts/spec_compiler bin/spec-compiler
cat > scripts/spec_compiler/build.sh <<'EOF_LOOKUP'
#!/usr/bin/env bash
[[ $1 == --path ]] || exit 1
if [[ -n ${INSTALL_DURING_LOOKUP:-} && ! -e installed ]]; then
  touch installed
  exit 0
fi
echo bin/spec-compiler/fixture
EOF_LOOKUP
cat > bin/spec-compiler/fixture <<'EOF_DRIVER'
#!/usr/bin/env bash
set -eu
[[ $# == 1 && -n $MALLOC_CONF && $GC_MARKERS == 4 ]]
count=$(awk 'END { print NR }')
echo "driver $count $GC_FREE_SPACE_DIVISOR" >> steps
[[ -z ${BUILD_FAIL:-} ]]
cat > "$1" <<'RUN'
#!/usr/bin/env bash
set -eu
[[ -z ${GC_FREE_SPACE_DIVISOR:-} && -z ${MALLOC_CONF:-} && -z ${GC_MARKERS:-} ]]
echo run >> steps
RUN
chmod +x "$1"
EOF_DRIVER
chmod +x scripts/spec_compiler/build.sh bin/spec-compiler/fixture
: > steps
if INSTALL_DURING_LOOKUP=1 GORI_SPEC_CACHE=1 scripts/run_specs.sh local "${many[@]:0:21}" 2>lookup-error; then
  exit 1
fi
grep -q 'Spec compiler changed' lookup-error
[[ ! -s steps ]]
GORI_SPEC_COMPILER=0 GORI_SPEC_CACHE=1 scripts/run_specs.sh local "${many[@]:0:129}"
for i in 1 2; do GORI_SPEC_CACHE=1 scripts/run_specs.sh local "${many[@]:0:129}"; done
for count in 119 120 128; do scripts/run_specs.sh ci "${many[@]:0:count}"; done
printf '%s\n' "${many[@]:0:125}" | GC_FREE_SPACE_DIVISOR=13 scripts/run_specs.sh compile 125 "$tmp/overridden"
scripts/run_specs.sh ci "${many[@]:0:21}"
scripts/run_specs.sh ci "${many[@]:0:20}"
CRYSTAL_OPTS=--error-trace scripts/run_specs.sh ci "${many[@]:0:21}"
if BUILD_FAIL=1 scripts/run_specs.sh ci "${many[@]:0:21}"; then exit 1; fi
diff -u - steps <<'EXPECTED'
build
run
driver 129 22
run
run
driver 119 8
run
driver 120 16
run
driver 128 16
run
driver 125 13
driver 21 8
run
build
run
build
run
driver 21 8
EXPECTED

# A Windows shard must compile only what its per-file driver receives.
cat > bin/crystal <<'EOF_BUILD'
#!/usr/bin/env bash
set -eu
[[ $1 == build && $3 == -o && $5 == --static && $6 == --no-debug ]]
[[ $7 == --single-module && $8 == --threads && $9 == 1 && $GC_FREE_SPACE_DIVISOR == 8 ]]
sed -e 's|^require "../../||' -e 's|"$||' "$2" > "$4"
EOF_BUILD
cat > scripts/windows_specs.sh <<'EOF_WIN'
#!/usr/bin/env bash
set -eu
runner=$1
shift
diff -u "$runner" <(printf '%s\n' "$@")
cat "$runner" >> windows-files
EOF_WIN
chmod +x scripts/windows_specs.sh
GORI_SPEC_BATCH_FILES=37 scripts/run_specs.sh windows shard 3 4
diff -u <(scripts/spec_shard.sh 3 4) windows-files

# A debug build keeps symbols and passes the line filter to the executable.
cat > bin/crystal <<'EOF_DEBUG'
#!/usr/bin/env bash
set -eu
[[ $* == 'build --single-module --threads 1 --stdin-filename spec -o '* ]]
[[ $GC_FREE_SPACE_DIVISOR == 6 ]]
cat > debug-imports
cat > "$8" <<'RUN'
#!/usr/bin/env bash
set -eu
[[ $* == '-l 12' && $GC_FREE_SPACE_DIVISOR == 6 ]]
touch debug-ran
RUN
chmod +x "$8"
EOF_DEBUG
GC_FREE_SPACE_DIVISOR=6 scripts/run_specs.sh debug "$PWD/spec/demo/nested/c d_spec.cr:12"
[[ -e debug-ran && $(cat debug-imports) == 'require "./spec/demo/nested/c d_spec.cr"' ]]

# Build hints from the newest dependency graph and the median of successive
# runs. Windows runs four files concurrently. A stale path must disappear.
mkdir -p measured/{scripts,spec/tui}
cp scripts/{spec_shard.sh,spec_profile.py} measured/scripts/
cd measured
printf 'file\tfull_app\tseconds\n' > old.tsv
printf 'spec/tui/z light_spec.cr\t1\t100\nspec/removed_spec.cr\t1\t90\n' >> old.tsv
printf 'file\tfull_app\tseconds\nspec/other_spec.cr\t0\t0.7\n' > latest.tsv
printf 'spec/tui/z light_spec.cr\t0\t2\nspec/tui/y_spec.cr\t0\t\nspec/tui/000_spec.cr\t1\t0.2\n' >> latest.tsv
printf 'file\tfull_app\tseconds\nspec/tui/z light_spec.cr\t0\t12\n' > win.tsv
python3 scripts/spec_profile.py --weights old.tsv latest.tsv --windows win.tsv > scripts/spec_weights.tsv
diff -u <(printf 'file\tlight\tseconds\nspec/other_spec.cr\t1\t0\nspec/tui/y_spec.cr\t1\t0\nspec/tui/z light_spec.cr\t1\t3\n') scripts/spec_weights.tsv

# Two large neighbours cannot share a 2 MiB TUI batch. Shift the cuts
# without changing require order, dropping files or violating either cap.
for i in {000..255}; do : > "spec/tui/${i}_spec.cr"; done
touch 'spec/tui/z light_spec.cr' spec/tui/y_spec.cr
for i in 032 096; do
  dd if=/dev/zero of="spec/tui/${i}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
  echo extra >> "spec/tui/${i}_spec.cr"
done
scripts/spec_shard.sh --batches spec > measured-plan
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 measured-plan | sort)
awk -F '\t' '
  { if (++n[$1] > 128 || $2 < previous[$1]) exit 1; previous[$1] = $2 }
  /\/(032|096)_spec.cr/ { if (++big[$1] > 1) exit 1 }
  END { if (n[0] != 128 || n[1] != 128 || n[2] != 2) exit 1 }
' measured-plan
diff -u <(printf '%s\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -2 measured-plan | cut -f2)
for i in 0 1 2; do
  scripts/spec_shard.sh --plan "$i" 3 > "measured-$i"
  groups < "measured-$i"
done > measured-groups
diff -u <(groups < measured-plan | sort) <(sort measured-groups)

# A runtime estimate can send even the smallest batch to the first runner,
# but must never change the source budget or the local compiler inputs.
printf 'spec/tui/z light_spec.cr\t1\t120\n' > scripts/spec_weights.tsv
printf 'spec/tui/y_spec.cr\t1\t0\nspec/missing_spec.cr\t0\t999\n' >> scripts/spec_weights.tsv
diff -u measured-plan <(scripts/spec_shard.sh --batches spec)
diff -u <(tail -2 measured-plan | cut -f2) <(scripts/spec_shard.sh 0 3)
# A light subset must not force an additional build for a small selection.
diff -u <(printf '0\t%s\n' spec/tui/{000,y}_spec.cr) \
  <(scripts/spec_shard.sh --batches spec/tui/{000,y}_spec.cr)

# Absorb only measured, light overflow. The 258 regular files otherwise
# need two builds. Preserve the fifth batch if five runners were requested.
mkdir spec/regular
for i in {000..257}; do : > "spec/regular/${i}_spec.cr"; done
printf '%s\t1\t0\n' spec/regular/{012,234}_spec.cr >> scripts/spec_weights.tsv
scripts/spec_shard.sh --batches spec > shared
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 shared | sort)
diff -u <(printf '3\t%s\n' spec/regular/{012,234}_spec.cr spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -4 shared)
for i in 0 1 2 3 4; do
  scripts/spec_shard.sh "$i" 5 > "worker-$i"
  [[ -s worker-$i ]]
done
diff -u <(find spec -name '*_spec.cr' | sort) <(cat worker-* | sort)

# Do not share if it would exceed the mixed cap or a regular byte limit.
dd if=/dev/zero of=spec/regular/234_spec.cr bs=1048576 count=0 seek=3 2>/dev/null
scripts/spec_shard.sh --batches spec > separate
diff -u <(printf '4\t%s\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -2 separate)
: > spec/regular/234_spec.cr
for i in 001 222; do dd if=/dev/zero of="spec/regular/${i}_spec.cr" bs=1048576 count=0 seek=3 2>/dev/null; done
diff -u separate <(scripts/spec_shard.sh --batches spec)
