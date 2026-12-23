#!/usr/bin/env bash
# Exercise the runners with recording stand-ins. No native dependencies needed.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{bin,scripts,spec/demo/nested}
cp scripts/{spec_batches,windows_specs}.sh "$tmp/scripts/"
cp scripts/spec_{cache,order}.py "$tmp/scripts/"
cd "$tmp"
export GORI_SPEC_CACHE=0
export PATH="$tmp/bin:$PATH"

cat > bin/crystal <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "$*" == 'spec --no-debug --threads 1 '* && $CRYSTAL_WORKERS == 1 ]]
shift 4
(( $# > 0 && $# <= 2 ))
echo "$#" >> counts
printf '%s\n' "$@" >> ran
[[ -z ${FAIL:-} ]]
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

# Fake an actual build, then check that cache hits still execute the binary.
unset CI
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
[[ $* == 'build --no-debug --threads 1 --stdin-filename spec -o '* && $CRYSTAL_WORKERS == 1 ]]
echo build >> builds
cat > requires
echo '#!/usr/bin/env bash' > "$8"
echo 'echo run >> executions' >> "$8"
echo '[[ -z ${TEST_FAIL:-} ]]' >> "$8"
chmod +x "$8"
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

cat > bin/runner <<'EOF'
#!/usr/bin/env bash
set -eu
[[ $1 == --verbose && $# -gt 1 ]]
shift
file=${2%:*}
while (( $# )); do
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
scripts/windows_specs.sh runner 'sample tests.cr' retry.cr > retry.log
diff -u <(printf '2\n3\n4\n') 'sample tests.cr.lines'
[[ $(cat retry.txt) == retry.cr && $(wc -l < retry.cr.lines) == 2 ]]
if scripts/windows_specs.sh runner fail.cr > failure.log; then exit 1; fi
[[ $(wc -l < fail.cr.lines) == 2 ]]
if scripts/windows_specs.sh runner missing.cr 2>missing.log; then exit 1; fi
echo 'describe "no matching declarations" do' > empty.cr
if scripts/windows_specs.sh runner empty.cr 2>empty.log; then exit 1; fi
grep -q 'No example locations in empty.cr' empty.log
