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

  def initialize(@origin : F::Origin, @calm : Int32, @secret : String? = nil)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first? || ""
    body = "BASELINE BODY CONTENT"
    body += "x" * ((@sent * 37) % 200) if @sent > @calm
    body += "y" * 2000 if (s = @secret) && line.includes?("#{s}=")
    head = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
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

describe "Gori::Miner::Engine: a page whose size wanders" do
  origin = F::Origin.new("http", "h", 80)
  names = (1..300).map { |i| "p#{i}" }

  it "reports nothing when calibration underestimated the page's own jitter" do
    backend = WanderingBackend.new(origin, calm: 3)
    mine(backend, names).should be_empty
    # A control shows the page moving by itself and the bands grow; without it every bucket
    # bisects to its names (hundreds of requests) and many of them confirm.
    backend.sent.should be < 60
  end

  it "still finds a parameter whose effect is larger than the jitter" do
    findings = mine(WanderingBackend.new(origin, calm: 3, secret: "secret"), names + ["secret"])
    findings.map(&.name).should eq(["secret"])
  end
end
