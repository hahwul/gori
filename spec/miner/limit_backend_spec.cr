require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# 429 for every request numbered in `limited`; otherwise a stable page that grows when the
# hidden `secret` query parameter is present.
private class LimiterBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @limited : Range(Int32, Int32), @secret : String? = nil,
                 @retry_after : String = "Retry-After: 0\r\n")
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    return result(429, "slow down", @retry_after) if @limited.includes?(@sent)
    line = String.new(bytes).lines.first? || ""
    hit = (s = @secret) && line.includes?("#{s}=")
    result(200, hit ? "BASELINE BODY CONTENT #{"X" * 40}" : "BASELINE BODY CONTENT")
  end

  private def result(code : Int32, body : String, extra : String = "") : Gori::Repeater::Result
    head = "HTTP/1.1 #{code} X\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# Lets `burst` requests through in every `window`, as a gateway in front of an API does, and
# answers the rest 429 with no `Retry-After`.
private class WindowBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @burst : Int32, @window : Time::Span)
    @opened = Time.instant
    @taken = 0
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    if Time.instant - @opened > @window
      @opened = Time.instant
      @taken = 0
    end
    @taken += 1
    code = @taken > @burst ? 429 : 200
    sleep 100.microseconds # the answer takes a moment, so every worker has one out
    head = "HTTP/1.1 #{code} X\r\nContent-Length: 2\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, "ok".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 100_i64)
  end
end

# 429 for every request that carries `name`, and a stable page for the rest.
private class NameLimiterBackend < F::Backend
  getter origin : F::Origin
  getter refused : Int32 = 0

  def initialize(@origin : F::Origin, @name : String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    limited = String.new(bytes).includes?("#{@name}=")
    @refused += 1 if limited
    head = "HTTP/1.1 #{limited ? 429 : 200} X\r\nContent-Length: 2\r\n\r\n".to_slice
    Fiber.yield
    Gori::Repeater::Result.new(head, "ok".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 100_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String)) : {Array(M::Finding), M::Progress?, M::Engine}
  c = M::Config.new
  c.values = [] of String
  c.concurrency = 2
  c.stability_rounds = 2
  c.retry_pause = 1.millisecond
  base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
  findings = [] of M::Finding
  done = nil.as(M::Progress?)
  engine.run do |ev|
    findings << ev.finding if ev.is_a?(M::FindingEvent)
    done = ev.progress if ev.is_a?(M::DoneEvent)
  end
  {findings, done, engine}
end

describe Gori::Miner::LimitBackend do
  origin = F::Origin.new("http", "h", 80)

  it "answers a rate-limited response as an error and passes any other through" do
    limiter = M::LimitBackend.new(LimiterBackend.new(origin, 2..2), M::Config.new)
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should be_nil
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should eq("rate limited (HTTP 429)")
  end

  it "sends nothing once a stop ends the back-off wait" do
    # No Retry-After, so the wait is `retry_pause`: long enough that only the stop can end it.
    inner = LimiterBackend.new(origin, 1..1, retry_after: "")
    c = M::Config.new
    c.values = [] of String
    c.retry_pause = 30.seconds
    limiter = M::LimitBackend.new(inner, c)
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should eq("rate limited (HTTP 429)")
    limiter.gate.stopped = -> { true }
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should eq(M::LimitBackend::STOPPED_ERROR)
    inner.sent.should eq(1)
  end

  # Nothing is hidden: 2 stability rounds + 1 control answer, then the limiter trips for good.
  it "reports no finding when a limiter trips mid-run" do
    findings, done, engine = mine(LimiterBackend.new(origin, 4..Int32::MAX), (1..40).map { |i| "p#{i}" })
    findings.should be_empty
    done.not_nil!.errors.should be > 0
    engine.first_error.should eq("rate limited (HTTP 429)")
    # One 40-name bucket, limited through its retry: counted for the bar, and as not tested.
    done.not_nil!.names_done.should eq(40)
    done.not_nil!.names_untested.should eq(40)
  end

  # The limiter recovers: the limited probe is re-sent, so the hidden name is still found and
  # the limiter's own status is never a finding's evidence.
  it "re-sends a limited probe and still finds the hidden parameter" do
    names = (1..40).map { |i| "p#{i}" } + ["secret"]
    findings, done, _ = mine(LimiterBackend.new(origin, 4..4, "secret"), names)
    findings.map(&.name).should eq(["secret"])
    findings.first.status.should eq(200)
    done.not_nil!.errors.should eq(0)
    done.not_nil!.names_untested.should eq(0)
  end

  # `retries` is for sends that failed. A limiter answers, and every name behind it can still be
  # tested as long as something gets through.
  it "loses no name to a limiter that keeps letting some requests through" do
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 5
    c.stability_rounds = 2
    c.retries = 0
    c.retry_pause = 2.milliseconds
    c.bucket_size[M::Location::Query] = 8
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: (1..200).map { |i| "p#{i}" },
      backend: WindowBackend.new(origin, 2, 5.milliseconds), config: c)
    done = nil.as(M::Progress?)
    notes = [] of String?
    engine.run do |ev|
      done = ev.progress if ev.is_a?(M::DoneEvent)
      notes << ev.note if ev.is_a?(M::BaselineEvent)
    end
    done.not_nil!.names_done.should eq(200)
    done.not_nil!.names_untested.should eq(0)
    done.not_nil!.errors.should eq(0)
    notes.last.to_s.should contain("rate-limits this run")
  end

  it "settles near the rate the target takes instead of spending most requests on refusals" do
    inner = WindowBackend.new(origin, 2, 5.milliseconds)
    c = M::Config.new
    c.values = [] of String
    c.retry_pause = 5.milliseconds
    limiter = M::LimitBackend.new(inner, c)
    wg = WaitGroup.new(10)
    10.times do
      spawn do
        8.times { until limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.nil?; end }
        wg.done
      end
    end
    wg.wait
    # 80 answers. Ten workers released together every time would be refused eight times in ten.
    inner.sent.should be < 160
  end

  it "stops being patient after a run of back-offs with no answer, and starts over on one" do
    limiter = M::LimitBackend.new(LimiterBackend.new(origin, 1..Gori::LimitGate::PATIENCE), M::Config.new(retry_pause: 1.millisecond))
    patient = (1..Gori::LimitGate::PATIENCE).map do
      limiter.patient?(limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error, 0)
    end
    patient.should eq([true] * (Gori::LimitGate::PATIENCE - 1) + [false])
    limiter.patient?("connection reset", 0).should be_false
  end

  it "counts the workers turned away together as one back-off" do
    limiter = M::LimitBackend.new(WindowBackend.new(origin, 0, 1.hour), M::Config.new)
    errors = Channel(String?).new(10)
    10.times { spawn { errors.send(limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error) } }
    10.times { limiter.patient?(errors.receive, 0).should be_true }
  end

  # A gateway that turns away one NAME: the rest of the run is answered, so the run as a whole
  # never looks locked out, and only the bucket that carries the name is given up on.
  it "gives up on a probe that is turned away every time while others are answered" do
    inner = NameLimiterBackend.new(origin, "p7")
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    c.retries = 0
    c.retry_pause = 1.millisecond
    c.bucket_size[M::Location::Query] = 4
    done = nil.as(M::Progress?)
    M::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
      names: (1..400).map { |i| "p#{i}" }, backend: inner, config: c).run do |ev|
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    inner.refused.should be <= Gori::LimitGate::REFUSALS + 1
    done.not_nil!.names_untested.should eq(4)
  end

  # Every worker the back-off held took its rate slot before the wait.
  it "takes a new rate slot after a back-off it was held by" do
    limiter = M::LimitBackend.new(LimiterBackend.new(origin, 1..1, retry_after: ""), M::Config.new(retry_pause: 1.millisecond))
    slots = 0
    limiter.gate.slot = -> { slots += 1; true }
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should_not be_nil
    slots.should eq(0)
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should be_nil
    slots.should eq(1)
  end

  # A limiter counting in fractions of a second rounds its hint down to nothing.
  it "waits, and takes a rate slot, when the answer asks for no wait at all" do
    limiter = M::LimitBackend.new(LimiterBackend.new(origin, 1..1), M::Config.new(retry_pause: 20.milliseconds))
    slots = 0
    limiter.gate.slot = -> { slots += 1; true }
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice)
    began = Time.instant
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should be_nil
    (Time.instant - began).should be >= 15.milliseconds
    slots.should eq(1)
  end

  # The one name showed signal in its bucket, then the limiter took every confirm round.
  it "counts a candidate whose confirmation was never answered as untested" do
    findings, done, _ = mine(LimiterBackend.new(origin, 5..Int32::MAX, "secret"), ["secret"])
    findings.should be_empty
    done.not_nil!.names_done.should eq(1)
    done.not_nil!.names_untested.should eq(1)
  end

  # The cap is spent by the bucket probe that nominated the name: no confirm round is sent, so
  # the name is neither tested nor a failure — the bar is left short, as for any budget end.
  it "leaves a candidate the cap kept from being confirmed unmarked" do
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    c.max_requests = 4_i64
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: ["secret"],
      backend: LimiterBackend.new(origin, 99..99, "secret"), config: c)
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    engine.run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    done.not_nil!.names_done.should eq(0)
    done.not_nil!.names_untested.should eq(0)
  end
end
