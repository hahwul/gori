require "../../spec_helper"

# `gori run authorize` — the CLI adapter over `Authorize::Plan`.
#
# Two halves, and both are the adapter's own contract rather than the builder's:
#
#   1. The REFUSAL sentences. `Authorize::PlanError::Reason` has five members and every
#      surface `case`s them exhaustively (plan.cr's header calls that an explicit trap), so
#      each arm is driven here through a REAL `Plan.build` — a sentence asserted against a
#      hand-built error would keep passing after the builder stopped raising that reason.
#   2. The OUTPUT. text/json/jsonl are the three shapes a script or an operator reads, and the
#      point of the tool is that a bypass is obvious in all of them.
#
# The wording lives behind `private def self.` (nothing outside `gori run` may phrase it), so
# it is reached through a shim in the same module — the pattern `env_unresolved_error_for_spec`
# (spec/cli/run/bind_from_disabled_rule_spec.cr) already uses.
module Gori::CLI::Run
  def self.read_authorize_identities_for_spec(path : String) : String
    read_authorize_identities(path)
  end

  def self.authorize_plan_error_for_spec(ex : Gori::Authorize::PlanError) : String
    authorize_plan_error(ex)
  end

  def self.authorize_skip_text_for_spec(s : Gori::Authorize::Skipped) : String
    authorize_skip_text(s)
  end

  def self.authorize_done_for_spec(sent : Int32, total : Int32, wire : Int32, reviews : Int32 = 0,
                                   untested : Int32 = 0) : String
    io = IO::Memory.new
    authorize_done(sent, total, wire, 0, reviews, 0, 0, 0, untested, io)
    io.to_s
  end

  def self.authorize_opening_for_spec(plan : Gori::Authorize::Plan) : String
    authorize_opening(plan)
  end

  def self.authorize_tally_key_for_spec(target : Gori::Authorize::Target) : Symbol
    authorize_tally_key(target)
  end
end

private alias A = Gori::Authorize

# A complete captured flow (request + response), the only kind Authorize replays.
private def capture_flow(store, method = "GET", target = "/admin", host = "acme.test",
                         req_headers = "Cookie: session=abc\r\n") : Int64
  head = "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n#{req_headers}\r\n"
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: host, port: 443,
    method: method, target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: "ok".to_slice,
    reason: "OK", content_type: "text/html", duration_us: 1_i64))
  id
end

# Two identities: the as-captured baseline plus one that drops the session. Anything less is
# `NoIdentities` by construction, so most examples need this in place first.
private def save_identities(store) : Nil
  store.set_setting(Gori::Store::AUTHORIZE_IDENTITIES_KEY, Gori::SessionSlot.serialize([
    A::Identity.as_captured,
    A::Identity.new("anonymous", remove_headers: ["Cookie"]),
  ]))
end

# The sentence `gori run authorize` would abort with for these options.
private def refusal(store, outbound = ungated_outbound, **opts) : String
  A::Plan.build(A::PlanOptions.new(store, **opts), outbound)
  fail "expected Plan.build to refuse"
rescue ex : A::PlanError
  Gori::CLI::Run.authorize_plan_error_for_spec(ex)
end

# --- fixtures for the formatters ------------------------------------------------

private def trial(identity : String, verdict : A::Verdict, status : Int32?, size : Int64?,
                  baseline = false, delta : String? = nil, error : String? = nil) : A::Trial
  meta = Gori::Repeater::ExchangeMeta.of(status, size, 1_000_i64, error)
  summary = A::ResponseSummary.new(status, size, 0_u64, error)
  A::Trial.new(identity, baseline, meta, verdict, delta, summary,
    "GET / HTTP/1.1\r\n\r\n".to_slice, nil, nil)
end

private def bypass_target : A::Target
  A::Target.new(7_i64, "GET", "https://acme.test/admin/users", [
    trial("as-captured", A::Verdict::Baseline, 200, 1200_i64, baseline: true),
    trial("anonymous", A::Verdict::Same, 200, 1200_i64, delta: "Δ status 200 · size same"),
    trial("low-priv", A::Verdict::Different, 403, 30_i64, delta: "Δ status 200 → 403"),
  ])
end

describe "gori run authorize — identity input" do
  it "removes a UTF-8 BOM before validating the identity file" do
    File.tempfile("gori-identities", ".json") do |file|
      json = %([{"name":"one","baseline":true}])
      file.print("\uFEFF" + json)
      file.flush
      text = Gori::CLI::Run.read_authorize_identities_for_spec(file.path)
      text.should eq(json)
      Gori::Authorize.explicit_json_error(text).should be_nil
    end
  end
end

describe "gori run authorize — plan refusals" do
  it "NoTarget: names both selectors and where to find the ids" do
    with_store do |store|
      save_identities(store)
      msg = refusal(store)
      msg.should contain("no request selected")
      msg.should contain("--flow")
      msg.should contain("--query")
      msg.should contain("gori run history")
    end
  end

  it "NoFlows: echoes the query that matched nothing" do
    with_store do |store|
      save_identities(store)
      capture_flow(store)
      msg = refusal(store, query: "host:nowhere.test")
      msg.should contain("nothing to replay")
      msg.should contain("host:nowhere.test")
      msg.should contain("gori run history")
    end
  end

  it "NoFlows: an unknown flow id gets the id sentence, not the query one" do
    with_store do |store|
      save_identities(store)
      msg = refusal(store, flow_ids: [4242_i64])
      msg.should contain("no captured flow with that id")
      msg.should_not contain("--query")
    end
  end

  it "BadQuery: says WHY an uncompilable query is refused rather than run" do
    with_store do |store|
      save_identities(store)
      capture_flow(store)
      msg = refusal(store, query: "status:>=foo")
      msg.should contain("status:>=foo")
      msg.should contain("EVERY captured flow")
      msg.should contain("gori run history")
    end
  end

  it "NoIdentities: the project source points at the tab and the flag" do
    with_store do |store|
      id = capture_flow(store)
      msg = refusal(store, flow_ids: [id])
      msg.should contain("this project has no identities saved")
      msg.should contain("--identities")
      msg.should_not contain("resolved to fewer")
    end
  end

  it "NoIdentities: the json source blames the file, not the project" do
    with_store do |store|
      id = capture_flow(store)
      # One entry, and it claims the baseline — so nothing is prepended and there is no second
      # identity to compare against.
      msg = refusal(store, flow_ids: [id], identities_json: %([{"name":"only-one","baseline":true}]))
      msg.should contain("--identities resolved to fewer than two identities")
      msg.should_not contain("this project has no identities")
    end
  end

  it "NothingToSend: names the flag that would have replayed the skipped method" do
    with_store do |store|
      save_identities(store)
      id = capture_flow(store, method: "POST")
      msg = refusal(store, flow_ids: [id])
      msg.should contain("every selected flow was skipped")
      msg.should contain("not a safe method to repeat") # the builder's tally, carried through
      msg.should contain("--unsafe-methods")
      msg.should contain("--allow-unscoped")
    end
  end

  it "NothingToSend: an out-of-scope selection is reported as such" do
    with_store do |store|
      save_identities(store)
      id = capture_flow(store)
      # `Outbound.allowlist(nil)` has nothing to allowlist against, so it blocks everything —
      # the same shape a project with no scope include rule presents to a stricter surface.
      msg = refusal(store, Gori::Outbound.allowlist(nil), flow_ids: [id])
      msg.should contain("outside project scope")
      msg.should contain("--allow-unscoped")
    end
  end

  it "lists every skipped flow with its own reason, not just a tally" do
    skipped = A::Skipped.new(12_i64, "POST", "https://acme.test/orders", :unsafe_method)
    line = Gori::CLI::Run.authorize_skip_text_for_spec(skipped)
    line.should contain("#12")
    line.should contain("POST")
    line.should contain("https://acme.test/orders")
    line.should contain("not a safe method to repeat")
  end
end

describe "gori run authorize — output" do
  it "text: shouts BYPASS on the headline and counts the identities that matched" do
    text = Gori::CLI::Output.authorize_target_text(bypass_target)
    lines = text.lines
    lines[0].should contain("[!] BYPASS")
    lines[0].should contain("#7")
    lines[0].should contain("https://acme.test/admin/users")
    lines[0].should contain("1 of 2 identities matched the baseline")
    lines[1].should contain("as-captured")
    lines[1].should contain("baseline")
    lines[2].should contain("anonymous")
    lines[2].should contain("same")
    lines[3].should contain("low-priv")
    lines[3].should contain("different")
  end

  # Same `ljust(7)` shape as the history row: `OPTIONS` (a CORS preflight is exactly the kind
  # of request an authz sweep is pointed at) ran flush into the URL, printing
  # `#7     OPTIONShttps://acme.test/admin`.
  it "text: keeps a space between a 7+-character METHOD and the URL" do
    t = A::Target.new(7_i64, "OPTIONS", "https://acme.test/admin", [
      trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true),
    ])
    Gori::CLI::Output.authorize_target_text(t).lines[0].should contain("OPTIONS https://acme.test/admin")
  end

  it "text: an enforced request is quiet, and an all-errored one says error" do
    enforced = A::Target.new(8_i64, "GET", "https://acme.test/me", [
      trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true),
      trial("anonymous", A::Verdict::Different, 403, 5_i64, delta: "Δ status 200 → 403"),
    ])
    Gori::CLI::Output.authorize_target_text(enforced).lines[0].should contain("[ ] enforced")

    errored = A::Target.new(9_i64, "GET", "https://acme.test/me", [
      trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true),
      trial("anonymous", A::Verdict::Error, nil, nil, error: "connect failed"),
    ])
    out = Gori::CLI::Output.authorize_target_text(errored)
    out.lines[0].should contain("[x] error")
    out.should contain("connect failed")
  end

  # The last column used to be `delta || error`, on a comment claiming an errored send has no
  # numbers to subtract. It has one: `ExchangeMeta.delta` builds its string out of whichever
  # facts BOTH sides carry, and two failed sends still have a duration each — so a trial that
  # never reached the host printed `Δ time -1.0 ms` and swallowed the only thing on the row
  # worth reading. Which failure it was matters per identity: a proxy that rejects one token
  # and times out on another is two different findings.
  it "text: an errored trial prints WHY, not a duration delta against another failure" do
    base = trial("as-captured", A::Verdict::Baseline, nil, nil, baseline: true,
      error: "connect failed: acme.test unreachable")
    other = Gori::Repeater::ExchangeMeta.of(nil, nil, 1_i64, "tls: handshake timeout")
    delta = Gori::Repeater::ExchangeMeta.delta(base.meta, other)
    delta.should_not be_nil # the trap itself: an errored PAIR is not delta-less
    errored = A::Target.new(9_i64, "GET", "https://acme.test/me", [base,
                                                                   trial("anonymous", A::Verdict::Error, nil, nil,
                                                                     error: "tls: handshake timeout", delta: delta)])
    out = Gori::CLI::Output.authorize_target_text(errored)
    out.should contain("tls: handshake timeout")
    out.should contain("connect failed: acme.test unreachable")
    out.should_not contain("Δ time")
  end

  it "text: names sends the scope gate refused before the socket" do
    blocked = A::Target.new(10_i64, "GET", "https://acme.test/admin",
      [trial("as-captured", A::Verdict::Baseline, nil, nil, baseline: true, error: "blocked"),
       trial("anonymous", A::Verdict::Error, nil, nil, error: "blocked")],
      2_i64, "sandbox: acme.test is not in scope")
    out = Gori::CLI::Output.authorize_target_text(blocked)
    out.should contain("2 sends refused before the socket")
    out.should contain("sandbox: acme.test is not in scope")
  end

  it "jsonl: one object per request, carrying every trial" do
    obj = JSON.parse(Gori::CLI::Output.authorize_target_json(bypass_target))
    obj["flow_id"].as_i64.should eq(7)
    obj["method"].as_s.should eq("GET")
    obj["verdict"].as_s.should eq("bypass")
    obj["same_count"].as_i.should eq(1)
    trials = obj["trials"].as_a
    trials.size.should eq(3)
    trials[0]["identity"].as_s.should eq("as-captured")
    trials[0]["baseline"].as_bool.should be_true
    trials[1]["verdict"].as_s.should eq("same")
    trials[1]["status"].as_i.should eq(200)
    trials[2]["delta"].as_s.should contain("403")
  end

  it "json: ONE array for the whole run, not a stream (the run-producing family's split)" do
    doc = JSON.parse(Gori::CLI::Output.authorize_array_json([bypass_target, bypass_target]))
    arr = doc.as_a
    arr.size.should eq(2)
    arr.each(&.["verdict"].as_s.should(eq("bypass")))
  end

  it "json: scrubs a captured method that is not valid UTF-8, so the document stays parseable" do
    t = A::Target.new(7_i64, String.new(Bytes[71, 0xE9, 84]), "https://acme.test/a",
      [trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true)])
    text = Gori::CLI::Output.authorize_target_json(t)
    text.valid_encoding?.should be_true
    JSON.parse(text)["method"].as_s.should eq("G�T")
  end

  it "json: blocked is emitted only when sends were actually refused" do
    Gori::CLI::Output.authorize_target_json(bypass_target).should_not contain("blocked")
    blocked = A::Target.new(11_i64, "GET", "https://acme.test/admin",
      [trial("as-captured", A::Verdict::Baseline, nil, nil, baseline: true),
       trial("anonymous", A::Verdict::Error, nil, nil, error: "blocked")],
      2_i64, "sandbox")
    JSON.parse(Gori::CLI::Output.authorize_target_json(blocked))["blocked"].as_i64.should eq(2)
  end

  it "aggregates the same way the TUI master row does" do
    Gori::CLI::Output.authorize_verdict(bypass_target).should eq(:bypass)
    review = A::Target.new(nil, "GET", "https://acme.test/x", [
      trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true),
      trial("anonymous", A::Verdict::Review, 200, 90_i64),
    ])
    Gori::CLI::Output.authorize_verdict(review).should eq(:review)
  end

  # `[x] error` is the per-request word for "nothing was compared", and it holds whichever
  # end the refusal came from — the gate or the socket. The run SUMMARY is where the two
  # part company, because they are fixed differently.
  it "says error for a request nothing answered, from the gate or from the network" do
    gated = A::Target.new(12_i64, "GET", "https://acme.test/admin",
      [trial("as-captured", A::Verdict::Baseline, nil, nil, baseline: true, error: "blocked"),
       trial("anonymous", A::Verdict::Error, nil, nil, error: "blocked")],
      2_i64, "sandbox")
    Gori::CLI::Output.authorize_verdict(gated).should eq(:error)
    gated.uncompared?.should be_true
    gated.fully_blocked?.should be_true
    gated.unanswered?.should be_false # the gate's report is the specific one

    dead = A::Target.new(13_i64, "GET", "https://acme.test/admin", [
      trial("as-captured", A::Verdict::Baseline, 200, 10_i64, baseline: true),
      trial("anonymous", A::Verdict::Error, nil, nil, error: "connect failed"),
    ])
    Gori::CLI::Output.authorize_verdict(dead).should eq(:error)
    dead.unanswered?.should be_true
  end
end

describe "gori run authorize — a set with two baselines" do
  # Driven through a REAL `Plan.build`, like every other arm here: a sentence asserted against
  # a hand-built error would keep passing after the builder stopped raising the reason.
  it "MultipleBaselines: names both and says which flag to clear" do
    with_store do |store|
      id = capture_flow(store)
      json = <<-JSON
        [{"name": "admin", "baseline": true, "set": [{"name": "Cookie", "value": "a=1"}]},
         {"name": "anonymous", "baseline": true, "set": [], "remove": ["Cookie"]}]
        JSON
      msg = refusal(store, flow_ids: [id], identities_json: json)
      msg.should contain("more than one identity claims the baseline")
      msg.should contain("admin")
      msg.should contain("anonymous")
      msg.should contain("baseline")
      # …and it says what running it would have meant, which is the part that made this worth
      # refusing rather than resolving: nothing would have been compared at all.
      msg.should contain("nothing would")
    end
  end
end

# `--limit` caps the QUERY's rows and nothing else, so the "capped" warning has to be built
# from that number. Counting the whole selection (`targets + skipped`) meant
# `gori run authorize 2 3 4 -q 'path:/soft' -n 4` warned about a cap on a query that matched
# one row — and raising --limit changed nothing, because the cap had never applied to the ids.
#
# A SOURCE guard, because the warning is printed straight to STDERR from `cmd_authorize`,
# which opens a project and dials: the behaviour itself is pinned on the builder
# (`spec/authorize/plan_spec.cr`, "#query_capped?"), and this is what keeps the surface
# reading that number rather than re-deriving one of its own.
describe "gori run authorize — the --limit warning" do
  it "asks the plan whether the query was capped, instead of counting the selection" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "authorize.cr"))
    src.should contain("plan.query_capped?(limit)")
    src.should_not contain("plan.targets.size + plan.skipped.size")
  end
end

# The summary multiplied replayed flows by identities, so an identity that changed nothing —
# recorded `NoEffect` and never sent — was counted as a send.
describe "gori run authorize — done line" do
  it "counts the requests that reached the wire" do
    Gori::CLI::Run.authorize_done_for_spec(1, 1, 2).should contain("1 request replayed · 2 sends")
  end

  it "does not let `0 possible bypasses` speak for answers it could not judge" do
    Gori::CLI::Run.authorize_done_for_spec(3, 3, 6, reviews: 2).should contain("0 possible bypasses · 2 to review")
    Gori::CLI::Run.authorize_done_for_spec(3, 3, 6).should_not contain("review")
  end

  it "counts a bypass even when another owner's baseline was denied" do
    denied = trial("as-captured", A::Verdict::Baseline, 403, 9_i64, baseline: true)
    unjudged = trial("bob", A::Verdict::Review, 200, 70_i64)
    leaked = [trial("bob", A::Verdict::Baseline, 200, 70_i64, baseline: true),
              trial("as-captured", A::Verdict::Same, 200, 70_i64)]
    mixed = A::Target.new(7_i64, "GET", "https://acme.test/orders/1", [denied, unjudged] + leaked)
    Gori::CLI::Run.authorize_tally_key_for_spec(mixed).should eq(:bypass)

    only_denied = A::Target.new(7_i64, "GET", "https://acme.test/orders/1", [denied, unjudged])
    Gori::CLI::Run.authorize_tally_key_for_spec(only_denied).should eq(:baseline_denied)
    Gori::CLI::Run.authorize_tally_key_for_spec(bypass_target).should eq(:bypass)
  end
end

describe "gori run authorize — object ids" do
  it "refuses with the flags to use" do
    with_store do |store|
      save_identities(store)
      id = capture_flow(store, target: "/orders/1042")
      msg = refusal(store, flow_ids: [id], object_param: "id", object_owners: [{"anonymous", "7"}])
      msg.should contain("path:2 (1042)")
      msg.should contain("--param path:2 --owns low-priv=2077")
    end
  end

  it "opens by naming the identities no id was given for" do
    with_store do |store|
      save_identities(store)
      id = capture_flow(store, target: "/orders/1042")
      cookie = ->(value : String) { [{"name" => "Cookie", "value" => value}] }
      json = [{name: "as-captured", baseline: true}, {name: "bob", set: cookie.call("s=b")},
              {name: "carol", set: cookie.call("s=c")}].to_json
      opening = ->(owners : Array({String, String})) do
        Gori::CLI::Run.authorize_opening_for_spec(A::Plan.build(A::PlanOptions.new(store, flow_ids: [id],
          identities_json: json, object_param: "path:2", object_owners: owners), ungated_outbound))
      end
      opening.call([{"bob", "7"}]).should end_with(" · not tested (no --owns): carol")
      opening.call([{"bob", "7"}, {"carol", "8"}]).should_not contain("not tested")
    end
  end

  it "lines the ids up, and says why a verdict is held at review" do
    rows = [
      trial("as-captured", A::Verdict::Baseline, 200, 40_i64, baseline: true).copy_with(object: "1042"),
      trial("bob", A::Verdict::Review, 200, 40_i64, delta: "size same").copy_with(object: "1042", note: "looks public"),
      trial("bob", A::Verdict::Baseline, 200, 40_i64, baseline: true).copy_with(object: "20777"),
      trial("as-captured", A::Verdict::Same, 200, 40_i64, delta: "size same").copy_with(object: "20777"),
      trial("anonymous", A::Verdict::Different, 401, 0_i64).copy_with(object: "20777", control: true),
    ]
    t = A::Target.new(12_i64, "GET", "https://acme.test/orders/1042", rows, object_position: "path 2")
    lines = Gori::CLI::Output.authorize_target_text(t).lines
    lines[0].should contain("BYPASS")
    lines[0].should contain("object ids in path 2")
    lines[0].should contain("1 of 2 requests for another identity's object got it")
    lines[1].should match(/as-captured\s+1042   baseline/)
    lines[2].should end_with("size same  — looks public")
    lines[4].should match(/as-captured\s+20777  same/)
    json = JSON.parse(Gori::CLI::Output.authorize_target_json(t))
    json["object_position"].as_s.should eq("path 2")
    json["trials"][1]["note"].as_s.should eq("looks public")
    json["trials"][3]["object_id"].as_s.should eq("20777")
    json["trials"][4]["control"].as_bool.should be_true
  end

  it "leaves an ordinary run's output alone" do
    t = A::Target.new(1_i64, "GET", "https://acme.test/a", [trial("as-captured", A::Verdict::Baseline, 200, 1_i64, baseline: true)])
    Gori::CLI::Output.authorize_target_json(t).should_not match(/object|control|note/)
  end
end

describe "gori run authorize — an identity that was never sent" do
  it "is counted on the row, in its JSON and in the summary" do
    t = A::Target.new(7_i64, "GET", "https://acme.test/admin", [
      trial("as-captured", A::Verdict::Baseline, 200, 1200_i64, baseline: true),
      trial("anonymous", A::Verdict::Different, 403, 30_i64),
      trial("nokey", A::Verdict::NoEffect, 200, 1200_i64),
    ])
    Gori::CLI::Output.authorize_target_text(t).lines[0].should match(/enforced.*1 not tested/)
    JSON.parse(Gori::CLI::Output.authorize_target_json(t))["not_tested_count"].as_i.should eq(1)
    Gori::CLI::Output.authorize_target_text(bypass_target).should_not contain("not tested")
    JSON.parse(Gori::CLI::Output.authorize_target_json(bypass_target))["not_tested_count"]?.should be_nil
    Gori::CLI::Run.authorize_done_for_spec(1, 1, 2, untested: 1).should contain("1 identity check not tested")
    Gori::CLI::Run.authorize_done_for_spec(1, 1, 2).should_not contain("not tested")
  end
end
