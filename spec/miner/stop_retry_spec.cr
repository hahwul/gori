require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A backend that answers OK for `ok_sends` and then errors forever, stopping the engine on
# the first error and counting every send that arrives after the stop. A retry is a NEW
# request, so that count is what a `mine_stop` / ^X costs the target.
private class StopRetryBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter after_stop : Int32 = 0
  property engine : M::Engine?

  def initialize(@origin : F::Origin, @ok_sends : Int32)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    send(bytes, nil)
  end

  def send(bytes : Bytes, verbatim : Array({Int32, Int32})?) : Gori::Repeater::Result
    @sent += 1
    @after_stop += 1 if @engine.try(&.stopped?)
    return ok if @sent <= @ok_sends
    @engine.try(&.stop)
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection refused")
  end

  private def ok : Gori::Repeater::Result
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head)
    Gori::Repeater::Result.new(head, body.to_slice, resp, 1000_i64)
  end
end

# Errors on every send, and counts them.
private class DeadBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection refused")
  end
end

# Every send finds its parked connection closed, so each goes out twice when the cap lets it.
private class StaleBackend < F::Backend
  getter origin : F::Origin = F::Origin.new("http", "t.test", 80)
  getter times = [] of Time::Instant
  getter refusals = 0
  @veto : Proc(String?, String?)? = nil

  def resend_veto=(veto : Proc(String?, String?)) : Nil
    @veto = veto
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @times << Time.instant
    if @veto.try(&.call(nil))
      @refusals += 1 # the probe keeps the failure its first copy got
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection closed before a response")
    end
    @times << Time.instant
    head = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, "page".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private RAW = "GET /s?q=hi HTTP/1.1\r\nHost: t.test\r\n\r\n"

describe "a stop ends the miner's retry chain" do
  it "puts nothing more on the wire once the engine is stopped" do
    cfg = M::Config.new(locations: [M::Location::Query], concurrency: 1,
      stability_rounds: 1, confirm_rounds: 1, retries: 5, retry_pause: 1.millisecond)
    plan = M::Plan.build(M::PlanOptions.new(RAW, target: "http://t.test:80", config: cfg),
      ungated_outbound)
    backend = StopRetryBackend.new(F::Origin.new("http", "t.test", 80), 4)
    engine = M::Engine.new(plan.request, false, plan.names, backend, cfg)
    backend.engine = engine
    engine.run { |_| }
    backend.after_stop.should eq(0)
  end

  # A pause can be minutes (`--retry-pause`), and one unsliced sleep held a stopped run
  # "running" for all of it.
  it "does not sit out a long retry pause once the engine is stopped" do
    cfg = M::Config.new(locations: [M::Location::Query], concurrency: 1,
      stability_rounds: 1, confirm_rounds: 1, retries: 5, retry_pause: 1.minute)
    engine = M::Engine.new(RAW.to_slice, false, ["a"], DeadBackend.new(F::Origin.new("http", "t.test", 80)), cfg)
    spawn { sleep 5.milliseconds; engine.stop }
    began = Time.instant
    engine.run { |_| }
    (Time.instant - began).should be < 10.seconds
  end

  # The calibration wave's own chain, whose stop check ran only BEFORE the pause: a stop that
  # arrived DURING `retry_pause` — the window a 500 ms default makes the likely one — bought
  # one more real request. The predicate answers false once, then true, which is that arrival.
  it "does not spend another calibration request on a stop that lands during the pause" do
    cfg = M::Config.new(locations: [] of M::Location, stability_rounds: 1,
      retries: 5, retry_pause: 1.millisecond)
    backend = DeadBackend.new(F::Origin.new("http", "t.test", 80))
    # The predicate is asked once before the send too (`calibrate` skips a round that is
    # already stopped), so the third ask is the one that lands inside `retry_pause`.
    asked = 0
    stopped = -> { asked += 1; asked > 2 }
    M::Baseline.new(backend, RAW.to_slice, cfg, stopped).calibrate([] of M::Location)
    backend.sent.should eq(1)
  end
end

describe "a miner's probe sent again on a fresh connection" do
  # It went out at once, so a run held to 20 a second sent 40.
  it "takes a rate slot of its own, and one request of the cap" do
    stale = StaleBackend.new
    cfg = M::Config.new(locations: [M::Location::Query], concurrency: 1, retries: 0, rps: 20.0, max_requests: 6_i64)
    M::Engine.new(RAW.to_slice, false, %w[a b c], stale, cfg).run { }
    stale.times.size.should eq(6)
    (stale.times.last - stale.times.first).should be >= 220.milliseconds # five gaps of 50 ms
  end

  it "is not sent, nor counted, once the run is stopped in that wait" do
    stale = StaleBackend.new
    cfg = M::Config.new(locations: [M::Location::Query], concurrency: 1, retries: 1, retry_pause: 5.seconds, rps: 0.1)
    engine = M::Engine.new(RAW.to_slice, false, %w[a b c], stale, cfg)
    spawn { sleep 50.milliseconds; engine.stop }
    done = nil.as(M::DoneEvent?)
    began = Time.instant
    engine.run { |ev| done = ev if ev.is_a?(M::DoneEvent) }
    (Time.instant - began).should be < 3.seconds
    stale.times.size.should eq(1)
    stale.refusals.should eq(1)
    done.should_not(be_nil).progress.sent.should eq(1)
  end
end
