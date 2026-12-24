module Gori
  module Repeater
    enum DiffKind
      Same
      Add # present only in the new (repeater) response
      Del # present only in the original response
    end

    record DiffLine, kind : DiffKind, text : String

    # Minimal LCS line diff. `a` = original, `b` = new (repeater). Capped to keep
    # the O(n*m) table bounded; very long bodies are truncated (the cap is noted
    # by the caller). Good enough for response comparison this milestone.
    #
    # Two similar messages share long identical runs, so the table is kept small by
    # (1) peeling the common prefix/suffix — the bulk of the lines for a near-match —
    # down to just the changed middle, and (2) interning lines to Int32 ids so the DP
    # compares integers on one flat, cache-friendly buffer instead of re-comparing
    # strings across an array-of-arrays. The result is still a minimal (optimal) diff.
    module Diff
      MAX_LINES = 1500

      # The most lines of one side `lines` ever reads: `drop_cut_tail` looks past the cut by at
      # most the rows one side has in surplus, itself at most MAX_LINES. A caller may stop
      # splitting a message here and get the same diff, and the same `truncated?`.
      LINES_READ = 2 * MAX_LINES

      # Unchanged lines kept either side of a change when a diff is FOLDED — the unified-diff
      # default, and the number the Comparer tab, `gori run compare --context` and MCP
      # `compare_flows` all mean by "context". One constant because a fold that keeps three
      # lines in one surface and five in another is two different diffs of the same pair.
      FOLD_CONTEXT = 3

      # A folded diff row: a real line, or the count of unchanged lines collapsed in its place.
      record Folded, line : DiffLine?, hidden : Int32

      # Collapse the runs of unchanged lines that are more than `context` away from any
      # change. A run of ONE is left alone: the marker that replaces it is a row too, so
      # collapsing it saves nothing and only costs the reader the line's content.
      #
      # `context` is clamped to `0..diff.size` first: a context at or past the diff's length folds
      # nothing, so the ceiling is exact, and it keeps `i + context` from overflowing on a caller's
      # `--context 2147483647` (#1691).
      def self.fold(diff : Array(DiffLine), context : Int = FOLD_CONTEXT) : Array(Folded)
        acc = [] of Folded
        each_visible(diff, context) do |index, hidden|
          acc << Folded.new(hidden > 0 ? nil : diff[index], hidden)
        end
        acc
      end

      # Unified and side-by-side rows share the same fold rule. Emit each
      # context window once, skipping any overlap with previous windows.
      # The sentinel at size flushes the trailing gap, even for all-Same.
      def self.each_visible(rows, context : Int?, &) : Nil
        unless context
          rows.each_index { |i| yield i, 0 }
          return
        end
        size = rows.size
        context = context.clamp(0, size).to_i
        cursor = 0
        (0..size).each do |i|
          next if i < size && rows[i].kind.same?
          left = i == size ? size : i - context
          if left > cursor + 1
            yield cursor, left - cursor
            cursor = left
          end
          stop = i + Math.min(size - i, context + 1)
          while cursor < stop
            yield cursor, 0
            cursor += 1
          end
        end
      end

      # Whether `lines` would CUT either side. The cap is silent by construction — `lines`
      # returns a diff of the truncated inputs and cannot say so — and the docstring above
      # makes noting it the caller's job. Deriving it here rather than at each call site is
      # what stops a caller forgetting: three of them did, and reported "no differences" over
      # a change that sat past the cut.
      def self.truncated?(a : Array(String), b : Array(String)) : Bool
        a.size > MAX_LINES || b.size > MAX_LINES
      end

      def self.lines(a : Array(String), b : Array(String)) : Array(DiffLine)
        m = Math.min(a.size, MAX_LINES)
        n = Math.min(b.size, MAX_LINES)

        p, s = common_ends(a, b, m, n)
        acc = Array(DiffLine).new(m + n - p - s)
        p.times { |k| acc << DiffLine.new(DiffKind::Same, a[k]) }
        emit_middle(acc, a, b, p, m - p - s, n - p - s)
        s.times { |k| acc << DiffLine.new(DiffKind::Same, a[m - s + k]) }
        drop_cut_tail(acc, a, b)
      end

      # Common prefix of `a[0, m]` and `b[0, n]`, then common suffix of what's left. Peeling the
      # prefix is exactly what the greedy backtrack does; peeling the suffix likewise keeps
      # the diff optimal (identical trailing lines are always Same).
      private def self.common_ends(a : Array(String), b : Array(String), m : Int32, n : Int32) : {Int32, Int32}
        p = 0
        while p < m && p < n && a[p] == b[p]
          p += 1
        end
        s = 0
        while s < m - p && s < n - p && a[m - 1 - s] == b[n - 1 - s]
          s += 1
        end
        {p, s}
      end

      # `lines` with the cap counted over the CHANGED middle only, and whether even that was
      # cut. For two documents gori itself split into many lines (`MessageDiff`): one changed
      # field at line 4000 is a short diff between two long equal runs, and `lines` would cut
      # it off. The table stays bounded, since the equal ends never enter it. A cut diff keeps
      # no common suffix, so its rows stay contiguous from the first line.
      def self.lines_past_cap(a : Array(String), b : Array(String)) : {Array(DiffLine), Bool}
        return {lines(a, b), false} unless truncated?(a, b)
        p, s = common_ends(a, b, a.size, b.size)
        cut = a.size - p - s > MAX_LINES || b.size - p - s > MAX_LINES
        s = 0 if cut
        acc = Array(DiffLine).new(p) { |k| DiffLine.new(DiffKind::Same, a[k]) }
        acc.concat(lines(a[p, a.size - p - s], b[p, b.size - p - s]))
        s.times { |k| acc << DiffLine.new(DiffKind::Same, a[a.size - s + k]) }
        {acc, cut}
      end

      # A previous insertion can push the other side's last lines past the
      # window. Only the surplus after the last match can be such a shift.
      # Compare those rows at their aligned positions, once each. A set of
      # values beyond the cut hid duplicates and even balanced replacements.
      private def self.drop_cut_tail(acc : Array(DiffLine), a : Array(String), b : Array(String)) : Array(DiffLine)
        return acc unless truncated?(a, b)
        start = (acc.rindex(&.kind.same?) || -1) + 1
        return acc if start == acc.size
        dels = (start...acc.size).count { |i| acc[i].kind.del? }
        adds = acc.size - start - dels
        return acc if dels == adds
        kind, past = dels > adds ? {DiffKind::Del, b} : {DiffKind::Add, a}
        return acc if past.size <= MAX_LINES

        # Each side's tail remains in source order even when edits interleave.
        index = MAX_LINES - Math.min(dels, adds)
        write = start
        (start...acc.size).each do |i|
          line = acc[i]
          if line.kind == kind
            index += 1
            next if index > MAX_LINES && past[index - 1]? == line.text
          end
          acc[write] = line
          write += 1
        end
        acc.truncate(0, write)
      end

      # Diff the changed middle a[p, mm] vs b[p, nn] (the prefix/suffix already peeled),
      # appending its del/add/same rows to `acc`. A one-sided middle is a pure run.
      private def self.emit_middle(acc : Array(DiffLine), a : Array(String), b : Array(String),
                                   p : Int32, mm : Int32, nn : Int32) : Nil
        if mm > 0 && nn > 0 && (mm > 1 || nn > 1)
          # Intern only the middle. IDs only need to match across sides, so
          # every line absent from A can share one sentinel on B.
          ids = Hash(String, Int32).new(initial_capacity: mm)
          aid = Array.new(mm) { |i| ids.put_if_absent(a[p + i]) { ids.size } }
          bid = Array.new(nn) { |j| ids[b[p + j]]? || -1 }
          if bid.any? { |id| id >= 0 }
            w = nn + 1
            backtrack(acc, a, b, aid, bid, lcs_table(aid, bid, mm, nn, w), p, mm, nn, w)
            return
          end
        end

        # Empty, a single replacement, or no shared line. The tie rule
        # always emits all deletions before additions in a disjoint middle.
        mm.times { |i| acc << DiffLine.new(DiffKind::Del, a[p + i]) }
        nn.times { |j| acc << DiffLine.new(DiffKind::Add, b[p + j]) }
      end

      # Each length is at most MAX_LINES (1500), so UInt16 halves the table.
      # dp[i*w + j] = LCS length of amid[i..] and bmid[j..], filled
      # bottom-up in one flat zeroed buffer — the boundary row/col stay 0 — so the DP is
      # one contiguous allocation the CPU can stream, not an array-of-arrays.
      private def self.lcs_table(aid : Array(Int32), bid : Array(Int32),
                                 mm : Int32, nn : Int32, w : Int32) : Slice(UInt16)
        dp = Slice(UInt16).new((mm + 1) * w, 0_u16)
        present = Slice(Bool).new(mm, false)
        bid.each { |id| present[id] = true if id >= 0 }
        i = mm - 1
        while i >= 0
          ai = aid[i]
          row = i * w
          nxt = row + w
          # Without a matching token anywhere on B, skipping this A
          # line preserves every suffix length, including the tie rule.
          unless present[ai]
            dp[row, w].copy_from(dp[nxt, w])
            i -= 1
            next
          end
          j = nn - 1
          while j >= 0
            dp[row + j] = ai == bid[j] ? dp[nxt + j + 1] + 1_u16 : Math.max(dp[nxt + j], dp[row + j + 1])
            j -= 1
          end
          i -= 1
        end
        dp
      end

      # Walk the filled table top-down, emitting Same/Del/Add with the same tie-break as
      # the classic backtrack (prefer Del on a length tie), then drain either surplus side.
      private def self.backtrack(acc : Array(DiffLine), a : Array(String), b : Array(String),
                                 aid : Array(Int32), bid : Array(Int32), dp : Slice(UInt16),
                                 p : Int32, mm : Int32, nn : Int32, w : Int32) : Nil
        i = 0
        j = 0
        while i < mm && j < nn
          if aid[i] == bid[j]
            acc << DiffLine.new(DiffKind::Same, a[p + i]); i += 1; j += 1
          elsif dp[(i + 1) * w + j] >= dp[i * w + j + 1]
            acc << DiffLine.new(DiffKind::Del, a[p + i]); i += 1
          else
            acc << DiffLine.new(DiffKind::Add, b[p + j]); j += 1
          end
        end
        while i < mm
          acc << DiffLine.new(DiffKind::Del, a[p + i]); i += 1
        end
        while j < nn
          acc << DiffLine.new(DiffKind::Add, b[p + j]); j += 1
        end
      end

      # Count of changed (added/removed) lines — for a quick summary.
      def self.change_count(diff : Array(DiffLine)) : Int32
        diff.count { |d| d.kind != DiffKind::Same }
      end
    end
  end
end
