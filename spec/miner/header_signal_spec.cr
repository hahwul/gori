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
                 @alternate_after : Int32 = Int32::MAX, @echo : Bool = false,
                 @mode_limit : Int32 = Int32::MAX, @bad_gateway_at : Int32 = 0,
                 @server : Bool = false, @name_headers : Bool = false,
                 @unique_header : Bool = false, @fail_controls_from : Int32 = Int32::MAX)
    @sightings = 0
  end

  # Every query parameter but `q` comes back as a response header of the same NAME.
  private def name_headers(line : String) : String
    return "X-Req-#{@sent}: 1\r\n" if @unique_header # a header NAME minted per response
    return "" unless @name_headers
    target = line.split(' ')[1]? || ""
    query = target.partition('?')[2]
    query.split('&').reject(&.starts_with?("q=")).join { |pair| "#{pair.partition('=')[0]}: 1\r\n" }
  end

  # A control is the request that carries made-up names: neither the secret nor `p1`, `p2` ...
  private def drops?(line : String) : Bool
    @sent == @fail_at || (@sent >= @fail_controls_from && line.matches?(/[?&](?!q=|p\d+=|#{@secret}=)[^=& ]+=/))
  end

  # What the secret, when it is in the request line, adds to the response head.
  private def secret_header(line : String) : String
    return "" unless (s = @secret) && (at = line.index("#{s}="))
    @sightings += 1
    return "" if @sightings > @mode_limit
    value = line[(at + s.size + 1)..].split(/[& ]/).first
    @echo ? "X-Echo: #{value}\r\n" : "X-Mode: on\r\n"
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first? || ""
    extra = @server ? "Server: t\r\n" : "" # a constant header, as every real origin has
    extra += secret_header(line)
    extra += name_headers(line)
    extra += "X-Warn: slow down\r\n" if @sent >= @warn_from
    extra += "X-Cache: HIT\r\n" if @sent == @cache_at
    extra += "X-Cache: HIT\r\n" if @sent > @alternate_after && @sent.even?
    extra += "X-Count: many\r\n" if @count_params && line.count('=') > 1 # any injected parameter
    return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection reset") if drops?(line)
    if @sent == @bad_gateway_at
      head = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 3\r\n\r\n".to_slice
      return Gori::Repeater::Result.new(head, "bad".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
    end
    body = "BASELINE BODY CONTENT"
    head = "HTTP/1.1 200 OK\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end

private def mine(backend : F::Backend, names : Array(String)) : Array(M::Finding)
  c = M::Config.new
  c.values = [] of String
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
    # Every control for the one header-only bucket fails: no verdict, so no finding from it.
    backend = HeaderBackend.new(origin, "secret", fail_controls_from: 4)
    c = M::Config.new
    c.values = [] of String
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
    c.values = [] of String
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    report = M::Baseline.new(backend, base, c).calibrate([M::Location::Query], {M::Location::Query => 8})
    report.header_controls[M::Location::Query].should eq(Set{"x-count", "=x-count: many"})
    report.header_seen.should eq(Set(String).new)

    # …and through the run: the secret's bucket sends controls, each of which carries
    # `X-Count`. Learning from them must not put this location's own header in the run-wide set.
    engine = M::Engine.new(base, http2: false, names: names + ["secret"],
      backend: HeaderBackend.new(origin, "secret", count_params: true), config: c)
    found = [] of String
    engine.run { |ev| found << ev.finding.name if ev.is_a?(M::FindingEvent) }
    found.should eq(["secret"])
    engine.@report.not_nil!.header_seen.not_nil!.includes?("x-count").should be_false
  end

  # After calibration every other response carries `X-Cache`: each probe has it and the control
  # sent right after does not, which is exactly what a real header-only parameter looks like in
  # one sample. Nothing is hidden.
  it "reports nothing for a header that alternates between requests" do
    backend = HeaderBackend.new(origin, alternate_after: 3)
    mine(backend, names).should be_empty
    backend.sent.should be < 60
  end

  # The canary comes back in a header calibration never saw. That is a reflection, judged by
  # its canary — the header-only rule must not swallow it.
  it "reports a name whose value is reflected into a new response header" do
    findings = mine(HeaderBackend.new(origin, "secret", echo: true), names + ["secret"])
    findings.map { |f| {f.name, f.evidence} }.should eq([{"secret", M::Evidence::Reflection}])
  end

  # The header follows the name on its first three sightings (the bucket probe and two confirm
  # rounds) and then stops. A majority would call that a finding; every round has to agree.
  it "drops a header-only candidate that misses one confirm round" do
    backend = HeaderBackend.new(origin, "secret", mode_limit: 3)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    engine = M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c)
    engine.run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    done.not_nil!.names_done.should eq(1)
    done.not_nil!.names_untested.should eq(0)
    # The header came and went with the name in the request: learned as noise.
    engine.@report.not_nil!.header_seen.not_nil!.includes?("x-mode").should be_true
  end

  # Send 8 is one of the three confirm rounds (2 stability, 1 control, the bucket probe and its
  # 2 controls, then the rounds). It comes back a 502: a different page, which says nothing
  # about the header. The round is asked again — and the real header is NOT learned as noise.
  it "does not learn a real header as noise from one unrelated error page" do
    backend = HeaderBackend.new(origin, "secret", bad_gateway_at: 8, server: true)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    done = nil.as(M::Progress?)
    engine = M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c)
    engine.run { |ev| done = ev.progress if ev.is_a?(M::DoneEvent) }
    done.not_nil!.found.should eq(1)
    done.not_nil!.names_untested.should eq(0)
    engine.@report.not_nil!.header_seen.not_nil!.includes?("x-mode").should be_false
  end

  # One control lost to a dropped connection is not the end of its bucket.
  it "judges a bucket again when its control failed once" do
    backend = HeaderBackend.new(origin, "secret", fail_at: 5)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: names + ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.map(&.name).should eq(["secret"])
    done.not_nil!.names_done.should eq(41)
    done.not_nil!.names_untested.should eq(0)
  end

  # The bucket's only metric difference is a new header that carries the canary, and its
  # controls fail. The reflection needs no control and is still reported; the other names go
  # out again without it, and are clean.
  it "keeps a reflection when the header control of its bucket fails" do
    backend = HeaderBackend.new(origin, "secret", echo: true, fail_controls_from: 4)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: names + ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.map { |f| {f.name, f.evidence} }.should eq([{"secret", M::Evidence::Reflection}])
    done.not_nil!.names_untested.should eq(0)
    done.not_nil!.names_done.should eq(41)
  end

  # Send 10 is the control after the confirm rounds (2 stability, 1 control, the bucket probe,
  # its 2 controls, 3 rounds). No control, no verdict, so the candidate is asked once more.
  it "asks a header candidate again when the control after its rounds fails" do
    backend = HeaderBackend.new(origin, "secret", fail_at: 10)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.map(&.name).should eq(["secret"])
    done.not_nil!.names_untested.should eq(0)
    done.not_nil!.errors.should eq(1)
  end

  # Every control fails from the bucket's first one on: untested, never clean.
  it "counts a header candidate untested when no control is answered" do
    backend = HeaderBackend.new(origin, "secret", fail_controls_from: 4)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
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
    backend.sent.should be < 20
  end

  # Send 10 is the control after the confirm rounds, and it comes back a 502. An error page is
  # no control: the candidate is asked once more, and the baseline's constant header is not
  # struck from the run's expectations.
  it "does not learn from a control that answered with an error page" do
    backend = HeaderBackend.new(origin, "secret", bad_gateway_at: 10, server: true)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    engine = M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c)
    engine.run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.map(&.name).should eq(["secret"])
    done.not_nil!.names_untested.should eq(0)
    engine.@report.not_nil!.header_always.includes?("server").should be_true
    engine.@report.not_nil!.header_seen.not_nil!.includes?("x-mode").should be_false
  end

  # Send 5 is the first confirm round, which carries a made-up name beside the reflected one.
  # The name was answered with others beside it before, so the made-up one may be what failed:
  # the round goes out again without it.
  it "asks a reflection round again without its made-up name when it failed" do
    backend = HeaderBackend.new(origin, "secret", echo: true, fail_at: 5)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.retries = 0
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.map { |f| {f.name, f.confidence} }.should eq([{"secret", M::Confidence::Confirmed}])
    done.not_nil!.errors.should eq(0)
    done.not_nil!.names_untested.should eq(0)
  end

  # An httpbin `/response-headers` style endpoint: every candidate "adds a header". The control's
  # own made-up names come back as header names at calibration, and the signal is switched off
  # for the location instead of confirming the whole wordlist.
  it "reports nothing where parameter names become response header names" do
    backend = HeaderBackend.new(origin, name_headers: true)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
    found = [] of String
    notes = [] of String?
    engine.run do |ev|
      found << ev.finding.name if ev.is_a?(M::FindingEvent)
      notes << ev.note if ev.is_a?(M::BaselineEvent)
    end
    found.should be_empty
    engine.@report.not_nil!.header_muted.includes?(M::Location::Query).should be_true
    backend.sent.should eq(3 + 1) # calibration and the one bucket: no control, no bisection
    # …and the operator is told the signal is off there.
    notes.compact.join.should contain("response-header findings disabled")
  end

  # Every response carries a header whose NAME is new. No control can ever explain the probe,
  # so after a few controls that each brought a name nobody had seen, the location's header
  # names stop being read — and a second baseline event says so.
  it "stops reading header names that change by themselves, and says so" do
    backend = HeaderBackend.new(origin, unique_header: true)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    engine = M::Engine.new(base, http2: false, names: names, backend: backend, config: c)
    found = [] of String
    notes = [] of String?
    engine.run do |ev|
      found << ev.finding.name if ev.is_a?(M::FindingEvent)
      notes << ev.note if ev.is_a?(M::BaselineEvent)
    end
    found.should be_empty
    engine.@report.not_nil!.header_muted.includes?(M::Location::Query).should be_true
    notes.compact.join.should contain("keep changing by themselves at query")
    backend.sent.should be < 30
  end

  # Two locations, each muted in turn. The surfaces keep only the latest baseline note, so the
  # last one has to name both.
  it "names every muted location in the latest note" do
    backend = HeaderBackend.new(origin, unique_header: true)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    c.locations = [M::Location::Query, M::Location::Headers]
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    notes = [] of String?
    M::Engine.new(base, http2: false, names: names, backend: backend, config: c).run do |ev|
      notes << ev.note if ev.is_a?(M::BaselineEvent)
    end
    last = notes.compact.last
    last.should contain("at query")
    last.should contain("at headers")
  end
end
