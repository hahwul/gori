require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A page whose size wanders by itself. The calibration samples happen to land together (the
# first `calm` responses are identical), so the bands start far too tight; every later response
# carries a different amount of filler, whatever was asked. `secret` adds a block bigger than
# any of it.
private class WanderingBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @calm : Int32, @secret : String? = nil,
                 @header_secret : String? = nil, @fail : Set(Int32) = Set(Int32).new,
                 @echo : String? = nil, @header_limit : Int32 = Int32::MAX,
                 @wander : Int32? = nil)
    @header_hits = 0
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    return Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection reset") if @fail.includes?(@sent)
    line = String.new(bytes).lines.first? || ""
    extra = ""
    if (h = @header_secret) && line.includes?("#{h}=")
      @header_hits += 1
      extra = "X-Mode: on\r\n" if @header_hits <= @header_limit
    end
    body = "BASELINE BODY CONTENT"
    if @sent > @calm
      body += "x" * (@wander || ((@sent * 37) % 200))
    end
    body += "y" * 2000 if (s = @secret) && line.includes?("#{s}=")
    if (e = @echo) && (at = line.index("#{e}="))
      body += " echoed #{line[(at + e.size + 1)..].split(/[& ]/).first} " + "z" * 500 # the canary, and bulk
    end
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

describe "Gori::Miner::Engine: a page whose size wanders" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..300).map { |i| "p#{i}" }

  it "reports nothing when calibration underestimated the page's own jitter" do
    backend = WanderingBackend.new(origin, calm: 3)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 2
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    found = [] of String
    notes = [] of String?
    M::Engine.new(base, http2: false, names: names, backend: backend, config: c).run do |ev|
      found << ev.finding.name if ev.is_a?(M::FindingEvent)
      notes << ev.note if ev.is_a?(M::BaselineEvent)
    end
    found.should be_empty
    # A wider band can hide a smaller effect, so the run says it widened.
    notes.compact.join.should contain("varies by itself")
    # A control shows the page moving by itself and the bands grow; without it every bucket
    # bisects to its names (hundreds of requests) and many of them confirm.
    backend.sent.should be < 60
  end

  it "still finds a parameter whose effect is larger than the jitter" do
    findings = mine(WanderingBackend.new(origin, calm: 3, secret: "secret"), names + ["secret"])
    findings.map(&.name).should eq(["secret"])
  end

  # The secret's only trace is a response header, on a page whose size wanders. Once the bands
  # have grown the probe is calm in every metric and differs only in its headers — it must then
  # be asked the header question, not written off because it is no longer a length signal.
  it "still finds a header-only parameter while the bands are being widened" do
    findings = mine(WanderingBackend.new(origin, calm: 3, header_secret: "hdr"), names + ["hdr"])
    findings.map { |f| {f.name, f.evidence} }.should eq([{"hdr", M::Evidence::ResponseHeaders}])
  end

  # Sends 7 and 9 are the controls of the two confirm rounds (2 stability, 1 control, the
  # bucket probe, its control, then probe/control twice). With no control there is no verdict,
  # so the candidate that showed signal is asked once more.
  it "asks a candidate again when its confirm controls fail" do
    backend = WanderingBackend.new(origin, calm: 1000, secret: "secret", fail: Set{7, 9})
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
    done.not_nil!.errors.should eq(2)
  end

  # The value is reflected, and the reflection also moves the page past its length band. A
  # reflection is judged by its canary: no control is sent for it, so a target that fails
  # every other request from here on (as a control would have been) cannot cost the finding.
  it "confirms a reflection without a control" do
    backend = WanderingBackend.new(origin, calm: 1000, echo: "cb")
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    M::Engine.new(base, http2: false, names: ["cb"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
    end
    findings.map { |f| {f.name, f.evidence, f.confidence} }
      .should eq([{"cb", M::Evidence::Reflection, M::Confidence::Confirmed}])
    # 2 stability, 1 control, the bucket probe, and two confirm rounds: every name in the
    # bucket reflected, so nothing is left to hold against a control.
    backend.sent.should eq(3 + 1 + 2)
  end

  # The header shows up once, enough to nominate the name, and never again. Every later body
  # sits outside the calibration band and inside the slack a control just taught. That round
  # is a miss, not an untested name.
  it "treats a calm header miss as tested when the page's own size already widened the band" do
    backend = WanderingBackend.new(origin, calm: 3, header_secret: "hdr", header_limit: 1, wander: 80)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: ["hdr"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    done.not_nil!.names_untested.should eq(0)
    done.not_nil!.names_done.should eq(1)
  end

  # Round 1 reproduces the length and no round after it does. A page that wanders does that by
  # itself; a parameter that changes the size changes it every time. Tested, and not a finding.
  it "drops a size that one confirm round reproduced and the next did not" do
    backend = LengthThenHeaderBackend.new(origin)
    c = M::Config.new
    c.values = [] of String
    c.concurrency = 1
    c.stability_rounds = 2
    base = "GET /search?q=1 HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
    findings = [] of M::Finding
    done = nil.as(M::Progress?)
    M::Engine.new(base, http2: false, names: ["secret"], backend: backend, config: c).run do |ev|
      findings << ev.finding if ev.is_a?(M::FindingEvent)
      done = ev.progress if ev.is_a?(M::DoneEvent)
    end
    findings.should be_empty
    done.not_nil!.names_untested.should eq(0)
  end
end

# `secret` lengthens the body on its first two sightings (the bucket and the first confirm
# round) and, on the third, leaves the body alone and adds one response header.
private class LengthThenHeaderBackend < F::Backend
  getter origin : F::Origin

  def initialize(@origin : F::Origin)
    @secret_hits = 0
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    line = String.new(bytes).lines.first? || ""
    body = "BASELINE BODY CONTENT"
    extra = ""
    if line.includes?("secret=")
      @secret_hits += 1
      if @secret_hits <= 2
        body += "y" * 2000
      elsif @secret_hits == 3
        extra = "X-Once: 1\r\n"
      end
    end
    head = "HTTP/1.1 200 OK\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1000_i64)
  end
end
