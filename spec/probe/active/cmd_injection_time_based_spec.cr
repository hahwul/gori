require "../../spec_helper"
require "../../support/probe_harness"

private alias P = Gori::Probe
private alias Rule = Gori::Probe::Active::CmdInjectionTimeBased

# A Repeater::Result whose LATENCY is what the rule reads; `error` set means the send failed.
private def tresp(duration_us : Int64, error : String? = nil) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 200 OK\r\n\r\n".to_slice, error ? nil : "ok".to_slice, nil, duration_us, error)
end

private T0 = 100_000_i64

# The legs with the confirming pairs answered as fast as the first ones.
private def confirmed(results : Array(Gori::Repeater::Result)) : Array(Gori::Repeater::Result)
  results + results[2..]
end

private class Timed < Gori::Fuzz::Backend
  getter origin : Gori::Fuzz::Origin = Gori::Fuzz::Origin.new("https", "acme.test", 443)

  def initialize(&@handler : String -> Int64 | String)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    case took = @handler.call(String.new(bytes))
    in Int64  then tresp(took)
    in String then tresp(1_i64, took)
    end
  end
end

private def flow(store, target = "/diag?host=example.org")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
end

describe Gori::Probe::Active::CmdInjectionTimeBased do
  rule = Rule.new

  it "ships OFF by default" do
    P.rule_disabled?("cmd_injection_time_based", Set(String).new).should be_true
    P.rule_enabled?("cmd_injection_time_based", Set{"cmd_injection_time_based"}).should be_true
  end

  it "plans two baselines and a long then short sleep per parameter, appended to the value" do
    with_store do |store|
      plan = rule.plan(flow(store)).not_nil!
      plan.followups.size.should eq(5)
      String.new(plan.request).should contain("/diag?host=example.org ")
      String.new(plan.followups[0]).should contain("/diag?host=example.org ")
      String.new(plan.followups[1]).should contain("host=example.org%24%28sleep%204%29%27%3Bsleep%204%3B%23%27 ")
      String.new(plan.followups[2]).should contain("host=example.org%24%28sleep%202%29%27%3Bsleep%202%3B%23%27 ")
    end
  end

  it "caps the parameters and states its request count" do
    with_store do |store|
      plan = rule.plan(flow(store, "/d?a=1&b=2&c=3&d=4")).not_nil!
      plan.params.size.should eq(Rule::MAX_PROBE_PARAMS)
      (plan.followups.size + 1).should eq(rule.requests_per_flow.end)
      rule.requests_per_flow.should eq(3..10)
      rule.dedup_key(flow(store)).should eq(rule.plan(flow(store)).try(&.dedup_key))
    end
  end

  {% unless flag?(:win32) %}
    # A real /bin/sh with `sleep` replaced by a function that reports each call on stderr, which a
    # command substitution does not capture: the payload must sleep exactly once in every context.
    it "sleeps exactly once in unquoted, double-quoted and single-quoted sh contexts" do
      {"true V", %(test -n "V"), "test -n 'V'", "echo report: V", "printf %s V | wc -c", "x=$(echo V); echo $x",
       "( echo V )", %(echo "$(echo V)"), "{ echo V; }", "if [ -n V ]; then echo y; fi", "echo V 2>&1"}.each do |template|
        io = IO::Memory.new
        script = "sleep() { echo SLEPT$1 >&2; }; " + template.sub("V", "example.org" + Rule.payload(4))
        Process.run("/bin/sh", ["-c", script], output: io, error: io)
        io.to_s.scan(/SLEPT4/).size.should eq(1), template
      end
    end

    # A newline to end the comment made the shell run what follows the value, and ` > f` empties `f`.
    it "adds no command that the application did not write" do
      dir = File.tempname("gori-cmd")
      Dir.mkdir(dir)
      begin
        {"echo V > report", "echo 'V' > report", %(echo "V" > report), "grep V /dev/null | cat - in > report"}.each do |template|
          File.write(File.join(dir, "in"), "row\n")
          File.write(File.join(dir, "report"), "kept")
          script = "sleep() { :; }; " + template.sub("V", "example.org" + Rule.payload(4))
          Process.run("/bin/sh", ["-c", script], chdir: dir)
          Dir.children(dir).sort.should eq(["in", "report"])
          File.size(File.join(dir, "report")).should be > 0, template
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  {% end %}

  describe "fires" do
    it "Critical when the latency scales with the injected sleep" do
      with_store do |store|
        detail = flow(store)
        plan = rule.plan(detail).not_nil!
        dets = rule.detections_all(plan, confirmed([tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]), detail)
        dets.map(&.code).should eq(["cmd_injection_time_based"])
        dets.first.severity.should eq(Gori::Store::Severity::Critical)
        dets.first.evidence.should eq("param `host`")
      end
    end

    it "on the second parameter alone" do
      with_store do |store|
        detail = flow(store, "/d?a=1&host=x")
        plan = rule.plan(detail).not_nil!
        results = [tresp(T0), tresp(T0), tresp(T0), tresp(T0), tresp(T0 + 4_200_000), tresp(T0 + 2_200_000)]
        rule.detections_all(plan, confirmed(results), detail).map(&.evidence).should eq(["param `host`"])
      end
    end
  end

  describe "refuses" do
    it "a uniformly slow endpoint, an unstable baseline, a lone slow leg, an inverted pair and an errored leg" do
      with_store do |store|
        detail = flow(store)
        plan = rule.plan(detail).not_nil!
        {
          [tresp(T0 + 4_000_000), tresp(T0 + 4_000_000), tresp(T0 + 4_100_000), tresp(T0 + 4_100_000)],
          [tresp(T0), tresp(T0 + 2_500_000), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)],
          [tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0)],
          [tresp(T0), tresp(T0), tresp(T0 + 2_100_000), tresp(T0 + 4_100_000)],
          [tresp(T0), tresp(T0), tresp(T0 + 4_100_000, "timed out"), tresp(T0 + 2_100_000)],
          [tresp(T0, "connection reset"), tresp(T0), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)],
        }.each do |results|
          rule.detections_all(plan, confirmed(results), detail).should be_empty
        end
      end
    end

    # Baselines 2 s apart (the guard trips at 1 s): measured from the slower one the legs scale, so only the stability
    # guard declines this row.
    it "a baseline whose own latency swings by the short delay, even when the legs scale over it" do
      with_store do |store|
        detail = flow(store)
        plan = rule.plan(detail).not_nil!
        results = [tresp(T0 + 2_000_000), tresp(T0), tresp(T0 + 6_100_000), tresp(T0 + 4_100_000)]
        rule.detections_all(plan, confirmed(results), detail).should be_empty
      end
    end

    # The reference is the SLOWER baseline: from the faster one these legs would confirm.
    it "legs that scale only over the faster of two stable baselines" do
      with_store do |store|
        detail = flow(store)
        plan = rule.plan(detail).not_nil!
        results = [tresp(T0), tresp(T0 + 900_000), tresp(T0 + 4_000_000), tresp(T0 + 1_800_000)]
        rule.detections_all(plan, confirmed(results), detail).should be_empty
      end
    end

    it "HEAD, and an unsafe method unless allow_unsafe" do
      with_store do |store|
        rule.plan(probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/d?q=1", method: "HEAD")).should be_nil
        post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/d?q=1", method: "POST")
        rule.plan(post).should be_nil
        rule.plan(post, P::Active::Options.new(allow_unsafe: true)).should_not be_nil
      end
    end
  end

  # `delays` answers each request's sleep, 0 for none; the durations of what was really sent.
  it "sends the short sleep only behind a long one that held, and repeats only a pair that scaled" do
    with_store do |store|
      sends = ->(delay : Int32, String -> Int64 | String) do
        sent = [] of String
        origin = Timed.new do |wire|
          sent << (URI.decode_www_form(wire.lines.first).match(/sleep (\d+)\)/).try(&.[1]) || "-")
          delay.call(sent.last.to_i? || 0, wire)
        end
        dets = probe_run_only("cmd_injection_time_based", flow(store, "/d?a=1&host=x"), origin)
        {sent, dets.size}
      end
      sends.call(->(_d : Int32, _w : String) { T0.as(Int64 | String) }).should eq({ %w[- - 4 4], 0 })
      sends.call(->(_d : Int32, _w : String) { "timed out".as(Int64 | String) }).should eq({ %w[-], 0 })
      sends.call(->(d : Int32, _w : String) { (d == 0 ? T0 : "timed out").as(Int64 | String) }).should eq({ %w[- - 4 4], 0 })
      host = ->(d : Int32, w : String) { (w.includes?("host=x%24") ? T0 + d * 1_010_000 : T0).as(Int64 | String) }
      sends.call(host).should eq({ %w[- - 4 4 2 04 02], 1 })
    end
  end
end
