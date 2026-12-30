require "./diff"

module Gori
  module Repeater
    # Maps a unified line-diff (`Repeater::Diff.lines`) into aligned side-by-side rows
    # for the Comparer's two-column view. Within each changed region the deleted
    # (A/left) lines are zipped against the added (B/right) lines so an edited line
    # shows old-on-left / new-on-right on the SAME row; surplus lines on either side
    # become left-only or right-only rows.
    module SideBySide
      enum RowKind
        Same    # unchanged — identical text in both columns
        Changed # an A line paired with a B line (edited)
        DelOnly # present only in A (left)
        AddOnly # present only in B (right)
      end

      record Row, left : String?, right : String?, kind : RowKind

      def self.rows(diff : Array(DiffLine)) : Array(Row)
        rows = Array(Row).new(diff.size)
        # Each side fills its next open slot. A pending half-row
        # already has a place in the output, even if the two kinds of
        # edit interleave. A Same row closes both runs.
        left = right = 0
        diff.each do |line|
          case line.kind
          in .same?
            rows << Row.new(line.text, line.text, RowKind::Same)
            left = right = rows.size
          in .del?
            if left < right
              rows[left] = Row.new(line.text, rows[left].right, RowKind::Changed)
            else
              rows << Row.new(line.text, nil, RowKind::DelOnly)
            end
            left += 1
          in .add?
            if right < left
              rows[right] = Row.new(rows[right].left, line.text, RowKind::Changed)
            else
              rows << Row.new(nil, line.text, RowKind::AddOnly)
            end
            right += 1
          end
        end
        rows
      end

      # Count of rows that differ — for the Comparer's summary footer.
      def self.change_count(rows : Array(Row)) : Int32
        rows.count { |r| r.kind != RowKind::Same }
      end
    end
  end
end
