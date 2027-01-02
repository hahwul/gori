require "../spec_helper"

private alias F = Gori::Fuzz
private alias R = Gori::Repeater::Result

# Records each group it is handed, by the payload its requests carry, and answers every member.
private class GroupBackend < F::Backend
  getter groups = [] of Array(String)
  getter origin : F::Origin = F::Origin.new("http", "h", 80)
  getter extra_requests : Int64 = 0_i64
  property on_group : Proc(Nil)? = nil

  def initialize(@answer : Proc(String, R) = ->(_p : String) { GroupBackend.ok })
  end

  def self.ok(status : Int32 = 200) : R
    head = "HTTP/1.1 #{status} X\r\nContent-Length: 0\r\n\r\n".to_slice
    R.new(head, Bytes.empty, Gori::Proxy::Codec::Http1.parse_response_head(head), 10_i64)
  end

  def send(bytes : Bytes) : R
    @answer.call(payload(bytes))
  end

  def send_race(jobs : Array(F::Job), warmup : Bytes? = nil, timeout : Time::Span? = nil) : Array(R)
    groups << jobs.map { |j| payload(j.bytes) }
    @extra_requests += jobs.size if warmup
    on_group.try(&.call)
    jobs.map { |j| @answer.call(payload(j.bytes)) }
  end

  def payload(bytes : Bytes) : String
    String.new(bytes)[/code=(\w*)/, 1]
  end
end

private record Ran, rows : Array(F::Result), errors : Array(String), done : F::DoneEvent

private def grouped_engine(backend : F::Backend, payloads : Int32, config : F::Config,
                           matcher : F::Matcher = F::Matcher.new) : F::Engine
  tmpl = F::Template.parse("GET /otp?code=§0§ HTTP/1.1\r\nHost: h\r\n\r\n")
  set = F::PayloadSet.new(F::InlineList.new((0...payloads).map(&.to_s)))
  F::Engine.new(F::Generator.new(tmpl, [set], config), matcher, backend, config)
end

private def drain(engine : F::Engine) : Ran
  rows = [] of F::Result
  errors = [] of String
  done = nil.as(F::DoneEvent?)
  engine.run do |ev|
    case ev
    when F::ResultEvent then rows << ev.result
    when F::ErrorEvent  then errors << ev.message
    when F::DoneEvent   then done = ev
    end
  end
  Ran.new(rows, errors, done.not_nil!)
end

private OTP = "GET /otp?code=§0§ HTTP/1.1\r\nHost: t.test\r\n\r\n"

private def plan(config : F::Config, *, raw : String = OTP, sources = [F::InlineList.new(%w[1 2 3 4 5])] of F::PayloadSource,
                 matcher : F::Matcher = F::Matcher.new) : F::Plan
  F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test", sources: sources, config: config,
    matcher: matcher), ungated_outbound)
end

describe "Fuzz::Engine — payloads sent in groups" do
  it "gives every member of a group the one time the group left, however long each took" do
    # The fast member's row is written when the slow one has answered, 2 s after the release.
    took = {"0" => 2_000_000_i64, "1" => 10_i64}
    backend = GroupBackend.new(->(p : String) { R.new(Bytes.empty, nil, nil, took[p]? || 10_i64) })
    before = Time.utc.to_unix_ms * 1000
    rows = drain(grouped_engine(backend, 2, F::Config.new(race_count: 2))).rows
    sent = rows.map(&.sent_at_us.not_nil!)
    sent.uniq.size.should eq(1)
    (sent[0] - (before - 2_000_000)).should be_close(0, 1_000_000)
  end

  it "sends the sweep's own requests race_count at a time, in order" do
    backend = GroupBackend.new
    engine = grouped_engine(backend, 7, F::Config.new(race_count: 3))
    engine.grouped?.should be_true
    engine.total.should eq(7)
    ran = drain(engine)
    backend.groups.should eq([%w[0 1 2], %w[3 4 5], %w[6]])
    ran.rows.map(&.index).should eq((0_i64..6_i64).to_a)
    ran.rows.map(&.payloads.first).should eq((0..6).map(&.to_s))
    ran.rows.map(&.group).should eq([1, 1, 1, 2, 2, 2, 3])
    ran.done.progress.sent.should eq(7)
    F.terminal_verdict(ran.done.progress, ran.done.stopped, nil).should eq(F::Terminal::Done)
    # Told to the gate the steps of a macro wait at, or a limited login ended the run in a minute.
    engine.@limits.@answered.should eq(7)
  end

  it "stays one group of copies when there is no payload to place" do
    backend = GroupBackend.new
    config = F::Config.new(race_count: 4)
    tmpl = F::Template.parse("GET /otp?code=§7§ HTTP/1.1\r\nHost: h\r\n\r\n")
    engine = F::Engine.new(F::Generator.new(tmpl, [] of F::PayloadSet, config), F::Matcher.new, backend, config)
    engine.grouped?.should be_false
    engine.total.should eq(4)
    drain(engine).rows.map(&.group).uniq!.should eq([nil])
    backend.groups.should eq([%w[7 7 7 7]])
  end

  it "stops after the group that met the stop condition, with every member reported" do
    backend = GroupBackend.new(->(p : String) { GroupBackend.ok(p == "4" ? 302 : 200) })
    matcher = F::Matcher.new
    matcher.match_status = "302"
    ran = drain(grouped_engine(backend, 20, F::Config.new(race_count: 3, stop_after_matches: 1), matcher))
    backend.groups.size.should eq(2)
    ran.rows.size.should eq(6)
    ran.done.stop_index.should eq(4)
  end

  it "sends no further group after a stop" do
    backend = GroupBackend.new
    engine = grouped_engine(backend, 20, F::Config.new(race_count: 5))
    backend.on_group = -> { engine.stop }
    ran = drain(engine)
    backend.groups.size.should eq(1)
    ran.rows.size.should eq(5) # what was in flight is still reported
    ran.done.stopped.should be_true
  end

  it "cuts the last group to what max_requests still holds" do
    backend = GroupBackend.new
    ran = drain(grouped_engine(backend, 20, F::Config.new(race_count: 4, max_requests: 10_i64)))
    backend.groups.map(&.size).should eq([4, 4, 2])
    ran.done.progress.requests.should eq(10)
    F.terminal_verdict(ran.done.progress, ran.done.stopped, 10_i64).should eq(F::Terminal::BudgetExhausted)
  end

  it "takes nothing of max_requests for a member the gate refused" do
    refused = R.new(Bytes.empty, nil, nil, 0_i64, Gori::Outbound::EXCLUDE_SWEEP_ERROR)
    backend = GroupBackend.new(->(p : String) { p.to_i < 6 ? refused : GroupBackend.ok })
    ran = drain(grouped_engine(backend, 20, F::Config.new(race_count: 4, max_requests: 5_i64)))
    # 0–5 refused, then 6–10 sent: the group that held 4–7 left two on the budget.
    backend.groups.flatten.last.should eq("10")
    ran.done.progress.requests.should eq(5)
    ran.done.progress.blocked.should eq(6)
  end

  it "counts every group's warm-ups against max_requests" do
    backend = GroupBackend.new
    config = F::Config.new(race_count: 3, max_requests: 9_i64, race_warmup: "GET / HTTP/1.1\r\n\r\n".to_slice)
    ran = drain(grouped_engine(backend, 20, config))
    backend.groups.map(&.size).should eq([3, 1]) # 6 + 2; one request left holds no warmed member
    ran.done.progress.requests.should be <= 9
    F.terminal_verdict(ran.done.progress, ran.done.stopped, 9_i64).should eq(F::Terminal::BudgetExhausted)
  end

  # The warm-ups were left out, so a run held to 200 a second sent 400.
  it "charges the warm-ups to the rate" do
    backend = GroupBackend.new
    times = [] of Time::Instant
    backend.on_group = -> { times << Time.instant; nil }
    config = F::Config.new(race_count: 3, rps: 200.0, race_warmup: "GET / HTTP/1.1\r\n\r\n".to_slice)
    drain(grouped_engine(backend, 9, config))
    times.size.should eq(3)
    (times.last - times.first).should be >= 50.milliseconds # two gaps of six requests, 30 ms each
  end

  it "ends the run when whole groups go unanswered" do
    dead = R.new(Bytes.empty, nil, nil, 0_i64, "race: dial failed — connect failed: 127.0.0.1:9 — host unreachable (refused/timeout)")
    backend = GroupBackend.new(->(_p : String) { dead })
    ran = drain(grouped_engine(backend, 200, F::Config.new(race_count: 20)))
    backend.groups.size.should eq(1)
    ran.rows.size.should eq(20)
    ran.errors.first.should start_with("target not answering: the first 20 sends all failed")
  end

  it "calibrates on the answers its rows report, redirects not followed" do
    moved = "HTTP/1.1 302 X\r\nLocation: /home\r\nContent-Length: 0\r\n\r\n".to_slice
    backend = GroupBackend.new(->(p : String) do
      p.empty? ? GroupBackend.ok : R.new(moved, Bytes.empty, Gori::Proxy::Codec::Http1.parse_response_head(moved), 10_i64)
    end)
    matcher = F::Matcher.new
    matcher.auto_calibrate = true
    engine = grouped_engine(backend, 4, F::Config.new(race_count: 2, follow_redirects: true, auto_calibrate: true), matcher)
    engine.calibrate_baseline
    drain(engine).rows.count(&.matched?).should eq(0)
  end

  it "waits a delay between groups and a rate per request" do
    {F::Config.new(race_count: 5, throttle_ms: 60) => 60, F::Config.new(race_count: 5, rps: 100.0) => 50}.each do |config, gap|
      started = Time.instant
      drain(grouped_engine(GroupBackend.new, 15, config))
      (Time.instant - started).total_milliseconds.should be >= gap * 2 - 5
    end
  end
end

describe "Fuzz::Plan — a race with payloads" do
  it "is a grouped sweep, named after its mode" do
    built = plan(F::Config.new(race_count: 2))
    built.engine.grouped?.should be_true
    built.total.should eq(5)
    built.engine.label.should eq("sniper · 2 at once")
    F.group_size(built.engine.label).should eq(2)
    F.group_size("race ×2").should be_nil
    F.group_size("sniper").should be_nil
    {0_i64, 1_i64, 2_i64, 4_i64}.map { |i| F.group_of(i, 2) }.should eq({1, 1, 2, 3})
  end

  it "names the clamped size, and a race of copies alone" do
    plan(F::Config.new(race_count: 500, mode: F::Mode::ClusterBomb)).engine.label.should eq("cluster-bomb · 100 at once")
    plan(F::Config.new(race_count: 500, mode: F::Mode::ClusterBomb), sources: [] of F::PayloadSource).engine.label.should eq("race ×100")
    plan(F::Config.new(mode: F::Mode::ClusterBomb)).engine.label.should eq("cluster-bomb")
  end

  it "takes a stop condition, which a race of copies refuses" do
    plan(F::Config.new(race_count: 2, stop_after_matches: 1)).engine.grouped?.should be_true
    expect_raises(Gori::Error, /without payloads/) do
      plan(F::Config.new(race_count: 2, stop_after_matches: 1), sources: [] of F::PayloadSource)
    end
  end

  it "sends copies when no position is marked, and repeats when the only set is null" do
    bare = "GET /otp HTTP/1.1\r\nHost: t.test\r\n\r\n"
    copies = plan(F::Config.new(race_count: 2), raw: bare)
    copies.engine.grouped?.should be_false
    copies.total.should eq(2)
    repeat = plan(F::Config.new(race_count: 2), raw: bare, sources: [F::NullPayloads.new(6)] of F::PayloadSource)
    repeat.engine.grouped?.should be_true
    repeat.total.should eq(6)
  end

  it "refuses a cap its first group cannot fit in, judged by the payloads there are" do
    ex = expect_raises(F::PlanError, /sends 4 requests, over the 3-request cap/) do
      plan(F::Config.new(race_count: 4, max_requests: 3_i64))
    end
    ex.reason.should eq(F::PlanError::Reason::BadRaceCount)
    plan(F::Config.new(race_count: 20, max_requests: 5_i64)).total.should eq(5)
  end
end

describe "Fuzz::Sender#send_race — distinct members" do
  it "leaves out only the member the scope gate refuses" do
    seen = Channel(String).new(8)
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while conn = server.accept?
        spawn_with(conn) do |c|
          head = Gori::Proxy::Codec::Http1.read_head(c)
          seen.send(String.new(head.not_nil!).lines.first)
          c << "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          c.close
        rescue
        end
      end
    rescue
    end
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "string", "/admin")
      sender = F::Sender.new(F::Origin.new("http", "127.0.0.1", server.local_address.port),
        Gori::Outbound.agent(scope, true), http2: false, verify: false, timeout: 3.seconds)
      jobs = %w[/a /admin /b].map_with_index do |path, i|
        F::Job.new(i.to_i64, [path], nil, "GET #{path} HTTP/1.1\r\nHost: h\r\n\r\n".to_slice)
      end
      results = sender.send_race(jobs)
      results.map { |r| r.response.try(&.status) }.should eq([200, nil, 200])
      Gori::Outbound.permanent_refusal?(results[1].error).should be_true
      sender.blocked.should eq(1)
      [seen.receive, seen.receive].sort.should eq(["GET /a HTTP/1.1", "GET /b HTTP/1.1"])
    end
  ensure
    server.try(&.close)
  end
end
