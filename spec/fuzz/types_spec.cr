require "../spec_helper"

private alias F = Gori::Fuzz

# The number both huge-run gates judge (`gori run fuzz`'s `--force`, MCP's BUDGET_EXHAUSTED):
# what the run can put on the wire, not how many candidates it has (#1209).
describe "Fuzz.request_bound" do
  it "bounds the candidate total by a positive max_requests" do
    F.request_bound(100_000_000_i64, 2_i64).should eq(2)
    F.request_bound(5_i64, 100_i64).should eq(5)
  end

  it "lets a cap bound a run whose total is unknown" do
    F.request_bound(nil, 1_i64).should eq(1)
    F.request_bound(nil, nil).should be_nil
  end

  it "ignores a non-positive cap, as CappedBackend does" do
    F.request_bound(200_000_i64, 0_i64).should eq(200_000)
    F.request_bound(nil, -1_i64).should be_nil
  end

  it "adds the requests a request-time macro's steps put on the wire (#1350)" do
    F.request_bound(1_000_i64, nil, 1_000_i64).should eq(2_000)
    F.request_bound(1_000_i64, 1_500_i64, 1_000_i64).should eq(1_500) # the cap still wins
    F.request_bound(nil, 40_i64, 1_000_i64).should eq(40)
    F.request_bound(Int64::MAX - 1, nil, 10_i64).should eq(Int64::MAX) # saturates, never overflows
  end
end

describe "Gori::Fuzz.all_failed?" do
  it "is true only when every send failed and nothing matched or met a stop condition" do
    Gori::Fuzz.all_failed?(3_i64, 3_i64).should be_true
    Gori::Fuzz.all_failed?(3_i64, 2_i64).should be_false
    Gori::Fuzz.all_failed?(3_i64, 3_i64, matched: 1_i64).should be_false
    Gori::Fuzz.all_failed?(3_i64, 3_i64, condition_met: true).should be_false
    Gori::Fuzz.all_failed?(0_i64, 0_i64).should be_false
    Gori::Fuzz.all_failed?(nil, 1_i64).should be_false
  end
end

# How many fields of `row` its copy still has, and the names of those it does not.
private def fields_kept(row : F::Result, copy : F::Result) : {Int32, Array(String)}
  kept = 0
  lost = [] of String
  {% for ivar in F::Result.instance_vars %}
    row.@{{ ivar.name }} == copy.@{{ ivar.name }} ? (kept += 1) : (lost << {{ ivar.name.stringify }})
  {% end %}
  {kept, lost}
end

describe "Fuzz::Result#without_bytes" do
  # A hand-written copy dropped `bounded` and `stop_hit` in one place and `sent_at_us` in another:
  # an event stream gori stopped reading was then blamed on the origin.
  it "drops the four byte fields and carries every other one" do
    row = F::Result.new(7_i64, ["p"], 1, 200, 10_i64, 2, 3, 4_i64, nil, true, true, "x",
      Bytes[1], Bytes[2], Bytes[3], true, "chain", 7, "denied", true, 2, Bytes[4],
      ws_close_code: 1008, ws_frames_in: 5, stop_hit: true, shape: 9_i64, extracts: ["x"] of String?,
      extractors: [] of F::Extractor, bounded: "events", group: 3_i64)
    row.sent_at_us = 11_i64
    row.redirects = 2
    kept, lost = fields_kept(row, row.without_bytes)
    lost.should eq(%w[head body request wire])
    kept.should be > 20
  end
end

describe "Fuzz::Result#held_bytes" do
  it "counts the row's text beside its messages" do
    row = F::Result.new(0_i64, ["pay", "load"], nil, 200, 1_i64, 1, 1, 1_i64, "err", true, false, "first",
      Bytes.new(10), Bytes.new(20), Bytes.new(30), wire: Bytes.new(40), extracts: ["first", nil, "second"] of String?)
    row.held_bytes.should eq(100 + 7 + 3 + 11)
    row.without_bytes.held_bytes.should eq(21)
    F::Result.new(0_i64, ["p"], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, "value").held_bytes.should eq(6)
  end
end

# The body is gone from a metrics-only row, so the row itself has to say what cut it.
describe "Fuzz::Matcher at the capture ceiling" do
  it "marks a body gori stopped reading, and no shorter one" do
    max = Gori::Proxy::Codec::Body::CAPTURE_READ_MAX
    {max => F::Result::CAPPED, max - 1 => nil}.each do |size, bounded|
      head = "HTTP/1.1 200 OK\r\nContent-Length: #{max + 10}\r\n\r\n".to_slice
      raw = Gori::Repeater::Result.new(head, Bytes.new(size, 'x'.ord.to_u8),
        Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64, incomplete: true)
      row = F::Matcher.new(keep_bodies: :none).build(F::Job.new(0_i64, ["p"], 0, "GET / HTTP/1.1\r\n\r\n".to_slice), raw)
      {row.incomplete?, row.bounded, row.body}.should eq({true, bounded, nil})
    end
  end
end

describe "Fuzz::Case" do
  it "folds the letters of a payload that is not valid UTF-8 and leaves its other bytes" do
    payload = String.new(Bytes['a'.ord, 0xff, 0xc3, 'B'.ord, 0xe2, 0x82])
    F::Case.new(:upper).apply(payload).to_slice.should eq(Bytes['A'.ord, 0xff, 0xc3, 'B'.ord, 0xe2, 0x82])
    F::Case.new(:lower).apply(payload).to_slice.should eq(Bytes['a'.ord, 0xff, 0xc3, 'b'.ord, 0xe2, 0x82])
    F::Case.new(:upper).apply("é\u{df}x").should eq("É\u{df}x".upcase)
  end
end

describe "Fuzz::SetSpec#display" do
  it "reads no more of a list than the row shows" do
    set = F::SetSpec.list(["one", "two", "é" * 10])
    set.display.should eq("one,two,#{"é" * 10}")
    set.display(4)[0, 4].should eq("one,")
    long = F::SetSpec.list(Array.new(50_000) { |i| "value#{i}" })
    long.display(80).size.should be < 400
    long.display(80)[0, 80].should eq(long.display[0, 80])
  end
end
