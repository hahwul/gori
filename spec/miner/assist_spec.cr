require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# Answers after a fixed delay, so requests overlap as they do against a real target, and
# records how many were ever in flight at once and when each went out.
#
#   reflect  names whose value is printed back
#   grow     names that lengthen the page
#   drift    every response from the Nth on is longer, whatever was asked: the page moved by
#            itself, which only a control can tell from a parameter
private class SlowBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0
  getter peak : Int32 = 0
  getter lines = [] of String

  DELAY = 4.milliseconds

  def initialize(@origin : F::Origin, @reflect : Array(String) = [] of String,
                 @grow : Array(String) = [] of String, @drift : Int32 = Int32::MAX)
    @inflight = 0
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    nth = (@sent += 1)
    line = String.new(bytes).lines.first
    @lines << line
    @peak = {@peak, @inflight += 1}.max
    sleep DELAY
    @inflight -= 1
    body = "BASELINE BODY CONTENT"
    line.split(' ')[1].partition('?')[2].split('&') do |pair|
      name, _, value = pair.partition('=')
      body += " saw #{value}" if @reflect.includes?(name)
      body += "x" * 400 if @grow.includes?(name)
    end
    body += "y" * 900 if nth >= @drift
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String), concurrency : Int32,
                 cap : Int64? = nil) : {Array(M::Finding), M::Progress, Time::Span}
  c = M::Config.new(concurrency: concurrency, stability_rounds: 2, max_requests: cap)
  c.values = [] of String
  engine = M::Engine.new("GET /s?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, http2: false,
    names: names, backend: backend, config: c)
  findings = [] of M::Finding
  done = nil.as(M::Progress?)
  started = Time.instant
  engine.run do |ev|
    findings << ev.finding if ev.is_a?(M::FindingEvent)
    done = ev.progress if ev.is_a?(M::DoneEvent)
  end
  {findings, done.not_nil!, Time.instant - started}
end

describe Gori::Miner::Assist do
  it "is run once, by whoever starts it first" do
    ran = 0
    piece = M::Assist.new { ran += 1 }
    piece.run
    piece.taken?.should be_true
    piece.finish
    ran.should eq(1)
  end

  it "is run by its owner when nobody took it" do
    ran = 0
    M::Assist.new { ran += 1 }.finish
    ran.should eq(1)
  end

  it "makes its owner wait for a worker that is still on it" do
    gate = Channel(Nil).new
    ran = false
    piece = M::Assist.new { gate.receive; ran = true }
    spawn { piece.run }
    Fiber.yield
    spawn { gate.send(nil) }
    piece.finish
    ran.should be_true
  end

  it "keeps what it raised for the owner instead of the fiber that ran it" do
    piece = M::Assist.new { raise "boom" }
    piece.run
    piece.failure.try(&.message).should eq("boom")
  end
end

describe Gori::Miner::Bet do
  it "answers with the first settlement" do
    bet = M::Bet.new
    bet.lost?.should be_false
    bet.settle(true)
    bet.settle(false)
    bet.stands?.should be_true
    bet.lost?.should be_false
  end
end

describe "Gori::Miner::Engine: work side by side" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..256).map { |i| "p#{i}" }

  it "confirms a bucket's reflected names on every worker, within the concurrency asked for" do
    reflect = names.first(24)
    one = SlowBackend.new(origin, reflect: reflect)
    ten = SlowBackend.new(origin, reflect: reflect)
    _, _, alone = mine(one, names, 1)
    findings, done, shared = mine(ten, names, 10)

    findings.map(&.name).sort!.should eq(reflect.sort)
    findings.all?(&.confidence.confirmed?).should be_true
    done.names_done.should eq(names.size)
    ten.peak.should be <= 10
    ten.sent.should be <= one.sent + 3 # a wider split, never a second confirmation
    (alone / shared).should be > 3     # 48 confirm requests were one worker's before
  end

  it "bisects while the control is out without sending more than a run that waits for it" do
    grow = %w[p7 p200]
    # A cap this close to the run's size turns the head start off (`EAGER_ROOM`).
    waits = SlowBackend.new(origin, grow: grow)
    eager = SlowBackend.new(origin, grow: grow)
    waited, _, _ = mine(waits, names, 10, cap: 80_i64)
    found, done, _ = mine(eager, names, 10)

    found.map(&.name).sort!.should eq(grow.sort)
    waited.map(&.name).sort!.should eq(grow.sort)
    # One control serves every probe that was out before it. The two names walked down here can
    # fall out of step and each need their own; a lost bet would send four pieces at a time.
    eager.sent.should be <= waits.sent + 3
    eager.peak.should be <= 10
    done.names_done.should eq(names.size)
  end

  it "drops the pieces of a bucket whose control moved too, and counts its names once" do
    # Calibration is 3 requests; everything after them is longer.
    backend = SlowBackend.new(origin, drift: 4)
    findings, done, _ = mine(backend, names, 10)

    findings.should be_empty
    done.names_done.should eq(names.size)
    done.names_untested.should eq(0)
    # 2 buckets, a control each, and at most the 4 pieces each had out.
    backend.sent.should be <= 3 + 2 + 2 + 8
  end
end
