require "../spec_helper"

# The out-of-band (OAST) active bridge: the SsrfOast rule plants a payload, `OutOfBand.sweep`
# promotes it when the target calls back. Both halves are driven here without a socket or a live
# interaction server — a deterministic minter stands in for a registered provider.

# A minter that hands out a fixed token so the plant/promote round trip is reproducible. The
# payload embeds the token as a host label the way a real provider's does.
private class FakeMinter < Gori::Probe::OutOfBand::Minter
  getter minted = 0

  def initialize(@token : String = "abc123deadbeef", @session_id : Int64 = 7_i64)
  end

  def mint : {String, String, Int64}?
    @minted += 1
    {"#{@token}.oast.example", @token, @session_id}
  end
end

# Records what the analyzer would persist, so a bare `Active.analyze` (no store) can assert the
# candidate it planted.
private class OobCollector
  getter seen = [] of {String, Gori::Probe::OutOfBand::Candidate}

  def call(rule_id : String, c : Gori::Probe::OutOfBand::Candidate) : Nil
    @seen << {rule_id, c}
  end
end

private class OkBackend < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin
  getter sent = 0

  def initialize(@origin : Gori::Fuzz::Origin)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice, "ok".to_slice, nil, 1_i64)
  end
end

private def oob_store(&)
  path = File.tempname("gori-oast", ".db")
  store = Gori::Store.open(path)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

private def ssrf_flow(store, target : String, method = "GET") : Gori::Store::FlowDetail
  head = "#{method} #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: method, target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n".to_slice,
    body: "ok".to_slice, reason: "OK", content_type: "text/html", duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# Simulate a provider callback landing in the store for `token`, so the sweep can match it.
private def land_callback(store, session_id : Int64, token : String, source : String = "10.1.2.3")
  store.insert_oast_callback(session_id, "uid-#{token}", "http", "GET", source,
    "#{token}.oast.example", "GET / HTTP/1.1\r\nHost: #{token}.oast.example\r\n\r\n".to_slice, nil, 2_000_i64)
end

describe Gori::Probe::Active::SsrfOast do
  rule = Gori::Probe::Active::SsrfOast.new

  it "plans NOTHING without an OAST minter (the capability gate)" do
    oob_store do |store|
      detail = ssrf_flow(store, "/fetch?url=https://good.example/x")
      rule.plan(detail).should be_nil
      rule.dedup_key(detail).should be_nil
    end
  end

  it "plans a probe for a URL-valued parameter when a minter is present" do
    oob_store do |store|
      minter = FakeMinter.new
      opts = Gori::Probe::Active::Options.new(oob: minter)
      detail = ssrf_flow(store, "/fetch?url=https://good.example/x")
      plan = rule.plan(detail, opts).not_nil!
      plan.oob.size.should eq(1)
      cand = plan.oob.first
      cand.token.should eq("abc123deadbeef")
      cand.code.should eq("ssrf_oast")
      cand.session_id.should eq(7_i64)
      # the payload host must ride in the rewritten request line
      String.new(plan.request).should contain("abc123deadbeef")
      # dedup_key must match the plan's, and be non-nil in exactly this case (equivalence)
      rule.dedup_key(detail, opts).should eq(plan.dedup_key)
    end
  end

  it "admits a bare host only under a conventional SSRF param name" do
    oob_store do |store|
      opts = Gori::Probe::Active::Options.new(oob: FakeMinter.new)
      # `q=` with a bare host is ordinary text — not probed
      rule.plan(ssrf_flow(store, "/s?q=internal.corp"), opts).should be_nil
      # `webhook=` with the same host is SSRF-shaped
      rule.plan(ssrf_flow(store, "/s?webhook=internal.corp"), opts).should_not be_nil
    end
  end

  it "admits the canonical blind-SSRF address targets under an SSRF param name" do
    oob_store do |store|
      opts = Gori::Probe::Active::Options.new(oob: FakeMinter.new)
      # cloud metadata / loopback / internal address — the whole point of an SSRF probe
      rule.plan(ssrf_flow(store, "/fetch?url=169.254.169.254"), opts).should_not be_nil
      rule.plan(ssrf_flow(store, "/fetch?url=127.0.0.1"), opts).should_not be_nil
      rule.plan(ssrf_flow(store, "/fetch?url=localhost"), opts).should_not be_nil
      # a numeric id under a URL-ish name is NOT host-shaped
      rule.plan(ssrf_flow(store, "/fetch?url=1234"), opts).should be_nil
    end
  end

  it "does not probe a non-URL parameter" do
    oob_store do |store|
      opts = Gori::Probe::Active::Options.new(oob: FakeMinter.new)
      rule.plan(ssrf_flow(store, "/s?page=2&name=John"), opts).should be_nil
    end
  end

  it "records a candidate through Active.analyze only after the probe is sent" do
    oob_store do |store|
      detail = ssrf_flow(store, "/fetch?url=https://good.example/x")
      backend = OkBackend.new(Gori::Fuzz::Origin.new("https", "acme.test", 443))
      collector = OobCollector.new
      Gori::Probe::Active.analyze(detail, outbound: Gori::Outbound.waived(nil, Gori::Outbound::Reason::Operator), overrides: nil,
        backend: backend, opts: Gori::Probe::Active::Options.new(oob: FakeMinter.new),
        on_oob: ->(rid : String, c : Gori::Probe::OutOfBand::Candidate) { collector.call(rid, c); nil })
      # log4shell_oast plants its once-per-origin lookup on the same GET.
      collector.seen.map(&.[0]).should eq(["ssrf_oast", "log4shell_oast"])
    end
  end
end

describe Gori::Probe::OutOfBand do
  it "promotes an outstanding probe to a Detection when its callback lands" do
    oob_store do |store|
      store.insert_probe_oast_probe("tok-match", "tok-match.oast.example", 7_i64, "ssrf_oast",
        "ssrf_oast", Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
        "acme.test", "https://acme.test/fetch", "param `url`", 42_i64)
      land_callback(store, 7_i64, "tok-match")

      dets, watermark = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.size.should eq(1)
      dets.first.code.should eq("ssrf_oast")
      dets.first.host.should eq("acme.test")
      dets.first.flow_id.should eq(42_i64)
      dets.first.evidence.not_nil!.should contain("HTTP callback")
      watermark.should be > 0_i64

      # idempotent: a second sweep over the same callback promotes nothing (the row is claimed)
      dets2, _ = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets2.should be_empty
      store.probe_oast_pending.should be_empty
    end
  end

  it "finds each token wherever it sits in a callback, in any case, once" do
    oob_store do |store|
      tokens = ["corr12345678nonceaaaaaa", "corr12345678noncebbbbbb", "zz-short", "corr12345678noncecccccc"]
      tokens.each do |t|
        store.insert_probe_oast_probe(t, "#{t}.oast.example", 7_i64, "ssrf_oast", "ssrf_#{t}",
          Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High, "acme.test", "https://acme.test/#{t}", nil, nil)
      end
      raw = "GET /#{tokens[0].upcase} HTTP/1.1\r\nX: #{tokens[0]}\r\n\r\n\xff#{tokens[2]}"
      store.insert_oast_callback(7_i64, "u1", "http", "GET", "10.0.0.1", "#{tokens[1].upcase}.oast.example", raw.to_slice, nil, 1_i64)
      store.insert_oast_callback(7_i64, "u2", "http", "GET", "10.0.0.2", "x", tokens[0].to_slice, nil, 2_i64)
      dets, _ = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.map(&.code).sort!.should eq(["ssrf_corr12345678nonceaaaaaa", "ssrf_corr12345678noncebbbbbb", "ssrf_zz-short"])
      dets.each(&.evidence.not_nil!.should(contain("10.0.0.1"))) # the first callback that carried it
      store.probe_oast_pending.map(&.token).should eq([tokens[3]])
    end
  end

  # The callback's bytes are the far side's: a scan per pending probe held the whole process.
  it "sweeps a large callback in one pass and lets other fibers run" do
    oob_store do |store|
      400.times do |i|
        t = "corr12345678%012d" % i
        store.insert_probe_oast_probe(t, t, 7_i64, "ssrf_oast", "ssrf_oast", Gori::Probe::Category::ACTIVE,
          "Blind SSRF", Gori::Store::Severity::High, "acme.test", "https://acme.test/", nil, nil)
      end
      store.insert_oast_callback(7_i64, "u", "http", "POST", "10.0.0.1", "x", ("a" * 2_000_000).to_slice, nil, 1_i64)
      ticks = 0
      done = false
      spawn do
        until done
          ticks += 1
          Fiber.yield
        end
      end
      Gori::Probe::OutOfBand.sweep(store, 0_i64)[0].should be_empty
      done = true
      ticks.should be > 5
    end
  end

  it "reads a project's callbacks a page at a time, and up to the one it started from" do
    oob_store do |store|
      page = Gori::Probe::OutOfBand::SWEEP_PAGE
      tokens = [0, page - 1, page, page * 2 + 3].map { |i| {i, "corr12345678%012d" % i} }.to_h
      tokens.each_value do |t|
        store.insert_probe_oast_probe(t, t, 7_i64, "ssrf_oast", "ssrf_#{t}", Gori::Probe::Category::ACTIVE,
          "Blind SSRF", Gori::Store::Severity::High, "acme.test", "https://acme.test/", nil, nil)
      end
      (page * 2 + 4).times do |i|
        store.insert_oast_callback(7_i64, "u#{i}", "dns", nil, "10.0.0.1", tokens[i]? || "x", "r".to_slice, nil, i.to_i64)
      end
      dets, watermark = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.map(&.code).should eq(tokens.values.map { |t| "ssrf_#{t}" })
      watermark.should eq(store.newest_oast_callback_id)
      Gori::Probe::OutOfBand.sweep(store, watermark).should eq({[] of Gori::Probe::Detection, watermark})
    end
  end

  it "moves its watermark past callbacks no probe was waiting for" do
    oob_store do |store|
      store.newest_oast_callback_id.should eq(0)
      Gori::Probe::OutOfBand.sweep(store, 0_i64)[1].should eq(0)
      store.insert_oast_callback(7_i64, "u", "dns", nil, "10.0.0.1", "x", "r".to_slice, nil, 1_i64)
      Gori::Probe::OutOfBand.sweep(store, 0_i64)[1].should eq(store.newest_oast_callback_id)
    end
  end

  it "mints against the most-recently-polled session, not merely the newest row" do
    oob_store do |store|
      old_id = store.insert_oast_session(nil, "interactsh", "https://oast.pro", "corrold", "s", nil, nil)
      new_id = store.insert_oast_session(nil, "interactsh", "https://oast.pro", "corrnew", "s", nil, nil)
      # With neither session polled there is nothing to mint against: every register path stamps
      # its row, so an unstamped one has no listener in this install (an imported archive's).
      Gori::Probe::OutOfBand::StoreMinter.build(store).should be_nil
      store.touch_oast_session(new_id)
      Gori::Probe::OutOfBand::StoreMinter.build(store).not_nil!.session_id.should eq(new_id)
      sleep 2.milliseconds # stamps are microseconds; keep the next one strictly later
      # But once the OLDER session is the one being polled (a live listener's heartbeat), the
      # minter follows it — so its payloads land where a callback will actually be read, instead
      # of against the newer row that was started and stopped.
      store.touch_oast_session(old_id)
      Gori::Probe::OutOfBand::StoreMinter.build(store).not_nil!.session_id.should eq(old_id)
    end
  end

  # A row is data, never an instruction: it can arrive in a shared archive, and its fields are
  # spliced into requests sent to the operator's target.
  it "never mints from a row whose correlation id or server URL fails the register-time check" do
    oob_store do |store|
      bad_id = store.insert_oast_session(nil, "webhook.site", "https://webhook.site", "a b", "", nil, nil)
      store.touch_oast_session(bad_id)
      Gori::Probe::OutOfBand::StoreMinter.build(store).should be_nil
    end
    oob_store do |store|
      bad_url = store.insert_oast_session(nil, "webhook.site", "https://web hook.site", "abc123", "", nil, nil)
      store.touch_oast_session(bad_url)
      Gori::Probe::OutOfBand::StoreMinter.build(store).should be_nil
    end
  end

  # The claim and the finding are ONE write. Split, a committed claim followed by a failed
  # upsert left the probe matched with no issue, and no later sweep looks at a matched probe.
  it "writes the finding with the claim, and a rolled-back write leaves the probe pending" do
    path = File.tempname("gori-oast-promote", ".db")
    store = Gori::Store.open(path)
    side = DB.open("sqlite3:#{path}?busy_timeout=5000")
    begin
      store.insert_probe_oast_probe("tok-commit", "tok-commit.oast.example", 7_i64, "ssrf_oast",
        "ssrf_oast", Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
        "acme.test", "https://acme.test/fetch", nil, 42_i64)
      land_callback(store, 7_i64, "tok-commit")

      side.exec("CREATE TRIGGER no_issue BEFORE INSERT ON probe_issues BEGIN SELECT RAISE(ABORT, 'busy'); END")
      dets, watermark = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.should be_empty
      watermark.should eq(0_i64) # the next sweep re-reads the same callback
      store.probe_oast_pending.size.should eq(1)

      side.exec("DROP TRIGGER no_issue")
      dets, _ = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.map(&.code).should eq(["ssrf_oast"])
      # persisted by the sweep itself: no caller upsert
      store.probe_issues.count(&.code.==("ssrf_oast")).should eq(1)
      store.probe_oast_pending.should be_empty
    ensure
      side.close
      store.close
      File.delete?(path)
      File.delete?("#{path}-wal")
      File.delete?("#{path}-shm")
    end
  end

  # A clear restarts probe ids, so a claim read before it must not land on the new row.
  it "does not claim a probe whose token differs from the one the sweep read" do
    oob_store do |store|
      store.insert_probe_oast_probe("tok-new", "tok-new.oast.example", 7_i64, "ssrf_oast",
        "ssrf_oast", Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
        "acme.test", "https://acme.test/fetch", nil, 42_i64)
      p = store.probe_oast_pending.first
      stale = Gori::Probe::Detection.new("ssrf_oast", "active", "acme.test", "https://acme.test/fetch",
        "Blind SSRF", Gori::Store::Severity::High, nil)
      store.promote_probe_oast([{p.id, "tok-old", stale}]).should eq([] of Gori::Probe::Detection)
      store.probe_oast_pending.size.should eq(1)
    end
  end

  it "leaves an unanswered probe outstanding (no callback ⇒ no finding)" do
    oob_store do |store|
      store.insert_probe_oast_probe("tok-lonely", "tok-lonely.oast.example", 7_i64, "ssrf_oast",
        "ssrf_oast", Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
        "acme.test", "https://acme.test/fetch", "param `url`", 42_i64)
      dets, _ = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.should be_empty
      store.probe_oast_pending.size.should eq(1)
    end
  end

  it "caps outstanding (un-promoted) probes so the table cannot grow without bound" do
    oob_store do |store|
      cap = Gori::Store::PROBE_OAST_PENDING_CAP
      (cap + 25).times do |i|
        store.insert_probe_oast_probe("tok-#{i}", "p#{i}", 1_i64, "ssrf_oast", "ssrf_oast",
          Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
          "acme.test", "https://acme.test/", nil, nil)
      end
      pending = store.probe_oast_pending
      pending.size.should eq(cap)
      # eviction drops the OLDEST — the newest token must survive
      pending.map(&.token).should contain("tok-#{cap + 24}")
      pending.map(&.token).should_not contain("tok-0")
    end
  end

  it "matches case-insensitively (DNS 0x20 / mixed-case echo)" do
    oob_store do |store|
      store.insert_probe_oast_probe("tok-case", "tok-case.oast.example", 7_i64, "ssrf_oast",
        "ssrf_oast", Gori::Probe::Category::ACTIVE, "Blind SSRF", Gori::Store::Severity::High,
        "acme.test", "https://acme.test/fetch", nil, nil)
      store.insert_oast_callback(7_i64, "uid-x", "dns", nil, "9.9.9.9",
        "TOK-CASE.OAST.EXAMPLE", "".to_slice, nil, 2_000_i64)
      dets, _ = Gori::Probe::OutOfBand.sweep(store, 0_i64)
      dets.size.should eq(1)
    end
  end
end
