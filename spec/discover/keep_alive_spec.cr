require "../spec_helper"
require "socket"

private alias D = Gori::Discover

# An origin that answers every request on the SAME socket and counts how many connections it
# ever accepted, plus the first request head it saw (so a spec can assert the bytes Discover
# actually wrote, not just the connection arithmetic). Modelled on the fuzz pool's helper —
# a shared support class would have to serve both, and the two want different accessors.
private class KeepAliveOrigin
  getter port : Int32
  getter connections : Int32 = 0
  getter requests : Int32 = 0
  getter first_head : String = ""
  getter times = [] of Time::Instant

  # `drop_every` N: every Nth request is read in full and the connection closed unanswered, so
  # a reused socket's request goes stale and the pool re-sends it.
  def initialize(@drop_every : Int32? = nil)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { accept_loop }
  end

  def close : Nil
    @server.close
  end

  private def accept_loop : Nil
    while conn = @server.accept?
      @connections += 1
      spawn serve(conn)
    end
  rescue
    # server closed
  end

  private def serve(conn : TCPSocket) : Nil
    loop do
      head = Gori::Proxy::Codec::Http1.read_head(conn)
      break unless head
      @first_head = String.new(head) if @first_head.empty?
      @requests += 1
      @times << Time.instant
      break if (n = @drop_every) && @requests % n == 0
      body = "pong"
      conn << "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n" << body
      conn.flush
    end
  rescue
    # The client closing a parked socket while this fiber sits in read_head is the NORMAL end
    # of a pooled connection (Sender#close does exactly that), not a failure to report.
  ensure
    conn.close rescue nil
  end
end

# Every fetch finds its parked connection closed, so each is sent twice when the gate lets it.
private class StaleBackend < D::Backend
  getter sent = 0
  getter refusals = [] of String
  @gate : Proc(String?)? = nil

  def resend_gate=(gate : Proc(String?)) : Nil
    @gate = gate
  end

  def fetch(scheme : String, host : String, port : Int32, target : String) : Gori::Repeater::Result
    @sent += 1
    if err = @gate.try(&.call)
      @refusals << err # the fetch keeps the failure its first copy got
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection closed before a response")
    end
    @sent += 1
    head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, Bytes.empty, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

# The project budget's slots that are out: taken and not handed back.
private class BudgetScope < D::OpenScope
  getter taken = 0

  def admit : String?
    @taken += 1
    nil
  end

  def refund(n : Int32) : Nil
    @taken -= n
  end
end

private def sweep(rps : Float64, retries : Int32 = 0, max_requests : Int64? = nil) : D::Config
  D::Config.new(concurrency: 1, spider: false, bruteforce: true, max_depth: 0, retries: retries,
    containment: D::Containment::SameOrigin, keep_alive: true, max_requests: max_requests,
    rps: rps, retry_pause: 5.seconds)
end

private def sender(keep_alive : Bool, idle : Int32 = 4) : D::Sender
  D::Sender.new(verify: false, timeout: 2.seconds, keep_alive: keep_alive, idle_conns: idle)
end

describe "Discover keep-alive" do
  # The whole point of the change: a brute-force pass is ~278 sends PER DIRECTORY, and every
  # one of them used to pay a TCP (and on https a TLS) handshake.
  it "serves many probes off ONE connection instead of dialing per probe" do
    origin = KeepAliveOrigin.new
    s = sender(true)
    10.times { |i| s.fetch("http", "127.0.0.1", origin.port, "/probe#{i}").error.should be_nil }
    origin.requests.should eq(10)
    origin.connections.should eq(1)
    stats = s.pool_stats.not_nil!
    stats.dialed.should eq(1)
    stats.reused.should eq(9)
    s.close
    origin.close
  end

  # The control: without it the example above would pass against an origin that simply
  # tolerates whatever gori sends.
  it "still dials once per probe with keep-alive off" do
    origin = KeepAliveOrigin.new
    s = sender(false)
    5.times { |i| s.fetch("http", "127.0.0.1", origin.port, "/probe#{i}") }
    origin.requests.should eq(5)
    origin.connections.should eq(5)
    s.pool_stats.should be_nil
    s.close
    origin.close
  end

  # `Connection: close` is what made every send single-use, and `ConnPool.reusable_request?`
  # refuses to park a socket that carried it — so leaving it in would make keep-alive a
  # silent no-op that still looks enabled. Assert the header on the wire, not the counters.
  it "omits Connection: close when pooling and keeps it when not" do
    pooled = KeepAliveOrigin.new
    s = sender(true)
    s.fetch("http", "127.0.0.1", pooled.port, "/a")
    pooled.first_head.downcase.should_not contain("connection: close")
    pooled.first_head.should contain("User-Agent: gori-discover")
    s.close
    pooled.close

    plain = KeepAliveOrigin.new
    ns = sender(false)
    ns.fetch("http", "127.0.0.1", plain.port, "/a")
    plain.first_head.should contain("Connection: close\r\n")
    ns.close
    plain.close
  end

  # A crawl derives URLs on several in-scope hosts, so the pool is per ORIGIN — but each one
  # parks up to `idle_conns` sockets, so the map is capped and origins past it dial per send
  # (which is what every origin did before). Same host, distinct ports = distinct origins.
  it "pools per origin and falls back to dial-per-send past MAX_POOLS" do
    origins = Array.new(D::Sender::MAX_POOLS + 1) { KeepAliveOrigin.new }
    s = sender(true)
    origins.each do |o|
      2.times { s.fetch("http", "127.0.0.1", o.port, "/a") }
    end
    # The first MAX_POOLS each reused their socket; the last one got no pool at all.
    origins[0, D::Sender::MAX_POOLS].each(&.connections.should(eq(1)))
    origins.last.connections.should eq(2)
    s.pool_stats.not_nil!.reused.should eq(D::Sender::MAX_POOLS.to_i64)
    s.close
    origins.each(&.close)
  end

  it "releases every parked socket when the run's engine finishes" do
    origin = KeepAliveOrigin.new
    s = sender(true)
    # No spider, no bruteforce candidates that resolve — the seed fetch alone is enough to
    # make the engine open (and then have to close) a pooled connection.
    cfg = D::Config.new(concurrency: 2, spider: true, bruteforce: false, max_depth: 0,
      containment: D::Containment::SameOrigin, retries: 0, keep_alive: true)
    engine = D::Engine.new("http://127.0.0.1:#{origin.port}/", [] of String, s, cfg)
    engine.run { |_| }
    # `close_all` drained the idle list, so a further send has to dial again rather than
    # hand back a socket the engine already released.
    before = origin.connections
    s.fetch("http", "127.0.0.1", origin.port, "/after")
    origin.connections.should eq(before + 1)
    s.close
    origin.close
  end

  # A pool's stale re-send is one more real fetch: the run's cap charges it (so `sent`, the count
  # every surface reports, includes it) and refuses it past the cap, like any other.
  it "charges a stale re-send to max_requests and reports it as sent" do
    origin = KeepAliveOrigin.new(drop_every: 2)
    s = sender(true, idle: 1)
    cfg = D::Config.new(concurrency: 1, spider: false, bruteforce: true, max_depth: 0,
      containment: D::Containment::SameOrigin, retries: 0, keep_alive: true, max_requests: 6_i64)
    engine = D::Engine.new("http://127.0.0.1:#{origin.port}/", %w[a b c d e f g h], s, cfg)
    done = nil.as(D::DoneEvent?)
    engine.run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
    s.close
    origin.close
    s.pool_stats.not_nil!.stale_retries.should be > 0
    origin.requests.should eq(6)
    done.should_not(be_nil).progress.sent.should eq(6)
  end

  # It went out at once, so a run held to 20 a second sent more than that.
  it "takes a rate slot for a stale re-send, and one slot of the project budget" do
    origin = KeepAliveOrigin.new(drop_every: 2)
    s = sender(true, idle: 1)
    scope = BudgetScope.new
    D::Engine.new("http://127.0.0.1:#{origin.port}/", %w[a b c d e f g h], s,
      sweep(rps: 20.0, max_requests: 6_i64), scope).run { }
    s.close
    origin.close
    s.pool_stats.not_nil!.stale_retries.should be > 0
    origin.times.size.should eq(6)
    (origin.times.last - origin.times.first).should be >= 220.milliseconds # five gaps of 50 ms
    scope.taken.should eq(6)
  end

  it "neither sends nor charges a re-send once the run is stopped in its wait" do
    stale = StaleBackend.new
    scope = BudgetScope.new
    engine = D::Engine.new("http://h/", %w[a b c], stale, sweep(rps: 0.1, retries: 1), scope)
    spawn { sleep 50.milliseconds; engine.stop }
    done = nil.as(D::DoneEvent?)
    began = Time.instant
    engine.run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
    (Time.instant - began).should be < 3.seconds # neither the slot nor the retry pause after it
    stale.sent.should eq(1)
    stale.refusals.size.should eq(1)
    scope.taken.should eq(1)
    done.should_not(be_nil).progress.sent.should eq(1)
  end

  it "does not wait for a slot when the run's cap refuses the re-send anyway" do
    stale = StaleBackend.new
    scope = BudgetScope.new
    done = nil.as(D::DoneEvent?)
    began = Time.instant
    D::Engine.new("http://h/", %w[a b c], stale, sweep(rps: 0.1, max_requests: 1_i64), scope)
      .run { |ev| done = ev if ev.is_a?(D::DoneEvent) }
    (Time.instant - began).should be < 3.seconds
    stale.refusals.should eq([D::CappedBackend::CAP_ERROR])
    scope.taken.should eq(1)
  end

  # `Plan.build` is the ONE place a Discover::Sender is constructed on every surface, so a
  # Config knob that never reached it would be a silent no-op on all three at once.
  it "is on by default and reaches the wire through the plan builder" do
    D::Config.new.keep_alive?.should be_true

    {true => 1, false => 3}.each do |keep_alive, expected_connections|
      origin = KeepAliveOrigin.new
      # `max_requests` bounds the run at 3 real sends (CappedBackend refuses the rest without
      # touching the network), so the connection count is the only thing that varies here.
      cfg = D::Config.new(concurrency: 1, spider: false, bruteforce: true, retries: 0,
        max_depth: 0, containment: D::Containment::SameOrigin, keep_alive: keep_alive,
        max_requests: 3_i64)
      plan = D::Plan.build(
        D::PlanOptions.new("http://127.0.0.1:#{origin.port}/", config: cfg, verify: false),
        ungated_outbound)
      plan.engine.run { |_| }
      origin.requests.should eq(3)
      origin.connections.should eq(expected_connections)
      origin.close
    end
  end
end
