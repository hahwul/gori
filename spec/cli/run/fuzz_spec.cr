require "../../spec_helper"

module Gori::CLI::Run
  def self.stdin_wordlist_for_spec(io : IO) : Fuzz::PayloadSource
    stdin_wordlist(false, io)
  end
end

# `fuzz -w -` looked for a file named `-` ("wordlist not found: -"), while `import --har -`,
# `wordlist save --from -` and `sequence --tokens -` all read stdin. One line per payload, the
# line ending dropped as a wordlist file's `LineIterator` drops it.
describe "gori run fuzz -w -" do
  it "reads the payload list from stdin" do
    src = Gori::CLI::Run.stdin_wordlist_for_spec(IO::Memory.new("a\nadmin\r\nmissing\n"))
    it = src.open_iterator
    got = [] of String
    while v = it.next_value
      got << v
    end
    got.should eq(["a", "admin", "missing"])
  end
end

describe "gori run fuzz — a --request with no --target" do
  it "quotes the Host header with both schemes instead of guessing one" do
    msg = Gori::CLI::Run.fuzz_no_target_message("GET /x HTTP/1.1\r\nHost: 127.0.0.1:19501\r\n\r\n")
    msg.should contain("--target http://127.0.0.1:19501 or --target https://127.0.0.1:19501")
    Gori::CLI::Run.fuzz_no_target_message("GET /x HTTP/1.1\r\n\r\n").should eq("--target is required for --request/stdin")
  end
end

describe "gori run fuzz — a streak of one error in text mode" do
  it "prints the first rows of a streak, counts the rest, and prints a different error" do
    io = IO::Memory.new
    fold = Gori::CLI::Run::FuzzErrorFold.new(io)
    row = ->(i : Int32, err : String?) do
      Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, err ? nil : 200, 1_i64, 1, 1, 1_i64, err, false, false, nil)
    end
    folded = (0...6).map { |i| fold.fold?(row.call(i, "connect failed: refused")) }
    folded.should eq([false, false, false, true, true, true])
    fold.fold?(row.call(6, "TLS handshake failed")).should be_false
    io.to_s.should eq("… 3 more rows with the same error: connect failed: refused\n")
    fold.fold?(row.call(7, nil)).should be_false
    fold.flush
    io.to_s.lines.size.should eq(1)
  end
end

describe "gori run fuzz — a run with no match rule ends with its rarest shapes" do
  res = ->(i : Int32, status : Int32?, shape : Int64, err : String?) do
    Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, status, 10_i64 + (status || 0), 1, 1, 1_i64, err,
      err.nil?, false, nil, shape: shape)
  end

  it "names the missing rule and lists the rare shape first" do
    shapes = Gori::Fuzz::Clusters.new
    6.times { |i| shapes.add(res.call(i, 404, 0x404_i64, nil)) }
    shapes.add(res.call(6, 200, 0x200_i64, nil))
    io = IO::Memory.new
    Gori::CLI::Run.note_fuzz_shapes(shapes, Gori::Fuzz::Progress.new(7_i64, 7_i64, 7_i64, 0_i64), io)
    lines = io.to_s.lines
    lines[0].should start_with("no match/filter rule")
    lines[1].should start_with("rarest response shapes (2 of 2;")
    lines[2].should contain("#6 p6")
    lines[3].should contain("×6")
  end

  it "skips the shape list for a single shape, and says nothing when every send failed" do
    one = Gori::Fuzz::Clusters.new
    one.add(res.call(0, 200, 0x200_i64, nil))
    io = IO::Memory.new
    Gori::CLI::Run.note_fuzz_shapes(one, Gori::Fuzz::Progress.new(1_i64, 1_i64, 1_i64, 0_i64), io)
    io.to_s.lines.size.should eq(1)
    dead = IO::Memory.new
    Gori::CLI::Run.note_fuzz_shapes(one, Gori::Fuzz::Progress.new(3_i64, 3_i64, 0_i64, 3_i64, failed: 3_i64), dead)
    dead.to_s.should eq("")
  end
end

describe "gori run fuzz — the slowest row" do
  slow = ->(payload : String, timed_out : Bool) do
    Gori::CLI::Run.fuzz_slowest_line(Gori::Fuzz::SlowRow.new(12_i64, [payload], 25_000_000_i64, 40_000_i64, timed_out))
  end

  it "is one line: index, time, median, payload" do
    slow.call("1 AND SLEEP(25)", false).should eq("slowest: #12 25.0s (median 40.0ms), payload 1 AND SLEEP(25)")
    slow.call("x", true).should eq("slowest: #12 timed out after 25.0s (median 40.0ms), payload x")
    slow.call("", false).should eq("slowest: #12 25.0s (median 40.0ms)")
  end

  it "stays one short line whatever the payload holds" do
    slow.call("a\r\nb\e[2J", false).should_not match(/[\r\n\e]/)
    slow.call("A" * 5000, false).size.should be < 140
  end
end
