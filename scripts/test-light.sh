#!/usr/bin/env bash
set -euo pipefail

target="${1-origin/main}"
if [[ "$target" == spec/* ]]; then
  selection=$target
else
  selection=$(scripts/spec_for_changes.sh "$target")
  if [[ -z "$selection" ]]; then
    echo "test-light: no spec mirrors what changed against $target"
    exit 0
  fi
fi
roots=()
while IFS= read -r path; do roots+=("$path"); done <<< "$selection"
files=$(find "${roots[@]}" -type f -name '*_spec.cr' | sort -u)
if [[ -z "$files" ]]; then echo "test-light: no spec files found" >&2; exit 1; fi
specs=()
while IFS= read -r file; do specs+=("$file"); done <<< "$files"
if (( ${#specs[@]} > 20 )); then
  echo "test-light: selected ${#specs[@]} files (limit 20). No tests ran." >&2
  echo "Choose a smaller path with ruto test-light spec/path/to/file_spec.cr" >&2
  exit 1
fi
exec scripts/spec_batches.sh files "${specs[@]}"
