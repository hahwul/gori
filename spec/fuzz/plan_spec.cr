require "../spec_helper"

private alias F = Gori::Fuzz

# The builder takes the Outbound as an argument (Layer-1 strictness differs per surface on
# purpose), so the equivalence check uses one ungated_outbound decision for all three — the gate is
# not what is under test here, `spec/outbound_spec.cr` owns that.
# Everything downstream of PlanOptions that a surface could get wrong, flattened so two
# plans can be compared with a single `should eq`. `jobs` is the decisive field: the exact
# request bytes, payloads and Sniper position of EVERY candidate the run would send.
private record Shape,
  scheme : String,
  host : String,
  port : Int32,
  http2 : Bool,
  positions : Int32,
  total : Int64?,
  request_target : String,
  mode : F::Mode,
  concurrency : Int32,
  keep_bodies : Symbol,
  auto_calibrate : Bool,
  match_status : String?,
  jobs : Array({Int64, Array(String), Int32?, String})

private def shape_of(options : F::PlanOptions) : Shape
  plan = F::Plan.build(options, ungated_outbound)
  jobs = [] of {Int64, Array(String), Int32?, String}
  plan.generator.each { |j| jobs << {j.index, j.payloads, j.position, String.new(j.bytes)} }
  Shape.new(scheme: plan.origin.scheme, host: plan.origin.host, port: plan.origin.port,
    http2: plan.http2?, positions: plan.template.position_count, total: plan.total,
    request_target: plan.request_target, mode: plan.config.mode,
    concurrency: plan.config.concurrency, keep_bodies: plan.config.keep_bodies,
    auto_calibrate: plan.matcher.auto_calibrate?, match_status: plan.matcher.match_status,
    jobs: jobs)
end

private def matcher(status : String?) : F::Matcher
  m = F::Matcher.new(keep_bodies: :none)
  m.match_status = status
  m
end

# The raw request a captured flow would seed all three surfaces with.
private RAW = "POST /s?q=hi&p=2 HTTP/1.1\r\nHost: t.test\r\n" \
              "Cookie: sid=abc\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
              "Content-Length: 5\r\n\r\nn=jay"

# What `^A params` leaves in the TUI editor — the auto_mark output, pinned as a LITERAL so
# the TUI arm of the comparison is an independent statement and not `auto_mark` checked
# against itself.
private AUTO_MARKED = "POST /s?q=§hi§&p=§2§ HTTP/1.1\r\nHost: t.test\r\n" \
                      "Cookie: sid=§abc§\r\nContent-Type: application/x-www-form-urlencoded\r\n" \
                      "Content-Length: 5\r\n\r\nn=§jay§"

private MARK_RAW    = "GET /find?term=VAL&page=VAL HTTP/1.1\r\nHost: t.test\r\n\r\n"
private MARK_MARKED = "GET /find?term=§VAL§&page=§VAL§ HTTP/1.1\r\nHost: t.test\r\n\r\n"

# One logical run, expressed the way each surface's option parser would hand it over.
# `gori run fuzz` and MCP arrive with the flow's raw text plus an --auto / marks
# instruction; the TUI arrives with text the editor already marked, and a target the
# operator typed. Equivalent inputs, three genuinely different shapes.
private record SurfaceCase,
  name : String,
  positions : Int32,
  total : Int64,
  origin : Tuple(String, String, Int32),
  cli : Proc(F::PlanOptions),
  mcp : Proc(F::PlanOptions),
  tui : Proc(F::PlanOptions)

private def surface_cases : Array(SurfaceCase)
  [
    SurfaceCase.new(
      name: "sniper over an auto-marked, flow-seeded request",
      positions: 4, total: 12_i64, origin: {"http", "t.test", 8080},
      cli: -> {
        F::PlanOptions.new(RAW, default_target: "http://t.test:8080", auto_mark: true,
          sources: [F::InlineList.new(%w[a b c])] of F::PayloadSource,
          config: F::Config.new(mode: F::Mode::Sniper, concurrency: 20, keep_bodies: :none),
          matcher: matcher("200"), verify: false)
      },
      # An agent that sends no `url` (or a blank one) means "use the flow's target".
      mcp: -> {
        F::PlanOptions.new(RAW, default_target: "http://t.test:8080", target: "", auto_mark: true,
          sources: [F::InlineList.new(%w[a b c])] of F::PayloadSource,
          config: F::Config.new(mode: F::Mode::Sniper, concurrency: 20, keep_bodies: :none),
          matcher: matcher("200"), verify: false)
      },
      tui: -> {
        F::PlanOptions.new(AUTO_MARKED, target: "http://t.test:8080",
          sources: [F::InlineList.new(%w[a b c])] of F::PayloadSource,
          config: F::Config.new(mode: F::Mode::Sniper, concurrency: 20, keep_bodies: :none),
          matcher: matcher("200"), verify: false)
      }),
    SurfaceCase.new(
      name: "cluster bomb over a --mark token, with a processing pipeline",
      positions: 2, total: 6_i64, origin: {"https", "t.test", 443},
      cli: -> {
        F::PlanOptions.new(MARK_RAW, target: "https://t.test", marks: ["VAL"], http2: true,
          sources: [F::InlineList.new(%w[x y]), F::NumberRange.new(1_i64, 3_i64)] of F::PayloadSource,
          processors: [F::Prefix.new("<")] of F::Processor,
          config: F::Config.new(mode: F::Mode::ClusterBomb, concurrency: 4, keep_bodies: :none),
          matcher: matcher(nil), verify: false)
      },
      mcp: -> {
        F::PlanOptions.new(MARK_RAW, default_target: "http://ignored.test", target: "https://t.test",
          marks: ["VAL"], http2: true,
          sources: [F::InlineList.new(%w[x y]), F::NumberRange.new(1_i64, 3_i64)] of F::PayloadSource,
          processors: [F::Prefix.new("<")] of F::Processor,
          config: F::Config.new(mode: F::Mode::ClusterBomb, concurrency: 4, keep_bodies: :none),
          matcher: matcher(nil), verify: false)
      },
      tui: -> {
        F::PlanOptions.new(MARK_MARKED, target: "https://t.test", http2: true,
          sources: [F::InlineList.new(%w[x y]), F::NumberRange.new(1_i64, 3_i64)] of F::PayloadSource,
          processors: [F::Prefix.new("<")] of F::Processor,
          config: F::Config.new(mode: F::Mode::ClusterBomb, concurrency: 4, keep_bodies: :none),
          matcher: matcher(nil), verify: false)
      }),
  ]
end

describe Gori::Fuzz::Plan do
  describe "surface equivalence" do
    surface_cases.each do |c|
      it "assembles the same run from CLI, MCP and TUI options — #{c.name}" do
        cli = shape_of(c.cli.call)
        # Pin the shape against literals first: three surfaces agreeing on a WRONG plan
        # would otherwise pass this spec silently.
        {cli.scheme, cli.host, cli.port}.should eq(c.origin)
        cli.positions.should eq(c.positions)
        cli.total.should eq(c.total)
        cli.jobs.size.should eq(c.total)

        shape_of(c.mcp.call).should eq(cli)
        shape_of(c.tui.call).should eq(cli)
      end
    end
  end

  it "renders the payload into every marked position (sniper, one at a time)" do
    plan = F::Plan.build(surface_cases[0].cli.call, ungated_outbound)
    jobs = [] of F::Job
    plan.generator.each { |j| jobs << j }
    # Position 0 is the `q` query value; the other three keep their template defaults.
    String.new(jobs[0].bytes).should start_with("POST /s?q=a&p=2 HTTP/1.1\r\n")
    jobs[0].position.should eq(0)
    # Position 3 is the body value, so Content-Length is resynced from 5 ("n=jay") to 3.
    body_job = jobs.find! { |j| j.position == 3 }
    String.new(body_job.bytes).should end_with("\r\n\r\nn=a")
    String.new(body_job.bytes).should contain("Content-Length: 3\r\n")
  end

  it "applies the processing pipeline to every payload set" do
    plan = F::Plan.build(surface_cases[1].cli.call, ungated_outbound)
    payloads = [] of Array(String)
    plan.generator.each { |j| payloads << j.payloads }
    payloads.should eq([["<x", "<1"], ["<x", "<2"], ["<x", "<3"],
                        ["<y", "<1"], ["<y", "<2"], ["<y", "<3"]])
  end

  describe "Env expansion" do
    it "expands the template and the target exactly once" do
      # `$A` resolves to the literal text `$B`. Expanding a second time (which
      # `gori run fuzz` used to do to a flow's target, and MCP to both) would resolve
      # that to "zzz" — so the surviving `$B` IS the assertion.
      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [{"A", "$B"}, {"B", "zzz"}]
      Gori::Settings.project_env_vars = [] of {String, String}
      plan = F::Plan.build(F::PlanOptions.new(
        "GET /p?x=§v§&t=$A HTTP/1.1\r\nHost: t.test\r\n\r\n",
        default_target: "http://$A.test",
        sources: [F::InlineList.new(["1"])] of F::PayloadSource,
        config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
      plan.origin.host.should eq("$B.test")
      jobs = [] of F::Job
      plan.generator.each { |j| jobs << j }
      String.new(jobs[0].bytes).should start_with("GET /p?x=1&t=$B HTTP/1.1\r\n")
    ensure
      Gori::Settings.env_vars = [] of {String, String}
      Gori::Settings.project_env_vars = [] of {String, String}
    end

    it "expands a registered var in the target" do
      Gori::Settings.env_prefix = "$"
      Gori::Settings.env_vars = [{"HOST", "api.test"}]
      Gori::Settings.project_env_vars = [] of {String, String}
      plan = F::Plan.build(F::PlanOptions.new(
        "GET /?x=§v§ HTTP/1.1\r\nHost: h\r\n\r\n", target: "https://$HOST",
        sources: [F::InlineList.new(["1"])] of F::PayloadSource,
        config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
      {plan.origin.scheme, plan.origin.host, plan.origin.port}.should eq({"https", "api.test", 443})
    ensure
      Gori::Settings.env_vars = [] of {String, String}
      Gori::Settings.project_env_vars = [] of {String, String}
    end
  end

  it "takes the request target from the UNMARKED first line" do
    # The gate matches this string against the scope rules, so a §…§ byte must never
    # reach it — auto_mark would otherwise turn `/s?q=hi` into `/s?q=§hi§`.
    plan = F::Plan.build(surface_cases[0].cli.call, ungated_outbound)
    plan.request_target.should eq("/s?q=hi&p=2")
  end

  it "counts each --mark token's occurrences so a surface can warn about a broad token" do
    plan = F::Plan.build(surface_cases[1].cli.call, ungated_outbound)
    plan.mark_matches.should eq([{"VAL", 2}])
  end

  it "syncs the matcher's auto-calibration flag from the config" do
    m = F::Matcher.new(keep_bodies: :none)
    m.auto_calibrate?.should be_false
    plan = F::Plan.build(F::PlanOptions.new(
      "GET /?x=§v§ HTTP/1.1\r\nHost: t.test\r\n\r\n", target: "http://t.test",
      sources: [F::InlineList.new(["1"])] of F::PayloadSource, matcher: m,
      config: F::Config.new(auto_calibrate: true, keep_bodies: :none), verify: false), ungated_outbound)
    plan.matcher.auto_calibrate?.should be_true
    m.auto_calibrate?.should be_false # synced on the run's own copy, not the caller's form
  end

  describe "the run owns a snapshot of the caller's objects" do
    marked = "GET /?a=§x§&b=§y§ HTTP/1.1\r\nHost: t.test\r\n\r\n"

    it "keeps the Mode, knobs and matcher it was built with when the caller edits them after" do
      config = F::Config.new(mode: F::Mode::Sniper, concurrency: 3, keep_bodies: :none)
      m = matcher("200")
      m.extractors = [F::Extractor.legacy("tok=(\\w+)")]
      plan = F::Plan.build(F::PlanOptions.new(marked, target: "http://t.test",
        sources: [F::InlineList.new(["AA", "BB", "CC"])] of F::PayloadSource,
        config: config, matcher: m, verify: false), ungated_outbound)
      before = plan.total
      before.should eq(6)

      # What the TUI's CONFIG card does while the run is calibrating: cycle Mode, retype rows.
      config.mode = F::Mode::ClusterBomb
      config.concurrency = 50
      config.max_requests = 1_i64
      config.update_content_length = false
      m.match_status = "500"
      m.extractors = [] of F::Extractor

      plan.config.mode.sniper?.should be_true
      plan.config.concurrency.should eq(3)
      plan.config.max_requests.should be_nil
      plan.config.update_content_length?.should be_true
      plan.matcher.match_status.should eq("200")
      plan.matcher.extractors.size.should eq(1)
      jobs = [] of Array(String)
      plan.generator.each { |j| jobs << j.payloads }
      jobs.size.should eq(before) # a sniper sweep, not the 9-request cluster bomb
      jobs.should eq([["AA", "y"], ["BB", "y"], ["CC", "y"], ["x", "AA"], ["x", "BB"], ["x", "CC"]])
    end

    it "keeps what the run writes off the caller's instances" do
      config = F::Config.new(keep_bodies: :none)
      m = matcher(nil)
      F::Plan.build(F::PlanOptions.new(marked, target: "http://t.test", verbatim: true,
        sources: [F::InlineList.new(["1"])] of F::PayloadSource,
        config: config, matcher: m, verify: false), ungated_outbound)
        .config.update_content_length?.should be_false # --verbatim, on the run's copy
      config.update_content_length?.should be_true
    end

    it "keeps a copy of the race warm-up bytes" do
      warm = "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice.dup
      config = F::Config.new(race_warmup: warm)
      snap = config.snapshot
      warm[0] = 'X'.ord.to_u8
      String.new(snap.race_warmup.not_nil!).should start_with("GET ")
    end
  end

  describe "refusals" do
    marked = "GET /?x=§v§ HTTP/1.1\r\nHost: t.test\r\n\r\n"
    payload = [F::InlineList.new(["1"])] of F::PayloadSource

    it "reports NoPositions for a template with no markers" do
      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new("GET / HTTP/1.1\r\nHost: t.test\r\n\r\n",
          target: "http://t.test", sources: payload), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::NoPositions)
    end

    it "reports NoTarget when neither an explicit nor a flow target is given" do
      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new(marked, sources: payload), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::NoTarget)
    end

    it "reports BadTarget with the expanded string a surface quotes back" do
      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new(marked, target: "::::", sources: payload), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::BadTarget)
      ex.detail.should eq("::::")
    end

    it "reports BadTarget for a scheme other than http(s) instead of dialling it as plain HTTP" do
      ex = expect_raises(F::PlanError, /unsupported target scheme "ftp"/) do
        F::Plan.build(F::PlanOptions.new(marked, target: "ftp://t.test", sources: payload), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::BadTarget)
    end

    it "reports NoPayloads when no set was configured" do
      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new(marked, target: "http://t.test"), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::NoPayloads)
    end

    it "refuses sets that produce no request, but still stores such a tab" do
      [F::InlineList.new([] of String), F::NumberRange.new(5_i64, 1_i64)].each do |empty|
        sets = [empty.as(F::PayloadSource)]
        ex = expect_raises(F::PlanError) do
          F::Plan.build(F::PlanOptions.new(marked, target: "http://t.test", sources: sets), ungated_outbound)
        end
        ex.reason.should eq(F::PlanError::Reason::NoPayloads)
        ex.detail.should eq(F::Plan::EMPTY_SETS)
        prepared = F::PreparedSession.build(F::PlanOptions.new(marked, target: "http://t.test", sources: sets), ungated_outbound)
        prepared.plan.total.should eq(0)
      end
    end

    it "checks positions, then the target, then the payloads" do
      # The order every surface's error text inherits: with all three wrong, the
      # template's missing positions is what gets reported.
      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new("GET / HTTP/1.1\r\nHost: t.test\r\n\r\n"), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::NoPositions)

      ex = expect_raises(F::PlanError) do
        F::Plan.build(F::PlanOptions.new(marked), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::NoTarget)
    end
  end

  # A null payload fills nothing, so a run of only null sets may have no position: it repeats
  # the request as it stands (#1912). A set that carries payloads, or a `marks` token that named
  # nothing, is still refused, since either would be dropped without a word.
  describe "null sets with no position" do
    raw = "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n"
    nulls = [F::NullPayloads.new(3)] of F::PayloadSource

    it "repeats the request unchanged, once per null payload, in every mode" do
      F::Mode.each do |mode|
        plan = F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test", sources: nulls,
          config: F::Config.new(mode: mode), verify: false), ungated_outbound)
        plan.total.should eq(3)
        plan.unused_payload_sets.should eq(0)
        sent = [] of String
        plan.generator.each { |job| sent << String.new(job.bytes) }
        sent.should eq([raw, raw, raw])
      end
    end

    it "still refuses whatever would be dropped: a set with payloads, a processor, a mark or --auto that made no position" do
      mixed = [F::NullPayloads.new(3), F::InlineList.new(["1"])] of F::PayloadSource
      [F::PlanOptions.new(raw, target: "http://t.test", sources: mixed),
       F::PlanOptions.new(raw, target: "http://t.test", sources: nulls, marks: ["absent"]),
       F::PlanOptions.new(raw, target: "http://t.test", sources: nulls, auto_mark: true),
       F::PlanOptions.new(raw, target: "http://t.test", sources: nulls,
         processors: [F::Prefix.new("PWN")] of F::Processor)].each do |options|
        ex = expect_raises(F::PlanError) { F::Plan.build(options, ungated_outbound) }
        ex.reason.should eq(F::PlanError::Reason::NoPositions)
      end
    end

    # Calibration needs a position to put its nonce in; with none it sampled nothing and said so
    # nowhere.
    it "refuses auto-calibration, which has no position to sample" do
      expect_raises(Gori::Error, /auto-calibration .* has none/) do
        F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test", sources: nulls,
          config: F::Config.new(auto_calibrate: true)), ungated_outbound)
      end
    end

    it "counts the set of a race with no position as unused" do
      list = [F::InlineList.new(%w[a b])] of F::PayloadSource
      plan = F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test", sources: list,
        config: F::Config.new(race_count: 2), verify: false), ungated_outbound)
      plan.unused_payload_sets.should eq(1)
    end
  end

  # Without payloads, `Config#race_count` bypasses the NoPositions/NoPayloads guards: the race is
  # N copies of one request. With them it is a sweep in groups (`grouped_race_spec.cr`).
  describe "race_count" do
    it "builds with no §…§ markers and no payload sources at all" do
      plan = F::Plan.build(F::PlanOptions.new("GET / HTTP/1.1\r\nHost: t.test\r\n\r\n",
        target: "http://t.test", config: F::Config.new(race_count: 10)), ungated_outbound)
      plan.template.position_count.should eq(0)
      String.new(plan.generator.baseline_request).should contain("GET / HTTP/1.1\r\n")
    end

    it "refuses a race_count below 2" do
      ex = expect_raises(F::PlanError, /race_count must be at least 2/) do
        F::Plan.build(F::PlanOptions.new("GET / HTTP/1.1\r\nHost: t.test\r\n\r\n",
          target: "http://t.test", config: F::Config.new(race_count: 1)), ungated_outbound)
      end
      # A PlanError (not a bare Gori::Error) so the CLI's `rescue Fuzz::PlanError` around
      # Plan.build catches it — closing outbound and prefixing the message — like every other
      # plan-input refusal above (see `validate_race_count`).
      ex.reason.should eq(F::PlanError::Reason::BadRaceCount)
    end

    # One sentence reaches MCP `fuzz_start` and `gori run fuzz` alike, so it names both
    # spellings instead of telling an agent to "drop --race".
    it "refuses a stop condition on a race, in surface-neutral words" do
      ex = expect_raises(Gori::Error) do
        F::Plan.build(F::PlanOptions.new("GET / HTTP/1.1\r\nHost: t.test\r\n\r\n",
          target: "http://t.test", config: F::Config.new(race_count: 3, stop_after_matches: 1)), ungated_outbound)
      end
      msg = ex.message.to_s
      %w[`stop_on`/`--stop-on` `race_count`/`--race`].each { |s| msg.should contain(s) }
      msg.should_not contain("Drop --race")
    end

    # A group is released whole, so a cap below it can only be honoured by refusing the run
    # before any dial — not by sending the group and recording a cap that never held (#1204).
    it "refuses a race group larger than max_requests, warm-ups included" do
      raw = "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n"
      ex = expect_raises(F::PlanError, /sends 20 requests, over the 1-request cap/) do
        F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test",
          config: F::Config.new(race_count: 20, max_requests: 1_i64)), ungated_outbound)
      end
      ex.reason.should eq(F::PlanError::Reason::BadRaceCount)
      ex.detail.should eq("20")

      ex = expect_raises(F::PlanError, /sends 6 requests/) do
        F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test",
          config: F::Config.new(race_count: 3, max_requests: 5_i64, race_warmup: raw.to_slice)), ungated_outbound)
      end
      ex.detail.should eq("6")
      # Over h2 the group shares one connection and no warm-up goes out.
      F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test", http2: true,
        config: F::Config.new(race_count: 3, max_requests: 3_i64, race_warmup: raw.to_slice)), ungated_outbound)

      # At the cap, and a request past MAX_RACE_SIZE judged as the clamped group it runs as.
      F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test",
        config: F::Config.new(race_count: 3, max_requests: 3_i64)), ungated_outbound)
      F::Plan.build(F::PlanOptions.new(raw, target: "http://t.test",
        config: F::Config.new(race_count: 500, max_requests: F::Engine::MAX_RACE_SIZE.to_i64)), ungated_outbound)
    end
  end

  # The Content-Length knob `Fuzz::Config` has always carried and no surface ever wrote.
  #
  # A fuzz template's framing headers are operator-authored evidence, not a draft to be
  # tidied (P7 / "malformed input IS the payload" names the fuzz path explicitly): a
  # `Content-Length: 5` over a ten-byte body IS the CL-desync probe. With the resync welded
  # on, every variation went out with the header corrected, the run reported `0 errors`, and
  # the desync class was unreachable from the Fuzzer on all three surfaces — while the
  # Repeater right next to it has `--verbatim` and Intercept documents the same switch as
  # "the desync switch, and the reason to hold a request at all".
  describe "update_content_length" do
    desync_tpl = "POST /x?p=\u00A7S\u00A7 HTTP/1.1\r\nHost: t.test\r\nContent-Length: 5\r\n\r\nAAAAAAAAAA"

    it "sends the operator's declared Content-Length when the knob is off" do
      plan = F::Plan.build(F::PlanOptions.new(desync_tpl, target: "http://t.test",
        sources: [F::InlineList.new(["aa"])] of F::PayloadSource,
        config: F::Config.new(update_content_length: false)), ungated_outbound)
      String.new(plan.generator.baseline_request).should contain("Content-Length: 5\r\n")
    end

    it "still recomputes it by default (the knob is opt-OUT, not a behaviour change)" do
      plan = F::Plan.build(F::PlanOptions.new(desync_tpl, target: "http://t.test",
        sources: [F::InlineList.new(["aa"])] of F::PayloadSource), ungated_outbound)
      String.new(plan.generator.baseline_request).should contain("Content-Length: 10\r\n")
    end

    # …and when it is about to rewrite framing the operator authored, the surface has to say
    # so. `rewrites_content_length?` is that fact, computed ONCE at plan-build rather than
    # discovered per request, so a surface can name the flag before the sweep starts.
    it "flags a template whose declared CL already disagrees with its own body" do
      F::Plan.build(F::PlanOptions.new(desync_tpl, target: "http://t.test",
        sources: [F::InlineList.new(["aa"])] of F::PayloadSource), ungated_outbound)
        .rewrites_content_length?.should be_true
    end

    it "does NOT flag a template whose CL is correct, one with no body, or one under --verbatim" do
      correct = "POST /y HTTP/1.1\r\nHost: t.test\r\nContent-Length: 1\r\n\r\n\u00A7S\u00A7"
      bodiless = "GET /z?q=\u00A7S\u00A7 HTTP/1.1\r\nHost: t.test\r\n\r\n"
      # `Transfer-Encoding` present: `ContentLength.sync` bails, so nothing is rewritten and
      # there is nothing to warn about — the one shape that was already verbatim.
      chunked = "POST /c HTTP/1.1\r\nHost: t.test\r\nTransfer-Encoding: chunked\r\n" \
                "Content-Length: 99\r\n\r\n1\r\n\u00A7S\u00A7\r\n0\r\n\r\n"
      src = [F::InlineList.new(["a"])] of F::PayloadSource
      {correct, bodiless, chunked}.each do |tpl|
        F::Plan.build(F::PlanOptions.new(tpl, target: "http://t.test", sources: src), ungated_outbound)
          .rewrites_content_length?.should be_false
      end
      F::Plan.build(F::PlanOptions.new(desync_tpl, target: "http://t.test", sources: src,
        config: F::Config.new(update_content_length: false)), ungated_outbound)
        .rewrites_content_length?.should be_false
    end
  end

  # The OTHER half of what "Auto Content-Length" means, and the half that was missing.
  #
  # A template with a body and no `Content-Length` used to go out unframed: the body was on the
  # wire with nothing declaring it, so an HTTP/1.1 origin read a ZERO-LENGTH body (a request
  # body has no close-delimited form) and every payload was scored against a request the origin
  # never read a body from. The Repeater's ^L has always added the header
  # (`FlowRequest.resync_content_length`, `add_if_missing: true`), so the SAME request replayed
  # one tab over worked — which is exactly what kept this invisible.
  describe "add_content_length_when_missing" do
    # A POST with a JSON body and no Content-Length: the shape a repeater session or a
    # hand-authored template carries when nobody typed the header.
    unframed_tpl = "POST /m HTTP/1.1\r\nHost: t.test\r\nContent-Type: application/json\r\n" \
                   "Connection: close\r\n\r\n{\"k\":\"§S§\"}"
    src = [F::InlineList.new(["ab"])] of F::PayloadSource

    it "frames a body the template declared no length for" do
      plan = F::Plan.build(F::PlanOptions.new(unframed_tpl, target: "http://t.test",
        sources: src), ungated_outbound)
      String.new(plan.generator.baseline_request).should contain("Content-Length: 9\r\n")
    end

    # …and does NOT call that a rewrite. `rewrites_content_length?`'s sentence is "your declared
    # Content-Length disagrees with your body", which is a lie about a template that declared
    # none — so the fact is computed off the no-add rendering, never off `baseline_request`.
    it "does not report an added header as a rewrite of one the operator authored" do
      F::Plan.build(F::PlanOptions.new(unframed_tpl, target: "http://t.test", sources: src),
        ungated_outbound).rewrites_content_length?.should be_false
    end

    it "reports an unframed body when the knob is off, and leaves the request unframed" do
      plan = F::Plan.build(F::PlanOptions.new(unframed_tpl, target: "http://t.test",
        sources: src, config: F::Config.new(update_content_length: false)), ungated_outbound)
      plan.unframed_body?.should be_true
      String.new(plan.generator.baseline_request).should_not contain("Content-Length")
    end

    # Nothing to warn about when gori frames it, when the template frames it itself (a declared
    # length, or chunked — which `ContentLength.sync` leaves alone by design), or when there is
    # no body at all to frame.
    it "stays quiet when the body is framed, self-framed, or absent" do
      declared = "POST /y HTTP/1.1\r\nHost: t.test\r\nContent-Length: 1\r\n\r\n§S§"
      chunked = "POST /c HTTP/1.1\r\nHost: t.test\r\nTransfer-Encoding: chunked\r\n\r\n" \
                "1\r\n§S§\r\n0\r\n\r\n"
      # A TE whose FINAL coding is not chunked. `ContentLength.chunked?` answers false for it
      # (that is the RFC 7230 §3.3.1 framing question), so gating on that predicate would both
      # invent a Content-Length beside the TE header and, here, tell the operator the template
      # "declares neither" — while pointing them at the toggle that manufactures the CL+TE pair.
      te_multi = "POST /t HTTP/1.1\r\nHost: t.test\r\nTransfer-Encoding: chunked, gzip\r\n\r\n" \
                 "1\r\n§S§\r\n0\r\n\r\n"
      bodiless = "GET /z?q=§S§ HTTP/1.1\r\nHost: t.test\r\n\r\n"
      F::Plan.build(F::PlanOptions.new(unframed_tpl, target: "http://t.test", sources: src),
        ungated_outbound).unframed_body?.should be_false
      # …and the self-framed / bodiless shapes stay quiet even under the knob that would
      # otherwise leave a body unframed, because none of them has an unframed body.
      {declared, chunked, te_multi, bodiless}.each do |tpl|
        F::Plan.build(F::PlanOptions.new(tpl, target: "http://t.test", sources: src,
          config: F::Config.new(update_content_length: false)), ungated_outbound)
          .unframed_body?.should be_false
      end
    end
  end
end

# The chunk sizes go out as written, and nothing said so: a sweep of a captured chunked POST read
# as the target's verdict on each payload when it was its verdict on the framing.
describe "Fuzz::Plan#chunked_note" do
  note = ->(tpl : String, http2 : Bool) {
    F::Plan.build(F::PlanOptions.new(tpl, target: "http://t.test", sources: [F::InlineList.new(["abc"])] of F::PayloadSource,
      http2: http2), ungated_outbound).chunked_note
  }
  head = "POST /c HTTP/1.1\r\nHost: t.test\r\nTransfer-Encoding: chunked\r\n\r\n"

  it "speaks for a position inside a chunk" do
    note.call("#{head}3\r\na=§S§\r\n0\r\n\r\n", false).not_nil!.should contain("chunk sizes are sent as written")
  end

  it "is nil for a position elsewhere, a body the operator bent, and HTTP/2" do
    note.call(head.sub("/c", "/c?q=§S§") + "3\r\na=b\r\n0\r\n\r\n", false).should be_nil
    note.call("#{head}§3§\r\na=b\r\n0\r\n\r\n", false).should be_nil
    note.call("#{head}ff\r\na=§S§\r\n0\r\n\r\n", false).should be_nil
    note.call("POST /c HTTP/1.1\r\nHost: t.test\r\nContent-Length: 3\r\n\r\na=§S§", false).should be_nil
    note.call("#{head}3\r\na=§S§\r\n0\r\n\r\n", true).should be_nil
  end
end

# PROVENANCE, on the `--mark` step of `Plan.build`.
#
# `--flow` / MCP `flow_id` seed the template with a capture's own bytes, and `--mark TOKEN`
# is then applied to them. The wrap used `String#gsub(String, String)`, and Crystal delegates
# that to the CHAR overload as soon as the needle is ONE BYTE long — char iteration
# substitutes the three bytes of U+FFFD for every byte that is not valid UTF-8. So the SIZE
# of the token decided whether the request survived: `--mark v` rewrote the bytes AROUND the
# token it was asked to wrap, `--mark v=` did not.
#
# Measured through `gori run fuzz --request` against a recording origin, body
# `v=1&bin=<ff fe 01 02>&w=2`:
#   --mark v   →  50 3d 31 26 62 69 6e 3d ef bf bd ef bf bd 01 02 26 77 3d 32   CL 16 → 20
#   --mark v=  →  50 31 26 62 69 6e 3d ff fe 01 02 26 77 3d 32                  intact
# …and on the corrupt run gori printed "the template's Content-Length disagrees with its own
# body", a disagreement it had just manufactured itself.
describe "Gori::Fuzz::Plan --mark over bytes" do
  # A latin-1/binary form field beside the token the operator marks. Deliberately NOT valid
  # UTF-8, so it must be searched for BYTE-wise — no `String#includes?` may be used on it.
  bin = Bytes[0xFF, 0xFE, 0x01, 0x02]
  raw = String.build do |io|
    io << "POST /f HTTP/1.1\r\nHost: t.test\r\n"
    io << "Content-Type: application/x-www-form-urlencoded\r\n"
    io << "Content-Length: 16\r\nConnection: close\r\n\r\n"
    io << "v=1&bin="
    io.write(bin)
    io << "&w=2"
  end
  wire = raw.to_slice.to_a

  keeps_bin = ->(b : Bytes) do
    b.size >= bin.size && (0..(b.size - bin.size)).any? { |i| b[i, bin.size] == bin }
  end

  # `evidence: true` so `Env.expand_wire` is out of the way and the mark step is the only
  # thing under test — which is also the provenance the defect matters on.
  plan_for = ->(marks : Array(String)) do
    F::Plan.build(F::PlanOptions.new(raw, evidence: true, target: "http://t.test",
      marks: marks, sources: [F::InlineList.new(["P"])] of F::PayloadSource,
      config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
  end

  it "a SINGLE-character --mark leaves every byte it was not asked to wrap alone" do
    plan = plan_for.call(["v"])
    plan.mark_matches.should eq([{"v", 1}])
    plan.template.position_count.should eq(1)
    plan.template.positions[0].default.should eq("v")
    # The template renders straight back to the capture — the marking added `§…§` and
    # nothing else, so `render(defaults)` is the wire again.
    plan.template.render(plan.template.default_payloads).to_a.should eq(wire)
    keeps_bin.call(plan.generator.baseline_raw).should be_true
    # …and gori therefore has no Content-Length disagreement to report, because it did not
    # manufacture one.
    plan.rewrites_content_length?.should be_false
  end

  it "sends the marked candidate with the capture's bytes intact" do
    sent = [] of Bytes
    plan_for.call(["v"]).generator.each { |j| sent << j.bytes }
    sent.size.should eq(1)
    keeps_bin.call(sent[0]).should be_true
    # `v` → `P`: same length, so the body is the capture with that one byte swapped.
    expected = wire.dup
    expected[expected.index(0x76_u8).not_nil!] = 0x50_u8
    sent[0].to_a.should eq(expected)
  end

  it "counts occurrences byte-wise, so the count and the wrapping agree" do
    plan = plan_for.call(["="])
    plan.mark_matches.should eq([{"=", 3}]) # `v=`, `bin=`, `w=` — the head carries none
    plan.template.position_count.should eq(3)
    keeps_bin.call(plan.generator.baseline_raw).should be_true
  end

  # COMPLEMENT: a MULTI-character token was already byte-safe and must stay byte-identical.
  it "is unchanged for a multi-character token" do
    plan = plan_for.call(["v="])
    plan.mark_matches.should eq([{"v=", 1}])
    plan.template.positions[0].default.should eq("v=")
    plan.template.render(plan.template.default_payloads).to_a.should eq(wire)
    keeps_bin.call(plan.generator.baseline_raw).should be_true
  end

  # COMPLEMENT: a token that does not occur is a no-op, and the ones next to it still apply.
  it "is unchanged for a token that does not occur in the template" do
    plan = plan_for.call(["ZZZ", "v="])
    plan.mark_matches.should eq([{"ZZZ", 0}, {"v=", 1}])
    plan.template.position_count.should eq(1)
    plan.template.render(plan.template.default_payloads).to_a.should eq(wire)
  end

  # COMPLEMENT: valid UTF-8, including multibyte, behaves exactly as before — both when the
  # SUBJECT is multibyte and when the TOKEN is (`§` is two BYTES but one CHAR, and it is the
  # byte count that decides which `gsub` overload runs).
  it "is unchanged on valid multibyte text" do
    utf8_body = "v=1&name=관리자🐿️&w=2"
    utf8 = "POST /f HTTP/1.1\r\nHost: t.test\r\n" \
           "Content-Length: #{utf8_body.bytesize}\r\n\r\n#{utf8_body}"
    plan = F::Plan.build(F::PlanOptions.new(utf8, evidence: true, target: "http://t.test",
      marks: ["v"], sources: [F::InlineList.new(["P"])] of F::PayloadSource,
      config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
    plan.template.render(plan.template.default_payloads).to_a.should eq(utf8.to_slice.to_a)
    String.new(plan.generator.baseline_raw).should contain("name=관리자🐿️")

    korean = "GET /?q=관리자 HTTP/1.1\r\nHost: t.test\r\n\r\n"
    kplan = F::Plan.build(F::PlanOptions.new(korean, evidence: true, target: "http://t.test",
      marks: ["관"], sources: [F::InlineList.new(["P"])] of F::PayloadSource,
      config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
    kplan.mark_matches.should eq([{"관", 1}])
    String.new(kplan.template.render(["P"])).should contain("q=P리자")
  end
end

private def mark_plan(raw : String, marks : Array(String), auto : Bool = false) : F::Plan
  # `evidence: true` for the same reason as the block above: `Env.expand_wire` stays out of the
  # way, so the mark step is the only thing under test.
  F::Plan.build(F::PlanOptions.new(raw, evidence: true, target: "http://t.test",
    auto_mark: auto, marks: marks,
    sources: [F::InlineList.new(["P"])] of F::PayloadSource,
    config: F::Config.new(keep_bodies: :none), verify: false), ungated_outbound)
end

# IDEMPOTENCE, on the same `--mark` step.
#
# `--mark TOKEN` wraps every occurrence of TOKEN in `§…§`, and it runs AFTER `--auto` and after
# every earlier `--mark`. Occurrences that are already inside a marker span are not candidates:
# re-wrapping one produces a nested `§§token§§`, which the template parser reads as an empty
# span plus literal text — the position count goes wrong and the rendered request no longer
# matches the capture the operator seeded it from.
#
# The scan therefore has to know where the spans are, and it has to read `§§` as the ESCAPE for
# one literal `§` (what the `--flow` seed makes of a capture that carried a `§` of its own)
# rather than as an empty span.
describe "Gori::Fuzz::Plan --mark over already-marked text" do
  raw = "GET /?role=admin&x=1 HTTP/1.1\r\nHost: t.test\r\n\r\n"

  it "does not re-wrap a token --auto already marked" do
    plan = mark_plan(raw, ["admin"], auto: true)
    plan.template.position_count.should eq(2)
    plan.template.default_payloads.should eq(["admin", "1"])
    String.new(plan.template.render(plan.template.default_payloads)).should eq(raw)
    plan.mark_matches.should eq([{"admin", 0}])
    # …and the run SAYS so: a count of 0 here is a token that made no position, exactly like a
    # token that is not in the text at all, and no other report distinguishes them (the CLI's
    # note fires above 1, and NoPositions cannot fire while --auto's positions exist).
    plan.shadowed_marks.should eq(["admin"])
  end

  it "does not re-wrap a token an earlier --mark already wrapped" do
    plan = mark_plan(raw, ["role=admin", "admin"])
    plan.template.position_count.should eq(1)
    plan.template.default_payloads.should eq(["role=admin"])
    String.new(plan.template.render(plan.template.default_payloads)).should eq(raw)
    plan.mark_matches.should eq([{"role=admin", 1}, {"admin", 0}])
    plan.shadowed_marks.should eq(["admin"]) # the one that landed is not listed
  end

  it "wraps the occurrences outside the markers and leaves the ones inside alone" do
    mixed = "GET /?role=§admin§&other=admin HTTP/1.1\r\nHost: t.test\r\n\r\n"
    plan = mark_plan(mixed, ["admin"])
    plan.mark_matches.should eq([{"admin", 1}])
    plan.template.position_count.should eq(2)
    plan.template.default_payloads.should eq(["admin", "admin"])
    String.new(plan.template.render(plan.template.default_payloads))
      .should eq("GET /?role=admin&other=admin HTTP/1.1\r\nHost: t.test\r\n\r\n")
    # It LANDED — one occurrence was inside a marker, but the mark still made a position, so
    # there is nothing to report. The count is the report.
    plan.shadowed_marks.should be_empty
  end

  # REGRESSION: an ESCAPED `§§` (what the --flow seed makes of a capture's own §) is
  # literal text, not a span — a token next to it must still be wrapped.
  it "still wraps a token adjacent to an escaped literal §" do
    esc = "GET /?q=a§§b HTTP/1.1\r\nHost: t.test\r\n\r\n"
    plan = mark_plan(esc, ["b"])
    plan.mark_matches.should eq([{"b", 1}])
    plan.template.position_count.should eq(1)
    plan.template.default_payloads.should eq(["b"])
    # `§§` is the escape for ONE literal `§`, so the rendering carries a single one.
    String.new(plan.template.render(plan.template.default_payloads))
      .should eq("GET /?q=a§b HTTP/1.1\r\nHost: t.test\r\n\r\n")
  end

  # The mirror case: a token flush BEFORE an escaped `§§` would wrap to `§a§§§b`, whose inner
  # `§§` `parse` reads as an escape — the position became `a§` and the capture's `§` was swept.
  it "skips a token flush before an escaped literal § and reports it shadowed" do
    plan = mark_plan("GET /?q=a§§b&z=§1§ HTTP/1.1\r\nHost: t.test\r\n\r\n", ["a"])
    plan.template.default_payloads.should eq(["1"])
    plan.shadowed_marks.should eq(["a"])
  end

  # A token that is not in the text is NOT a shadowed mark: it has nothing to report beyond
  # the 0 count, and conflating the two would make the note fire for a plain typo.
  it "does not report a token that simply does not occur" do
    plan = mark_plan("GET /?role=§admin§ HTTP/1.1\r\nHost: t.test\r\n\r\n", ["ZZZ"])
    plan.mark_matches.should eq([{"ZZZ", 0}])
    plan.shadowed_marks.should be_empty
  end

  # TOUCHING an existing marker corrupts the template just as straddling one does, so it is
  # skipped too — on EITHER side. `parse` applies the `§§` escape INSIDE an interior as well, so
  # `?a=§x§b` + `--mark b` splices `§x§§b§`, which comes back as the SINGLE position `x§b`: the
  # operator's `b` is swallowed (the sweep sends `?a=P`, not `?a=Pb`) and a `§` (0xC2 0xA7)
  # nobody typed goes out on the wire — the two harms the skip exists to prevent, one byte
  # outside a strict-overlap test. Skipped AND reported, never silently dropped.
  it "does not wrap a token flush against a marker on either side" do
    after = mark_plan("GET /?a=§x§b HTTP/1.1\r\nHost: t.test\r\n\r\n", ["b"])
    after.template.default_payloads.should eq(["x"]) # NOT ["x§b"] — one merged position
    String.new(after.template.render(after.template.default_payloads))
      .should eq("GET /?a=xb HTTP/1.1\r\nHost: t.test\r\n\r\n")
    after.template.position_count.should eq(1)
    after.mark_matches.should eq([{"b", 0}])
    after.shadowed_marks.should eq(["b"])

    before = mark_plan("GET /?a=b§x§ HTTP/1.1\r\nHost: t.test\r\n\r\n", ["b"])
    before.template.default_payloads.should eq(["x"])
    String.new(before.template.render(before.template.default_payloads))
      .should eq("GET /?a=bx HTTP/1.1\r\nHost: t.test\r\n\r\n")
    before.mark_matches.should eq([{"b", 0}])
    before.shadowed_marks.should eq(["b"])
  end

  # …and ONE byte of separation is enough — `§x§Z§b§` is two clean positions. This is the
  # boundary the advancing span cursor has to land on exactly: it retires a span only once the
  # occurrence starts PAST the span's end, and a cursor that retires one byte early (or a touch
  # test that only checks overlap) shows up here as a mark that silently does not land. The
  # escaped-`§§` case above cannot catch either, because it yields no span at all.
  it "wraps a token one byte clear of a marker on either side" do
    after = mark_plan("GET /?a=§x§Zb HTTP/1.1\r\nHost: t.test\r\n\r\n", ["b"])
    after.mark_matches.should eq([{"b", 1}])
    after.shadowed_marks.should be_empty
    after.template.default_payloads.should eq(["x", "b"])
    String.new(after.template.render(after.template.default_payloads))
      .should eq("GET /?a=xZb HTTP/1.1\r\nHost: t.test\r\n\r\n")

    before = mark_plan("GET /?a=bZ§x§ HTTP/1.1\r\nHost: t.test\r\n\r\n", ["b"])
    before.mark_matches.should eq([{"b", 1}])
    before.template.default_payloads.should eq(["b", "x"])
    String.new(before.template.render(before.template.default_payloads))
      .should eq("GET /?a=bZx HTTP/1.1\r\nHost: t.test\r\n\r\n")
  end

  # …and the same boundary over a CAPTURE's bytes, which is the provenance that matters: the
  # spans are BYTE offsets (`marked_byte_spans`) precisely because a `--flow` body may not be
  # valid UTF-8, so the cursor has to land on the same offsets the scan walks.
  it "wraps a token clear of a marker in a non-UTF-8 body" do
    bin = Bytes[0xFF, 0xFE, 0x01, 0x02]
    plain = String.build do |io|
      io << "a=x&b=2&bin="
      io.write(bin)
    end
    marked = String.build do |io|
      io << "a=§x§&b=2&bin="
      io.write(bin)
    end
    head = "POST /f HTTP/1.1\r\nHost: t.test\r\nContent-Length: #{plain.bytesize}\r\n\r\n"
    plan = mark_plan("#{head}#{marked}", ["2"])
    plan.mark_matches.should eq([{"2", 1}])
    plan.shadowed_marks.should be_empty
    plan.template.position_count.should eq(2)
    plan.template.default_payloads.should eq(["x", "2"])
    # The capture's non-UTF-8 bytes are still there, byte for byte.
    plan.template.render(plan.template.default_payloads).to_a.should eq("#{head}#{plain}".to_slice.to_a)
  end
end

# `PlanOptions#verbatim?` (`gori run fuzz --verbatim`, MCP `verbatim:true`): the operator's
# template as written. It used to stop only the Content-Length resync, so `expand_wire` still
# promoted a bare-LF head to CRLF and expanded `$GEN` / consumed `$$` under the flag.
describe "Fuzz::Plan.build — verbatim" do
  raw = "GET /?q=§a§&u=$GEN.UUID&e=$$ENV.X HTTP/1.1\r\nHost: t.test\r\nX-A: 1\nX-B: 2\r\n\r\n"
  build = ->(verbatim : Bool, cfg : F::Config) do
    F::Plan.build(F::PlanOptions.new(raw, verbatim: verbatim, target: "http://t.test",
      sources: [F::InlineList.new(["P"])] of F::PayloadSource, config: cfg, verify: false),
      ungated_outbound)
  end

  it "skips expand_wire and the Content-Length resync, and the draft control still runs both" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      cfg = F::Config.new(keep_bodies: :none)
      plan = build.call(true, cfg)
      base = String.new(plan.generator.baseline_raw)
      base.should eq("GET /?q=a&u=$GEN.UUID&e=$$ENV.X HTTP/1.1\r\nHost: t.test\r\nX-A: 1\nX-B: 2\r\n\r\n")
      plan.config.update_content_length?.should be_false # the run's copy; the caller's is untouched

      draft = String.new(build.call(false, F::Config.new(keep_bodies: :none)).generator.baseline_raw)
      draft.should contain("X-A: 1\r\nX-B: 2")
      draft.should contain("e=$ENV.X ")
    end
  end
end

describe "Gori::Fuzz::Plan — --param / params" do
  req = "GET /api/v1/users?id=1&page=1 HTTP/1.1\r\nHost: 127.0.0.1:19501\r\n\r\n"
  sets = [F::InlineList.new(["a"]).as(F::PayloadSource)]

  it "sweeps only the named parameter's value" do
    plan = F::Plan.build(F::PlanOptions.new(req, target: "http://127.0.0.1:19501", params: ["id"], sources: sets), ungated_outbound)
    plan.template.position_count.should eq(1)
    String.new(plan.generator.baseline_raw).should eq(req)
  end

  it "refuses a name in no field, naming it, and keeps it on a prepared tab" do
    ex = expect_raises(F::PlanError) do
      F::Plan.build(F::PlanOptions.new(req, target: "http://127.0.0.1:19501", params: ["id", "nope"], sources: sets), ungated_outbound)
    end
    ex.reason.should eq(F::PlanError::Reason::NoPositions)
    ex.missing_params.should eq(["nope"])
    saved = F::SessionOptions.capture(F::PlanOptions.new(req, params: ["id"]))
    saved.apply(F::PlanOptions.new(req)).params.should eq(["id"])
  end

  it "names the framing a --mark token also lands on" do
    plan = F::Plan.build(F::PlanOptions.new(req, target: "http://127.0.0.1:19501", marks: ["1"], sources: sets), ungated_outbound)
    plan.mark_framing_hits["1"]?.should eq(["the HTTP version", "the Host header"])
  end
end
