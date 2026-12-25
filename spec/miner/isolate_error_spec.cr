require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# Answers a stable page, except that a request carrying any `fatal` query name gets no answer
# at all — and, once `dead_after` requests have been seen, neither does anything else.
private class NoAnswerBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @fatal : Array(String) = [] of String,
                 @dead_after : Int32 = Int32::MAX, @fail_at : Set(Int32) = Set(Int32).new,
                 @every_other_after : Int32 = Int32::MAX, @max_params : Int32 = Int32::MAX)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    raise "runaway: #{@sent} sends" if @sent > 500 # a loop fails the spec instead of hanging it
    Fiber.yield                                    # as a real send does, so two workers' failures overlap
    line = String.new(bytes).lines.first? || ""
    if line.count('=') - 1 > @max_params || @fail_at.includes?(@sent) || @sent > @dead_after || (@sent > @every_other_after && @sent.even?) || @fatal.any? { |n| line.includes?("#{n}=") }
      return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "response head read timed out")
    end
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String)) : {Array(M::Finding), M::Progress}
  c = M::Config.new
  c.values = [] of String
  c.concurrency = 2
  c.stability_rounds = 2
  c.retries = 0
  c.retry_pause = 1.millisecond
  base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
  findings = [] of M::Finding
  done = nil.as(M::Progress?)
  engine.run do |ev|
    findings << ev.finding if ev.is_a?(M::FindingEvent)
    done = ev.progress if ev.is_a?(M::DoneEvent)
  end
  {findings, done.not_nil!}
end

describe "Gori::Miner::Engine: a bucket whose probe gets no answer" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..40).map { |i| "p#{i}" }

  it "isolates the one name that makes the request fail" do
    findings, done = mine(NoAnswerBackend.new(origin, ["boom"]), names + ["boom"])
    findings.map { |f| {f.name, f.evidence, f.confidence} }
      .should eq([{"boom", M::Evidence::Error, M::Confidence::Confirmed}])
    # Every other name was answered once its piece was re-sent without `boom`.
    done.names_done.should eq(41)
    done.names_untested.should eq(0)
    done.errors.should eq(0)
  end

  it "waits for a target that is gone, and ends the run without splitting a bucket" do
    # 2 stability rounds + 1 control answer, then the target is gone.
    backend = NoAnswerBackend.new(origin, dead_after: 3)
    c_names = (1..300).map { |i| "p#{i}" } # three buckets of 128/128/44
    findings, done = mine(backend, c_names)
    findings.should be_empty
    done.names_done.should eq(0) # the bar is left short: they were not tested
    # 3 calibration, a bucket per worker, the untouched request twice (retries are off, so a
    # failure has to repeat), and that again after each of six pauses.
    backend.sent.should eq(3 + 2 + 2 + 6)
  end

  it "isolates each of several names that fail, in different pieces or the same one" do
    findings, done = mine(NoAnswerBackend.new(origin, ["p1", "p2", "p40"]), names)
    findings.map(&.name).sort!.should eq(["p1", "p2", "p40"])
    findings.all?(&.evidence.error?).should be_true
    done.names_done.should eq(40)
    done.names_untested.should eq(0)
  end

  it "does not isolate under a request cap it would cross" do
    # 3 calibration + the bucket's probe spend the cap; the pieces are refused, not failed.
    backend = NoAnswerBackend.new(origin, ["boom"])
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    c.retries = 0
    c.max_requests = 4_i64
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: names + ["boom"], backend: backend, config: c)
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    engine.run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    backend.sent.should eq(4)
    done.not_nil!.names_done.should eq(0) # a budget-ended run leaves the bar short
    done.not_nil!.errors.should eq(0)
  end

  it "does not chase a failure that does not repeat" do
    # One request in the whole run gets no answer: the first bucket probe.
    backend = NoAnswerBackend.new(origin, fail_at: Set{4})
    findings, done = mine(backend, names)
    findings.should be_empty
    done.names_untested.should eq(0)
    done.errors.should eq(0)
    # calibration, the failed probe, the untouched request (answered: the target is there), the
    # probe's repeat, and the bucket judged once more.
    backend.sent.should eq(3 + 1 + 1 + 1 + 1)
  end

  it "ends against a target that fails every other request" do
    # A failed bucket answers on its repeat and is requeued; it fails again on its next turn.
    # Requeued once is the limit, or the run never ends.
    backend = NoAnswerBackend.new(origin, every_other_after: 3)
    findings, done = mine(backend, (1..300).map { |i| "p#{i}" })
    findings.should be_empty
    backend.sent.should be < 40
    (done.names_done).should eq(300)
  end

  # ONE bucket, one worker: its probe fails and its repeat is answered, and it fails again once
  # it is requeued. It is written off then, not isolated again.
  it "does not requeue the same bucket twice" do
    backend = NoAnswerBackend.new(origin, fail_at: Set{4, 7})
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: names, backend: backend, config: c).run do |ev|
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    # calibration, the probe, the untouched request (answered both times: the target is there),
    # the probe's repeat, the requeued probe
    backend.sent.should eq(3 + 1 + 1 + 1 + 1 + 1)
    done.not_nil!.names_untested.should eq(40)
  end

  # The target drops any request with more than two injected parameters. A bogus-name control
  # is answered, so it never looks dead — and every bucket used to walk its whole failure
  # tree. Three isolations in a row that name nothing end it for the run.
  it "stops isolating after isolations that name nothing" do
    backend = NoAnswerBackend.new(origin, max_params: 2)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.retries = 0
    c.bucket_size[M::Location::Query] = 16
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: (1..160).map { |i| "p#{i}" }, backend: backend, config: c).run do |ev|
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    # Ten buckets. Without the limit each one is isolated in full (over 300 sends in all).
    backend.sent.should be < 150
    done.not_nil!.names_done.should eq(160)
    done.not_nil!.names_untested.should be > 0
  end

  # A bucket of ONE name (the tail of a wordlist, a location mined one name at a time) that
  # gets no answer is confirmed like any isolated name, not written off.
  it "confirms a one-name bucket that makes the request fail" do
    findings, done = mine(NoAnswerBackend.new(origin, ["boom"]), ["boom"])
    findings.map { |f| {f.name, f.evidence} }.should eq([{"boom", M::Evidence::Error}])
    done.names_untested.should eq(0)
  end
end
