require "../spec_helper"

private alias F = Gori::Fuzz

private def row(index : Int32, us : Int64, *, status : Int32? = 200, error : String? = nil,
                timed_out : Bool = false) : F::Result
  F::Result.new(index.to_i64, ["p#{index}"], 0, status, 1_i64, 1, 1, us, error, false, false, nil,
    timed_out: timed_out)
end

private def timing(durations_ms : Enumerable(Int32)) : F::Timing
  t = F::Timing.new
  durations_ms.each_with_index { |ms, i| t.add(row(i, ms * 1000_i64)) }
  t
end

describe Gori::Fuzz::Timing do
  it "names the one slow row, with the run's median" do
    s = timing([40, 41, 25_000, 39, 40, 42]).outlier.not_nil!
    {s.index, s.payloads, s.duration_us, s.timed_out}.should eq({2_i64, ["p2"], 25_000_000_i64, false})
    s.median_us.should be_close(40_000, 1_300)
  end

  it "says nothing about a noisy run, a uniformly slow one, or a small one" do
    timing([40, 900, 60, 300, 45, 700, 1_000]).outlier.should be_nil  # under a second over the median
    timing([3_000, 3_100, 9_000, 3_050, 2_900]).outlier.should be_nil # slow, but only 3x
    timing([40, 40, 40, 25_000]).outlier.should be_nil                # four rows
    timing([25_000, 25_000, 25_000, 40, 40]).outlier.should be_nil    # slow is this run's normal
    F::Timing.new.outlier.should be_nil
  end

  it "counts a timed-out send, and leaves out one that never got to wait" do
    t = timing([40, 40, 40, 40])
    t.add(row(4, 10_000_000_i64, status: nil, error: "read timed out", timed_out: true))
    t.outlier.not_nil!.timed_out.should be_true

    refused = F::Timing.new
    20.times { |i| refused.add(row(i, 50_i64, status: nil, error: "connection refused")) }
    refused.add(row(20, 5_000_000_i64))
    {refused.rows, refused.outlier}.should eq({1_i64, nil})
  end

  it "does not depend on the order rows arrive in" do
    rows = [row(0, 40_000_i64), row(1, 9_000_000_i64), row(2, 41_000_i64), row(3, 9_000_000_i64),
            row(4, 40_000_i64), row(5, 42_000_i64)]
    picked = [rows, rows.reverse].map do |order|
      t = F::Timing.new
      order.each { |r| t.add(r) }
      t.outlier
    end
    picked[0].not_nil!.index.should eq(1)
    picked[0].should eq(picked[1])
  end

  it "keeps the median within a bucket's width, at any scale" do
    [1_i64, 31_i64, 32_i64, 999_i64, 65_537_i64, 12_345_678_i64].each do |us|
      t = F::Timing.new
      5.times { |i| t.add(row(i, us + i * us // 100)) }
      t.add(row(9, 1_i64 << 45))
      t.outlier.not_nil!.median_us.should be_close(us + us // 50, us // 20 + 2)
    end
  end
end
