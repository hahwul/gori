require "../../spec_helper"
require "../../support/probe_harness"
require "socket"

private alias Active = Gori::Probe::Active
private alias Breaker = Gori::Probe::Active::Breaker

private HTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private TIMEOUT = 10.seconds

private def silence : Gori::Repeater::Result
  Gori::Repeater::Result.new(Bytes.empty, nil, nil, TIMEOUT.total_microseconds.to_i64, "Read timed out", timed_out: true)
end

private def answer : Gori::Repeater::Result
  Gori::Repeater::Result.new(HTML.to_slice, "ok".to_slice, nil, 1_i64)
end

# Answers a request when the block says so, and counts what it was sent.
private class Origin < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin = Gori::Fuzz::Origin.new("https", "acme.test", 443)
  getter sent = [] of String

  def initialize(&@answers : String -> Bool)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent << String.new(bytes)
    @answers.call(@sent.last) ? answer : silence
  end
end

# A scan's own breaker, over sends that really happened: each is called silent while `down`.
private class ScriptedBreaker < Breaker
  getter asked = 0

  def initialize(@down : Int32)
    super(TIMEOUT)
  end

  def silent?(result : Gori::Repeater::Result) : Bool
    (@asked += 1) <= @down
  end
end

# Every request of a `/wait` flow goes unanswered.
private class WaitingBreaker < Breaker
  @waiting = false

  def initialize
    super(TIMEOUT)
  end

  def turn(origin : String, detail : Gori::Store::FlowDetail, sender : Gori::Fuzz::Backend) : Turn
    @waiting = detail.row.target.starts_with?("/wait")
    super
  end

  def silent?(result : Gori::Repeater::Result) : Bool
    @waiting
  end
end

private def flow(store, target = "/p?q=mug", method = "GET") : Gori::Store::FlowDetail
  probe_capture_flow(store, HTML, target: target, method: method, body: "x")
end

private def analyze(detail, origin, breaker)
  Active.analyze(detail, timeout: TIMEOUT, outbound: ungated_outbound, overrides: nil, backend: origin,
    breaker: breaker)
end

private def captured?(request : String) : Bool
  request.starts_with?("GET /p?q=mug HTTP/1.1\r\nHost: acme.test\r\n\r\n")
end

private def with_answering_server(&)
  server = TCPServer.new("127.0.0.1", 0)
  spawn do
    while sock = server.accept?
      begin
        sock.read(Bytes.new(16384))
        sock << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
      rescue
      ensure
        sock.close rescue nil
      end
    end
  end
  yield server.local_address.port
ensure
  server.try(&.close)
end

private def local_flow(store, port : Int32, path : String) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "http", host: "127.0.0.1",
    port: port, method: "GET", target: path, http_version: "HTTP/1.1",
    head: "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: HTML.to_slice,
    body: "x".to_slice, content_type: "text/html", duration_us: 1_i64))
  id
end

describe Breaker do
  it "gives a flow up after three silent checks and a silent captured request" do
    with_store do |store|
      dead = Origin.new { false }
      breaker = Breaker.new(TIMEOUT)
      analyze(flow(store), dead, breaker)
      dead.sent.size.should eq(Breaker::SILENT_PROBES + 1)
      captured?(dead.sent.last).should be_true
      breaker.in_doubt?(Breaker.origin(flow(store).row)).should be_true
    end
  end

  # A filter that drops attack payloads looks the same for several checks in a row.
  it "runs every check against an origin that still answers the captured request" do
    with_store do |store|
      detail = flow(store)
      unbroken = Origin.new { |r| captured?(r) }
      analyze(detail, unbroken, ScriptedBreaker.new(0))
      filtered = Origin.new { |r| captured?(r) }
      analyze(detail, filtered, Breaker.new(TIMEOUT))
      asked = (unbroken.sent.size // Breaker::SILENT_PROBES)
      asked.should be > 1
      filtered.sent.count { |r| !captured?(r) }.should eq(unbroken.sent.count { |r| !captured?(r) })
      filtered.sent.size.should be <= unbroken.sent.size + asked
    end
  end

  it "does not count a refused connection as silence" do
    with_store do |store|
      breaker = Breaker.new(TIMEOUT)
      detail = flow(store)
      turn = breaker.turn("o", detail, Origin.new { false })
      10.times { turn.note(Gori::Repeater::Result.new(Bytes.empty, nil, nil, 900_i64, "Connection refused")) }
      turn.over?.should be_false
    end
  end

  # A slow origin may act on it each time, whatever the checks were allowed to send.
  it "never re-sends a captured write, and learns nothing from that" do
    with_store do |store|
      post = flow(store, method: "POST")
      origin = Origin.new { false }
      breaker = Breaker.new(TIMEOUT)
      breaker.unanswered("o")
      turn = breaker.turn("o", post, origin)
      3.times { turn.note(silence) }
      turn.over?.should be_false
      origin.sent.should be_empty
      breaker.in_doubt?("o").should be_true
      turn.note(answer)
      breaker.in_doubt?("o").should be_false
    end
  end

  it "holds an origin after three given-up flows, for longer each time, until it answers" do
    with_store do |store|
      now = Time.instant
      breaker = Breaker.new(TIMEOUT, -> { now })
      up = false
      origin = Origin.new { up }
      detail = flow(store)
      turn = -> { breaker.turn("o", detail, origin) }

      3.times { turn.call.note(silence) }
      breaker.held?("o").should be_false # three flows with one silent check each prove nothing

      first = turn.call
      3.times { first.note(silence) }
      second, third = turn.call, turn.call # in doubt, so each asks before its first check
      {first, second, third}.map(&.over?).should eq({true, true, true})
      {first, second, third}.map(&.paused?).should eq({false, false, true})
      origin.sent.size.should eq(3)
      breaker.held?("o").should be_true
      breaker.held?("another").should be_false

      now += Breaker::HOLD
      breaker.held?("o").should be_false
      again = turn.call
      again.over?.should be_true
      again.paused?.should be_false # announced once
      now += Breaker::HOLD
      breaker.held?("o").should be_true
      now += Breaker::HOLD
      breaker.held?("o").should be_false

      up = true
      turn.call.over?.should be_false
      breaker.in_doubt?("o").should be_false
    end
  end
end

describe "Gori::Probe::Scan and an origin that stops answering" do
  it "skips the rest of its flows, names them, and charges the budget only for those it asked" do
    with_answering_server do |port|
      with_store do |store|
        ids = (1..9).map { |i| local_flow(store, port, "/p#{i}?q=mug") }
        coverage = Active::Coverage.new
        budget = Gori::Probe::Scan::Budget.new(6) # three flows ask, and three more at the end
        Gori::Probe::Scan.scan_flows(store, ids, active: true, allow_unscoped: true, active_budget: budget,
          coverage: coverage, breaker: ScriptedBreaker.new(Int32::MAX))
        coverage.given_up.should eq(9)
        budget.exhausted?.should be_false
        lines = coverage.lines(unsafe: "U", enable: "E", unscoped: nil).join("\n")
        lines.should contain("9 endpoints cut short or skipped, the origin stopped answering")
        lines.should contain("/p1?q=mug") # the first of the scan, not the first to give up
        JSON.parse(JSON.build { |j| coverage.to_json(j) })["stopped_answering"]["endpoints"].as_i.should eq(9)
      end
    end
  end

  # Three endpoints that hold every request open must not cost the others their checks.
  it "asks the flows it skipped before the ones it cut short" do
    with_answering_server do |port|
      with_store do |store|
        ids = (1..9).map { |i| local_flow(store, port, i <= 3 ? "/wait#{i}?q=mug" : "/p#{i}?q=mug") }
        coverage = Active::Coverage.new
        breaker = WaitingBreaker.new
        Gori::Probe::Scan.scan_flows(store, ids, active: true, allow_unscoped: true, coverage: coverage, breaker: breaker)
        coverage.given_up.should eq(3)
        coverage.given_up_url.not_nil!.should contain("/wait1")
      end
    end
  end

  # Down for one check of the first flow, three flows long: everything is still checked.
  it "goes back at the end to the flows of an origin that was away for a while" do
    with_answering_server do |port|
      with_store do |store|
        ids = (1..5).map { |i| local_flow(store, port, "/p#{i}?q=mug") }
        coverage = Active::Coverage.new
        breaker = ScriptedBreaker.new(Breaker::SILENT_PROBES + Breaker::SILENT_FLOWS)
        Gori::Probe::Scan.scan_flows(store, ids, active: true, allow_unscoped: true, coverage: coverage, breaker: breaker)
        coverage.given_up.should eq(0)
        breaker.in_doubt?(Breaker.origin(store.get_flow(ids[0]).not_nil!.row)).should be_false

        steady = ScriptedBreaker.new(0)
        Gori::Probe::Scan.scan_flows(store, ids, active: true, allow_unscoped: true, breaker: steady)
        questions = Breaker::SILENT_FLOWS + 1
        again = 1 # the captured page, which the first flow's checks share and its second turn asks for anew
        breaker.asked.should eq(steady.asked + questions + again)
      end
    end
  end
end
