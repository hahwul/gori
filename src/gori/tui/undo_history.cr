module Gori::Tui::UndoHistory
  MAX_STEPS = 100
  MAX_BYTES = 16_i64 * 1024 * 1024

  # A single long line can cost as much as a whole document per edit.
  # Always keep the newest step, even for a cut larger than the budget.
  # Sum cached weights over at most 101 entries so a pop, reset or folded
  # change cannot leave a separate running total out of sync.
  def self.trim(steps : Array(T)) : Nil forall T
    return if steps.size <= 1
    bytes = steps.sum(&.retained_bytes)
    while steps.size > 1 && (steps.size > MAX_STEPS || bytes > MAX_BYTES)
      bytes -= steps.shift.retained_bytes
    end
  end
end
