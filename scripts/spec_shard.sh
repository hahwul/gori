#!/usr/bin/env bash
# --batches PATH... plans sequential local builds. --plan INDEX TOTAL returns
# one CI runner's batches. INDEX TOTAL alone lists its files without batch IDs.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
max_override=256
batch_files=${GORI_SPEC_BATCH_FILES:-$max_override}
if [[ ! $batch_files =~ ^[1-9][0-9]{0,2}$ || $batch_files -gt $max_override ]]; then
  echo "GORI_SPEC_BATCH_FILES must be between 1 and $max_override" >&2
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
      -v batch_files="$batch_files" '
    BEGIN {
      # Bound shared application builds even for small files. The TUI
      # weight halves both the file and byte budgets.
      max_files = 176
      max_bytes = 3584 * 1024
      ui_weight = 2
      # This snapshot is only a hint. find remains the source of all paths.
      hints = "scripts/spec_weights.tsv"
      while ((getline row < hints) > 0) {
        split(row, fields, "\t")
        if (fields[2] == 1) light[fields[1]] = 1
        seconds[fields[1]] = fields[3] + 0
      }
      close(hints)
    }
    # Spread a short tail across the remaining batches. A single leftover
    # file can cost another build of the entire application.
    function take(remaining, cap, workers,   groups) {
      groups = int((remaining + cap - 1) / cap)
      if (groups < workers) groups = workers
      return int((remaining + groups - 1) / groups)
    }
    function add(path, weight) {
      files[++used] = path
      weight_bytes[path] = weight * sizes[path]
      group_bytes[b] += weight_bytes[path]
      if (path ~ /^([.]\/)*spec\/tui\/controllers\// && !(path in light)) controllers[b] = 1
      count[b]++
    }
    # Keep related files in path order within each group. Charge TUI specs
    # twice the weight: their shared UI code costs more to compile even in a
    # small batch. Keep a single build for small mixed selections.
    function pack(paths, num, weight, workers,   i, path, limit) {
      for (i = 1; i <= num; i++) {
        path = paths[i]
        if (i == 1 || count[b] >= limit || group_bytes[b] + weight * sizes[path] > max_bytes) {
          b++
          limit = take(num - i + 1, max_files / weight, workers--)
        }
        add(path, weight)
      }
    }
    # A handful of regular specs over the file limit can force another
    # application build. Move only that overflow into the light TUI batch,
    # and only if the remaining full batches still fit their byte limit.
    function fill_light(   need, room, i, path, move, packed, n, sum) {
      need = other_count % max_files
      if (!need || need + light_count > max_files / ui_weight ||
          int(other_count / max_files) + ui_batches < total) return

      room = max_bytes / ui_weight - light_bytes
      for (i = other_count; i > 0 && need; i--) {
        path = regular[i]
        if (!(path in light) || sizes[path] > room) continue
        move[path] = 1
        room -= sizes[path]
        need--
      }
      if (need) return

      for (i = 1; i <= other_count; i++) {
        path = regular[i]
        if (path in move) continue
        if (n % max_files == 0) sum = 0
        sum += sizes[path]
        if (sum > max_bytes) return
        packed[++n] = path
      }
      for (i = 1; i <= n; i++) regular[i] = packed[i]
      other_count = n
      for (path in move) isolated[path] = 1
    }
    # Equal counts (within one file) starting at a different path each time.
    function ui_slot(i, start, groups) {
      return int(((i + heavy_count - start) % heavy_count) * groups / heavy_count)
    }
    # Keep the light TUI specs together only if this saves a full application
    # compile without adding any batches. Try shifting the cuts around the
    # sorted paths to minimize the largest source footprint. Retain the
    # original require order inside each batch, including the one that wraps.
    function split_ui(   cap, groups, start, best, low, high, i, j, slot, bytes) {
      cap = max_files / ui_weight
      groups = int((heavy_count + cap - 1) / cap)
      if (!light_count || !groups || light_count > cap || light_bytes * ui_weight > max_bytes ||
          groups + 1 != ui_batches ||
          int((other_count + max_files - 1) / max_files) + ui_batches < total) return 0

      low = max_bytes + 1
      for (start = 0; start * groups < heavy_count; start++) {
        for (j = 0; j < groups; j++) bytes[j] = 0
        high = 0
        for (i = 0; i < heavy_count; i++) {
          j = ui_slot(i, start, groups)
          bytes[j] += sizes[heavy[i]] * ui_weight
          if (bytes[j] > high) high = bytes[j]
        }
        if (high < low) { best = start; low = high }
      }
      if (low > max_bytes) return 0

      fill_light()
      pack(regular, other_count, 1, total - ui_batches)

      for (i = 0; i < heavy_count; i++)
        slot[i] = ui_slot(i, best, groups)
      for (j = 0; j < groups; j++) {
        b++
        for (i = 0; i < heavy_count; i++)
          if (slot[i] == j) add(heavy[i], ui_weight)
      }
      b++
      for (i = 1; i <= NR; i++)
        if (all[i] in isolated) add(all[i], ui_weight)
      return 1
    }
    # Controller integration specs import much of the UI. Split those
    # groups before scheduling so each build can go to a different runner.
    function make_batches(   g, cap, remaining, n, k, path, full) {
      last = -1
      for (g = 0; g <= b; g++) {
        cap = controllers[g] ? max_files / 4 : max_files
        remaining = count[g]
        while (remaining) {
          last++
          batch_size[last] = take(remaining, cap, 1)
          remaining -= batch_size[last]
          full = 0
          for (k = 0; k < batch_size[last]; k++) {
            path = files[++n]
            batch[n] = last
            if (!(path in light)) full = 1
            cost[last] += seconds[path] + weight_bytes[path] / 65536
          }
          # Cold full builds took about 180 s for 2 MiB of weighted
          # source. Charge the shared application once per compilation.
          if (full) cost[last] += 150
        }
      }
    }
    {
      size = $1
      sub(/^[0-9]+ /, "")
      sizes[$0] = size
      bytes += size
      all[NR] = $0
      if ($0 ~ /^([.]\/)*spec\/tui\//) {
        tui[++ui_count] = $0
        if ($0 in light) {
          isolated[$0] = 1
          light_count++
          light_bytes += size
        } else heavy[heavy_count++] = $0
      } else regular[++other_count] = $0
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
        if (!split_ui()) {
          pack(regular, other_count, 1, total - ui_batches)
          pack(tui, ui_count, ui_weight, total - b - 1)
        }
      }

      # Assign the largest remaining batch to the least loaded runner.
      # Whole batches keep local and CI compiler inputs identical.
      make_batches()
      for (i = 0; i <= last; i++) {
        next_batch = -1
        for (j = 0; j <= last; j++)
          if (!(j in owner) && (next_batch < 0 || cost[j] > cost[next_batch])) next_batch = j
        best = 0
        for (j = 1; j < total; j++)
          if (load[j] < load[best]) best = j
        owner[next_batch] = best
        load[best] += cost[next_batch] + 1
      }

      # Apply local overrides only after assigning shards so reproducing
      # one with less memory still selects exactly the same files.
      number = -1
      for (n = 1; n <= NR; n++) {
        if (owner[batch[n]] != idx) continue
        if (!remaining) remaining = batch_size[batch[n]]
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
