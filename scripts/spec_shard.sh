#!/usr/bin/env bash
# --batches PATH... plans sequential local builds. --plan INDEX TOTAL returns
# one CI runner's batches. INDEX TOTAL alone lists its files without batch IDs.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
max_files=256
batch_files=${GORI_SPEC_BATCH_FILES:-$max_files}
if [[ ! $batch_files =~ ^[1-9][0-9]{0,2}$ || $batch_files -gt $max_files ]]; then
  echo "GORI_SPEC_BATCH_FILES must be between 1 and $max_files" >&2
  exit 2
fi

if [[ ${1:-} == --batches ]]; then
  shift
  (( $# )) || exit 2
  set -- "${@#"$PWD"/}"
  set -- "${@#./}"
  plan=1
  idx=0
  total=1
else
  plan=0
  if [[ ${1:-} == --plan ]]; then plan=1; shift; fi
  idx=${1:?usage: spec_shard.sh INDEX TOTAL}
  total=${2:?usage: spec_shard.sh INDEX TOTAL}
  if [[ ! $idx =~ ^(0|[1-9][0-9]*)$ || ! $total =~ ^[1-9][0-9]*$ || $idx -ge $total ]]; then
    echo "spec_shard.sh: INDEX $idx out of range for TOTAL $total" >&2
    exit 1
  fi
  set -- spec
fi

# Group neighbouring paths so specs for a subsystem share their imports.
# wc works on GNU and BSD. Keep spaces and deduplicate overlapping roots.
find "$@" -type f -name '*_spec.cr' -print0 | xargs -0 wc -c |
  awk 'NF >= 2 && $2 != "total" { size = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); print size, $0 }' |
  sort -u -k2 |
  awk -v idx="$idx" -v total="$total" -v plan="$plan" \
      -v max_files="$max_files" -v batch_files="$batch_files" '
    BEGIN {
      max_bytes = 4 * 1024 * 1024
      ui_weight = 2
    }
    # Spread a short tail across the remaining batches. A single leftover
    # file can cost another build of the entire application.
    function take(remaining, cap, workers,   groups) {
      groups = int((remaining + cap - 1) / cap)
      if (groups < workers) groups = workers
      return int((remaining + groups - 1) / groups)
    }
    # Keep related files in path order within each group. Charge TUI specs
    # twice the weight: their shared UI code costs more to compile even in a
    # small batch. Keep a single build for small mixed selections.
    function pack(paths, num, weight, workers,   i, path, limit) {
      for (i = 1; i <= num; i++) {
        path = paths[i]
        if (i == 1 || count[b] >= limit || cost[b] + weight * sizes[path] > max_bytes) {
          b++
          limit = take(num - i + 1, max_files / weight, workers--)
        }
        files[++used] = path
        batch[used] = b
        cost[b] += weight * sizes[path]
        count[b]++
      }
    }
    {
      size = $1
      sub(/^[0-9]+ /, "")
      sizes[$0] = size
      bytes += size
      all[NR] = $0
      if ($0 ~ /^([.]\/)*spec\/tui\//) tui[++ui_count] = $0
      else regular[++other_count] = $0
    }
    END {
      if (!NR) exit 1
      if (total > NR) total = NR
      b = -1
      if (ui_count && NR * ui_weight <= max_files && bytes * ui_weight <= max_bytes) {
        pack(all, NR, ui_weight, total)
      } else {
        # Reserve enough groups to populate every requested shard.
        ui_batches = int((ui_count * ui_weight + max_files - 1) / max_files)
        pack(regular, other_count, 1, total - ui_batches)
        pack(tui, ui_count, ui_weight, total - b - 1)
      }

      # Assign the largest remaining batch to the least loaded runner.
      # Whole batches keep local and CI compiler inputs identical.
      for (i = 0; i <= b; i++) {
        next_batch = -1
        for (j = 0; j <= b; j++)
          if (!(j in owner) && (next_batch < 0 || cost[j] > cost[next_batch])) next_batch = j
        best = 0
        for (j = 1; j < total; j++)
          if (load[j] < load[best]) best = j
        owner[next_batch] = best
        load[best] += cost[next_batch] + 1
      }

      # Apply a smaller local limit only after scheduling. Reproducing a CI
      # shard with less memory must still select exactly the same files.
      number = -1
      for (n = 1; n <= NR; n++) {
        if (owner[batch[n]] != idx) continue
        if (!remaining) remaining = count[batch[n]]
        if (!left) {
          number++
          left = take(remaining, batch_files, 1)
        }
        left--
        remaining--
        if (plan) printf "%d\t", number
        print files[n]
      }
    }'
