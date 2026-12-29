#!/usr/bin/env bash
# Exercise the runners with recording stand-ins. No native dependencies needed.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{bin,scripts,spec/demo/nested}
cp scripts/{spec_batches,spec_shard,run_specs,windows_specs}.sh "$tmp/scripts/"
cp scripts/spec_{cache,order,profile}.py "$tmp/scripts/"
cp scripts/{linux,windows}_specs.py "$tmp/scripts/"
mkdir -p "$tmp"/typecheck/{bench,eval,scripts}
cp scripts/{bench,script}_check.sh "$tmp/typecheck/scripts/"
cd "$tmp"
unset GC_INITIAL_HEAP_SIZE GC_USE_ENTIRE_HEAP
unset GORI_SPEC_BATCH_FILES GC_FREE_SPACE_DIVISOR GORI_SPEC_COMPILER CRYSTAL_OPTS MALLOC_CONF GC_MARKERS
unset GORI_SPEC_WORKERS GORI_SPEC_TIMINGS_DIR GORI_SPEC_JUNIT_DIR GORI_WINDOWS_SMOKE_SHARD GC_UNMAP_THRESHOLD
export GORI_SPEC_CACHE=0
export PATH="$tmp/bin:$PATH"

# CI checks every program once, even after a failure in either worker.
# Record the calling shell so worker placement needs no sleeps or timing.
(
  cd typecheck
  touch "bench/plain file.cr" scripts/program.cr eval/example.cr
  for file in bench/{one,two}.cr; do echo 'Gori::Session.open' > "$file"; done
  cat > "$tmp/bin/crystal" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == build && $3 == -o && $4 == /dev/null && $5 == --no-codegen ]]
printf '%s\t%s\n' "$PPID" "$2" >> checks
[[ $2 != "$FAIL_FILE" ]]
EOF
  chmod +x "$tmp/bin/crystal"
  for file in '' "bench/plain file.cr" bench/one.cr scripts/program.cr eval/example.cr; do
    : > checks
    status=0
    FAIL_FILE="$file" scripts/bench_check.sh --ci > output 2>&1 || status=$?
    if [[ -n $file ]]; then
      [[ $status == 1 ]]
      grep -Fq "$file" output
    else
      [[ $status == 0 ]]
    fi
    diff -u <(printf '%s\n' bench/*.cr scripts/*.cr eval/*.cr | sort) <(cut -f2 checks | sort)
    awk -F '\t' '{ pid[$2] = $1 } END {
      if (pid["bench/one.cr"] != pid["bench/two.cr"] ||
          pid["bench/one.cr"] == pid["bench/plain file.cr"]) exit 1
    }' checks
  done
)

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
  if [[ -f extra-deps ]]; then cat extra-deps; fi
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

# test-light and the batch runner can both reuse a closed set of unit
# imports. Loading the application makes every source relevant again.
(
  export XDG_CACHE_HOME="$tmp/unit-cache" CRYSTAL_WORKERS=1
  mkdir -p spec/support
  touch spec/support/unit.cr src/gori.cr
  printf '%s\n' spec/support/unit.cr src/shared.cr > extra-deps
  : > builds
  : > executions
  scripts/spec_batches.sh files spec/order/b_spec.cr
  echo change >> src/extra.cr
  python3 scripts/spec_cache.py --batch spec/order/b_spec.cr
  [[ $(wc -l < builds) == 1 && $(wc -l < executions) == 2 ]]
  echo change >> src/shared.cr
  scripts/spec_batches.sh files spec/order/b_spec.cr
  [[ $(wc -l < builds) == 2 ]]
  echo src/gori.cr >> extra-deps
  echo change >> spec/order/b_spec.cr
  scripts/spec_batches.sh files spec/order/b_spec.cr
  echo change >> src/extra.cr
  scripts/spec_batches.sh files spec/order/b_spec.cr
  [[ $(wc -l < builds) == 4 && $(wc -l < executions) == 5 ]]
  : > extra-deps
)

cat > bin/runner <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == --verbose && $# -gt 1 ]]
# Parallel attempts and isolated retries inherit the caller's GC settings.
[[ ${GC_MARKERS-unset} == "${EXPECTED_MARKERS-unset}" ]]
shift
file=${2%:*}
while (( $# )); do
  if [[ $1 == --junit_output ]]; then
    [[ $2 == "$GORI_SPEC_JUNIT_DIR/$file.xml" ]]
    # All shared report directories must exist before any worker starts.
    [[ -d $GORI_SPEC_JUNIT_DIR/suite/nested && -d $(dirname "$2") ]]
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
mkdir -p suite/nested
cp retry.cr suite/nested/other.cr
RUNNER_ENVIRONMENT=github-hosted GORI_SPEC_JUNIT_DIR=reports scripts/windows_specs.sh runner 'sample tests.cr' retry.cr suite/nested/other.cr > retry.log
grep -q 'Windows spec pool: 5 workers' retry.log
diff -u <(printf '2\n3\n4\n') 'sample tests.cr.lines'
[[ $(cat retry.txt) == retry.cr && $(wc -l < retry.cr.lines) == 2 ]]
RUNNER_ENVIRONMENT=github-hosted GC_MARKERS=2 EXPECTED_MARKERS=2 \
  scripts/windows_specs.sh runner retry.cr > explicit.log
grep -q 'of 0 retried alone' explicit.log
# One report per file, even after a retry. Keep only the final attempt.
python3 scripts/spec_profile.py --junit reports > reports.tsv
diff -u <(printf 'file\tline\tseconds\nspec/retry.cr\t1\t2\nspec/sample tests.cr\t1\t3\nspec/suite/nested/other.cr\t1\t1\n') reports.tsv
if scripts/windows_specs.sh runner fail.cr > failure.log; then exit 1; fi
[[ $(wc -l < fail.cr.lines) == 2 ]]
grep -q 'failing: 1 (of 1 retried alone)' failure.log
if scripts/windows_specs.sh runner 2>no-files.log; then exit 1; fi
if scripts/windows_specs.sh runner missing.cr 2>missing.log; then exit 1; fi
echo 'describe "no matching declarations" do' > empty.cr
if scripts/windows_specs.sh runner empty.cr 2>empty.log; then exit 1; fi
grep -q 'No example locations in empty.cr' empty.log

printf '#!/bin/sh\nexec sleep 20\n' > bin/sleeper
chmod +x bin/sleeper
# Timing hints affect the queue and pool size only. Preserve ties and
# keep unmeasured files even when the snapshot is out of date.
PYTHONPATH=scripts python3 - <<'PY'
import os
from pathlib import Path
import windows_specs as win

weights = Path("scripts/spec_weights.tsv")
files = ["new", "slow here", "same", "slow elsewhere"]
os.environ["RUNNER_ENVIRONMENT"] = "github-hosted"
assert win.schedule(files) == (files, 5)
weights.write_text("file\tlight\tseconds\twindows_seconds\n"
                   "slow elsewhere\t0\t99\t11\nslow here\t1\t0\t12\n"
                   "removed\t1\t0\t100\nsame\t0\t1\t12\n")
order = ["slow here", "same", "slow elsewhere", "new"]
assert win.schedule(files) == (order, 7)
for runner in ("self-hosted", ""):
    os.environ["RUNNER_ENVIRONMENT"] = runner
    assert win.schedule(files) == (order, 4)
os.environ["RUNNER_ENVIRONMENT"] = "github-hosted"
weights.write_text("".join(f"{file}\t0\t0\t25\n" for file in files))
assert win.schedule(files) == (files, 9)
many = files + ["fifth", "sixth"]
weights.write_text("".join(f"{file}\t0\t0\t12\n" for file in many))
assert win.schedule(many) == (many, 10)
weights.write_text("same\t0\t11\n")
assert win.schedule(files) == (["same", "new", "slow here", "slow elsewhere"], 5)
weights.unlink()

# Both tight deadlines run before the ordinary queue, including when the
# file order is interleaved. Preserve failures from either phase for retry.
first = "./spec/decoder/serialized/dotnet_viewstate_spec.cr"
second = "spec/repeater/dripped_frame_spec.cr"
cases = {f: [f] for f in ("long", first, "other", second)}
calls = []
def record(runner, args):
    file, = args
    if file not in (first, second):
        assert calls[:2] == [first, second]
    calls.append(file)
    return "missed" if file in (first, "long") else None

from unittest.mock import patch
with patch.object(win, "run", record):
    failures = win.attempt("fixture", cases, 4, "serial-results")
    assert failures == [first, "long"]
    assert sorted(calls) == sorted(cases)
    calls.clear()
    assert list(win.results("fixture", {second: [second]}, 1)) == [(second, None)]
    assert calls == [second]

win.TIMEOUT = 0.1
assert "TIMEOUT" in win.run("sleeper", [])
PY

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

# Imports under eval/ and scripts/ are hashed. Editing an unrelated spec
# must not invalidate those batches, but changing an import still must.
mkdir -p eval/out
touch eval/demo.cr scripts/demo.cr
printf '%s\n' eval/demo.cr scripts/demo.cr > extra-deps
: > builds
: > executions
split_demo
echo edit >> spec/demo/a_spec.cr
split_demo
[[ $(wc -l < builds) == 2 && $(wc -l < executions) == 4 ]]
echo edit >> eval/demo.cr
split_demo
echo edit >> scripts/demo.cr
split_demo
[[ $(wc -l < builds) == 6 && $(wc -l < executions) == 8 ]]

# An import in the excluded output directory makes the graph unsuitable
# for narrowing. Rebuild both batches even for an unrelated spec edit.
touch eval/out/generated.cr
echo eval/out/generated.cr >> extra-deps
echo invalidate >> shard.lock
split_demo
echo edit >> spec/demo/a_spec.cr
split_demo
[[ $(wc -l < builds) == 10 && $(wc -l < executions) == 12 ]]

# Linux parallel runs must execute the discovered examples exactly once,
# including multiple examples generated on the same source line.
if [[ $OSTYPE == linux* ]]; then
  (
    mkdir -p linux/{bin,spec}
    cp -R scripts linux/
    cd linux
    touch shard.yml shard.lock spec/{01..20}_spec.cr 'spec/a b_spec.cr' spec/limit_gate_spec.cr
    echo 'elapsed.should be < 10.milliseconds' > spec/limit_gate_spec.cr
    echo 'elapsed.total_milliseconds.should be < 100.0' > spec/03_spec.cr
    echo 'elapsed.total_milliseconds.should be < 1000.0' > spec/02_spec.cr
    unset GC_INITIAL_HEAP_SIZE
    export PATH="$PWD/bin:$PATH" GORI_SPEC_WORKERS=3 XDG_CACHE_HOME="$PWD/cache"
    cat > bin/crystal <<'BUILD'
#!/usr/bin/env bash
set -eu
if [[ $1 == env ]]; then exit 0; fi
cat >/dev/null
echo build >> builds
cp fixture "$9"
chmod +x "$9"
BUILD
    chmod +x bin/crystal
    cat > fixture <<'RUN'
#!/usr/bin/env python3
import os
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

report = Path(sys.argv[sys.argv.index("--junit_output") + 1])
cases = ["spec/limit_gate_spec.cr:5", "spec/a b_spec.cr:3", "spec/a b_spec.cr:3",
         "spec/a b_spec.cr:6", "spec/01_spec.cr:7", "spec/02_spec.cr:9", "spec/04_spec.cr:8",
         "spec/05_spec.cr:13", "spec/06_spec.cr:15", "spec/07_spec.cr:17", "spec/03_spec.cr:11"]
mode = os.getenv("RESULT")
if mode == "serial":
    cases = [cases[0], cases[-1]]
if "--dry-run" not in sys.argv:
    selected = [sys.argv[i + 1] for i, arg in enumerate(sys.argv) if arg == "--location"]
    assert selected and len(selected) == len(set(selected))
    if cases[0] in selected:
        assert selected == [cases[0], cases[-1]]
        assert os.environ["GC_INITIAL_HEAP_SIZE"] == "32M" and os.environ["GC_MARKERS"] == "4"
        (report.parent / "serial").touch()
    else:
        assert (report.parent / "serial").exists()
        assert "GC_INITIAL_HEAP_SIZE" not in os.environ and os.environ["GC_MARKERS"] == "1"
    assert ("spec/a b_spec.cr:3" in selected) == ("spec/a b_spec.cr:6" in selected)
    cases = [c for c in cases if c in selected]
    with open("runs", "a") as log:
        print(os.environ["TMPDIR"], file=log)
    if mode == "missing":
        cases.pop()
    if mode == "duplicate":
        cases.append(cases[0])
    if mode == "crash":
        sys.exit(11)
else:
    mode = None
root = ET.Element("testsuite")
for location in cases:
    file, line = location.rsplit(":", 1)
    case = ET.SubElement(root, "testcase", file=os.path.abspath(file), line=line)
    if line == "9":
        ET.SubElement(case, "skipped")
ET.ElementTree(root).write(report)
sys.exit(int(mode == "fail"))
RUN
    GORI_SPEC_TIMINGS_DIR=times scripts/run_specs.sh ci spec
    [[ $(wc -l < times/0.tsv) == 12 && $(sort -u runs | wc -l) == 4 ]]
    [[ $(grep -c $'^spec/a b_spec.cr\t3\t' times/0.tsv) == 2 ]]
    # Only slow, discovered Linux files add workers. Exclude serial files,
    # Windows hints and stale rows. Explicit counts still win.
    printf '%s\t0\t15\t0\n' spec/{limit_gate,missing}_spec.cr > scripts/spec_weights.tsv
    printf 'spec/01_spec.cr\t0\t14\t50\n' >> scripts/spec_weights.tsv
    check_linux_workers() {
      : > runs
      GORI_SPEC_WORKERS=$1 GORI_SPEC_TIMINGS_DIR=auto scripts/run_specs.sh ci spec
      [[ $(wc -l < auto/0.tsv) == 12 && $(sort -u runs | wc -l) == $(($2 + 1)) ]]
    }
    check_linux_workers auto 4
    printf 'spec/02_spec.cr\t0\t15\t0\n' >> scripts/spec_weights.tsv
    check_linux_workers auto 5
    printf '%s\t0\t15\t0\n' spec/{04,05}_spec.cr >> scripts/spec_weights.tsv
    check_linux_workers auto 6
    check_linux_workers 4 4
    : > runs
    RESULT=serial GORI_SPEC_WORKERS=auto GORI_SPEC_TIMINGS_DIR=serial scripts/run_specs.sh ci spec
    [[ $(wc -l < serial/0.tsv) == 3 && $(wc -l < runs) == 1 ]]
    if GORI_SPEC_WORKERS=auto scripts/run_specs.sh local spec; then exit 1; fi
    for result in fail missing duplicate crash; do
      status=0
      GORI_SPEC_TIMINGS_DIR="$result" RESULT="$result" scripts/run_specs.sh ci spec || status=$?
      if [[ $result == fail ]]; then
        [[ $status == 1 && -s fail/0.tsv ]]
      else
        [[ $status == 2 && ! -e "$result/0.tsv" ]]
      fi
    done
    if GORI_SPEC_WORKERS=5 scripts/run_specs.sh ci spec; then exit 1; fi
    : > builds
    : > runs
    GORI_SPEC_CACHE=1 scripts/run_specs.sh local spec
    GORI_SPEC_CACHE=1 GORI_SPEC_WORKERS=2 scripts/run_specs.sh local spec
    [[ $(wc -l < builds) == 1 && $(wc -l < runs) == 7 ]]
  )
fi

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

# Two files exactly fill the 3.5 MiB regular or 1.75 MiB TUI budget.
# The next file must start another batch.
mkdir -p spec/size spec/tui/size
for file in a b; do
  dd if=/dev/zero of="spec/size/${file}_spec.cr" bs=1024 count=0 seek=1792 2>/dev/null
  dd if=/dev/zero of="spec/tui/size/${file}_spec.cr" bs=1024 count=0 seek=896 2>/dev/null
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
for ((i=0; i<177; i++)); do : > "spec/many/$i test_spec.cr"; done
for ((i=0; i<89; i++)); do : > "spec/tui/many/$i test_spec.cr"; done
scripts/spec_shard.sh --batches spec/many spec/many > tiny
[[ $(wc -l < tiny) == 177 ]]
# Avoid an extra application build for just one file at the boundary.
awk -F '\t' '{ if ($1 != (NR > 89)) exit 1 }' tiny
# Existing overrides up to 256 are still valid. They can only lower a cap.
GORI_SPEC_BATCH_FILES=256 scripts/spec_shard.sh --batches spec/many > max-override
diff -u tiny max-override
# Exercise both sides of the compiler GC threshold and a large cache miss.
: > steps
scripts/run_specs.sh ci spec/many
many=(spec/many/*)
GORI_SPEC_CACHE=1 scripts/run_specs.sh local "${many[@]:0:129}"
diff -u <(printf 'build\nrun\n%.0s' 1 2 3) steps
scripts/spec_shard.sh --batches ./spec/tui/many "$PWD"/spec/tui/many > tiny
[[ $(wc -l < tiny) == 89 ]]
awk -F '\t' '{ if ($1 != (NR > 45)) exit 1 }' tiny
scripts/spec_shard.sh --batches spec > local-plan
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 local-plan | sort)
awk -F '\t' '$2 ~ /^spec\/tui\// { ui[$1]++ ; next } { regular[$1]++ }
             END { for (batch in ui) if (regular[batch]) exit 1 }' local-plan
groups() {
  awk -F '\t' '{ paths[$1] = paths[$1] "|" $2 } END { for (i in paths) print paths[i] }'
}
# The two oversized files have opposite costs on Linux and Windows.
# Change ownership without changing a single batch or its require order.
printf 'spec/a_spec.cr\t0\t300\t0\nspec/b_spec.cr\t0\t0\t1200\n' > scripts/spec_weights.tsv
for i in {0..5}; do
  scripts/spec_shard.sh --plan "$i" 6 > "shard-$i"
  diff -u <(cut -f2 "shard-$i") <(scripts/spec_shard.sh "$i" 6)
  GORI_SPEC_BATCH_FILES=37 scripts/spec_shard.sh --plan "$i" 6 > smaller
  diff -u <(cut -f2 "shard-$i") <(cut -f2 smaller)
  awk -F '\t' '{ if (++n[$1] > 37) exit 1 }' smaller
  groups < "shard-$i"
done > ci-groups
diff -u <(groups < local-plan | sort) <(sort ci-groups)
for i in {0..5}; do
  scripts/spec_shard.sh --windows --plan "$i" 6 > "win-shard-$i"
  groups < "win-shard-$i"
done > win-groups
diff -u <(sort ci-groups) <(sort win-groups)
diff -u <(printf '0\tspec/a_spec.cr\n') shard-0
diff -u <(printf '0\tspec/b_spec.cr\n') win-shard-0
# The smoke runner starts later. Assign it fewer batches without changing
# the files or the order within any build. Linux ignores the Windows load.
(
  mkdir -p smoke/{scripts,spec}
  cp scripts/spec_shard.sh smoke/scripts/
  cd smoke
  for f in a b c; do
    dd if=/dev/zero of="spec/${f}_spec.cr" bs=1048576 count=0 seek=2 2>/dev/null
  done
  scripts/spec_shard.sh --windows 1 2 > normal
  diff -u <(echo spec/b_spec.cr) normal
  export GORI_WINDOWS_SMOKE_SHARD=1
  diff -u normal <(scripts/spec_shard.sh 1 2)
  diff -u <(printf 'spec/a_spec.cr\nspec/b_spec.cr\n') <(scripts/spec_shard.sh --windows 0 2)
  diff -u <(echo spec/c_spec.cr) <(scripts/spec_shard.sh --windows 1 2)
  # With just two builds the smoke runner still has work.
  mv spec/c_spec.cr spare
  diff -u normal <(scripts/spec_shard.sh --windows 1 2)
)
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
codegen=unchanged
if [[ $1 == --codegen-gc ]]; then
  codegen=$2
  shift 2
fi
[[ $# == 1 && -n $MALLOC_CONF && $GC_MARKERS == 4 ]]
count=$(awk 'END { print NR }')
echo "driver $count $GC_FREE_SPACE_DIVISOR $codegen${GC_UNMAP_THRESHOLD:+ unmap=$GC_UNMAP_THRESHOLD}${GC_USE_ENTIRE_HEAP:+ entire=$GC_USE_ENTIRE_HEAP}" >> steps
[[ -z ${BUILD_FAIL:-} ]]
cat > "$1" <<'RUN'
#!/usr/bin/env bash
set -eu
[[ -z ${GC_FREE_SPACE_DIVISOR:-} && -z ${MALLOC_CONF:-} && -z ${GC_MARKERS:-} ]]
[[ -z ${GC_UNMAP_THRESHOLD:-} && -z ${GC_USE_ENTIRE_HEAP:-} ]]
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
for count in 23 24 25 28 29 88 89 128; do scripts/run_specs.sh ci "${many[@]:0:count}"; done
compile_fixture() {
  printf '%s\n' "$@" | scripts/run_specs.sh compile "$tmp/overridden" bin/spec-compiler/fixture "$@"
}
GC_UNMAP_THRESHOLD=3 compile_fixture "${many[@]:0:129}"
GC_FREE_SPACE_DIVISOR=13 compile_fixture "${many[@]:0:125}"
GC_FREE_SPACE_DIVISOR=8 compile_fixture "${many[@]:0:24}"
scripts/run_specs.sh ci "${many[@]:0:21}"
scripts/run_specs.sh ci "${many[@]:0:20}"
CRYSTAL_OPTS=--error-trace scripts/run_specs.sh ci "${many[@]:0:21}"
if BUILD_FAIL=1 scripts/run_specs.sh ci "${many[@]:0:21}"; then exit 1; fi
diff -u - steps <<'EXPECTED'
build
run
driver 129 10 32 unmap=1
run
run
driver 23 8 unchanged
run
driver 24 18 80 unmap=1
run
driver 25 18 80 unmap=1
run
driver 28 18 80 unmap=1
run
driver 29 12 16
run
driver 88 12 16
run
driver 89 22 64 unmap=1
run
driver 128 22 64 unmap=1
run
driver 129 10 32 unmap=3
driver 125 13 unchanged
driver 24 8 unchanged
driver 21 8 unchanged
run
build
run
build
run
driver 21 8 unchanged
EXPECTED

# A cache miss and a direct build must select the same GC settings.
# Keep the conservative settings for mixed non-TUI and oversized batches.
(
  : > steps
  touch spec/tui/many/{89..120}_spec.cr
  ui=(spec/tui/many/*)
  scripts/run_specs.sh batch "${ui[@]:0:89}"
  scripts/run_specs.sh batch "${ui[@]:0:120}"
  GORI_SPEC_COMPILER_KEY=bin/spec-compiler/fixture python3 scripts/spec_cache.py "${ui[@]:0:120}"
  GC_FREE_SPACE_DIVISOR=13 compile_fixture "${ui[@]:0:120}"
  compile_fixture "${ui[@]}"
  runner=(spec/tui/runner_spec.cr "${ui[@]:0:119}")
  scripts/run_specs.sh batch "${runner[@]}"
  GORI_SPEC_COMPILER_KEY=bin/spec-compiler/fixture python3 scripts/spec_cache.py "${runner[@]}"
  compile_fixture "${ui[@]:0:88}" spec/tui/runner/project_spec.cr
  compile_fixture "${runner[@]}" "${ui[119]}"
  GC_FREE_SPACE_DIVISOR=13 compile_fixture "${runner[@]}"
  for extra in spec/tui/controllers/history_spec.cr spec/app_spec.cr; do
    compile_fixture "${ui[@]:0:119}" "$extra"
    compile_fixture "${runner[@]:0:119}" "$extra"
  done
  diff -u - steps <<'EXPECTED'
driver 89 8 22 unmap=1
run
driver 120 8 22 unmap=1
run
driver 120 8 22 unmap=1
run
driver 120 13 unchanged
driver 121 22 64 unmap=1
driver 120 8 22 unmap=1
run
driver 120 8 22 unmap=1
run
driver 89 8 22 unmap=1
driver 121 22 64 unmap=1
driver 120 13 unchanged
driver 120 8 22 unmap=1
driver 120 8 22 unmap=1
driver 120 22 64 unmap=1
driver 120 22 64 unmap=1
EXPECTED
)

# Large CLI and send-path batches use the same budget on a direct build and a cache miss.
(
  : > steps
  cli=("${many[@]:0:128}" spec/cli/run_spec.cr)
  scripts/run_specs.sh batch "${cli[@]}"
  GORI_SPEC_COMPILER_KEY=bin/spec-compiler/fixture python3 scripts/spec_cache.py "${cli[@]}"
  compile_fixture spec/cli_spec.cr "${many[@]:0:128}"
  compile_fixture spec/env_send_paths_spec.cr "${many[@]:0:128}"
  compile_fixture spec/env_send_paths_spec.cr "${many[@]:0:127}"
  compile_fixture spec/cli/run_spec.cr "${many[@]:0:127}"
  compile_fixture spec/client_spec.cr "${many[@]:0:128}"
  GC_INITIAL_HEAP_SIZE=64M compile_fixture "${cli[@]}"
  GC_USE_ENTIRE_HEAP=0 compile_fixture "${cli[@]}"
  GC_FREE_SPACE_DIVISOR=13 compile_fixture "${cli[@]}"
  diff -u - steps <<'EXPECTED'
driver 129 12 64 unmap=1 entire=1
run
driver 129 12 64 unmap=1 entire=1
run
driver 129 12 64 unmap=1 entire=1
driver 129 12 64 unmap=1 entire=1
driver 128 22 64 unmap=1
driver 128 22 64 unmap=1
driver 129 10 32 unmap=1
driver 129 16 64 unmap=1
driver 129 16 64 unmap=1 entire=0
driver 129 13 unchanged
EXPECTED
)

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
GORI_SPEC_BATCH_FILES=37 scripts/run_specs.sh windows shard 0 6
diff -u <(scripts/spec_shard.sh --windows 0 6) windows-files
: > windows-files
GORI_SPEC_BATCH_FILES=37 scripts/run_specs.sh windows shard 3 4
diff -u <(scripts/spec_shard.sh --windows 3 4) windows-files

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
# runs. A stale path must disappear.
mkdir -p measured/{scripts,spec/tui}
cp scripts/{spec_shard.sh,spec_profile.py} measured/scripts/
cd measured
printf 'file\tfull_app\tseconds\n' > old.tsv
printf 'spec/tui/z light_spec.cr\t1\t100\nspec/removed_spec.cr\t1\t90\n' >> old.tsv
printf 'file\tfull_app\tseconds\nspec/other_spec.cr\t0\t0.7\n' > latest.tsv
printf 'spec/tui/z light_spec.cr\t0\t2\nspec/tui/y_spec.cr\t0\t\nspec/tui/000_spec.cr\t1\t0.2\n' >> latest.tsv
printf 'file\tfull_app\tseconds\nspec/tui/z light_spec.cr\t1\t12\n' > win.tsv
printf 'file\tfull_app\tseconds\nspec/tui/z light_spec.cr\t1\t20\nspec/removed_spec.cr\t0\t99\nspec/tui/000_spec.cr\t0\t8\n' > win2.tsv
python3 scripts/spec_profile.py --weights old.tsv latest.tsv --windows win.tsv --windows win2.tsv > scripts/spec_weights.tsv
diff -u - scripts/spec_weights.tsv <<'EXPECTED'
file	light	seconds	windows_seconds
spec/other_spec.cr	1	0	0
spec/tui/000_spec.cr	0	0	8
spec/tui/y_spec.cr	1	0	0
spec/tui/z light_spec.cr	1	51	16
EXPECTED
python3 scripts/spec_profile.py --weights old.tsv latest.tsv > shared.tsv
diff -u - shared.tsv <<'EXPECTED'
file	light	seconds
spec/other_spec.cr	1	0
spec/tui/y_spec.cr	1	0
spec/tui/z light_spec.cr	1	51
EXPECTED

# Two large neighbours cannot share a 1.75 MiB TUI batch. Shift the cuts
# without changing require order, dropping files or violating either cap.
for i in {000..175}; do : > "spec/tui/${i}_spec.cr"; done
touch 'spec/tui/z light_spec.cr' spec/tui/y_spec.cr
for i in 022 066; do
  dd if=/dev/zero of="spec/tui/${i}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
  echo extra >> "spec/tui/${i}_spec.cr"
done
scripts/spec_shard.sh --batches spec > measured-plan
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 measured-plan | sort)
awk -F '\t' '
  { if (++n[$1] > 88 || $2 < previous[$1]) exit 1; previous[$1] = $2 }
  /\/(022|066)_spec.cr/ { if (++big[$1] > 1) exit 1 }
  END { if (n[0] != 88 || n[1] != 88 || n[2] != 2) exit 1 }
' measured-plan
diff -u <(printf '%s\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -2 measured-plan | cut -f2)
for i in 0 1 2; do
  scripts/spec_shard.sh --plan "$i" 3 > "measured-$i"
  groups < "measured-$i"
done > measured-groups
diff -u <(groups < measured-plan | sort) <(sort measured-groups)

# A full compilation outweighs a two-minute isolated suite. On Windows
# one eight-minute file still takes eight minutes with either pool size.
printf 'spec/tui/z light_spec.cr\t1\t120\t480\n' > scripts/spec_weights.tsv
printf 'spec/tui/y_spec.cr\t1\t0\nspec/missing_spec.cr\t0\t999\n' >> scripts/spec_weights.tsv
diff -u <(tail -2 measured-plan | cut -f2) <(scripts/spec_shard.sh 2 3)
diff -u <(tail -2 measured-plan | cut -f2) <(scripts/spec_shard.sh --windows 0 3)
diff -u <(tail -2 measured-plan | cut -f2) <(RUNNER_ENVIRONMENT=github-hosted scripts/spec_shard.sh --windows 0 3)
# The two full batches have equal source bytes. The first has 88 short
# files and the second one long file. Five workers reverse their order.
check_windows_order() {
  local runner=$1 longest=$2 first=$3 slow=${4:-0}
  printf '%s\t1\t0\t0\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr' > scripts/spec_weights.tsv
  awk -F '\t' -v longest="$longest" -v slow="$slow" '
    $1 == 0 { print $2 "\t0\t0\t" (NR <= slow ? 12 : 3) }
    $1 == 1 && !seen++ { print $2 "\t0\t0\t" longest }
  ' measured-plan >> scripts/spec_weights.tsv
  diff -u <(awk -F '\t' -v first="$first" '$1 == first { print $2 }' measured-plan) \
    <(RUNNER_ENVIRONMENT=$runner scripts/spec_shard.sh --windows 0 3)
}
check_windows_order self-hosted 57 0
check_windows_order github-hosted 57 1
# Five workers need 52.8 seconds plus the cost of starting 88 processes.
check_windows_order github-hosted 54 0
# Four 12-second files add four slots. The first batch costs 34.90 seconds.
check_windows_order github-hosted 35 1 4
check_windows_order github-hosted 34 0 4
# Six long files still use only ten slots. The first batch costs 33.21s.
check_windows_order github-hosted 34 1 6
check_windows_order github-hosted 33 0 6
check_windows_order self-hosted 44 0 4
# Two long Linux files make the first batch cost 288 / 6 = 48s.
# The second batch is bounded by its one long file.
for longest in 47 49; do
  printf '%s\t1\t0\t0\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr' > scripts/spec_weights.tsv
  awk -F '\t' -v longest="$longest" '
    $1 == 0 { print $2 "\t0\t" (NR <= 2 ? 15 : 3) "\t0" }
    $1 == 1 && !seen++ { print $2 "\t0\t" longest "\t0" }
  ' measured-plan >> scripts/spec_weights.tsv
  diff -u <(awk -F '\t' -v first="$((longest > 48))" '$1 == first { print $2 }' measured-plan) \
    <(scripts/spec_shard.sh 0 3)
done
printf 'spec/tui/z light_spec.cr\t1\t240\nspec/tui/y_spec.cr\t1\t0\n' > scripts/spec_weights.tsv
diff -u measured-plan <(scripts/spec_shard.sh --batches spec)
diff -u <(tail -2 measured-plan | cut -f2) <(scripts/spec_shard.sh 0 3)
diff -u <(tail -2 measured-plan | cut -f2) <(scripts/spec_shard.sh --windows 0 3)
# A light subset must not force an additional build for a small selection.
diff -u <(printf '0\t%s\n' spec/tui/{000,y}_spec.cr) \
  <(scripts/spec_shard.sh --batches spec/tui/{000,y}_spec.cr)

# Absorb only measured, light overflow. The 178 regular files otherwise
# need two builds. Preserve the fifth batch if five runners were requested.
mkdir spec/regular
for i in {000..177}; do : > "spec/regular/${i}_spec.cr"; done
printf '%s\t1\t0\n' spec/regular/{012,160}_spec.cr >> scripts/spec_weights.tsv
scripts/spec_shard.sh --batches spec > shared
diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 shared | sort)
diff -u <(printf '3\t%s\n' spec/regular/{012,160}_spec.cr spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -4 shared)
for i in 0 1 2 3 4; do
  scripts/spec_shard.sh "$i" 5 > "worker-$i"
  [[ -s worker-$i ]]
done
diff -u <(find spec -name '*_spec.cr' | sort) <(cat worker-* | sort)

# Do not share if it would exceed the mixed cap or a regular byte limit.
dd if=/dev/zero of=spec/regular/160_spec.cr bs=1048576 count=0 seek=3 2>/dev/null
scripts/spec_shard.sh --batches spec > separate
diff -u <(printf '4\t%s\n' spec/tui/y_spec.cr 'spec/tui/z light_spec.cr') <(tail -2 separate)
: > spec/regular/160_spec.cr
for i in 001 151; do dd if=/dev/zero of="spec/regular/${i}_spec.cr" bs=1048576 count=0 seek=3 2>/dev/null; done
diff -u separate <(scripts/spec_shard.sh --batches spec)

# Isolated files can share one build past the integration cap. Leave a
# fourth build when all four runners need work.
(
  mkdir -p overflow/{scripts,spec/tui}
  cp scripts/spec_shard.sh overflow/scripts/
  cd overflow
  touch spec/{000..177}_spec.cr spec/tui/{app,light}-{00..87}_spec.cr
  printf '%s\t1\t0\n' spec/{176,177}_spec.cr spec/tui/light-* > scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk -F '\t' '
    { if ($2 < previous[$1]) exit 1; previous[$1] = $2; n[$1]++ }
    $1 == 0 && $2 !~ /^spec\/[01][0-9][0-9]_/ { exit 1 }
    $1 == 1 && $2 !~ /\/app-/ { exit 1 }
    END { if (n[0] != 176 || n[1] != 88 || n[2] != 90) exit 1 }
  ' plan
  for i in 0 1 2; do
    scripts/spec_shard.sh --plan "$i" 3 | groups
  done > assigned
  diff -u <(groups < plan | sort) <(sort assigned)
  for i in 0 1 2 3; do
    scripts/spec_shard.sh "$i" 4 > "worker-$i"
    [[ -s worker-$i ]]
  done
  diff -u <(find spec -name '*_spec.cr' | sort) <(cat worker-* | sort)

  # A larger isolated build still observes the byte cap.
  touch spec/tui/light-88_spec.cr
  printf 'spec/tui/light-88_spec.cr\t1\t0\n' >> scripts/spec_weights.tsv
  for i in 00 01; do
    dd if=/dev/zero of="spec/tui/light-${i}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
  done
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk -F '\t' '
    /\/light-/ { if ($1 < 2 || ++sizes[$1] > 192) exit 1 }
    /\/light-0[01]_/ { if (++big[$1] > 1) exit 1 }
    /\/app-/ { if ($1 != 1) exit 1 }
  ' plan
)

# Two overflow files leave two slots in the isolated build. Skip a file that exceeds the
# remaining byte budget and keep the earlier full batch intact.
(
  mkdir -p spare/{scripts,spec/tui}
  cp scripts/spec_shard.sh spare/scripts/
  cd spare
  touch spec/{000..353}_spec.cr spec/tui/app-{00..87}_spec.cr spec/tui/light-{000..187}_spec.cr
  printf '%s\t1\t0\n' spec/175_spec.cr spec/{348..353}_spec.cr spec/tui/light-* > scripts/spec_weights.tsv
  for file in spec/351_spec.cr spec/tui/light-000_spec.cr; do
    dd if=/dev/zero of="$file" bs=1048576 count=0 seek=1 2>/dev/null
  done
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(printf '0\t%s\n' spec/{000..175}_spec.cr
            printf '1\t%s\n' spec/{176..348}_spec.cr spec/351_spec.cr
            printf '2\t%s\n' spec/tui/app-*
            printf '3\t%s\n' spec/{349,350,352,353}_spec.cr spec/tui/light-*) plan
  for i in 0 1 2 3; do
    scripts/spec_shard.sh --windows --plan "$i" 4 | groups
  done > assigned
  diff -u <(groups < plan | sort) <(sort assigned)
)

# Reserve one compact build for integration controllers. Only the
# smallest other integration files should accompany them.
(
  mkdir -p compact/{scripts,spec/tui/controllers}
  cp scripts/spec_shard.sh compact/scripts/
  cd compact
  touch spec/tui/controllers/{00..19}_spec.cr spec/tui/{a..d}_spec.cr
  touch spec/tui/light-{00..87}_spec.cr
  for i in {000..095}; do echo larger > "spec/tui/${i}_spec.cr"; done
  printf '%s\t1\t0\n' spec/tui/light-* > scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  diff -u <(printf '%s\n' spec/tui/controllers/* spec/tui/{a..d}_spec.cr | sort) \
    <(awk -F '\t' '$1 == 1 { print $2 }' plan)
  diff -u <(printf '0\t%s\n' spec/tui/[0-9]*) <(head -96 plan)
  for i in 0 1 2; do
    scripts/spec_shard.sh --plan "$i" 3 | groups
  done > assigned
  diff -u <(groups < plan | sort) <(sort assigned)
  for i in 0 1 2 3; do
    scripts/spec_shard.sh "$i" 4 > "worker-$i"
    [[ -s worker-$i ]]
  done
  diff -u <(find spec -name '*_spec.cr' | sort) <(cat worker-* | sort)

  # A minute-long file puts a regular build ahead of the dense UI build.
  # Only Linux puts the reserved controller build ahead of both.
  (
    mkdir -p costs/scripts
    cp -R spec plan costs/
    cp scripts/spec_{shard.sh,weights.tsv} costs/scripts/
    cd costs
    touch spec/app_spec.cr
    printf 'spec/app_spec.cr\t0\t60\t60\nspec/tui/000_spec.cr\t0\t14\t14\n' >> scripts/spec_weights.tsv
    for i in 0 1 2; do
      scripts/spec_shard.sh "$i" 4 > "linux-$i"
      scripts/spec_shard.sh --windows "$i" 4 > "windows-$i"
    done
    diff -u <(awk -F '\t' '$1 == 1 { print $2 }' plan) linux-0
    diff -u <(echo spec/app_spec.cr) linux-1
    diff -u <(awk -F '\t' '$1 == 0 { print $2 }' plan) linux-2
    diff -u linux-1 windows-0
    diff -u linux-0 windows-1
    diff -u linux-2 windows-2

    # A shorter file falls behind both UI builds on Linux.
    mv spec/app_spec.cr spec/short_spec.cr
    printf 'spec/short_spec.cr\t0\t30\t30\n' >> scripts/spec_weights.tsv
    diff -u linux-0 <(scripts/spec_shard.sh 0 4)
    diff -u linux-2 <(scripts/spec_shard.sh 1 4)
    diff -u <(echo spec/short_spec.cr) <(scripts/spec_shard.sh 2 4)
  )

  # Use at most four extra controller slots to avoid another UI build.
  for i in {096..107}; do echo larger > "spec/tui/${i}_spec.cr"; done
  for i in {108..111}; do
    echo larger > "spec/tui/${i}_spec.cr"
    scripts/spec_shard.sh --batches spec > plan
    diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
    awk -v extra="$((i - 107))" '
      { n[$1]++ }
      END { if (n[0] != 108 || n[1] != 24 + extra || n[2] != 88) exit 1 }
    ' plan
  done

  # Beyond the cap, split the remaining integrations evenly.
  echo larger > spec/tui/112_spec.cr
  touch spec/tui/light-extra-{000..088}_spec.cr
  printf '%s\t1\t0\n' spec/tui/light-extra-* >> scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk -F '\t' '
    { n[$1]++ }
    END { if (n[0] != 57 || n[1] != 56 || n[2] != 24 || n[3] != 177 || n[4]) exit 1 }
  ' plan
  # The separate isolated batch can grow to 192 files. Keep the override
  # and split evenly when it no longer fits.
  touch spec/tui/light-extra-{089..103}_spec.cr
  printf '%s\t1\t0\n' spec/tui/light-extra-{089..103}_spec.cr >> scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  awk '$1 == 3 { n++ } END { if (n != 192) exit 1 }' plan
  GORI_SPEC_BATCH_FILES=176 scripts/spec_shard.sh --batches spec > smaller
  diff -u <(cut -f2 plan) <(cut -f2 smaller)
  awk '$1 >= 3 { n[$1]++ } END { if (n[3] != 96 || n[4] != 96) exit 1 }' smaller
  touch spec/tui/light-extra-104_spec.cr
  printf '%s\t1\t0\n' spec/tui/light-extra-104_spec.cr >> scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk '
    { n[$1]++ }
    END { if (n[3] != 97 || n[4] != 96) exit 1 }
  ' plan
  mkdir extra
  mv spec/tui/{096..112}_spec.cr spec/tui/light-extra-* extra/

  # Keep the old cuts when the denser build exceeds the byte budget.
  for i in 000 048; do
    dd if=/dev/zero of="spec/tui/${i}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
  done
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk -F '\t' '
    /\/(000|048)_spec/ { if (++big[$1] > 1) exit 1 }
    { n[$1]++ }
    END { if (n[0] != 48 || n[1] != 48 || n[2] != 24 || n[3] != 88) exit 1 }
  ' plan
)

# With equal file counts, keep the lighter half of a dense suite with
# runner_spec. The extra planning weight must not change the real byte cap.
(
  mkdir -p dense/{scripts,spec/tui/controllers}
  cp scripts/spec_shard.sh dense/scripts/
  cd dense
  touch spec/tui/controllers/{00..23}_spec.cr spec/tui/light-{00..87}_spec.cr
  printf '%s\t1\t0\n' spec/tui/light-* > scripts/spec_weights.tsv
  for i in {000..095}; do printf '%11s' '' > "spec/tui/a-$i"_spec.cr; done
  for i in {000..094}; do printf '%9s' '' > "spec/tui/b-$i"_spec.cr; done
  printf '%9s' '' > spec/tui/runner_spec.cr
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(printf '1\t%s\n' spec/tui/b-* spec/tui/runner_spec.cr) <(awk '$1 == 1' plan)
  # A rotation cannot trade two files in the middle of their groups.
  printf x > spec/tui/a-050_spec.cr
  printf '%19s' '' > spec/tui/b-050_spec.cr
  scripts/spec_shard.sh --batches spec > traded
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 traded | sort)
  awk -F '\t' '
    $2 ~ /a-050/ && $1 != 1 { exit 1 }
    $2 ~ /b-050/ && $1 != 0 { exit 1 }
    $2 ~ /runner_spec/ && $1 != 1 { exit 1 }
    { if (prev[$1] > $2) exit 1; prev[$1] = $2; n[$1]++ }
    END { if (n[0] != 96 || n[1] != 96) exit 1 }
  ' traded
  for file in spec/tui/{a-*,b-*,runner_spec.cr}; do printf '%16384s' '' > "$file"; done
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk '{ n[$1]++ } END { if (n[0] != 96 || n[1] != 96 || n[2] != 24 || n[3] != 88) exit 1 }' plan
)

# Linux schedules a large tight-GC build first. A single slow file costs
# more than four shorter files that can run together on one runner.
(
  mkdir -p costs/{scripts,spec/cli}
  cp scripts/spec_shard.sh costs/scripts/
  cd costs
  touch spec/a-{001..176}_spec.cr spec/cli/{001..176}_spec.cr spec/z-{001..176}_spec.cr
  printf '%s\t0\t12\t0\n' spec/a-{001..004}_spec.cr > scripts/spec_weights.tsv
  printf 'spec/z-001_spec.cr\t0\t15\t0\n' >> scripts/spec_weights.tsv
  diff -u <(printf '%s\n' spec/cli/*) <(scripts/spec_shard.sh 0 3)
  diff -u <(printf '%s\n' spec/z-*) <(scripts/spec_shard.sh 1 3)
  diff -u <(printf '%s\n' spec/a-*) <(scripts/spec_shard.sh 2 3)
  diff -u <(printf '%s\n' spec/a-*) <(scripts/spec_shard.sh --windows 0 3)
)

# Three dense builds can absorb the controllers. Keep the same batches on
# each platform, preserve every path and fall back when we need more builds.
(
  mkdir -p combined/{scripts,spec/tui/controllers}
  cp scripts/spec_shard.sh combined/scripts/
  cd combined
  touch spec/tui/controllers/{00..19}_spec.cr spec/tui/app-{000..338}_spec.cr spec/tui/runner_spec.cr
  touch spec/tui/light-{00..87}_spec.cr
  printf '%s\t1\t0\n' spec/tui/light-* > scripts/spec_weights.tsv
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk -F '\t' '
    { if ($2 < prev[$1]) exit 1; prev[$1] = $2; n[$1]++ }
    /controllers/ && $1 >= 3 { exit 1 }
    /light-/ && $1 != 3 { exit 1 }
    END { if (n[0] != 120 || n[1] != 120 || n[2] != 120 || n[3] != 88) exit 1 }
  ' plan
  for platform in linux windows; do
    flags=()
    if [[ $platform == windows ]]; then flags=(--windows); fi
    for i in 0 1 2 3; do
      scripts/spec_shard.sh "${flags[@]}" --plan "$i" 4 | groups
    done > assigned
    diff -u <(groups < plan | sort) <(sort assigned)
  done
  for i in 0 1 2 3 4; do
    scripts/spec_shard.sh "$i" 5 > "worker-$i"
    [[ -s worker-$i ]]
  done
  diff -u <(find spec -name '*_spec.cr' | sort) <(cat worker-* | sort)

  # Dense UI builds outrank the regular build. With four runners,
  # both platforms give the isolated tail to the regular build.
  touch spec/app_spec.cr
  printf 'spec/tui/app-000_spec.cr\t0\t5\t5\n' >> scripts/spec_weights.tsv
  for mode in linux windows; do
    flags=()
    if [[ $mode == windows ]]; then flags=(--windows); fi
    diff -u <(echo spec/app_spec.cr) <(scripts/spec_shard.sh "${flags[@]}" 3 5)
    diff -u <(printf '%s\n' spec/app_spec.cr spec/tui/light-*) <(scripts/spec_shard.sh "${flags[@]}" 3 4)
  done
  mv spec/app_spec.cr spare

  # Three builds no longer fit the byte cap. Each pair of large files
  # exceeds it, so four of them require at least four integration builds.
  for i in 000 090 180 270; do
    dd if=/dev/zero of="spec/tui/app-${i}_spec.cr" bs=1048576 count=0 seek=1 2>/dev/null
  done
  scripts/spec_shard.sh --batches spec > plan
  diff -u <(find spec -name '*_spec.cr' | sort) <(cut -f2 plan | sort)
  awk '/app-(000|090|180|270)_spec/ { if (++big[$1] > 1) exit 1 }' plan
)

# Integration controllers split at 44 files. Isolated controllers can
# still share a single, larger batch without importing the application.
mkdir -p spec/tui/controllers
for i in {00..44}; do touch "spec/tui/controllers/${i}_spec.cr"; done
scripts/spec_shard.sh --batches spec/tui/controllers > controller-plan
awk -F '\t' '{ if ($1 != (NR > 23)) exit 1 } END { if (NR != 45) exit 1 }' controller-plan
printf '%s\t1\t0\n' spec/tui/controllers/*_spec.cr >> scripts/spec_weights.tsv
diff -u <(printf '0\t%s\n' spec/tui/controllers/*_spec.cr) \
  <(scripts/spec_shard.sh --batches spec/tui/controllers)

# With three equal-cost builds and two runners, the two controller
# compilations can run on different workers. Local caps preserve ownership.
mkdir -p parallel/{scripts,spec/tui}
cp scripts/spec_shard.sh parallel/scripts/
cp -R spec/tui/controllers parallel/spec/tui/
cd parallel
touch spec/{00..43}_spec.cr
for i in 0 1; do
  scripts/spec_shard.sh "$i" 2 > "runner-$i"
  diff -u "runner-$i" <(GORI_SPEC_BATCH_FILES=15 scripts/spec_shard.sh "$i" 2)
done
diff -u <(tail -22 ../controller-plan | cut -f2) <(grep controllers runner-0)
diff -u <(head -23 ../controller-plan | cut -f2) runner-1
