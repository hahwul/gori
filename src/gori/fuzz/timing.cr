module Gori::Fuzz
  # A row far slower than the run it is in: a fact about the clock, not a verdict.
  record SlowRow,
    index : Int64,
    payloads : Array(String),
    duration_us : Int64,
    median_us : Int64,
    # No answer came: the duration is how long the run waited for one.
    timed_out : Bool

  # How long a run's rows took: the slowest one, and a histogram the median is read from.
  # A fixed size however long the run is (`BUCKETS` counts and sums), so nothing is kept per row.
  class Timing
    # A row is named only when it took this much longer than the median, and this many times it,
    # in a run with enough rows for a median to mean something.
    MIN_ROWS   =             5
    MIN_GAP_US = 1_000_000_i64
    MIN_RATIO  =             5
    # Buckets per doubling of the duration: a bucket spans about 3% of its value.
    private SUB_BITS = 5
    private SUB      = 1 << SUB_BITS
    # Everything past 2^40 µs (12 days) is in the last doubling.
    private TOP_BIT = 40
    private BUCKETS = (TOP_BIT - SUB_BITS + 2) * SUB

    getter rows : Int64 = 0_i64
    @slowest : SlowRow? = nil # its median is filled in by `outlier`

    def initialize
      @counts = Slice(Int64).new(BUCKETS, 0_i64)
      @sums = Slice(Int64).new(BUCKETS, 0_i64)
    end

    # Only a row whose duration is the target's: one that was answered, or whose wait for an
    # answer timed out. A refused or reset send came back fast without being tested.
    def add(r : Result) : Nil
      return unless r.status || r.timed_out?
      us = Math.max(r.duration_us, 0_i64)
      @rows += 1
      at = bucket(us)
      @counts[at] += 1
      @sums[at] += us
      top = @slowest
      # The lowest index of equals, so the answer does not depend on arrival order.
      if top.nil? || us > top.duration_us || (us == top.duration_us && r.index < top.index)
        @slowest = SlowRow.new(r.index, r.payloads, us, 0_i64, r.timed_out? && r.status.nil?)
      end
    end

    # The slowest row when it is a clear outlier, else nil. Read after every row
    # (`Engine#snapshot`), so the histogram is walked only once a row is slow enough to matter.
    def outlier : SlowRow?
      return nil unless (top = @slowest) && @rows >= MIN_ROWS && top.duration_us >= MIN_GAP_US
      mid = median
      return nil if top.duration_us - mid < MIN_GAP_US || top.duration_us < mid * MIN_RATIO
      top.copy_with(median_us: mid)
    end

    # The mean of the bucket the middle row is in (the lower middle of an even count).
    private def median : Int64
      left = (@rows + 1) // 2
      @counts.each_with_index do |n, i|
        left -= n
        return @sums[i] // n if left <= 0
      end
      0_i64
    end

    private def bucket(us : Int64) : Int32
      return us.to_i32 if us < SUB
      top = Math.min(63 - us.leading_zeros_count, TOP_BIT)
      shift = top - SUB_BITS
      ((shift + 1) << SUB_BITS) + Math.min((us >> shift) - SUB, SUB - 1).to_i32
    end
  end
end
