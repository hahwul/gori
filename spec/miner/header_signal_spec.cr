require "../spec_helper"

private alias M = Gori::Miner
private alias F = Gori::Fuzz

# A stable page. `secret` in the query adds an `X-Mode` response header and nothing else; from
# request `warn_from` on, EVERY response carries `X-Warn` whatever was asked.
private class HeaderBackend < F::Backend
  getter origin : F::Origin
  getter sent : Int32 = 0

  def initialize(@origin : F::Origin, @secret : String? = nil, @warn_from : Int32 = Int32::MAX)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    line = String.new(bytes).lines.first? || ""
    extra = ""
    extra += "X-Mode: on\r\n" if (s = @secret) && line.includes?("#{s}=")
    extra += "X-Warn: slow down\r\n" if @sent >= @warn_from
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
end
