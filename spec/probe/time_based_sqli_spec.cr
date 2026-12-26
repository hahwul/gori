require "../spec_helper"
require "../support/probe_harness"
require "../../src/gori/probe/active/time_based_sqli"

private alias P = Gori::Probe

# A hand-built Repeater::Result whose LATENCY (duration_us) is what the time-based rule reads.
# `error` set ⇒ ok? false (an errored / timed-out leg the rule must skip).
private def tresp(duration_us : Int64, status : Int32 = 200, error : String? = nil) : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n"
  body = error ? nil : "ok".to_slice
  Gori::Repeater::Result.new(head.to_slice, body, nil, duration_us, error)
end

private T0 = 100_000_i64 # baseline latency, 0.1 s

# The legs with the confirming pairs answered as fast as the first ones.
private def confirmed(results : Array(Gori::Repeater::Result)) : Array(Gori::Repeater::Result)
  results + results[2..]
end

describe "Gori::Probe::Active::TimeBlindSqli" do
  rule = Gori::Probe::Active::TimeBlindSqli.new

  it "ships OFF by default (opt-in), so a fresh project never plans it automatically" do
    P.rule_disabled?("sqli_time_based", Set(String).new).should be_true
    P.rule_enabled?("sqli_time_based", Set(String).new).should be_false
    # Present in the stored deviation set ⇒ ENABLED (the default-OFF flip).
    P.rule_enabled?("sqli_time_based", Set{"sqli_time_based"}).should be_true
  end

  it "plans two baselines + two increasing delays per query param per family (MySQL by default)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      plan.params.map(&.name).should eq(["id"])
      plan.followups.size.should eq(9)                          # 2nd baseline + 2 families × (long, short), twice
      String.new(plan.request).should contain("/s?id=42 ")      # baseline: no delay
      String.new(plan.followups[0]).should contain("/s?id=42 ") # 2nd baseline: no delay
      sent = plan.followups.map { |f| URI.decode(String.new(f).split(' ')[1].lchop("/s?id=42")) }
      sent[1].should eq(" AND (SELECT 5 FROM (SELECT(SLEEP(4)))x)")
      sent[2].should eq(" AND (SELECT 5 FROM (SELECT(SLEEP(2)))x)")
      sent[3].should eq("' AND (SELECT 5 FROM (SELECT(SLEEP(4)))x) AND '1'!='2")
      sent[5].should eq(" AND (SELECT 5 FROM (SELECT(SLEEP(04)))x)") # again, spelled anew
    end
  end

  it "fires Critical when the latency scales across the two delays" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # Layout: base1, base2, [mysql-num long, mysql-num short, mysql-str long, mysql-str short].
      # Numeric legs don't land (no delay); the string family scales: +4.1 s then +2.1 s.
      results = [tresp(T0), tresp(T0),
                 tresp(T0), tresp(T0),                         # mysql-numeric: no delay
                 tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)] # mysql-string: scales
      dets = rule.detections_all(plan, confirmed(results), detail)
      dets.size.should eq(1)
      dets.first.code.should eq("sqli_time_based")
      dets.first.severity.should eq(Gori::Store::Severity::Critical)
      dets.first.title.should contain("Time-based blind SQL injection")
      dets.first.evidence.not_nil!.should contain("id")
      dets.first.evidence.not_nil!.should contain("mysql-string") # names the confirming family
    end
  end

  it "does NOT fire on a uniformly slow endpoint (delays do not scale)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # Every leg is ~5 s: above the absolute floors, but the long/short increment is ~0, so the
      # scaling check — the whole point of two increasing delays — rejects it.
      slow = 5_000_000_i64
      results = [tresp(T0), tresp(T0), tresp(slow), tresp(slow), tresp(slow), tresp(slow)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "does NOT fire when only the long leg is slow (a single latency spike)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # The short leg answered at baseline speed, so the short-delta floor fails: a one-off spike on
      # the long leg alone is not an injected delay.
      results = [tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0), tresp(T0 + 4_100_000), tresp(T0)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # The long leg goes first, so a throttle adding ~1 s per request makes the short leg slower.
  it "does NOT fire on a progressive slow-down throttle (latency grows with request count)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [tresp(T0), tresp(T0), tresp(T0 + 1_000_000), tresp(T0 + 2_000_000),
                 tresp(T0 + 3_000_000), tresp(T0 + 4_000_000)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # A bare SLEEP in a WHERE runs once per row it is evaluated on, and `id IN (<v>)` reads them all.
  it "never sends a SLEEP that a row of its own could run" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42&name=a")
      plan = rule.plan(detail, Gori::Probe::Active::Options.new(aggressive: true)).not_nil!
      sleeps = plan.followups.map { |f| URI.decode(String.new(f).split(' ')[1]) }.select(&.matches?(/\bSLEEP\(/))
      sleeps.should_not be_empty
      sleeps.each(&.should(match(/FROM \(SELECT\(SLEEP\(\d+\)\)\)x\)/)))
    end
  end

  # Should a delay run more than once all the same, both legs share the multiplier, and every
  # threshold is a floor, so it scales the signal instead of misjudging it.
  it "fires when the delay runs twice (both legs multiplied)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [tresp(T0), tresp(T0), tresp(T0), tresp(T0),
                 tresp(T0 + 8_100_000), tresp(T0 + 4_100_000)] # two rows: 2 × 4 s, 2 × 2 s
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  # Known miss: run three times, the long leg (3 × 4 s) outlasts the 10 s read timeout. A
  # timed-out leg is not evidence, so the family is skipped rather than read as the long delay.
  it "declines when a repeated delay makes the long leg time out (known miss)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      timed_out = Gori::Repeater::Result.new("HTTP/1.1 200 X\r\n\r\n".to_slice, nil, nil, 10_000_000_i64,
        "read timeout", true, timed_out: true)
      results = [tresp(T0), tresp(T0), tresp(T0), tresp(T0), timed_out, tresp(T0 + 6_100_000)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # Baselines 2 s apart (the guard trips at 1 s): measured from the slower one the string legs scale, so only the
  # stability guard declines this row.
  it "declines on a baseline swing even when the legs scale over the slower baseline" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [tresp(T0 + 2_000_000), tresp(T0), tresp(T0), tresp(T0),
                 tresp(T0 + 6_100_000), tresp(T0 + 4_100_000)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  # The reference is the SLOWER baseline: from the faster one these legs would confirm.
  it "does NOT fire on legs that scale only over the faster of two stable baselines" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [tresp(T0), tresp(T0 + 900_000), tresp(T0), tresp(T0),
                 tresp(T0 + 4_000_000), tresp(T0 + 1_800_000)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "declines on a high-variance baseline (its own jitter could satisfy the thresholds)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      # The two baselines disagree by ≥ MIN_SHORT_DELTA (2 s) — the endpoint's nominal latency swings
      # as much as the smallest delay we inject — so even scaling-looking legs are declined.
      results = [tresp(T0), tresp(T0 + 2_000_000),
                 tresp(T0), tresp(T0),
                 tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]
      rule.detections_all(plan, confirmed(results), detail).should be_empty
    end
  end

  it "skips a family whose leg errored and still confirms via another family" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      results = [tresp(T0), tresp(T0),
                 tresp(0, error: "reset"), tresp(0, error: "reset"), # mysql-numeric: errored legs
                 tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]       # mysql-string: scales
      rule.detections_all(plan, confirmed(results), detail).size.should eq(1)
    end
  end

  it "declines when either baseline is missing or errored" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      rule.detections_all(plan, [] of Gori::Repeater::Result, detail).should be_empty
      # First baseline errored.
      b1 = [tresp(0, error: "dns"), tresp(T0), tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]
      rule.detections_all(plan, confirmed(b1), detail).should be_empty
      # Second baseline errored.
      b2 = [tresp(T0), tresp(0, error: "dns"), tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]
      rule.detections_all(plan, confirmed(b2), detail).should be_empty
    end
  end

  # `UPDATE cart SET qty=5 AND SLEEP(4)-- - WHERE id=2` writes every row of the table.
  it "comments out nothing that the application put behind the value" do
    P::Active::TimeBlindSqli::FAMILIES.each do |family|
      suffix = URI.decode(family.suffix(4, false))
      suffix.should_not match(/--|#|\/\*/), family.label
    end
  end

  it "aggressive raises the family set to all backends and the param cap" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      agg = rule.plan(detail, P::Active::Options.new(aggressive: true)).not_nil!
      agg.followups.size.should eq(25) # 2nd baseline + 6 families × (long, short) twice, one param
      joined = agg.followups.map { |b| String.new(b) }.join(" ")
      joined.should contain("PG_SLEEP")
      joined.should contain("WAITFOR")
      wide = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?" + (0...6).map { |i| "p#{i}=v" }.join("&"))
      rule.plan(wide).not_nil!.params.size.should eq(P::Active::TimeBlindSqli::MAX_PROBE_PARAMS)
      rule.plan(wide, P::Active::Options.new(aggressive: true)).not_nil!.params.size.should eq(5)
    end
  end

  it "gates unsafe methods: POST nil by default, non-nil under allow_unsafe; HEAD always out" do
    with_store do |store|
      post = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "POST")
      rule.plan(post).should be_nil
      rule.plan(post, P::Active::Options.new(allow_unsafe: true)).should_not be_nil
      head = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42", method: "HEAD")
      rule.plan(head, P::Active::Options.new(allow_unsafe: true)).should be_nil
    end
  end

  it "dedup_key stays identical to plan.dedup_key (equivalence invariant)" do
    with_store do |store|
      ["/s?id=42", "/s?a=1&b=2&c=3", "/s?flag&x=9", "/s"].each do |t|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: t)
        rule.dedup_key(detail).should eq(rule.plan(detail).try(&.dedup_key))
      end
      none = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")
      rule.dedup_key(none).should be_nil
      rule.plan(none).should be_nil
    end
  end

  it "dedup_key distinguishes aggressive mode and matches plan.dedup_key" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      base_key = rule.dedup_key(detail).not_nil!
      aggr_opts = P::Active::Options.new(aggressive: true)
      aggr_key = rule.dedup_key(detail, aggr_opts).not_nil!

      base_key.should_not eq(aggr_key)
      aggr_key.should contain("|aggr")
      rule.plan(detail, aggr_opts).not_nil!.dedup_key.should eq(aggr_key)
    end
  end

  it "requests_per_flow is 4..6, and up to 18 with a candidate (default posture)" do
    rule.requests_per_flow.should eq(4..18)
  end

  it "drops a delay the confirming pair does not repeat, and one shorter than the sleep asked for" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
      plan = rule.plan(detail).not_nil!
      first = [tresp(T0), tresp(T0), tresp(T0), tresp(T0), tresp(T0 + 4_100_000), tresp(T0 + 2_100_000)]
      rule.stop_after?(plan, first).should be_false
      rule.detections_all(plan, first + [tresp(T0)] * 4, detail).should be_empty
      # A server that sleeps 4 s cannot answer in 3.
      quick = [tresp(T0), tresp(T0), tresp(T0), tresp(T0), tresp(T0 + 3_000_000), tresp(T0 + 1_500_000)]
      rule.detections_all(plan, confirmed(quick), detail).should be_empty
      rule.stop_after?(plan, quick).should be_true
    end
  end
end
