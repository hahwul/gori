require "../../spec_helper"
require "../../support/probe_harness"

private alias Active = Gori::Probe::Active
private alias Coverage = Gori::Probe::Active::Coverage

private HTML = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def lines(coverage : Coverage) : String
  coverage.lines(unsafe: "--unsafe", aggressive: "--aggressive", enable: "ENABLE", unscoped: "UNSCOPED").join("\n")
end

private def reply(body = "ok", error : String? = nil, timed_out = false) : Gori::Repeater::Result
  Gori::Repeater::Result.new(error ? Bytes.empty : HTML.to_slice, body.to_slice, nil, 1_i64, error, timed_out: timed_out)
end

describe Coverage do
  it "names the checks that are off, and why, once per endpoint" do
    with_store do |store|
      coverage = Coverage.new
      2.times do
        coverage.consider(probe_capture_flow(store, HTML, target: "/p?q=mug", body: "x"), Active::Options::DEFAULT,
          Set{"ssti"})
      end
      coverage.not_run[{Coverage::Gap::OffByDefault, "sqli_time_based"}].should eq(1)
      coverage.not_run[{Coverage::Gap::SwitchedOff, "ssti"}].should eq(1)
      lines(coverage).should contain("off by default — turn on with ENABLE: sqli_time_based (1 endpoint)")
    end
  end

  it "says a write needs the unsafe option, and stops saying it once that is given" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, target: "/p", method: "POST", body: "x",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 5\r\n", req_body: "q=mug")
      coverage = Coverage.new
      coverage.consider(flow, Active::Options::DEFAULT, Set(String).new)
      coverage.not_run.has_key?({Coverage::Gap::NeedsUnsafe, "sqli_boolean_based"}).should be_true
      lines(coverage).should contain("add --unsafe to include")

      coverage = Coverage.new
      coverage.consider(flow, Active::Options.new(allow_unsafe: true), Set(String).new)
      coverage.not_run.keys.none?(&.[0].needs_unsafe?).should be_true
    end
  end

  it "says a write needs an aggressive scan where the unsafe option alone leaves a check out" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, target: "/p?q=mug", method: "PUT", body: "x")
      gap = {Coverage::Gap::NeedsAggressive, "nosql_operator_injection"}
      {Active::Options::DEFAULT, Active::Options.new(allow_unsafe: true)}.each do |opts|
        coverage = Coverage.new
        coverage.consider(flow, opts, Set(String).new)
        coverage.not_run[gap]?.should eq(1)
        coverage.not_run.keys.count(&.[0].needs_aggressive?).should eq(1)
        lines(coverage).should contain("add --aggressive to include: nosql_operator_injection (1 endpoint)")
        coverage.summary.should contain("not run (needs an aggressive scan): nosql_operator_injection")
      end

      coverage = Coverage.new
      coverage.consider(flow, Active::Options.new(allow_unsafe: true, aggressive: true), Set(String).new)
      coverage.not_run.has_key?(gap).should be_false
    end
  end

  # The one-line verdict is cut at the edge of the status bar.
  it "leads the short form with what this request lost, not with what every scan leaves out" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, target: "/f?file=a.pdf", body: "x")
      coverage = Coverage.new
      coverage.consider(flow, Active::Options::DEFAULT, Set{"ssti"})
      coverage.judged(Active::ReflectedParam.new, flow, [reply(timed_out: true)], found: false)
      parts = coverage.summary.map(&.partition(':')[0])
      parts.should eq(["no complete answer (timed out)", "partly tested", "not run (switched off in this project)", "not run (off by default)"])
    end
  end

  it "says which parameters went untested, and nothing when each got every form of its value" do
    with_store do |store|
      numeric = probe_capture_flow(store, HTML, target: "/p?id=1", body: "x")
      rule = Active::BooleanBlindSqli.new
      rule.limits(numeric, Active::Options::DEFAULT).should be_nil
      rule.limits(numeric, Active::Options.new(aggressive: true)).should be_nil
      rule.limits(probe_capture_flow(store, HTML, target: "/p?q=mug", body: "x"), Active::Options::DEFAULT).should be_nil
      many = probe_capture_flow(store, HTML, target: "/p?a=x&b=x&c=x&d=x&e=x&f=x&g=x", body: "x")
      rule.limits(many, Active::Options::DEFAULT).not_nil!.should contain("only the first 6 parameters")
    end
  end

  it "names what the scope gate kept out, once per endpoint" do
    with_store do |store|
      coverage = Coverage.new
      coverage.empty?.should be_true
      {"/p?q=1", "/p?q=2", "/other"}.each { |t| coverage.outside(probe_capture_flow(store, HTML, target: t, body: "x").row) }
      coverage.out_of_scope.should eq(2)
      coverage.empty?.should be_false
      lines(coverage).should match(/outside the project scope — .*UNSCOPED: 2 endpoints, first: .*\/p\?q=1/)
      coverage.lines(unsafe: "--unsafe", aggressive: "--aggressive", enable: "ENABLE", unscoped: nil).should be_empty
      JSON.parse(JSON.build { |j| coverage.to_json(j) })["out_of_scope"]["endpoints"].as_i.should eq(2)
    end
  end

  it "has tested nothing until one probe is answered" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, target: "/p?q=mug", body: "x")
      coverage = Coverage.new
      coverage.consider(flow, Active::Options::DEFAULT, Set(String).new)
      coverage.answered?.should be_false
      coverage.judged(Active::ReflectedParam.new, flow, [reply(error: "connection refused")], found: false)
      coverage.answered?.should be_false
      coverage.judged(Active::ReflectedParam.new, flow, [reply], found: true)
      coverage.answered?.should be_true
    end
  end

  it "reports a check whose probes got no answer, and not one that found something" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML, target: "/p?q=mug", body: "x")
      rule = Active::BooleanBlindSqli.new
      coverage = Coverage.new
      coverage.judged(rule, flow, [reply, reply], found: false)
      coverage.judged(rule, flow, [reply, reply(timed_out: true)], found: true)
      coverage.empty?.should be_true
      coverage.judged(rule, flow, [reply, reply(timed_out: true), reply(error: "timed out")], found: false)
      entry = coverage.unjudged.first
      entry.reason.should eq("timed out")
      entry.probes.should eq(2)
      entry.rules.should eq(["sqli_boolean_based"])
      json = JSON.parse(JSON.build { |j| coverage.to_json(j) })
      json["not_judged"][0]["first_url"].as_s.should eq("https://acme.test/p?q=mug")
      json["not_run"]?.should be_nil
    end
  end

  it "counts a limiter's answer as none" do
    with_store do |store|
      limited = Gori::Repeater::Result.new("HTTP/1.1 429 Too Many Requests\r\n\r\n".to_slice, "slow down".to_slice, nil, 1_i64)
      flow = probe_capture_flow(store, HTML, target: "/p?q=mug", body: "x")
      coverage = Coverage.new
      coverage.judged(Active::ReflectedParam.new, flow, [reply, limited], found: false)
      lines(coverage).should contain("HTTP 429, rate limited")
      # It is what `ratelimit_bypass` asks about.
      coverage = Coverage.new
      captured = probe_capture_flow(store, "HTTP/1.1 429 Too Many Requests\r\n\r\n", target: "/otp", status: 429)
      coverage.judged(Active::RateLimitBypass.new, captured, [limited], found: false)
      lines(coverage).should be_empty
    end
  end
end
