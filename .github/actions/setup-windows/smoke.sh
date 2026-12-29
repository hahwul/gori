#!/usr/bin/env bash
# The application and HTTP smoke have finished. The ConPTY check uses
# its own database, home and listener. It can run alongside the last shard.
set -euo pipefail

case ${MODE:?} in
  changed|none) exec python -X utf8 .github/actions/setup-windows/tui.py ;;
  full) ;;
  *) echo "Unknown Windows test scope: $MODE" >&2; exit 2 ;;
esac

python -X utf8 .github/actions/setup-windows/tui.py &
tui=$!
status=0
if [[ -n ${CRYSTAL_LIBRARY_PATH:-} ]]; then
  scripts/run_specs.sh windows shard "$GORI_WINDOWS_SMOKE_SHARD" "$((GORI_WINDOWS_SMOKE_SHARD + 1))" || status=$?
else
  echo "Missing Windows library path from the smoke build" >&2
  status=1
fi
# Finish both checks, including when a compiler or assertion failed.
wait "$tui" || status=$?
exit "$status"
