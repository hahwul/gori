require "./spec_helper"
require "../src/gori/cache_poisoning"
require "compress/gzip"

private alias CP = Gori::CachePoisoning
private alias AZ = Gori::Authorize

# A tiny cache in front of an origin that reflects `X-Forwarded-Host` and the `utm` param into
# the page. The cache keys on the path and query, minus `utm` unless `keyed_param`, plus
# `X-Forwarded-Host` only when `keyed_header`.
private class PoisonOrigin < Gori::Fuzz::Backend
  getter sent = [] of String
  @entries = {} of String => {String, Bytes}
  @seen : String? = nil
  @refused = 0_i64

  def initialize(*, @keyed_header = false, @keyed_param = false, @ignore_buster = false,
                 @caches = true, @gzip = false, @in_location = false, @sticky = false,
                 @refuse : String? = nil, @fail = false, @announce = true, @cold_first = 0,
                 @keyed_cookie = false)
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "h.test", 443)
  end

  def blocked : Int64
    @refused
  end

  def blocked_reason : String?
    @refused > 0 ? @refuse : nil
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    text = String.new(bytes)
    @sent << text
    if reason = @refuse
      @refused += 1
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, reason)
    end
    return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, "connection refused") if @fail
    xfh, utm, key = read(text)
    cold = @sent.size <= @cold_first
    if @caches && !cold && (hit = @entries[key]?)
      return respond(hit[0] + (@announce ? "X-Cache: HIT\r\nAge: 5\r\n" : ""), hit[1])
    end
    head, body = render(xfh || utm)
    @entries[key] = {head, body} if @caches && !cold
    respond(head + (@announce ? "X-Cache: MISS\r\n" : ""), body)
  end

  private def read(text : String) : {String?, String?, String}
    lines = text.split("\r\n")
    target = lines.first.split[1]
    xfh = lines.find(&.starts_with?("X-Forwarded-Host: ")).try(&.lchop("X-Forwarded-Host: "))
    path, _, query = target.partition('?')
    pairs = query.split('&').reject(&.empty?)
    utm = pairs.find(&.starts_with?("utm=")).try(&.lchop("utm="))
    pairs.reject!(&.starts_with?("utm=")) unless @keyed_param
    pairs.reject!(&.starts_with?("__gori_cache_bust=")) if @ignore_buster
    key = "#{path}?#{pairs.join('&')}"
    key += "|#{xfh}" if @keyed_header
    key += "|#{lines.find(&.starts_with?("Cookie: "))}" if @keyed_cookie
    {xfh, utm, key}
  end

  private def render(reflect : String?) : {String, Bytes}
    @seen = reflect if reflect && @sticky
    reflect ||= @seen
    if @in_location
      return {"HTTP/1.1 302 Found\r\nLocation: https://#{reflect || "h.test"}/\r\n", Bytes.empty}
    end
    page = reflect ? %(<script src="//#{reflect}/app.js"></script>) : "<p>home</p>"
    return {"HTTP/1.1 200 OK\r\n", page.to_slice} unless @gzip
    io = IO::Memory.new
    Compress::Gzip::Writer.open(io) { |gz| gz << page }
    {"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n", io.to_slice}
  end

  private def respond(head : String, body : Bytes) : Gori::Repeater::Result
    wire = "#{head}Content-Length: #{body.size}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(wire, body, nil, 1_000_i64)
  end
end

private def poison_engine(origin : PoisonOrigin) : AZ::Engine
  AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
    origin.as(Gori::Fuzz::Backend)
  })
end

private def home_flow(method = "GET", target = "/home", extra = "") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", method, "h.test", 443,
    target, 200, 100_i64, Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", "#{method} #{target} HTTP/1.1\r\nHost: h.test\r\n#{extra}\r\n".to_slice,
    nil, nil, nil)
end

private def header(spec : String) : CP::Input
  CP::Input.header(spec).as(CP::Input)
end

private def param(spec : String) : CP::Input
  CP::Input.param(spec).as(CP::Input)
end

private def target_of(request : String) : String
  request.lines.first.split[1]
end

private def check(origin : PoisonOrigin, inputs : Array(CP::Input), stop : Proc(Bool)? = nil) : CP::Report?
  CP.check(poison_engine(origin), home_flow, inputs, stop)
end

describe Gori::CachePoisoning do
  it "records each canary it sent in the planted-token ledger, and none for an unsent input" do
    with_store do |store|
      report = check(PoisonOrigin.new, [header("X-Forwarded-Host"), param("utm")]).not_nil!
      CP.record_planted(store, report, "h.test")
      rows = report.results.map { |r| store.probe_planted(r.canary.not_nil!).not_nil! }
      rows.map { |r| {r.rule_id, r.location, r.name, r.host, r.flow_id} }.should eq([
        {"cache_poisoning", "header", "X-Forwarded-Host", "h.test", 1_i64},
        {"cache_poisoning", "query", "utm", "h.test", 1_i64},
      ])

      unsent = check(PoisonOrigin.new(ignore_buster: true), [header("X-Forwarded-Host")]).not_nil!
      unsent.results.map(&.canary).should eq([nil])
      CP.record_planted(store, unsent, "h.test")
      store.@db.scalar("SELECT COUNT(*) FROM probe_planted_tokens").should eq(2)
    end
  end

  it "reports POISONED when an unkeyed header's canary is served to a request without it" do
    origin = PoisonOrigin.new
    report = check(origin, [header("X-Forwarded-Host")]).not_nil!
    result = report.results.first
    result.verdict.should eq(CP::Verdict::Poisoned)
    report.poisoned?.should be_true
    report.buster_keyed.should be_true
    canary = result.canary.not_nil!
    canary.should match(/\Agori[0-9a-f]{16}\z/)

    origin.sent.size.should eq(5) # two preflights, poison, probe, control
    report.sent_count.should eq(5)
    _, preflight, poison, probe, control = origin.sent
    preflight.should_not contain("X-Forwarded-Host")
    poison.should contain("X-Forwarded-Host: #{canary}\r\n")
    probe.should_not contain("X-Forwarded-Host")
    target_of(probe).should eq(target_of(poison))
    target_of(control).should_not eq(target_of(probe))
    target_of(control).should_not eq(target_of(preflight))
    result.probe_cache.should eq(Gori::CacheStatus::Signal::Hit)
  end

  it "reports POISONED for an unkeyed param, probing the same target minus the param" do
    origin = PoisonOrigin.new
    result = check(origin, [param("utm")]).not_nil!.results.first
    result.verdict.should eq(CP::Verdict::Poisoned)
    canary = result.canary.not_nil!
    poison, probe = target_of(origin.sent[2]), target_of(origin.sent[3])
    poison.should match(/\A\/home\?__gori_cache_bust=[0-9a-f]{16}&utm=#{canary}\z/)
    probe.should eq(poison.rchop("&utm=#{canary}"))
  end

  it "reports REFLECTED, with no control, when the cache keys on the input" do
    origin = PoisonOrigin.new(keyed_header: true)
    report = check(origin, [header("X-Forwarded-Host")]).not_nil!
    report.results.first.verdict.should eq(CP::Verdict::Reflected)
    report.results.first.control.should be_nil
    origin.sent.size.should eq(4)
  end

  it "reports REFLECTED when nothing is cached" do
    origin = PoisonOrigin.new(caches: false)
    check(origin, [param("utm")]).not_nil!.results.first.verdict.should eq(CP::Verdict::Reflected)
  end

  it "reports CLEAN and sends no probe when the response does not reflect the input" do
    origin = PoisonOrigin.new
    result = check(origin, [header("X-Original-URL: /{canary}")]).not_nil!.results.first
    result.verdict.should eq(CP::Verdict::Clean)
    result.probe.should be_nil
    origin.sent.size.should eq(3)
  end

  it "reports REVIEW when the control under a new buster carries the canary too" do
    origin = PoisonOrigin.new(sticky: true)
    result = check(origin, [header("X-Forwarded-Host")]).not_nil!.results.first
    result.verdict.should eq(CP::Verdict::Review)
    result.control.should_not be_nil
    origin.sent.size.should eq(5)
  end

  # The safety rule: a fresh buster drawing a cache hit means the buster is not in the key, so
  # any injection would land in the entry real users are served.
  it "injects nothing when a fresh buster already draws a cache hit" do
    origin = PoisonOrigin.new(ignore_buster: true)
    origin.send("GET /home HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice)
    origin.sent.clear
    report = check(origin, [header("X-Forwarded-Host"), param("utm")]).not_nil!
    report.buster_keyed.should be_false
    report.results.map(&.verdict).should eq([CP::Verdict::Review, CP::Verdict::Review])
    report.results.map(&.canary).should eq([nil, nil])
    origin.sent.size.should eq(1)
    origin.sent.none? { |r| r.includes?("X-Forwarded-Host") || r.includes?("utm=") }.should be_true
    report.sent_count.should eq(1)
  end

  it "injects nothing when the buster is not keyed and the shared entry is cold" do
    origin = PoisonOrigin.new(ignore_buster: true)
    report = check(origin, [header("X-Forwarded-Host"), param("utm")]).not_nil!
    report.buster_keyed.should be_false
    report.results.map(&.verdict).should eq([CP::Verdict::Review, CP::Verdict::Review])
    origin.sent.size.should eq(2)
    origin.sent.none? { |r| r.includes?("X-Forwarded-Host") || r.includes?("utm=") }.should be_true
  end

  it "reports the buster keying as unknown when no response carries a cache signal" do
    origin = PoisonOrigin.new(announce: false)
    report = check(origin, [header("X-Forwarded-Host")]).not_nil!
    report.buster_keyed.should be_nil
    report.results.first.verdict.should eq(CP::Verdict::Poisoned)
  end

  # Two cold preflights can miss on a cache that ignores the buster; the control is a fresh
  # buster too, so its cache hit is the late proof.
  it "reports REVIEW and stops injecting when a later fresh buster draws a cache hit" do
    origin = PoisonOrigin.new(ignore_buster: true, cold_first: 2)
    report = check(origin, [header("X-Forwarded-Host"), param("utm")]).not_nil!
    report.buster_keyed.should be_false
    report.poisoned?.should be_false
    first, second = report.results
    first.verdict.should eq(CP::Verdict::Review)
    first.fresh_buster_hit?.should be_true
    second.verdict.should eq(CP::Verdict::Review)
    second.canary.should be_nil
    origin.sent.none?(&.includes?("utm=")).should be_true
  end

  # Per-node stores: the control lands on a node whose entry is warm and clean, so only its
  # cache hit says the poison went to the live key.
  it "does not report POISONED when the control under a fresh buster is a cache hit" do
    trial = ->(head : String, body : String) do
      AZ::Trial.new("t", false, Gori::Repeater::ExchangeMeta.of(200, 0_i64, nil, nil), AZ::Verdict::Review,
        nil, AZ::ResponseSummary.new(200, nil, 0_u64), Bytes.empty, head.to_slice, body.to_slice)
    end
    miss, hit = "HTTP/1.1 200 OK\r\nX-Cache: MISS\r\n\r\n", "HTTP/1.1 200 OK\r\nX-Cache: HIT\r\n\r\n"
    CP.judge("goriabc", [trial.call(miss, "goriabc"), trial.call(hit, "goriabc"), trial.call(miss, "clean")])
      .should eq(CP::Verdict::Poisoned)
    CP.judge("goriabc", [trial.call(miss, "goriabc"), trial.call(hit, "goriabc"), trial.call(hit, "clean")])
      .should eq(CP::Verdict::Review)
    CP.judge("goriabc", [trial.call(hit, "goriabc")]).should eq(CP::Verdict::Review)
  end

  it "keeps the inputs already judged when stopped part-way" do
    origin = PoisonOrigin.new
    report = check(origin, [header("X-Forwarded-Host"), param("utm")], -> { origin.sent.size >= 5 }).not_nil!
    report.partial?.should be_true
    report.results.map(&.verdict).should eq([CP::Verdict::Poisoned])
    origin.sent.size.should eq(5)
  end

  it "replaces a param the captured query already carries" do
    origin = PoisonOrigin.new
    report = CP.check(poison_engine(origin), home_flow(target: "/home?utm=spring&a=1"), [param("utm")]).not_nil!
    result = report.results.first
    result.verdict.should eq(CP::Verdict::Poisoned)
    target_of(origin.sent[0]).should start_with("/home?utm=spring&a=1&")
    target_of(origin.sent[2]).should match(/\A\/home\?a=1&__gori_cache_bust=[0-9a-f]{16}&utm=#{result.canary}\z/)
    target_of(origin.sent[3]).should eq(target_of(origin.sent[2]).rchop("&utm=#{result.canary}"))
  end

  it "confirms POISONED without the captured session when the capture carries one" do
    origin = PoisonOrigin.new
    report = CP.check(poison_engine(origin), home_flow(extra: "Cookie: sid=1\r\n"), [header("X-Forwarded-Host")]).not_nil!
    result = report.results.first
    result.verdict.should eq(CP::Verdict::Poisoned)
    result.anonymous.should_not be_nil
    origin.sent.size.should eq(6)
    origin.sent.last.should_not contain("Cookie")
    target_of(origin.sent.last).should eq(target_of(origin.sent[3]))
    origin.sent[0, 5].all?(&.includes?("Cookie: sid=1")).should be_true
  end

  it "reports REVIEW when only the captured session is served the poisoned entry" do
    origin = PoisonOrigin.new(keyed_cookie: true)
    report = CP.check(poison_engine(origin), home_flow(extra: "Cookie: sid=1\r\n"), [header("X-Forwarded-Host")]).not_nil!
    report.results.first.verdict.should eq(CP::Verdict::Review)
    report.results.first.anonymous.should_not be_nil
    report.poisoned?.should be_false
  end

  it "drops the captured no-cache request headers from every send" do
    origin = PoisonOrigin.new
    flow = home_flow(extra: "Cache-Control: no-cache\r\nPragma: no-cache\r\n")
    CP.check(poison_engine(origin), flow, [header("X-Forwarded-Host")]).not_nil!
    origin.sent.size.should eq(5)
    origin.sent.none? { |r| r.includes?("Cache-Control") || r.includes?("Pragma") }.should be_true
  end

  it "finds the canary in a gzip-encoded body" do
    origin = PoisonOrigin.new(gzip: true)
    result = check(origin, [header("X-Forwarded-Host")]).not_nil!.results.first
    String.new(result.poison.not_nil!.response_body.not_nil!).should_not contain(result.canary.not_nil!)
    result.verdict.should eq(CP::Verdict::Poisoned)
  end

  it "finds the canary in a response header" do
    origin = PoisonOrigin.new(in_location: true)
    result = check(origin, [header("X-Forwarded-Host")]).not_nil!.results.first
    result.verdict.should eq(CP::Verdict::Poisoned)
  end

  it "budgets two preflights plus each input's own sends" do
    origin = PoisonOrigin.new
    report = check(origin, [header("X-Forwarded-Host"), header("X-Other: {canary}")]).not_nil!
    report.results.map(&.verdict).should eq([CP::Verdict::Poisoned, CP::Verdict::Clean])
    origin.sent.size.should eq(2 + 3 + 1)
    report.sent_count.should eq(6)
  end

  it "sends a `$` token in the operator's header value as typed" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      origin = PoisonOrigin.new
      check(origin, [header("X-Forwarded-Host: $GEN.UUID.{canary}")])
      origin.sent[2].should contain("X-Forwarded-Host: $GEN.UUID.gori")
    end
  end

  it "reports BLOCKED for every input when gori refused the preflight" do
    origin = PoisonOrigin.new(refuse: "sandbox")
    report = check(origin, [header("X-Forwarded-Host"), param("utm")]).not_nil!
    report.results.map(&.verdict).should eq([CP::Verdict::Blocked, CP::Verdict::Blocked])
    report.blocked_reason.should eq("sandbox")
    report.buster_keyed.should be_nil
    report.sent_count.should eq(0)
    origin.sent.size.should eq(1)
  end

  it "reports ERRORED for every input when the preflight got no answer" do
    origin = PoisonOrigin.new(fail: true)
    report = check(origin, [header("X-Forwarded-Host")]).not_nil!
    report.results.first.verdict.should eq(CP::Verdict::Errored)
    report.buster_keyed.should be_nil
    origin.sent.size.should eq(1)
  end

  it "returns nil when stopped part-way" do
    origin = PoisonOrigin.new
    check(origin, [header("X-Forwarded-Host")], -> { origin.sent.size >= 2 }).should be_nil
    origin.sent.size.should eq(2)
  end

  describe "Input" do
    it "defaults the value to the canary placeholder" do
      header("X-Forwarded-Host").template.should eq("{canary}")
      param("utm").template.should eq("{canary}")
      header("X-Host:  evil-{canary}").template.should eq("evil-{canary}")
      param("cb=x{canary}y").template.should eq("x{canary}y")
    end

    it "refuses a value without the canary, a bad header name, and framing bytes" do
      {CP::Input.header("X-Host: evil.test"), CP::Input.header("X Host"), CP::Input.header(""),
       CP::Input.header("X-Host: {canary}\r\nX-Other: 1"), CP::Input.param("utm=plain"),
       CP::Input.param("=x{canary}"), CP::Input.param("a b"), CP::Input.param("utm={canary} x")}.each do |parsed|
        parsed.should be_a(String)
      end
      CP::Input.header("X-Host: evil.test").as(String).should contain("{canary}")
    end
  end

  describe "skip_reason" do
    it "declines an unsafe method unless asked, and needs no session to strip" do
      CP.skip_reason(home_flow("POST"), false).should eq(:unsafe_method)
      CP.skip_reason(home_flow("POST"), true).should be_nil
      CP.skip_reason(home_flow, false).should be_nil
    end
  end
end
