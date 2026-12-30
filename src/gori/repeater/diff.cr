module Gori
  module Repeater
    enum DiffKind
      Same
      Add # present only in the new (repeater) response
      Del # present only in the original response

      # Stable spellings shared by the CLI and MCP JSON projections.
      def label : String
        case self
        in .same? then "same"
        in .add?  then "add"
        in .del?  then "del"
        end
      end
    end

    record DiffLine, kind : DiffKind, text : String

    # Minimal LCS line diff. `a` = original, `b` = new (repeater). Capped to keep
    # the O(n*m) table bounded; very long bodies are truncated (the cap is noted
    # by the caller). Good enough for response comparison this milestone.
    #
    # Two similar messages share long identical runs, so the table is kept small by
    # (1) peeling the common prefix/suffix — the bulk of the lines for a near-match —
    # down to just the changed middle, and (2) interning lines to build a bit mask of
    # matches for each distinct line. Each cell of the backtrack table costs one bit.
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

      # Stream the selected rows to the writer. In particular a capped
      # consumer can stop without materializing the rest of a long diff.
      record Projection, rows : Array(DiffLine), context : Int64? = nil, changes_only : Bool = false do
        include Enumerable(Folded)

        def each(& : Folded ->) : Nil
          if @changes_only
            @rows.each { |line| yield Folded.new(line, 0) unless line.kind.same? }
          else
            Diff.each_visible(@rows, @context) do |index, hidden|
              yield Folded.new(hidden > 0 ? nil : @rows[index], hidden)
            end
          end
        end
      end

      # Collapse the runs of unchanged lines that are more than `context` away from any
      # change. A run of ONE is left alone: the marker that replaces it is a row too, so
      # collapsing it saves nothing and only costs the reader the line's content.
      #
      # `context` is clamped to `0..diff.size` first: a context at or past the diff's length folds
      # nothing, so the ceiling is exact, and it keeps `i + context` from overflowing on a caller's
      # `--context 2147483647` (#1691).
      def self.fold(diff : Array(DiffLine), context : Int = FOLD_CONTEXT) : Array(Folded)
        Projection.new(diff, context.clamp(0, diff.size).to_i64).to_a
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
        lines_past_cap(a, b) { }
      end

      # Give the caller a chance to use a complete alternative before
      # allocating rows for a comparison it would have to discard.
      def self.lines_past_cap(a : Array(String), b : Array(String), &) : {Array(DiffLine), Bool}
        return {lines(a, b), false} unless truncated?(a, b)
        p, s = common_ends(a, b, a.size, b.size)
        if p == a.size && p == b.size
          return {Array(DiffLine).new(p) { |k| DiffLine.new(DiffKind::Same, a[k]) }, false}
        end
        cut = a.size - p - s > MAX_LINES || b.size - p - s > MAX_LINES
        if cut
          yield
          # The capped window peels its own ends. It can look ahead
          # LINES_READ lines at most, even for a very large document.
          return {lines(a, b), true} if p == 0
          middle = lines(a[p, LINES_READ], b[p, LINES_READ])
          acc = Array(DiffLine).new(p + middle.size)
          p.times { |k| acc << DiffLine.new(DiffKind::Same, a[k]) }
          acc.concat(middle)
        else
          # Both equal ends have already been peeled. Build directly
          # in the final buffer, even when only a single line changed.
          ma = a.size - p - s
          mb = b.size - p - s
          acc = Array(DiffLine).new(a.size + mb)
          p.times { |k| acc << DiffLine.new(DiffKind::Same, a[k]) }
          emit_middle(acc, a, b, p, ma, mb)
          s.times { |k| acc << DiffLine.new(DiffKind::Same, a[a.size - s + k]) }
        end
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
        if mm == 1 && nn > 1
          return if emit_single?(acc, b, a[p], p, nn, DiffKind::Add)
        elsif nn == 1 && mm > 1
          return if emit_single?(acc, a, b[p], p, mm, DiffKind::Del)
        elsif mm > 1 && nn > 1
          # Only ids on B need a mask. All lines missing from B can
          # share a sentinel on A, including the disjoint case below.
          ids = Hash(String, Int32).new(initial_capacity: nn)
          bid = Array.new(nn) { |j| ids.put_if_absent(b[p + j]) { ids.size } }
          aid = Array.new(mm) { |i| ids[a[p + i]]? || -1 }
          if aid.any? { |id| id >= 0 }
            w = (mm + 63) // 64
            backtrack(acc, a, b, aid, bid, lcs_table(aid, bid, ids.size, w), p, mm, nn, w)
            return
          end
        end

        # Empty, a single replacement, or no shared line. The tie rule
        # always emits all deletions before additions in a disjoint middle.
        mm.times { |i| acc << DiffLine.new(DiffKind::Del, a[p + i]) }
        nn.times { |j| acc << DiffLine.new(DiffKind::Add, b[p + j]) }
      end

      # Only one possible match. Take the first occurrence, as the
      # backtrack would, and use the A line for Same in either direction.
      private def self.emit_single?(acc : Array(DiffLine), many : Array(String), single : String,
                                    p : Int32, length : Int32, kind : DiffKind) : Bool
        at = (0...length).find { |k| many[p + k] == single } || return false
        length.times do |k|
          if k == at
            acc << DiffLine.new(DiffKind::Same, kind.add? ? single : many[p + k])
          else
            acc << DiffLine.new(kind, many[p + k])
          end
        end
        true
      end

      # Each column for B[j..] stores the *difference* between consecutive
      # suffix lengths down A. A set bit means L(i,j) == L(i+1,j), a clear
      # bit means it grew by one. The last A line is the low bit. This gives
      # the backtrack its tie decision directly, without counting set bits.
      private def self.lcs_table(aid : Array(Int32), bid : Array(Int32),
                                 distinct : Int32, w : Int32) : Slice(UInt64)
        masks = Slice(UInt64).new(distinct * w, 0_u64)
        aid.each_with_index do |id, i|
          next if id < 0
          bit = aid.size - 1 - i
          masks[id * w + bit // 64] |= 1_u64 << (bit % 64)
        end

        # The empty suffix of B has length zero everywhere. For each new
        # B line, add the matching set bits to the previous column. A match
        # starts a carry through the plateau up to the next increase in
        # length. Unmatched set bits stay set. Carry crosses word boundaries
        # but never columns (bit-parallel LCS, Crochemore et al.).
        table = Slice(UInt64).new((bid.size + 1) * w)
        table[bid.size * w, w].fill(UInt64::MAX)
        (bid.size - 1).downto(0) do |j|
          base = j * w
          mask = bid[j] * w
          carry = 0_u128
          w.times do |k|
            prev = table[base + w + k]
            match = masks[mask + k]
            sum = prev.to_u128 &+ (prev & match) &+ carry
            table[base + k] = sum.to_u64! | (prev & ~match)
            carry = sum >> 64
          end
        end
        table
      end

      # Walk the filled table top-down, emitting Same/Del/Add with the same tie-break as
      # the classic backtrack (prefer Del on a length tie), then drain either surplus side.
      private def self.backtrack(acc : Array(DiffLine), a : Array(String), b : Array(String),
                                 aid : Array(Int32), bid : Array(Int32), dp : Slice(UInt64),
                                 p : Int32, mm : Int32, nn : Int32, w : Int32) : Nil
        i = 0
        j = 0
        while i < mm && j < nn
          bit = mm - 1 - i
          if aid[i] == bid[j]
            acc << DiffLine.new(DiffKind::Same, a[p + i]); i += 1; j += 1
          elsif dp[j * w + bit // 64].bit(bit % 64) == 1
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
