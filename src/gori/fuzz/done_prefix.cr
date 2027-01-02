module Gori::Fuzz
  # How many payload indices from 0 have all completed. Results land as they finish, out of index
  # order, so while a run is live a row can still arrive below one already paged. Below this mark
  # none can, so a live run is paged by offset up to here only.
  class DonePrefix
    getter value = 0_i64
    # Completed indices past the mark: about the concurrency window. A result the engine loses (a
    # worker that raised) stalls the mark, and this set grows by every later index.
    @ahead = Set(Int64).new

    def note(index : Int64) : Nil
      return if index < @value
      @ahead << index
      while @ahead.delete(@value)
        @value += 1
      end
    end

    # Let the set go once nothing reads the mark any more. Reassigned, not `clear`ed:
    # `Hash#clear` keeps its buckets.
    def release : Nil
      @ahead = Set(Int64).new
    end
  end
end
