#!/usr/bin/env bash
# Type-checks every harness in bench/ and reports the ones that no longer compile.
#
# Usage: scripts/bench_check.sh   (ruto typecheck -- bench)
#        scripts/bench_check.sh --ci   (bench, scripts and eval on two workers)
#        scripts/bench_check.sh WHAT UNIT FILE...   (how scripts/script_check.sh reuses it)
#
# ONE implementation with two callers on purpose. The Rutofile recipe is the local entry
# point and CI runs the same script, so the two cannot drift into checking different things —
# which matters here more than usual, because the failure this guards against is silent by
# construction: nothing else in CI compiles bench/, so a rotted harness stays green until
# someone reaches for it mid-investigation. Seventeen had rotted that way before this
# existed.
#
# `--no-codegen`: this asks whether each harness still describes the API it measures, not
# whether it produces a fast binary. Harnesses are never RUN here — several want a loopback
# origin or a seeded multi-GB database, and their run times are minutes.
set -uo pipefail

cd "$(dirname "$0")/.."

if [[ ${1:-} == --ci ]]; then
  # Opening a session pulls in enough UI code to retain over 2 GiB.
  # Keep those checks on the same worker as the theme exporter. The
  # string is a scheduling hint only. Every file still builds separately.
  regular=() sessions=()
  for file in bench/*.cr; do
    if grep -qF 'Session.open' "$file"; then
      sessions+=("$file")
    else
      regular+=("$file")
    fi
  done

  scripts/bench_check.sh "bench harnesses" harnesses "${regular[@]}" &
  worker=$!
  failed=0
  scripts/bench_check.sh "bench harnesses" harnesses "${sessions[@]}" || failed=1
  scripts/script_check.sh || failed=1
  wait "$worker" || failed=1
  exit "$failed"
fi

[ $# -eq 0 ] && set -- "bench harnesses" harnesses bench/*.cr
what=$1 unit=$2
shift 2

fail=0
broken=()
for f in "$@"; do
  if ! crystal build "$f" -o /dev/null --no-codegen 2>/dev/null; then
    broken+=("$f")
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "$what that no longer compile:" >&2
  for f in "${broken[@]}"; do
    echo "  $f" >&2
  done
  echo "" >&2
  echo "Re-run one for the compiler's reason:  crystal build ${broken[0]} -o /dev/null --no-codegen" >&2
  exit 1
fi

echo "all $what build ($# $unit)"
