require "../spec_helper"
require "../support/fake_host"
require "file_utils"

include Gori::Tui

private CACHE_CHECKS_CA = File.tempname("gori-cache-checks-ca")
Spec.after_suite { FileUtils.rm_rf(CACHE_CHECKS_CA) }

# A shared cache keyed on the request-target alone, in front of an origin with a private
# `/account.css` (401 without a Cookie) and a `/home` that reflects X-Forwarded-Host.
private class MockCache < Gori::Fuzz::Backend
  getter sent = 0

  getter blocked = 0_i64

  def initialize(@caches = true, @fail : String? = nil, @refuse : String? = nil)
    @entries = {} of String => String
  end

  def blocked_reason : String?
    @refuse
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("https", "h.test", 443)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    @sent += 1
    if reason = @refuse
      @blocked += 1
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, reason)
    end
    if reason = @fail
      return Gori::Repeater::Result.new(Bytes.empty, nil, nil, 0_i64, reason)
    end
    lines = String.new(bytes).split("\r\n")
    target = lines.first.split[1]
    if @caches && (hit = @entries[target]?)
      return respond(200, "X-Cache: HIT\r\n", hit)
    end
    cookie = lines.any?(&.starts_with?("Cookie: "))
    xfh = lines.find(&.starts_with?("X-Forwarded-Host: ")).try(&.lchop("X-Forwarded-Host: "))
    status, body = if target.starts_with?("/account")
                     cookie ? {200, "private account content"} : {401, "log in"}
                   else
                     {200, xfh ? %(<script src="//#{xfh}/a.js"></script>) : "<p>home</p>"}
                   end
    @entries[target] = body if @caches && status == 200
    respond(status, "X-Cache: MISS\r\n", body)
  end

  private def respond(status : Int32, extra : String, body : String) : Gori::Repeater::Result
    head = "HTTP/1.1 #{status} OK\r\n#{extra}Content-Length: #{body.bytesize}\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, body.to_slice, nil, 1_000_i64)
  end
end

private def flow(id : Int64, target : String, method = "GET", extra = "") : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(id, 1_i64, "https", method, "h.test", 443,
    target, 200, 100_i64, Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1",
    "#{method} #{target} HTTP/1.1\r\nHost: h.test\r\n#{extra}\r\n".to_slice, nil, nil, nil)
end

private def with_checks(backend : MockCache, &)
  root = File.tempname("gori-cache-checks")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("cache")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(CACHE_CHECKS_CA), Gori::Verbs.registry, project)
  host = FakeHost.new(session)
  engine_for = ->(outbound : Gori::Outbound) {
    Gori::Authorize::Engine.new(->(_o : Gori::Fuzz::Origin, _h2 : Bool, _sni : String?) {
      backend.as(Gori::Fuzz::Backend)
    }, outbound)
  }
  begin
    yield CacheChecks.new(host, engine_for), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def drain_until_landed(checks : CacheChecks) : Nil
  deadline = Time.instant + 10.seconds
  until checks.drain
    raise "the cache check never landed" if Time.instant > deadline
    sleep 1.millisecond
  end
end

private def drain_until_idle(checks : CacheChecks) : Nil
  deadline = Time.instant + 10.seconds
  while checks.running?
    raise "the cache checks never finished" if Time.instant > deadline
    checks.drain
    sleep 1.millisecond
  end
end

private def poison_input : Gori::CachePoisoning::Input
  Gori::CachePoisoning::Input.header("X-Forwarded-Host").as(Gori::CachePoisoning::Input)
end

describe CacheChecks do
  it "runs a deception check off the UI fiber and posts a cached verdict with its candidate" do
    backend = MockCache.new
    with_checks(backend) do |checks, host, session|
      checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
      # Nothing has been sent yet: the call returned before the check fiber ran.
      backend.sent.should eq(0)
      checks.running?.should be_true
      host.jobs.active.map(&.kind).should eq([:cache_check])
      host.notifications.empty?.should be_true

      drain_until_landed(checks)
      checks.running?.should be_false
      host.jobs.active.should be_empty
      note = host.notifications.latest.not_nil!
      note.level.should eq(:success)
      note.message.should start_with("cache deception #7: cached — GET https://h.test/account.css (anonymous cache: hit)")
      note.message.should contain("recorded as a Probe finding")
      note.detail.not_nil!.should contain("cache-busted: 401")
      issue = session.store.probe_issues.find(&.code.==(CacheChecks::DECEPTION_CODE)).not_nil!
      issue.host.should eq("h.test")
      issue.sample_flow_id.should eq(7_i64)
    end
  end

  it "does not claim a Probe finding for a host where the operator deleted it" do
    with_checks(MockCache.new) do |checks, host, session|
      store = session.store
      store.upsert_probe_issue(Gori::Probe::Detection.new(CacheChecks::DECEPTION_CODE, "active", "h.test",
        "https://h.test/x", "t", Gori::Store::Severity::High))
      store.delete_probe_issue(store.probe_issues.first.id).should be_true
      checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
      drain_until_landed(checks)
      message = host.notifications.latest.not_nil!.message
      message.should start_with("cache deception #7: cached")
      message.should_not contain("recorded as a Probe finding")
      message.should end_with("not listed in Probe: this finding was deleted, dismissed or promoted for h.test")
      store.probe_issues.should be_empty
    end
  end

  it "posts a protected verdict without a candidate" do
    with_checks(MockCache.new(caches: false)) do |checks, host, session|
      checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
      drain_until_landed(checks)
      note = host.notifications.latest.not_nil!
      note.level.should eq(:info)
      note.message.should start_with("cache deception #7: protected")
      session.store.probe_issues.should be_empty
    end
  end

  it "finishes the job as an error when the check errored or every send was blocked" do
    {MockCache.new(fail: "connection refused") => "errored", MockCache.new(refuse: "sandbox") => "blocked"}.each do |backend, verdict|
      with_checks(backend) do |checks, host, _session|
        checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
        drain_until_landed(checks)
        host.notifications.latest.not_nil!.message.should start_with("cache deception #7: #{verdict}")
        job = host.jobs.overview.first
        job.state.should eq(:error)
        job.note.should eq(verdict)
      end
    end
  end

  it "posts a poisoned verdict and records the input as the candidate's evidence" do
    with_checks(MockCache.new) do |checks, host, session|
      checks.poisoning(flow(9_i64, "/home"), poison_input)
      drain_until_landed(checks)
      note = host.notifications.latest.not_nil!
      note.level.should eq(:success)
      note.message.should start_with("cache poisoning #9: poisoned — header X-Forwarded-Host · GET https://h.test/home")
      note.detail.not_nil!.should contain("probe: 200")
      issue = session.store.probe_issues.find(&.code.==(CacheChecks::POISONING_CODE)).not_nil!
      issue.evidence.should eq("header X-Forwarded-Host")
    end
  end

  it "refuses an unsafe method with the reason and the CLI that can check it" do
    backend = MockCache.new
    with_checks(backend) do |checks, host, _session|
      checks.deception(flow(7_i64, "/account", "POST", "Cookie: sid=1\r\n"))
      checks.poisoning(flow(8_i64, "/home", "POST"), poison_input)
      host.statuses.should eq([
        "cache deception: flow #7 cannot be checked: not a safe method to repeat " \
        "(the TUI checks safe methods only: use `gori run cache-deception --unsafe-methods`)",
        "cache poisoning: flow #8 cannot be checked: not a safe method to repeat " \
        "(the TUI checks safe methods only: use `gori run cache-poisoning --unsafe-methods`)",
      ])
      checks.running?.should be_false
      host.jobs.active.should be_empty
    end
  end

  it "refuses a deception check on a flow with no session to strip" do
    with_checks(MockCache.new) do |checks, host, _session|
      checks.deception(flow(7_i64, "/account"))
      host.statuses.last.should contain("carries no Cookie or Authorization to strip")
      checks.running?.should be_false
    end
  end

  it "refuses a second check of the same flow while the first runs" do
    with_checks(MockCache.new) do |checks, host, _session|
      checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
      checks.deception(flow(7_i64, "/account.css", extra: "Cookie: sid=1\r\n"))
      host.statuses.last.should eq("cache deception: already checking flow #7")
      host.jobs.active.size.should eq(1)
      drain_until_landed(checks)
    end
  end

  it "checks two inputs of one flow side by side, and refuses only the same input twice" do
    with_checks(MockCache.new) do |checks, host, _session|
      lang = Gori::CachePoisoning::Input.header("lang").as(Gori::CachePoisoning::Input)
      checks.poisoning(flow(9_i64, "/home"), poison_input)
      checks.poisoning(flow(9_i64, "/home"), lang)
      host.jobs.active.size.should eq(2)
      checks.poisoning(flow(9_i64, "/home"), lang)
      host.statuses.last.should eq("cache poisoning: already checking flow #9 (header lang)")
      host.jobs.active.size.should eq(2)
      drain_until_idle(checks)
    end
  end

  it "delivers every result when more checks finish than the buffer holds" do
    with_checks(MockCache.new) do |checks, host, _session|
      count = CacheChecks::RESULTS_BUFFER + 4
      (1..count).each { |i| checks.deception(flow(i.to_i64, "/account.css", extra: "Cookie: sid=1\r\n")) }
      sleep 50.milliseconds # every check finishes before the first drain
      drain_until_idle(checks)
      host.notifications.all.size.should eq(count)
      host.jobs.active.should be_empty
    end
  end

  it "stops a running check on project exit and reports no verdict" do
    backend = MockCache.new
    with_checks(backend) do |checks, host, _session|
      checks.poisoning(flow(9_i64, "/home"), poison_input)
      checks.stop_all
      drain_until_landed(checks)
      backend.sent.should eq(0)
      host.notifications.empty?.should be_true
      host.jobs.overview.first.state.should eq(:stopped)
    end
  end
end

describe "MinerController.poisoning_input" do
  finding = ->(name : String, location : Gori::Miner::Location) {
    Gori::Miner::Finding.new(name, location, Gori::Miner::Evidence::Reflection,
      Gori::Miner::Confidence::Confirmed, "c", 200, 0_i64)
  }

  it "tests a header finding as that header and a query finding as that parameter" do
    header = MinerController.poisoning_input(finding.call("X-Forwarded-Host", Gori::Miner::Location::Headers))
    header.as(Gori::CachePoisoning::Input).label.should eq("header X-Forwarded-Host")
    param = MinerController.poisoning_input(finding.call("utm_source", Gori::Miner::Location::Query))
    param.as(Gori::CachePoisoning::Input).label.should eq("param utm_source")
  end

  it "refuses every other location" do
    {Gori::Miner::Location::Form, Gori::Miner::Location::Multipart, Gori::Miner::Location::Json,
     Gori::Miner::Location::Cookies}.each do |location|
      MinerController.poisoning_input(finding.call("debug", location)).should be_a(String)
    end
  end

  it "refuses a parameter that only reacts to a value of its own" do
    MinerController.poisoning_input(finding.call("debug", Gori::Miner::Location::Query).copy_with(value: "1")).should be_a(String)
  end

  it "refuses a name the input parser would split" do
    MinerController.poisoning_input(finding.call("a=b", Gori::Miner::Location::Query)).should be_a(String)
    {"a&b", "a#b", "a%26b", "a b"}.each do |name|
      MinerController.poisoning_input(finding.call(name, Gori::Miner::Location::Query)).should be_a(String), name
    end
    MinerController.poisoning_input(finding.call("X:Y", Gori::Miner::Location::Headers)).should be_a(String)
  end
end
