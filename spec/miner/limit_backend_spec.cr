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

private def mine(backend : F::Backend, names : Array(String)) : {Array(M::Finding), M::Progress?, M::Engine}
  c = M::Config.new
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
    c.retry_pause = 30.seconds
    limiter = M::LimitBackend.new(inner, c)
    limiter.send("GET / HTTP/1.1\r\n\r\n".to_slice).error.should eq("rate limited (HTTP 429)")
    limiter.stopped = -> { true }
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
