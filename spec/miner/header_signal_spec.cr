require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A stable page. `secret` in the query adds an `X-Mode` response header and nothing else; from
# request `warn_from` on, EVERY response carries `X-Warn` whatever was asked.
private class HeaderBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @secret : String? = nil, @warn_from : Int32 = Int32::MAX,
                 @cache_at : Int32 = 0, @fail_at : Int32 = 0, @count_params : Bool = false,
                 @alternate_after : Int32 = Int32::MAX)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first? || ""
    extra = ""
    extra += "X-Mode: on\r\n" if (s = @secret) && line.includes?("#{s}=")
    extra += "X-Warn: slow down\r\n" if @sent >= @warn_from
    extra += "X-Cache: HIT\r\n" if @sent == @cache_at
    extra += "X-Cache: HIT\r\n" if @sent > @alternate_after && @sent.even?
    extra += "X-Count: many\r\n" if @count_params && line.count('=') > 1 # any injected parameter
    return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection reset") if @sent == @fail_at
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String)) : Array(M::Finding)
  c = M::Config.new
  c.concurrency = 2
  c.stability_rounds = 2
  base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  findings = [] of M::Finding
  M::Engine.new(base, http2: false, names: names, backend: backend, config: c).run do |ev|
    findings << ev.finding if ev.is_a?(M::FindingEvent)
  end
  findings
end

describe "Gori::Miner::Engine: a response-header-only signal" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..40).map { |i| "p#{i}" }

  it "finds the name that adds a response header and changes nothing else" do
    findings = mine(HeaderBackend.new(origin, "secret"), names + ["secret"])
    findings.map { |f| {f.name, f.evidence} }.should eq([{"secret", M::Evidence::ResponseHeaders}])
  end

  it "reports nothing when the origin starts sending a header mid-run" do
    # 2 stability rounds + 1 control are calibrated without it; every probe after carries it.
    backend = HeaderBackend.new(origin, warn_from: 4)
    mine(backend, (1..300).map { |i| "p#{i}" }).should be_empty
    # One nominee is walked down and refused by the control; the rest never bisect.
    backend.sent.should be < 40
  end

  it "still finds the name when its control carries an unrelated new header" do
    # Request 5 is the first control (2 stability + 1 calibration control + the bucket probe).
    findings = mine(HeaderBackend.new(origin, "secret", cache_at: 5), names + ["secret"])
    findings.map(&.name).should eq(["secret"])
  end

  it "does not accept a header signal whose control could not be had" do
    # The control for the one header-only bucket fails: no verdict, so no finding from it.
    backend = HeaderBackend.new(origin, "secret", fail_at: 5)
    c = M::Config.new
    c.concurrency = 2
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    done.not_nil!.names_untested.should eq(1)
  end

  # The page answers ANY extra parameter with `X-Count`. The location's control carries it, so
  # it is not a signal there — and it stays out of the run-wide set, where it would hide the
  # same header appearing at another location.
  it "holds what a location's control provokes against that location, from calibration on" do
    backend = HeaderBackend.new(origin, "secret", count_params: true)
    c = M::Config.new
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    report = M::Baseline.new(backend, base, c).calibrate([M::Location::Query], {M::Location::Query => 8})
    report.header_controls[M::Location::Query].should eq(Set{"x-count"})
    report.header_seen.should eq(Set(String).new)

    findings = mine(HeaderBackend.new(origin, "secret", count_params: true), names + ["secret"])
    findings.map(&.name).should eq(["secret"])
  end

  # After calibration every other response carries `X-Cache`: each probe has it and the control
  # sent right after does not, which is exactly what a real header-only parameter looks like in
  # one sample. Nothing is hidden.
  it "reports nothing for a header that alternates between requests" do
    backend = HeaderBackend.new(origin, alternate_after: 3)
    mine(backend, names).should be_empty
    backend.sent.should be < 60
  end
end
