#!/usr/bin/env bash
# --batches PATH... plans sequential local builds. --plan INDEX TOTAL returns
# one CI runner's batches. INDEX TOTAL alone lists its files without batch IDs.
# Prefix with --windows to assign the same batches using Windows timings.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
windows=0
if [[ ${1:-} == --windows ]]; then windows=1; shift; fi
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
      -v batch_files="$batch_files" -v windows="$windows" '
    BEGIN {
      # Bound shared application builds even for small files. The TUI
      # weight halves both the file and byte budgets.
      max_files = 176
      isolated_cap = 192
      runner_weight = 1.7
      max_bytes = 3584 * 1024
      ui_weight = 2
      controller_target = 24
      controller_cap = 28
      integration_cap = 108
      mixed_cap = 120
      # Match full CI even when reproducing a shard with fewer workers.
      linux_workers = 4
      hosted_windows = windows && ENVIRON["RUNNER_ENVIRONMENT"] == "github-hosted"
      windows_workers = hosted_windows ? 5 : 4
      # This snapshot is only a hint. find remains the source of all paths.
      hints = "scripts/spec_weights.tsv"
      while ((getline row < hints) > 0) {
        columns = split(row, fields, "\t")
        if (fields[2] == 1) light[fields[1]] = 1
        # Older inventories only have a single shared time estimate.
        if (!windows) {
          serial[fields[1]] = fields[3] + 0
          seconds[fields[1]] = fields[3] / linux_workers
        } else if (columns >= 4) {
          serial[fields[1]] = fields[4] + 0
          seconds[fields[1]] = fields[4] / windows_workers
        } else seconds[fields[1]] = fields[3] + 0
      }
      close(hints)
    }
    # Spread a short tail across the remaining batches. A single leftover
    # file can cost another build of the entire application.
    function batches(n, cap) { return int((n + cap - 1) / cap) }
    function take(remaining, cap, workers,   groups) {
      groups = batches(remaining, cap)
      if (groups < workers) groups = workers
      return int((remaining + groups - 1) / groups)
    }
    function controller(path) {
      return path ~ /^([.]\/)*spec\/tui\/controllers\// && !(path in light)
    }
    function add(path, weight) {
      files[++used] = path
      weight_bytes[path] = weight * sizes[path]
      group_bytes[b] += weight_bytes[path]
      if (controller(path)) controllers[b] = 1
      count[b]++
    }
    # Keep related files in path order within each group. Charge TUI specs
    # twice the weight: their shared UI code costs more to compile even in a
    # small batch. Keep a single build for small mixed selections.
    function pack(paths, num, weight, workers, cap,   i, path, limit) {
      if (!cap) cap = max_files / weight
      for (i = 1; i <= num; i++) {
        path = paths[i]
        if (i == 1 || count[b] >= limit || group_bytes[b] + weight * sizes[path] > max_bytes) {
          b++
          limit = take(num - i + 1, cap, workers--)
        }
        add(path, weight)
      }
    }
    # A handful of regular specs over the file limit can force another
    # application build. Move at most one batch of isolated overflow if
    # the remaining full batches still fit their byte limit.
    function fill_light(groups, cap,   need, room, i, path, move, packed, n, sum) {
      need = other_count % max_files
      if (!need || need > cap ||
          int(other_count / max_files) + groups + batches(light_count + need, cap) < total) return

      room = max_bytes / ui_weight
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
    # After packing, spare room in a single isolated build can relieve
    # the last full regular batch without shifting any earlier boundary.
    function fill_spare(   slots, room, path, first, i, kept) {
      if (b < 0 || count[b] != max_files) return
      slots = isolated_cap
      room = max_bytes / ui_weight
      for (path in isolated) {
        slots--
        room -= sizes[path]
      }
      if (slots == isolated_cap || slots <= 0 || room <= 0) return

      first = used - count[b] + 1
      for (i = used; i >= first && slots; i--) {
        path = files[i]
        if (!(path in light) || sizes[path] > room) continue
        isolated[path] = 1
        group_bytes[b] -= weight_bytes[path]
        room -= sizes[path]
        slots--
      }
      kept = first - 1
      for (i = first; i <= used; i++)
        if (!(files[i] in isolated)) files[++kept] = files[i]
      count[b] -= used - kept
      used = kept
    }
    # Controller tests share a large import graph. When a UI group would
    # split at the 44-file cap, reserve a small build for them instead.
    # Fill the remaining slots with the smallest integration specs by
    # source size. Keep the original order in both lists.
    function reserve_controllers(   chosen, i, n, sum, path, best, kept, tail) {
      for (i = 0; i < heavy_count; i++) {
        path = heavy[i]
        if (!controller(path)) continue
        chosen[path] = 1
        sum += sizes[path]
        n++
      }
      if (!n || n > controller_cap) return 0
      # Leave room for inference in the controller build. Use up to four
      # more slots if that avoids an extra integration build.
      if (n > controller_target) controller_target = n
      tail = heavy_count % integration_cap
      if (tail > controller_target && tail <= controller_cap) controller_target = tail
      while (n < controller_target) {
        best = ""
        for (i = 0; i < heavy_count; i++) {
          path = heavy[i]
          if (!(path in chosen) && (best == "" || sizes[path] < sizes[best])) best = path
        }
        chosen[best] = 1
        sum += sizes[best]
        n++
      }
      if (sum * ui_weight > max_bytes) return 0
      n = kept = 0
      for (i = 0; i < heavy_count; i++) {
        path = heavy[i]
        if (path in chosen) reserved[++n] = path
        else heavy[kept++] = path
      }
      heavy_count = kept
      return n
    }
    # Equal counts (within one file) starting at a different path each time.
    function ui_slot(i, start, groups) {
      return int(((i + heavy_count - start) % heavy_count) * groups / heavy_count)
    }
    # Rotate cuts in path order to minimize the largest source footprint.
    function best_cut(groups,   start, best, low, high, i, j, bytes, runner) {
      best = -1
      for (start = 0; start * groups < heavy_count; start++) {
        for (j = 0; j < groups; j++) bytes[j] = 0
        high = 0
        runner = -1
        for (i = 0; i < heavy_count; i++) {
          j = ui_slot(i, start, groups)
          bytes[j] += sizes[heavy[i]] * ui_weight
          if (bytes[j] > high) high = bytes[j]
          if (heavy[i] ~ /\/runner_spec[.]cr$/) runner = j
        }
        if (high > max_bytes) continue
        # Reserve space for the controllers pulled in by the runner.
        if (runner >= 0 && heavy_count > groups * max_files / ui_weight)
          if (bytes[runner] * runner_weight > high) high = bytes[runner] * runner_weight
        if (best < 0 || high < low) { best = start; low = high }
      }
      return best
    }
    # A rotation alone can leave the runner too full. Trade a large
    # neighbour for a smaller file when that lowers the weighted peak.
    # Keep counts, runner specs and the unweighted byte cap intact.
    function lighten_runner(slot,   i, j, r, bytes, large, small, delta, peak, best) {
      r = -1
      for (i = 0; i < heavy_count; i++) {
        bytes[slot[i]] += sizes[heavy[i]]
        if (heavy[i] ~ /\/runner_spec[.]cr$/) r = slot[i]
      }
      if (r < 0) return
      while (1) {
        large = small = -1
        for (i = 0; i < heavy_count; i++)
          if (slot[i] == r && heavy[i] !~ /\/runner(_spec[.]cr$|\/)/ &&
              (large < 0 || sizes[heavy[i]] > sizes[heavy[large]])) large = i
        if (large < 0) return
        best = bytes[r] * runner_weight
        for (i = 0; i < heavy_count; i++) {
          j = slot[i]
          if (j == r || heavy[i] ~ /\/runner\//) continue
          delta = sizes[heavy[large]] - sizes[heavy[i]]
          if (delta <= 0 || (bytes[j] + delta) * ui_weight > max_bytes) continue
          peak = (bytes[r] - delta) * runner_weight
          if (peak < bytes[j] + delta) peak = bytes[j] + delta
          if (peak < best) { best = peak; small = i }
        }
        if (small < 0) return
        j = slot[small]
        delta = sizes[heavy[large]] - sizes[heavy[small]]
        bytes[r] -= delta
        bytes[j] += delta
        slot[large] = j
        slot[small] = r
      }
    }
    # Separating controllers lets the remaining integrations share larger
    # builds. Keep the byte limit, the required number of runners and the
    # original require order even when the last group wraps around.
    function split_ui(   cap, groups, best, i, j, slot, small, n, dedicated, builds, fewer, spare) {
      cap = max_files / ui_weight
      groups = batches(heavy_count, cap)
      if (!groups || groups >= ui_batches) return 0

      # A large suite can spread the controllers across the existing
      # integration builds. Only combine them if a whole build goes away
      # and both the byte cap and the requested runner count still fit.
      best = -1
      fewer = batches(heavy_count, mixed_cap)
      spare = batches(other_count, max_files) + batches(light_count, isolated_cap)
      if (fewer >= 3 && fewer < groups && spare + fewer >= total &&
          controller_count > 0 && controller_count <= controller_cap)
        best = best_cut(fewer)
      if (best >= 0) {
        groups = fewer
      } else if (groups > 1) {
        dedicated = reserve_controllers()
        groups = batches(heavy_count, cap)
      }
      spare = batches(other_count, max_files) + (dedicated > 0) + batches(light_count, cap)
      if (spare + groups < total) return 0

      if (dedicated) {
        fewer = batches(heavy_count, integration_cap)
        if (fewer < groups && spare + fewer >= total) {
          best = best_cut(fewer)
          if (best >= 0) groups = fewer
        }
      }
      if (best < 0) best = best_cut(groups)
      if (best < 0) return 0
      builds = groups + (dedicated > 0)

      # The worker checks above and in fill_light account for each group.
      # Use the same batch boundaries in a local run and on every runner.
      fill_light(builds, cap)
      pack(regular, other_count, 1, 1)
      fill_spare()

      for (i = 0; i < heavy_count; i++)
        slot[i] = ui_slot(i, best, groups)
      if (heavy_count > groups * cap) lighten_runner(slot)
      for (j = 0; j < groups; j++) {
        b++
        for (i = 0; i < heavy_count; i++)
          if (slot[i] == j) add(heavy[i], ui_weight)
        if (count[b] > cap) {
          dense[b] = 1
          mixed[b] = !dedicated
        }
      }
      pack(reserved, dedicated, ui_weight, 1)
      for (i = 1; i <= NR; i++)
        if (all[i] in isolated) small[++n] = all[i]
      # These files do not import the application. Keep the TUI byte
      # budget and leave enough batches for all requested workers.
      pack(small, n, ui_weight, total - b - 1, isolated_cap)
      return 1
    }
    # Controller integration specs import much of the UI. Split those
    # groups before scheduling so each build can go to a different runner.
    function make_batches(   g, cap, remaining, n, k, path, full, elapsed, longest, tight_gc) {
      last = -1
      for (g = 0; g <= b; g++) {
        # Packing already applied the appropriate file and byte limits.
        cap = controllers[g] && !dense[g] ? max_files / 4 : count[g]
        remaining = count[g]
        while (remaining) {
          last++
          batch_size[last] = take(remaining, cap, 1)
          remaining -= batch_size[last]
          full = elapsed = longest = tight_gc = 0
          for (k = 0; k < batch_size[last]; k++) {
            path = files[++n]
            batch[n] = last
            if (!(path in light)) full = 1
            # Match needs_large_batch_gc in run_specs.sh.
            if (path ~ /^spec\/(cli_spec[.]cr$|cli\/|env_send_paths_spec[.]cr$)/) tight_gc = 1
            elapsed += seconds[path]
            if (serial[path] > longest) longest = serial[path]
            cost[last] += weight_bytes[path] / 65536
          }
          # JUnit omits process startup and teardown, even for short files.
          if (hosted_windows) elapsed += 0.16 * batch_size[last] / windows_workers
          # One worker must finish the longest file on its own.
          cost[last] += (elapsed > longest ? elapsed : longest)
          # Approximate compiler seconds from full runs on each platform.
          # With controllers spread out, Linux UI builds now take about
          # as long as regular builds. Large tight-GC builds take longer.
          if (full) {
            # Schedule the controller build early. Its tighter Linux GC
            # budget can make it the longest compile despite its file count.
            if (controllers[g] && count[g] == controller_target) cost[last] += (windows ? 155 : 170)
            else if (dense[g] && (windows || !mixed[g])) cost[last] += (windows ? 115 : 135)
            else if (!windows && batch_size[last] > 128 && tight_gc) cost[last] += 115
            else cost[last] += (windows ? 100 : 90)
          }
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
        } else {
          if (controller($0)) controller_count++
          heavy[heavy_count++] = $0
        }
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
        ui_batches = batches(ui_count, max_files / ui_weight)
        if (!split_ui()) {
          pack(regular, other_count, 1, total - ui_batches)
          pack(tui, ui_count, ui_weight, total - b - 1)
        }
      }

      # Assign the largest remaining batch to the least loaded runner.
      # Whole batches keep local and CI compiler inputs identical.
      make_batches()
      # The last Windows CI runner builds and smoke-tests the application
      # first. Charge only the extra time beyond normal runner setup.
      smoke = windows && total > 1 && ENVIRON["GORI_WINDOWS_SMOKE_SHARD"] == total - 1
      if (smoke) load[total - 1] = 165
      for (i = 0; i <= last; i++) {
        next_batch = -1
        for (j = 0; j <= last; j++)
          if (!(j in owner) && (next_batch < 0 || cost[j] > cost[next_batch])) next_batch = j
        best = 0
        for (j = 1; j < total; j++)
          if (load[j] < load[best]) best = j
        # Even a small suite must give the smoke runner a nonempty plan.
        if (smoke && i == last && !smoke_assigned) best = total - 1
        if (best == total - 1) smoke_assigned = 1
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
