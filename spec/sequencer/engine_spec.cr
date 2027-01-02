require "../spec_helper"

private alias Q = Gori::Sequencer
private alias F = Gori::Fuzz

# A backend that issues an incrementing session cookie each send (a sequential-token
# server) so a collection over it is both extractable and detectably weak. `latency`
# simulates real network round-trip time with a `sleep` — a fiber yield point that lets
# the dispatcher fiber race ahead of completions, exactly like a real socket read would.
# A near-instantaneous fake backend (the old default here) never yields between dispatch
# and completion often enough to expose that race, which is why this spec didn't catch
# the live-collection overshoot bug (see engine.cr's dispatch loop comment).
private class CounterCookieBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @start : Int32 = 1000, @latency : Time::Span = 2.milliseconds)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    sleep @latency
    n = @start + @sent
    @sent += 1
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=#{n}; Path=/\r\nContent-Length: 2\r\n\r\n"
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice, resp, 500_i64)
  end
end

private class BlockedBackend < F::Backend
  getter origin : F::Origin
  getter calls : Int32 = 0

  def initialize(@origin : F::Origin, @reason : String)
  end

  # The shape Outbound-gated senders return: no head, no response, the reason in `error`.
  def send(bytes : Bytes) : Gori::Repeater::Result
    @calls += 1
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, @reason)
  end
end

private def run_blocked(reason : String) : {Q::DoneEvent, Int32}
  backend = BlockedBackend.new(F::Origin.new("http", "h", 80), reason)
  config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 2, concurrency: 1,
    retries: 2, retry_pause: 1.millisecond)
  req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  done = nil.as(Q::DoneEvent?)
  Q::Engine.new(req, http2: false, backend: backend, config: config).run do |ev|
    done = ev if ev.is_a?(Q::DoneEvent)
  end
  {done.not_nil!, backend.calls}
end

# Extracts a token on some sends and MISSES on the rest — the shape neither
# `CounterCookieBackend` (never misses) nor a wrong descriptor (always misses) can produce,
# and the only one that exercises the dispatcher's projection SHRINKING again after it has
# already reached the goal. `latency` is a real `sleep`, i.e. a fiber yield point, for the
# reason CounterCookieBackend carries one.
private class HalfMissBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @hit_every : Int32 = 2, @latency : Time::Span = 1.millisecond)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    sleep @latency
    n = @sent
    @sent += 1
    head = if n % @hit_every == 0
             "HTTP/1.1 200 OK\r\nSet-Cookie: SID=#{1000 + n}; Path=/\r\nContent-Length: 2\r\n\r\n"
           else
             "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n"
           end
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice, resp, 500_i64)
  end
end

# An origin that DELETES the session on every reply: `Set-Cookie: SID=` with no value is
# what a logout / stale-session response carries, and it is a real `Set-Cookie` for the
# named cookie — so the descriptor MATCHES and hands back "".
private class EmptyCookieBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=; Max-Age=0; Path=/\r\nContent-Length: 2\r\n\r\n"
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice, resp, 500_i64)
  end
end

# Fails every send with a TRANSIENT error, so `send_with_retries` runs its full chain.
private class RefusedBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter times = [] of Time::Instant

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    @times << Time.instant
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection refused")
  end
end

# Raises out of `send` — the shape `Engine#run_job`'s rescue exists for. A raised sample is
# counted in `@errors` and produces NO event at all (`process_one` never returns, so neither
# `SampleEvent` nor `emit_progress` runs), which is why a consumer must read the engine's own
# counter rather than the last `ProgressEvent` it happened to receive.
private class RaisingBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    raise IO::Error.new("socket exploded")
  end
end

# Reports one `extra_requests` per call — a keep-alive `ConnPool` stale re-send, which is a
# whole request on the wire INSIDE one `send` call (`Fuzz::Backend#extra_requests`).
private class PoolRetryBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin)
  end

  def extra_requests : Int64
    @sent.to_i64
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=#{"%08x" % (@sent &* 7919)}; Path=/\r\nContent-Length: 2\r\n\r\n"
    resp = Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice)
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice, resp, 100_i64)
  end
end

# Every send finds its parked connection closed, so each goes out twice when the cap lets it.
private class StaleBackend < F::Backend
  getter origin : F::Origin = F::Origin.new("http", "h", 80)
  getter times = [] of Time::Instant
  getter refusals = 0
  @veto : Proc(String?, String?)? = nil

  def resend_veto=(veto : Proc(String?, String?)) : Nil
    @veto = veto
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @times << Time.instant
    if @veto.try(&.call(nil))
      @refusals += 1 # the sample keeps the failure its first copy got
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection closed before a response")
    end
    @times << Time.instant
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=#{1000 + @times.size}; Path=/\r\nContent-Length: 2\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, "ok".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

# Issues one token; every later send is stopped while it waits for the project budget, and
# comes back the way `Outbound#admit` answers it.
private class BudgetStopBackend < F::Backend
  getter origin : F::Origin
  property engine : Q::Engine?
  @calls = 0

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @calls += 1
    if @calls > 1
      @engine.try(&.stop)
      return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, Gori::Outbound::BUDGET_STOPPED_ERROR)
    end
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=1000; Path=/\r\nContent-Length: 2\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice), 100_i64)
  end
end

# The origin answered (a token included) and then the read failed: a DELIVERED errored result.
private class DeliveredErrorBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=#{1000 + @sent}; Path=/\r\nContent-Length: 10\r\n\r\n"
    Gori::Repeater::Result.new(head.to_slice, "ok".to_slice,
      Gori::Proxy::Codec::Http1.parse_response_head(head.to_slice), 100_i64,
      "upstream closed before the body finished", true, delivered: true)
  end
end

private def collect_done(engine : Q::Engine) : Q::DoneEvent
  done = nil.as(Q::DoneEvent?)
  engine.run { |ev| done = ev if ev.is_a?(Q::DoneEvent) }
  done.not_nil!
end

private def drain(engine : Q::Engine) : Array(Q::Sample)
  samples = [] of Q::Sample
  engine.run { |ev| samples << ev.sample if ev.is_a?(Q::SampleEvent) }
  samples
end

describe Gori::Sequencer::Engine do
  it "collects exactly the goal count of tokens in live-replay mode, no overshoot" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay,
      token_loc: Q::TokenLoc.cookie("SID"), goal: 25, concurrency: 1, retries: 0)
    req = "GET /login HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    samples = drain(Q::Engine.new(req, http2: false, backend: backend, config: config))

    # The dispatch loop stops handing out jobs once enough are already IN FLIGHT to
    # reach the goal (not only once they've fully round-tripped), so — with a backend
    # that never misses extraction — the count lands EXACTLY on the goal. This backend
    # has non-zero `latency` (a real `sleep`, i.e. a fiber yield point) specifically so
    # this spec exercises the same dispatcher/worker race that only manifested against
    # real network latency; a near-instant fake backend does not reliably yield between
    # dispatch and completion and would let a regression here slip back in unnoticed.
    samples.size.should eq(25)
    samples.all? { |s| s.token }.should be_true
    Q::Stats.analyze(samples.compact_map(&.token)).sequential.should be_true
  end

  it "collects exactly the goal count at concurrency > 1, no overshoot" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay,
      token_loc: Q::TokenLoc.cookie("SID"), goal: 40, concurrency: 5, retries: 0)
    req = "GET /login HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    samples = drain(Q::Engine.new(req, http2: false, backend: backend, config: config))

    samples.size.should eq(40)
    samples.all? { |s| s.token }.should be_true
  end

  it "terminates via the max-sends cap when the descriptor never matches" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay,
      token_loc: Q::TokenLoc.cookie("NOPE"), goal: 100, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    samples = drain(Q::Engine.new(req, http2: false, backend: backend, config: config))

    samples.none?(&.token).should be_true
    backend.sent.should eq(config.max_sends) # goal never met → stops exactly at the cap (goal*2)
  end

  # The goal counts tokens and not their size, so a location that takes in whole pages held
  # every one of them until memory ran out.
  it "stops with a reason once the tokens add up to the byte ceiling" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"),
      goal: 100, concurrency: 1, retries: 0)
    config.token_bytes_max = 10_i64 # three 4-byte tokens
    events = [] of Q::Event
    Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend,
      config: config).run { |ev| events << ev }
    events.count(&.is_a?(Q::SampleEvent)).should be_close(3, 2)
    events.select(Q::ErrorEvent).map(&.message).join.should contain "token location"
    events.last.should be_a(Q::DoneEvent)
  end

  it "ends a stopped run as stopped, though its last tokens passed the byte ceiling" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"),
      goal: 100, concurrency: 1, retries: 0)
    config.token_bytes_max = 10_i64
    engine = Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend,
      config: config)
    events = [] of Q::Event
    engine.run do |ev|
      events << ev
      engine.stop if ev.is_a?(Q::SampleEvent) && events.count(&.is_a?(Q::SampleEvent)) == 3
    end
    events.none?(Q::ErrorEvent).should be_true
    events.last.as(Q::DoneEvent).stopped.should be_true
  end

  it "says nothing of the byte ceiling when the goal was reached with it" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"),
      goal: 3, concurrency: 1, retries: 0)
    config.token_bytes_max = 10_i64
    events = [] of Q::Event
    Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend,
      config: config).run { |ev| events << ev }
    events.count(&.is_a?(Q::SampleEvent)).should eq 3
    events.none?(Q::ErrorEvent).should be_true
  end

  it "emits pasted tokens in manual mode without touching the network" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["aa", "bb", "", "cc"])
    samples = drain(Q::Engine.new(Bytes.empty, http2: false, backend: backend, config: config))

    samples.map(&.token).should eq(["aa", "bb", "cc"])
    backend.sent.should eq(0)
  end

  it "runs manual mode with NO backend at all (an analyse-only engine has no sender)" do
    # Manual mode sends nothing, so it takes no send seam — the TUI used to hand it a
    # throwaway Sender pointed at http://localhost:80 purely to satisfy this constructor.
    config = Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["aa", "bb"])
    samples = drain(Q::Engine.new(Bytes.empty, http2: false, backend: nil, config: config))
    samples.map(&.token).should eq(["aa", "bb"])
  end

  it "refuses a live-replay engine with no backend at construction" do
    # The other half of the nilable backend: rejected here rather than discovered inside a
    # worker fiber, which is what makes manual mode's nil safe everywhere else.
    config = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"), goal: 1)
    expect_raises(ArgumentError, "live replay needs a send backend") do
      Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: nil, config: config)
    end
  end

  it "reports a Done event with collected/sent counts" do
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 10, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    done = nil.as(Q::DoneEvent?)
    Q::Engine.new(req, http2: false, backend: backend, config: config).run do |ev|
      done = ev if ev.is_a?(Q::DoneEvent)
    end
    done.not_nil!.collected.should eq(10) # lands exactly on the goal, no overshoot
    # …and with no retries, the two send counters agree.
    done.not_nil!.sent.should eq(10)
    done.not_nil!.requests.should eq(10_i64)
  end

  # `sent` counts REPLAYS — the numerator against `goal` — and a retry costs none of it. So a
  # collection against a dead origin with `--retries 2` reported "6 sent" for 18 real
  # requests: a 3x understatement of the load gori put on the target, and `sent` is the number
  # that matters to a tester working inside an agreed request budget on a client's production
  # system. `Fuzz::CappedBackend#sent` was already the true count, already what `max_requests`
  # is enforced against, and already published by miner and discover as their own `sent`.
  it "publishes the TRUE wire count separately from the replay count under --retries" do
    backend = BlockedBackend.new(F::Origin.new("http", "h", 80), "no response from h:80")
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 2, concurrency: 1, retries: 2)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    done = nil.as(Q::DoneEvent?)
    Q::Engine.new(req, http2: false, backend: backend, config: config).run do |ev|
      done = ev if ev.is_a?(Q::DoneEvent)
    end
    d = done.not_nil!
    d.requests.should eq((d.sent * 3).to_i64) # 1 attempt + 2 retries per replay
    d.requests.should be > d.sent.to_i64
  end

  # …but the retry only makes sense for a transient error. A sandbox or exclude refusal is
  # Layer 2 saying no before a socket is ever opened, so the second and third attempt cannot
  # come out differently — they only triple the load gori aims at a target the operator has
  # already put off limits. Both refusals used to be retried like any other error string.
  it "does not retry a sandbox refusal" do
    d, calls = run_blocked(Gori::Outbound::SANDBOX_SWEEP_ERROR)
    d.sent.should be > 0 # guard: without this, `calls == sent` passes vacuously as 0 == 0
    calls.should eq(d.sent)
    d.requests.should eq(0) # …and none of them left gori
  end

  it "does not retry a scope-exclude refusal" do
    d, calls = run_blocked(Gori::Outbound::EXCLUDE_SWEEP_ERROR)
    d.sent.should be > 0
    calls.should eq(d.sent)
    d.requests.should eq(0)
  end

  # `requests` is "what the run put on the wire", and `CappedBackend#sent` counts CALLS — a
  # pool stale re-send is a whole request that left the machine inside one of them. `Fuzz::
  # Engine` has always added `extra_requests`; this engine reported the call count alone, and
  # the Sequencer is the run most exposed to it (every sample is the same request re-sent down
  # a connection `keep_alive` deliberately reuses). The BUDGET stays on the call count: that is
  # what `max_requests` is enforced against, in both engines.
  it "counts a pool stale re-send in requests, which the call count alone misses" do
    backend = PoolRetryBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 3, concurrency: 1, retries: 0)
    d = collect_done(Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
      http2: false, backend: backend, config: config))
    d.collected.should eq(3)
    d.sent.should eq(3)
    d.requests.should eq(6_i64) # 3 calls + one re-send each
  end

  # A raised sample is counted and SILENT. `run_job`'s rescue bumps `@errors` and emits
  # nothing — no SampleEvent, no ProgressEvent — so a consumer that reads its error count off
  # the progress stream reports "0 failures" next to a first_error naming one. The engine's
  # own counter is the one that is exact once `run` has returned, and that is what
  # `sequence_status` publishes.
  it "counts a raising sample in errors while emitting no event for it" do
    backend = RaisingBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 3, concurrency: 1, retries: 0)
    progress = [] of Q::ProgressEvent
    samples = [] of Q::Sample
    engine = Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
      http2: false, backend: backend, config: config)
    engine.run do |ev|
      progress << ev if ev.is_a?(Q::ProgressEvent)
      samples << ev.sample if ev.is_a?(Q::SampleEvent)
    end
    engine.errors.should be > 0
    engine.first_error.should eq("socket exploded")
    backend.sent.should be > 0 # guard: the sends really happened
    samples.should be_empty
    progress.should be_empty # nothing on the stream a consumer could have counted them from
  end

  # A run that collects nothing because every replay was REFUSED is a failure, not a clean
  # "0 collected" — the reason used to be counted into @errors and the string discarded, so
  # `gori run sequence` printed "0 collected" and exited 0.
  it "retains the first refusal reason of a wholly-blocked run" do
    backend = BlockedBackend.new(F::Origin.new("http", "h", 80), "blocked by a scope exclude rule")
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = Q::Engine.new(req, http2: false, backend: backend, config: config)
    engine.run { }
    engine.first_error.should eq("blocked by a scope exclude rule")
    engine.errors.should be > 0
  end

  it "leaves first_error nil when replays succeed but no token matches" do
    # The control case the CLI backstop depends on: "responded, but the descriptor found
    # nothing" is a real verdict and must NOT be reported as a failed run.
    backend = CounterCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("NOPE"), goal: 3, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = Q::Engine.new(req, http2: false, backend: backend, config: config)
    engine.run { }
    engine.first_error.should be_nil
  end

  # A miss LOWERS the dispatcher's optimistic projection again, and the loop used to have
  # broken out of itself by then: the run ended below its goal with the `max_sends` budget
  # barely touched, and the shortfall grew with concurrency (19/20 at 1, 35/40 at 5). It now
  # HOLDS on the projection and tops up instead — landing exactly on the goal, still with no
  # overshoot, and still bounded by `max_sends` for a descriptor that never matches.
  it "tops up a late extraction miss instead of ending below the goal" do
    backend = HalfMissBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 20, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    d = collect_done(Q::Engine.new(req, http2: false, backend: backend, config: config))
    d.collected.should eq(20)
    d.requests.should be <= config.max_sends
  end

  it "tops up late extraction misses at concurrency > 1 too" do
    backend = HalfMissBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 40, concurrency: 5, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    d = collect_done(Q::Engine.new(req, http2: false, backend: backend, config: config))
    d.collected.should eq(40)
    d.requests.should be <= config.max_sends
  end

  # A retry is a NEW request, so a stop mid-chain used to keep aiming `retries` more of them
  # at the target and hold the run open for `retries * retry_pause` per worker — up to 1000
  # requests and ~8 minutes on MCP's ceilings, after `sequence_stop` had already answered.
  it "ends the retry chain on stop instead of sending the rest of it" do
    backend = RefusedBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1,
      retries: 20, retry_pause: 20.milliseconds)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = Q::Engine.new(req, http2: false, backend: backend, config: config)
    at_stop = 0
    spawn do
      sleep 60.milliseconds
      at_stop = backend.sent
      engine.stop
    end
    d = collect_done(engine)
    at_stop.should be > 0 # guard: the stop landed mid-chain, not before the first send
    d.stopped.should be_true
    # The in-flight request may still be counted; the remaining ~17 retries may not.
    (backend.sent - at_stop).should be <= 1
  end

  # Only the dispatcher asked for a slot, so against a failing origin each retry came on top.
  it "takes a rate slot for a retry, and waits for none past the cap" do
    backend = RefusedBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1, retries: 20,
      retry_pause: 1.millisecond, rps: 20.0, max_requests: 5_i64)
    done = collect_done(Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend, config: config))
    backend.sent.should eq(5)
    (backend.times.last - backend.times.first).should be >= 180.milliseconds # four gaps of 50 ms
    done.requests.should eq(5)
  end

  it "ends with its run a retry that waits for a slot" do
    backend = RefusedBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1, retries: 20,
      retry_pause: 1.millisecond, rps: 0.1)
    engine = Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend, config: config)
    spawn { sleep 50.milliseconds; engine.stop }
    began = Time.instant
    collect_done(engine).stopped.should be_true
    (Time.instant - began).should be < 3.seconds
    backend.sent.should eq(1)
  end

  # A pool's re-send went out at once, so a collection held to 20 a second sent 40.
  it "takes a rate slot for a request sent again on a fresh connection" do
    stale = StaleBackend.new
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 3, concurrency: 1, retries: 0, rps: 20.0)
    collect_done(Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: stale, config: config))
    stale.times.size.should eq(6)
    (stale.times.last - stale.times.first).should be >= 220.milliseconds # five gaps of 50 ms
  end

  it "does not send it, nor count it, once the run is stopped in that wait" do
    stale = StaleBackend.new
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 3, concurrency: 1, retries: 1,
      retry_pause: 5.seconds, rps: 0.1)
    engine = Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: stale, config: config)
    spawn { sleep 50.milliseconds; engine.stop }
    began = Time.instant
    done = collect_done(engine)
    (Time.instant - began).should be < 3.seconds
    stale.times.size.should eq(1)
    stale.refusals.should eq(1)
    done.requests.should eq(1)
  end

  # `""` is truthy in Crystal, so an empty extraction counted toward the goal and carried no
  # error — while `Stats.analyze` drops empty tokens. A collection against an origin that
  # DELETES the session cookie reported "5 collected" over a report reading "0 usable / 5
  # total · CRITICAL (no usable tokens)". Manual mode has always skipped an empty token.
  it "treats an empty extraction as a miss, not a collected token" do
    backend = EmptyCookieBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1, retries: 0)
    req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = Q::Engine.new(req, http2: false, backend: backend, config: config)
    samples = drain(engine)
    samples.none?(&.token).should be_true
    samples.all? { |s| s.error == "no token matched" }.should be_true
    # The goal is never met, so the run ends on the max-sends guard rather than reporting
    # a full collection of unusable tokens.
    backend.sent.should eq(config.max_sends)
    engine.first_error.should be_nil
  end

  # A stop that ends a wait for the project budget sent nothing: no sample, no error, no send.
  it "counts nothing for a sample a stop ended at the project budget" do
    backend = BudgetStopBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 5, concurrency: 1, retries: 0)
    engine = Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend, config: config)
    backend.engine = engine
    samples = [] of Q::Sample
    done = nil.as(Q::DoneEvent?)
    engine.run do |ev|
      samples << ev.sample if ev.is_a?(Q::SampleEvent)
      done = ev if ev.is_a?(Q::DoneEvent)
    end
    samples.size.should eq(1)
    done.try(&.sent).should eq(1)
    engine.errors.should eq(0)
    engine.first_error.should be_nil
  end

  # The origin acted on a delivered request and may have issued a token; a retry would consume
  # another one and report it in that sample's place, hiding the gap from the sequence analysis.
  it "does not retry a result whose response arrived" do
    backend = DeliveredErrorBackend.new(F::Origin.new("http", "h", 80))
    config = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"), goal: 2, concurrency: 1,
      retries: 3, retry_pause: 1.millisecond)
    samples = drain(Q::Engine.new("GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false, backend: backend, config: config))
    samples.should_not be_empty
    backend.sent.should eq(samples.size) # one request per sample, no retry
    samples.all?(&.error).should be_true
  end
end
