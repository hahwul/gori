require "../spec_helper"

private alias F = Gori::Fuzz

# A backend that fails every send with a network-shaped error — the retry loop's input.
private class FailingBackend < F::Backend
  getter sent = 0

  def initialize(@origin : F::Origin)
  end

  def origin : F::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection refused")
  end
end

# Answers the n-th send with a 302 to `locs[n]` while there is one, then 200. `h2` is what
# `Backend#http2?` reports, so a spec can see what the engine writes on an h2 hop.
private class HopBackend < F::Backend
  getter sent = [] of String
  # Runs after each reply is built — a spec stops the engine from inside a send with it.
  property on_send : Proc(Int32, Nil)? = nil

  def initialize(@origin : F::Origin, @locs : Array(String?), @h2 : Bool = false)
  end

  def origin : F::Origin
    @origin
  end

  def http2? : Bool
    @h2
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent << String.new(bytes)
    loc = @locs[@sent.size - 1]?
    head = if loc
             "HTTP/1.1 302 Found\r\nLocation: #{loc}\r\nContent-Length: 0\r\n\r\n"
           else
             "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
           end.to_slice
    @on_send.try(&.call(@sent.size))
    Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private def one_payload(tpl : String, cfg : F::Config) : F::Generator
  F::Generator.new(F::Template.parse(tpl), [F::PayloadSet.new(F::InlineList.new(["1"]))], cfg)
end

private def follow(origin : F::Origin, locs : Array(String?) | Array(String), h2 : Bool = false,
                   tpl : String = "GET /dir/start?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n") : Array(String)
  cfg = F::Config.new(concurrency: 1, follow_redirects: true, max_redirects: 5)
  be = HopBackend.new(origin, locs.map(&.as(String?)), h2)
  F::Engine.new(one_payload(tpl, cfg), F::Matcher.new, be, cfg).run { }
  be.sent
end

private def request_lines(sent : Array(String)) : Array(String)
  sent.map { |r| r.lines.first }
end

describe "Fuzz::Engine — a stop stops" do
  it "does not re-send a failed payload after stop, even with --retries pending" do
    cfg = F::Config.new(concurrency: 1, retries: 5, retry_pause: 60.milliseconds)
    be = FailingBackend.new(F::Origin.new("http", "h", 80))
    engine = F::Engine.new(one_payload("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, be, cfg)
    results = [] of F::Result
    done = Channel(Nil).new(1)
    spawn do
      engine.run { |ev| results << ev.result if ev.is_a?(F::ResultEvent) }
      done.send(nil)
    end
    sleep 20.milliseconds # inside the first retry pause
    engine.stop
    done.receive
    be.sent.should eq(1) # the attempt that was in flight; none of the five retries
    results.size.should eq(1)
    results[0].error.should eq("connection refused")
    results[0].resent_count.should eq(0) # no re-send happened, so none is claimed
  end

  it "does not follow a redirect hop after stop — the 3xx in hand is the row" do
    cfg = F::Config.new(concurrency: 1, follow_redirects: true, max_redirects: 5)
    be = HopBackend.new(F::Origin.new("http", "h", 80), ["/a", "/b", "/c"] of String?)
    engine = F::Engine.new(one_payload("GET /start?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, be, cfg)
    # The stop lands while the payload's own send is in flight (its 302 is being answered).
    be.on_send = ->(n : Int32) { engine.stop if n == 1 }
    results = [] of F::Result
    engine.run { |ev| results << ev.result if ev.is_a?(F::ResultEvent) }
    be.sent.size.should eq(1) # the payload; not one hop of the three on offer
    results.size.should eq(1)
    results[0].status.should eq(302)
    results[0].error.should be_nil # nothing failed — the chain was not started
  end
end

describe "Fuzz::Engine#follow_redirects — what the row says about the hops" do
  it "counts the hops that replaced the payload's own answer" do
    cfg = F::Config.new(concurrency: 1, follow_redirects: true, max_redirects: 5)
    {["/a", "/b"] of String? => 2, [nil] of String? => 0}.each do |locs, count|
      be = HopBackend.new(F::Origin.new("http", "h", 80), locs)
      rows = [] of F::Result
      F::Engine.new(one_payload("GET /start?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, be, cfg)
        .run { |ev| rows << ev.result if ev.is_a?(F::ResultEvent) }
      rows[0].status.should eq(200)
      rows[0].redirects.should eq(count)
    end
  end
end

describe "Fuzz::Engine#follow_redirects — resolving the Location" do
  it "follows a RELATIVE reference against the request that was answered" do
    sent = follow(F::Origin.new("http", "h", 80), ["next?x=1", "?y=2", "../up", "sub/leaf", nil])
    request_lines(sent).should eq([
      "GET /dir/start?q=1 HTTP/1.1",
      "GET /dir/next?x=1 HTTP/1.1", # relative to /dir/
      "GET /dir/next?y=2 HTTP/1.1", # query-only: same path, new query
      "GET /up HTTP/1.1",           # dot-segment climbs out of /dir/
      "GET /sub/leaf HTTP/1.1",     # …and the next hop resolves against /up
    ])
  end

  it "treats scheme and host case-insensitively on an absolute-form Location" do
    sent = follow(F::Origin.new("http", "h", 80), ["HTTP://H/abs", nil])
    request_lines(sent).should eq(["GET /dir/start?q=1 HTTP/1.1", "GET /abs HTTP/1.1"])
  end

  it "still refuses a cross-origin, cross-scheme, or unsafe Location" do
    follow(F::Origin.new("http", "h", 80), ["http://other/x"]).size.should eq(1)
    follow(F::Origin.new("http", "h", 80), ["https://h/x"]).size.should eq(1)
    follow(F::Origin.new("http", "h", 80), ["//other/x"]).size.should eq(1)
    follow(F::Origin.new("http", "h", 80), ["/a b"]).size.should eq(1)
    follow(F::Origin.new("http", "h", 80), ["a b"]).size.should eq(1)
  end

  # A template with no `Host:` of its own: the hop falls back to the dial origin's authority.
  it "brackets an IPv6 literal in the hop's Host header" do
    hostless = "GET /dir/start?q=§a§ HTTP/1.1\r\n\r\n"
    sent = follow(F::Origin.new("http", "::1", 8080), ["/x", nil], tpl: hostless)
    sent[1].should contain("Host: [::1]:8080\r\n")
    sent = follow(F::Origin.new("https", "::1", 443), ["/x", nil], tpl: hostless)
    sent[1].should contain("Host: [::1]\r\n") # default port omitted
  end

  # A vhost dialled by address: the hop addresses the vhost the template addressed, and an
  # absolute `Location` naming that vhost is same-origin — the hop dials the same socket.
  it "writes the template's own Host on the hop, and follows an absolute Location to it" do
    vhost = "GET /start?q=§a§ HTTP/1.1\r\nHost: app.internal\r\n\r\n"
    sent = follow(F::Origin.new("http", "10.0.0.5", 80), ["/next", "http://APP.internal/abs", nil], tpl: vhost)
    request_lines(sent).should eq(["GET /start?q=1 HTTP/1.1", "GET /next HTTP/1.1", "GET /abs HTTP/1.1"])
    sent[1].should contain("\r\nHost: app.internal\r\n")
    sent[2].should contain("\r\nHost: app.internal\r\n")
    # The dial origin's own authority is still same-origin; another host still is not.
    follow(F::Origin.new("http", "10.0.0.5", 80), ["http://10.0.0.5/x", nil], tpl: vhost).size.should eq(2)
    follow(F::Origin.new("http", "10.0.0.5", 80), ["http://other/x"], tpl: vhost).size.should eq(1)
  end

  # Two `Host:` lines, or one gori could not write back into a line it authors, are tests of
  # their own: the hop uses the dial origin rather than pick one or splice the bytes.
  it "falls back to the dial origin for a duplicated or unwritable template Host" do
    dup = "GET /s?q=§a§ HTTP/1.1\r\nHost: a.test\r\nHost: b.test\r\n\r\n"
    follow(F::Origin.new("http", "10.0.0.5", 80), ["/x", nil], tpl: dup)[1].should contain("\r\nHost: 10.0.0.5\r\n")
    spaced = "GET /s?q=§a§ HTTP/1.1\r\nHost: a.test evil\r\n\r\n"
    follow(F::Origin.new("http", "10.0.0.5", 80), ["/x", nil], tpl: spaced)[1].should contain("\r\nHost: 10.0.0.5\r\n")
  end

  it "writes no Connection: close on an h2 hop (a connection-specific field h2 forbids)" do
    h1 = follow(F::Origin.new("https", "h", 443), ["/x", nil], h2: false)
    h1[1].should contain("Connection: close\r\n")
    h2 = follow(F::Origin.new("https", "h", 443), ["/x", nil], h2: true)
    h2[1].should_not contain("Connection")
    h2[1].should eq("GET /x HTTP/1.1\r\nHost: h\r\n\r\n")
  end
end

# A hop that FAILED: the row keeps the payload's own 3xx and notes the hop on `error`.
private class RefusedHopBackend < F::Backend
  def initialize(@origin : F::Origin)
    @n = 0
  end

  def origin : F::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @n += 1
    if @n == 1
      head = "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 2\r\n\r\n".to_slice
      Gori::Repeater::Result.new(head, "ok".to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
    else
      Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "connection refused")
    end
  end
end

describe "Fuzz::Matcher — a row whose redirect hop was refused" do
  it "is still matched on the payload's own response" do
    cfg = F::Config.new(concurrency: 1, follow_redirects: true)
    matcher = F::Matcher.new
    matcher.match_status = "302"
    be = RefusedHopBackend.new(F::Origin.new("http", "h", 80))
    results = [] of F::Result
    F::Engine.new(one_payload("GET /start?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), matcher, be, cfg).run do |ev|
      results << ev.result if ev.is_a?(F::ResultEvent)
    end
    results.size.should eq(1)
    r = results[0]
    r.status.should eq(302)
    r.error.not_nil!.should start_with(F::REDIRECT_HOP_REFUSED)
    r.matched?.should be_true # the 302 IS the open-redirect finding
  end

  it "is still not matched when the row itself is a failed send" do
    m = F::Matcher.new
    m.match_status = "302"
    dead = Gori::Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, "#{F::REDIRECT_HOP_REFUSED}x")
    job = F::Job.new(0_i64, ["1"], nil, Bytes.new(0))
    m.build(job, dead).matched?.should be_false # no response to match on
  end
end

# `baseline_request` raising is the one way `run_race` can fail before its first dial.
private class ExplodingGenerator < F::Generator
  def baseline_request : Bytes
    raise Gori::Error.new("chain exploded")
  end
end

describe "Fuzz::Engine#run_race — a raise before the release" do
  it "reports an ErrorEvent, then Done, instead of a silent empty run" do
    cfg = F::Config.new(concurrency: 1, race_count: 2)
    tpl = F::Template.parse("GET /race HTTP/1.1\r\nHost: h\r\n\r\n")
    gen = ExplodingGenerator.new(tpl, [] of F::PayloadSet, cfg)
    be = FailingBackend.new(F::Origin.new("http", "h", 80))
    events = [] of F::Event
    F::Engine.new(gen, F::Matcher.new, be, cfg).run { |ev| events << ev }
    errors = events.select(F::ErrorEvent)
    errors.size.should eq(1)
    errors[0].message.should eq("chain exploded")
    events.last.should be_a(F::DoneEvent)
    be.sent.should eq(0)
  end
end

# Answers send n with a 302 to locs[n] (a Proc of the request), else 200.
private class HopReflectBackend < F::Backend
  getter sent = [] of String

  def initialize(@origin : F::Origin, @locs : Array(Proc(String, String?)))
  end

  def origin : F::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    req = String.new(bytes)
    @sent << req
    loc = @locs[@sent.size - 1]?.try(&.call(req))
    head = (loc ? "HTTP/1.1 302 Found\r\nLocation: #{loc}\r\nContent-Length: 0\r\n\r\n" : "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n").to_slice
    Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private def run_hops(origin, tpl, payload, locs : Array(Proc(String, String?)))
  cfg = F::Config.new(concurrency: 1, follow_redirects: true, max_redirects: 5)
  gen = F::Generator.new(F::Template.parse(tpl), [F::PayloadSet.new(F::InlineList.new([payload]))], cfg)
  be = HopReflectBackend.new(origin, locs)
  results = [] of F::Result
  F::Engine.new(gen, F::Matcher.new, be, cfg).run { |ev| results << ev.result if ev.is_a?(F::ResultEvent) }
  {be.sent, results}
end

private def hop_host_of(req : String) : String?
  req.lines.find(&.downcase.starts_with?("host:")).try(&.[5..].strip)
end

# Redirect hops and the template Host (round-3 audit): only the template's own Host, as a bare
# authority, on the dial port; a Location naming the dial address takes that address.
describe "Fuzz redirect hops and the template Host" do
  # Host-header injection sweep: the server builds an absolute Location from the Host it was sent.
  it "keeps a Host-header payload's reflected absolute Location as the row" do
    reflect = ->(r : String) { "http://#{hop_host_of(r)}/login".as(String?) }
    sent, results = run_hops(F::Origin.new("http", "10.0.0.5", 80), "GET /reset HTTP/1.1\r\nHost: §a§\r\n\r\n", "evil.test",
      [reflect, ->(_r : String) { nil.as(String?) }])
    sent.size.should eq(1)
    results[0].status.should eq(302)
  end

  it "sends a Location naming the dial address with that address as Host" do
    sent, _ = run_hops(F::Origin.new("http", "10.0.0.5", 80), "GET /s?q=§a§ HTTP/1.1\r\nHost: app.internal\r\n\r\n", "1",
      [->(_r : String) { "http://10.0.0.5/x".as(String?) }, ->(_r : String) { nil.as(String?) }])
    sent.size.should eq(2)
    hop_host_of(sent[1]).should eq("10.0.0.5")
  end

  it "does not follow a Location on another port than the one dialled" do
    sent, _ = run_hops(F::Origin.new("http", "h.test", 8080), "GET /s?q=§a§ HTTP/1.1\r\nHost: h.test\r\n\r\n", "1",
      [->(_r : String) { "http://h.test/other-port".as(String?) }, ->(_r : String) { nil.as(String?) }])
    sent.size.should eq(1)
  end

  it "keeps an IPv6 Host spelling on the hop" do
    sent, _ = run_hops(F::Origin.new("http", "::1", 8080), "GET /s?q=§a§ HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n", "1",
      [->(_r : String) { "/n".as(String?) }, ->(_r : String) { nil.as(String?) }])
    hop_host_of(sent[1]).should eq("[::1]:8080")
    sent, _ = run_hops(F::Origin.new("http", "::1", 8080), "GET /s?q=§a§ HTTP/1.1\r\nHost: ::1\r\n\r\n", "1",
      [->(_r : String) { "/n".as(String?) }, ->(_r : String) { nil.as(String?) }])
    hop_host_of(sent[1]).should eq("[::1]:8080")
  end

  it "falls back to the dial origin for a Host with userinfo" do
    sent, _ = run_hops(F::Origin.new("http", "10.0.0.5", 80), "GET /s?q=§a§ HTTP/1.1\r\nHost: u@evil.test\r\n\r\n", "1",
      [->(_r : String) { "/n".as(String?) }, ->(_r : String) { nil.as(String?) }])
    hop_host_of(sent[1]).should eq("10.0.0.5")
  end

  it "falls back to the dial origin for a Host with a path" do
    sent, _ = run_hops(F::Origin.new("http", "10.0.0.5", 80), "GET /dir/s?q=§a§ HTTP/1.1\r\nHost: a.test/zz\r\n\r\n", "1",
      [->(_r : String) { "next".as(String?) }, ->(_r : String) { nil.as(String?) }])
    sent[1].lines.first.should eq("GET /dir/next HTTP/1.1")
    hop_host_of(sent[1]).should eq("10.0.0.5")
  end
end

# Fails every send part-way through its answer, and notes when each one came.
private class CutBackend < F::Backend
  getter times = [] of Time::Instant
  # As HTTP/3 reports a request that was sent and heard nothing.
  property? silent = false

  def http3? : Bool
    silent?
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @times << Time.instant
    head = silent? ? Bytes.empty : "HTTP/1.1 200 OK\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, nil, nil, 1_i64, "Connection reset by peer", delivered: true)
  end
end

describe "Fuzz::Engine — --retries" do
  # The origin had begun its answer, so it had acted on the request.
  it "does not send a POST again once the origin has answered part of it" do
    {"POST" => 1, "GET" => 3}.each do |method, sends|
      cfg = F::Config.new(concurrency: 1, retries: 2, retry_pause: 0.seconds)
      cut = CutBackend.new
      F::Engine.new(one_payload("#{method} /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, cut, cfg).run { }
      cut.times.size.should eq(sends), method
    end
  end

  it "sends a POST again over HTTP/3 when nothing at all came back" do
    cfg = F::Config.new(concurrency: 1, retries: 2, retry_pause: 0.seconds)
    silent = CutBackend.new
    silent.silent = true
    F::Engine.new(one_payload("POST /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, silent, cfg).run { }
    silent.times.size.should eq(3)
  end

  it "takes a rate slot for each re-send" do
    cfg = F::Config.new(concurrency: 1, retries: 4, retry_pause: 0.seconds, rps: 50.0)
    cut = CutBackend.new
    F::Engine.new(one_payload("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n", cfg), F::Matcher.new, cut, cfg).run { }
    cut.times.size.should eq(5)
    (cut.times.last - cut.times.first).should be >= 70.milliseconds
  end
end

# Every connection it is handed has gone stale: each send goes out twice, as a pool does it.
private class StaleBackend < F::Backend
  getter times = [] of Time::Instant
  getter refusals = [] of String
  @veto : Proc(String?, String?)? = nil

  def resend_veto=(veto : Proc(String?, String?)) : Nil
    @veto = veto
  end

  def origin : F::Origin
    F::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @times << Time.instant
    if err = @veto.try(&.call(nil))
      @refusals << err # the row keeps the failure the first copy got
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 1_i64, "connection closed before a response")
    end
    @times << Time.instant
    head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, Bytes.empty, Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end
end

private def payloads_of(count : Int32, cfg : F::Config) : F::Generator
  F::Generator.new(F::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
    [F::PayloadSet.new(F::InlineList.new((1..count).map(&.to_s)))], cfg)
end

describe "Fuzz::Engine — a request sent again on a fresh connection" do
  # It went out at once, so a run held to 50 a second sent 100.
  it "takes a rate slot of its own" do
    cfg = F::Config.new(concurrency: 1, retries: 0, rps: 50.0)
    stale = StaleBackend.new
    F::Engine.new(payloads_of(3, cfg), F::Matcher.new, stale, cfg).run { }
    stale.times.size.should eq(6)
    (stale.times.last - stale.times.first).should be >= 80.milliseconds # five gaps of 20 ms
  end

  it "is not sent, nor counted, once the run is stopped in that wait" do
    cfg = F::Config.new(concurrency: 1, retries: 0, rps: 1.0)
    stale = StaleBackend.new
    engine = F::Engine.new(payloads_of(3, cfg), F::Matcher.new, stale, cfg)
    spawn do
      sleep 50.milliseconds
      engine.stop
    end
    done = nil.as(F::Progress?)
    started = Time.instant
    engine.run { |ev| done = ev.progress if ev.is_a?(F::DoneEvent) }
    (Time.instant - started).should be < 800.milliseconds
    stale.times.size.should eq(1)
    stale.refusals.size.should eq(1)
    done.not_nil!.requests.should eq(1)
  end
end
