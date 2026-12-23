#!/usr/bin/env bash
# Run spec files against a prebuilt Windows spec runner, one process per file (#1510).
#
# One process per file: on Windows an exception raised from an `ensure` while another unwinds
# aborts the whole process (FAST_FAIL), so a single run would lose every result after the first
# such failure. A failed file runs once more, alone: the heavy migration specs can outrun the
# timeout when they share the runner with three others. A file that fails twice is a real failure.
#
# usage: scripts/windows_specs.sh RUNNER.exe SPEC_FILE...
set -euo pipefail
runner=${1:?usage: windows_specs.sh RUNNER.exe SPEC_FILE...}
shift
export RUNNER=$runner
# The workflow passes the list as arguments from an env var of this name. Windows xargs counts the
# environment against its exec limit and refuses to start under a long list.
unset FILES

# Scan the shard once. Pass only line numbers to each worker so even a
# large file fits comfortably in the Windows command line. Feeding paths
# on stdin also avoids a second command line with the entire shard.
locations() {
  awk '
    {
      file = $0
      lines = ""
      number = 0
      while ((status = getline line < file) > 0) {
        number++
        if (line ~ /^[[:space:]]*it(\(|[[:space:]]+[^=[:space:]])/)
          lines = lines " " number
      }
      close(file)
      if (status < 0) {
        print "Cannot read " file > "/dev/stderr"
        exit 1
      }
      if (lines == "") {
        print "No example locations in " file > "/dev/stderr"
        exit 1
      }
      print file "\t" lines
    }'
}

run_file() {
  local file=$1 number code out
  local -a locs=() numbers
  read -r -a numbers <<< "$2"
  for number in "${numbers[@]}"; do
    locs+=(--location "$file:$number")
  done
  # An unfiltered invocation would run every spec in the binary.
  (( ${#locs[@]} )) || return 1
  # Each worker writes its own report. A retry replaces the failed attempt.
  if [[ -n ${GORI_SPEC_JUNIT_DIR:-} ]]; then
    locs+=(--junit_output "$GORI_SPEC_JUNIT_DIR/$file.xml")
  fi
  # An outer timeout too: a call that blocks the whole scheduler starves the watchdog.
  # `|| code=$?`: the retry below calls this from this script's own `-e` shell.
  code=0
  out=$(timeout -k 5 400 "$RUNNER" --verbose "${locs[@]}" 2>&1) || code=$?
  [ "$code" -eq 0 ] && return 0
  [ "$code" -eq 124 ] && out="$out
TIMEOUT: still running after 400s"
  printf '::group::FAIL %s\n%s\n::endgroup::\n' "$1" "$(echo "$out" | tail -60)"
}
export -f run_file

start=$SECONDS
(( $# )) || { echo "No spec files supplied" >&2; exit 1; }
printf '%s\n' "$@" | locations |
  while IFS=$'\t' read -r file numbers; do
    printf '%s\0%s\0' "$file" "$numbers"
  done | xargs -0 -r -P 4 -n 2 bash -c 'run_file "$1" "$2"' _ | tee spec-results.txt
sed -n 's/^::group::FAIL //p' spec-results.txt > retry.txt
locations < retry.txt | while IFS=$'\t' read -r file numbers; do
  run_file "$file" "$numbers"
done | tee spec-retry.txt
failed=$(grep -c '^::group::FAIL' spec-retry.txt || true)
echo "$# spec files in $((SECONDS - start))s; failing: $failed (of $(wc -l < retry.txt) retried alone)"
test "$failed" -eq 0
