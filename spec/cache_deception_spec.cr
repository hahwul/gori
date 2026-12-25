require "./spec_helper"

# Issue #1247 — the web cache DECEPTION verdict. `CacheDeception.classify` turns a finished
# `Authorize::Target` (the engine it borrows) into a headline, reading the ONE fact Authorize
# does not: the anonymous response's cache status. Pure, so it is pinned here without a socket.
private alias CD = Gori::CacheDeception
private alias AZ = Gori::Authorize

# A trial with a chosen response head (so the classifier can read its cache headers) and status.
private def cd_trial(name : String, baseline : Bool, status : Int32,
                     verdict : AZ::Verdict, cache_lines : Array(String) = [] of String) : AZ::Trial
  head = ("HTTP/1.1 #{status} OK\r\n" + cache_lines.map { |l| "#{l}\r\n" }.join + "\r\n").to_slice
  meta = Gori::Repeater::ExchangeMeta.of(status, 40_i64, 1_000_i64, nil)
  summary = AZ::ResponseSummary.new(status, 40_i64, 0_u64)
  AZ::Trial.new(name, baseline, meta, verdict, baseline ? nil : "Δ", summary,
    "req".to_slice, head, "body".to_slice)
end

private def errored_trial(name : String, baseline : Bool) : AZ::Trial
  meta = Gori::Repeater::ExchangeMeta.of(nil, nil, 0_i64, "connection refused")
  summary = AZ::ResponseSummary.new(nil, nil, 0_u64, error: "connection refused")
  AZ::Trial.new(name, baseline, meta, baseline ? AZ::Verdict::Baseline : AZ::Verdict::Error,
    nil, summary, "req".to_slice, nil, nil)
end

private def target(authed : AZ::Trial, anon : AZ::Trial, control : AZ::Trial? = nil, *,
                   blocked : Int64 = 0, reason : String? = nil) : AZ::Target
  trials = [authed, anon]
  trials << control if control
  AZ::Target.new(1_i64, "GET", "https://h.test/account", trials, blocked, reason)
end

private LIMIT = "HTTP/1.1 429 X\r\nContent-Length: 0\r\n\r\n".to_slice

private class CacheDeceptionBackend < Gori::Fuzz::Backend
  getter sent = [] of Bytes

  def initialize(@origin : Gori::Fuzz::Origin, @cache_hit : Bool = true,
                 @query_ignored : Bool = false, @fresh_token : Bool = false, @limits : Bool = false)
  end

  def origin : Gori::Fuzz::Origin
    @origin
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent << bytes
    return Gori::Repeater::Result.new(LIMIT, nil, Gori::Proxy::Codec::Http1.parse_response_head(LIMIT), 1_000_i64) if @limits && @sent.size.odd?
    text = String.new(bytes)
    cache_busted = text.includes?("__gori_cache_bust=")
    headers = @cache_hit && (!cache_busted || @query_ignored) ? "X-Cache: HIT\r\nAge: 30\r\n" : ""
    body = "private account content"
    body += " #{1000 + @sent.size}" if @fresh_token
    head = "HTTP/1.1 200 OK\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, nil, 1_000_i64)
  end
end

describe Gori::CacheDeception do
  # A response head ended on a bare-LF blank line is read on LF by the codec; the cache signal
  # in it must not read `none`, or a cached private response reports SERVED (false negative).
  it "reports CACHED when the anonymous cache hit arrived in a bare-LF head" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    head = "HTTP/1.1 200 OK\nX-Cache: HIT\nAge: 30\n\n".to_slice
    meta = Gori::Repeater::ExchangeMeta.of(200, 40_i64, 1_000_i64, nil)
    anon = AZ::Trial.new("anonymous", false, meta, AZ::Verdict::Same, "Δ",
      AZ::ResponseSummary.new(200, 40_i64, 0_u64), "req".to_slice, head, "body".to_slice)
    control = cd_trial("anonymous-cache-busted", false, 403, AZ::Verdict::Different)
    report = CD.classify(target(authed, anon, control))
    report.verdict.should eq(CD::Verdict::Cached)
    report.cache.should eq(Gori::CacheStatus::Signal::Hit)
  end

  it "reports CACHED when the anonymous re-request got the authenticated body FROM a cache" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT", "Age: 30"])
    control = cd_trial("anonymous-cache-busted", false, 403, AZ::Verdict::Different)
    report = CD.classify(target(authed, anon, control))
    report.verdict.should eq(CD::Verdict::Cached)
    report.verdict.deception?.should be_true
    report.cache.should eq(Gori::CacheStatus::Signal::Hit)
  end

  it "reports CACHED when the control is redirected elsewhere (to a login page)" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT"])
    summary = AZ::ResponseSummary.new(302, 0_i64, 0_u64, location: "/login")
    control = AZ::Trial.new("anonymous-cache-busted", false, Gori::Repeater::ExchangeMeta.of(302, 0_i64, 1_000_i64, nil),
      AZ::Verdict::Different, "Δ", summary, "req".to_slice, "HTTP/1.1 302 Found\r\nLocation: /login\r\n\r\n".to_slice, nil)
    CD.classify(target(authed, anon, control)).verdict.should eq(CD::Verdict::Cached)
  end

  it "reports REVIEW, not CACHED, when the buster itself broke the control (404, 429, 5xx …)" do
    {400, 404, 429, 500, 502, 503}.each do |status|
      authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
      anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT"])
      control = cd_trial("anonymous-cache-busted", false, status, AZ::Verdict::Different)
      CD.classify(target(authed, anon, control)).verdict.should eq(CD::Verdict::Review)
    end
  end

  it "reports SERVED when a cache-busted anonymous control also gets the same content" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT"])
    control = cd_trial("anonymous-cache-busted", false, 200, AZ::Verdict::Same)
    report = CD.classify(target(authed, anon, control))
    report.verdict.should eq(CD::Verdict::Served)
    report.verdict.deception?.should be_false
    report.cache.should eq(Gori::CacheStatus::Signal::Hit)
  end

  it "does not report CACHED without a completed cache-busted control" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT"])
    CD.classify(target(authed, anon)).verdict.should eq(CD::Verdict::Review)
  end

  it "reports PROTECTED when the anonymous re-request got a different response" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 403, AZ::Verdict::Different, ["X-Cache: MISS"])
    CD.classify(target(authed, anon)).verdict.should eq(CD::Verdict::Protected)
  end

  it "reports REVIEW when the anonymous response was similar but not identical" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Review, ["X-Cache: HIT"])
    CD.classify(target(authed, anon)).verdict.should eq(CD::Verdict::Review)
  end

  it "reports ERRORED when the anonymous send failed (nothing was compared)" do
    authed = cd_trial("as-captured", true, 200, AZ::Verdict::Baseline)
    CD.classify(target(authed, errored_trial("anonymous", false))).verdict.should eq(CD::Verdict::Errored)
  end

  it "reports ERRORED when the authenticated baseline send failed" do
    anon = cd_trial("anonymous", false, 200, AZ::Verdict::Same, ["X-Cache: HIT"])
    control = cd_trial("anonymous-cache-busted", false, 403, AZ::Verdict::Different)
    CD.classify(target(errored_trial("as-captured", true), anon, control)).verdict.should eq(CD::Verdict::Errored)
  end

  it "sends an anonymous cache-busted control through the shared replay engine" do
    origin = Gori::Fuzz::Origin.new("https", "h.test", 443)
    backend = CacheDeceptionBackend.new(origin)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    })
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443,
      "/account?from=history", 200, 100_i64, Gori::Store::FlowState::Complete)
    request = "GET /account?from=history HTTP/1.1\r\nHost: h.test\r\n" \
              "Cookie: session=secret\r\nAuthorization: Bearer secret\r\n\r\n".to_slice
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", request, nil, nil, nil)

    report = CD.check(engine, detail).not_nil!
    report.verdict.should eq(CD::Verdict::Served)
    backend.sent.size.should eq(3)
    control = String.new(backend.sent.last)
    control.should contain("GET /account?from=history&__gori_cache_bust=")
    control.should_not contain("Cookie:")
    control.should_not contain("Authorization:")
  end

  it "counts a request that was sent again" do
    backend = CacheDeceptionBackend.new(Gori::Fuzz::Origin.new("https", "h.test", 443), limits: true)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) { backend.as(Gori::Fuzz::Backend) }, pause: 1.millisecond)
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443, "/account", 200, 100_i64, Gori::Store::FlowState::Complete)
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /account HTTP/1.1\r\nHost: h.test\r\nCookie: session=secret\r\n\r\n".to_slice, nil, nil, nil)
    CD.check(engine, detail).not_nil!.sent_count.should eq(6)
    backend.sent.size.should eq(6)
  end

  it "drops the captured no-cache request headers from every send, and still skips a flow with no credential" do
    origin = Gori::Fuzz::Origin.new("https", "h.test", 443)
    backend = CacheDeceptionBackend.new(origin)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    })
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443,
      "/account", 200, 100_i64, Gori::Store::FlowState::Complete)
    reload = "Cache-Control: no-cache\r\nPragma: no-cache\r\n"
    request = "GET /account HTTP/1.1\r\nHost: h.test\r\nCookie: session=secret\r\n#{reload}\r\n".to_slice
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", request, nil, nil, nil)

    CD.check(engine, detail).not_nil!
    backend.sent.size.should eq(3)
    backend.sent.none? { |b| String.new(b).includes?("Cache-Control") || String.new(b).includes?("Pragma") }.should be_true
    String.new(backend.sent.first).should contain("Cookie: session=secret")

    bare = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET /account HTTP/1.1\r\nHost: h.test\r\n#{reload}\r\n".to_slice, nil, nil, nil)
    CD.skip_reason(bare, false).should eq(:nothing_to_strip)
  end

  it "reports REVIEW when a cache ignores the query buster and serves the private body again" do
    origin = Gori::Fuzz::Origin.new("https", "h.test", 443)
    backend = CacheDeceptionBackend.new(origin, query_ignored: true)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    })
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443,
      "/account", 200, 100_i64, Gori::Store::FlowState::Complete)
    request = "GET /account HTTP/1.1\r\nHost: h.test\r\nCookie: session=secret\r\n\r\n".to_slice
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", request, nil, nil, nil)

    report = CD.check(engine, detail).not_nil!
    report.verdict.should eq(CD::Verdict::Review)
    report.verdict.deception?.should be_false
    report.cache.should eq(Gori::CacheStatus::Signal::Hit)
    report.control.should_not be_nil
    Gori::CacheStatus.classify(report.control.not_nil!.response_head).should eq(Gori::CacheStatus::Signal::Hit)
    backend.sent.size.should eq(3)
  end

  it "skips the control when the anonymous response has no cache-hit evidence" do
    origin = Gori::Fuzz::Origin.new("https", "h.test", 443)
    backend = CacheDeceptionBackend.new(origin, cache_hit: false)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    })
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443,
      "/account", 200, 100_i64, Gori::Store::FlowState::Complete)
    request = "GET /account HTTP/1.1\r\nHost: h.test\r\nCookie: session=secret\r\n\r\n".to_slice
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", request, nil, nil, nil)

    report = CD.check(engine, detail).not_nil!
    report.verdict.should eq(CD::Verdict::Served)
    backend.sent.size.should eq(2)
    report.control.should be_nil
  end

  # Authorize holds a similar answer at `review`; here a public page with a fresh number on each
  # load is still a public page.
  it "still reports SERVED for a public page that changes a number on every load" do
    origin = Gori::Fuzz::Origin.new("https", "h.test", 443)
    backend = CacheDeceptionBackend.new(origin, fresh_token: true)
    engine = AZ::Engine.new(->(_origin : Gori::Fuzz::Origin, _http2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    })
    row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "h.test", 443,
      "/account", 200, 100_i64, Gori::Store::FlowState::Complete)
    request = "GET /account HTTP/1.1\r\nHost: h.test\r\nCookie: session=secret\r\n\r\n".to_slice
    detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", request, nil, nil, nil)

    CD.check(engine, detail).not_nil!.verdict.should eq(CD::Verdict::Served)
    backend.sent.size.should eq(3)
  end

  it "reports BLOCKED when gori refused every send before the socket" do
    authed = errored_trial("as-captured", true)
    anon = errored_trial("anonymous", false)
    t = target(authed, anon, blocked: 2_i64, reason: "sandbox")
    report = CD.classify(t)
    report.verdict.should eq(CD::Verdict::Blocked)
    report.blocked_reason.should eq("sandbox")
  end

  describe "skip_reason (reuses Authorize::Passive's rules)" do
    it "declines an unsafe method unless asked, and names it Passive's way" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "POST", target: "/x", http_version: "HTTP/1.1",
          head: "POST /x HTTP/1.1\r\nHost: h.test\r\nCookie: sid=1\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
        store.flush
        detail = store.get_flow(id).not_nil!
        CD.skip_reason(detail, false).should eq(:unsafe_method)
        CD.skip_reason(detail, true).should be_nil # --unsafe-methods lifts it
        Gori::Authorize::Passive.reason_label(:unsafe_method).should eq("not a safe method to repeat")
      end
    end

    # An `X-Api-Key` credential survives the anonymous strip, so "anonymous" would send the
    # authenticated bytes and its matching answer read `served`.
    it "skips a flow with no Cookie or Authorization for the anonymous identity to strip" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
          method: "GET", target: "/x", http_version: "HTTP/1.1",
          head: "GET /x HTTP/1.1\r\nHost: h.test\r\nX-Api-Key: k\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
        store.flush
        detail = store.get_flow(id).not_nil!
        CD.skip_reason(detail, false).should eq(:nothing_to_strip)
        Gori::Authorize::Passive.reason_label(:nothing_to_strip).should contain("no Cookie or Authorization")
      end
    end

    it "skips a head stored as an h2 field list, which the replay would raise on" do
      with_store do |store|
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "h.test", port: 443,
          method: "GET", target: "/account", http_version: "HTTP/2",
          head: ":method: GET\r\n:path: /account\r\n:authority: h.test\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
        store.flush
        detail = store.get_flow(id).not_nil!
        expect_raises(Gori::Repeater::FlowRequest::PseudoHeaderHead) { Gori::Repeater::FlowRequest.build(detail) }
        # A skip, not an error: MCP answers INVALID_ARGUMENT with this label instead of an
        # INTERNAL error, and the CLI moves on to the next flow.
        CD.skip_reason(detail, false).should eq(:pseudo_header_head)
        CD.skip_reason(detail, true).should eq(:pseudo_header_head)
        Gori::Authorize::Passive.reason_label(:pseudo_header_head).should contain("HTTP/2 field list")
      end
    end
  end

  it "fixes the priming identities to as-captured (baseline) then anonymous" do
    ids = CD.identities
    ids.size.should eq(2)
    ids.first.baseline?.should be_true
    ids.last.name.should eq("anonymous")
    ids.last.remove_headers.should eq(["Cookie", "Authorization", "Cache-Control", "Pragma"])
    ids.first.remove_headers.should eq(["Cache-Control", "Pragma"])
  end
end
