require "../spec_helper"
require "../support/checkout_origin"

private alias S = Gori::Steps

private def plan(store : Gori::Store, scenario : Int64) : S::Plan
  slots = Gori::Env.layer.as?(Gori::Bindings).try(&.slots).try(&.names) || [] of String
  S::Plan.build(store, store.get_steps_scenario(scenario).not_nil!, slots)
end

private def run(store : Gori::Store, scenario : Int64, outbound : Gori::Outbound = ungated_outbound, **options)
  ready = plan(store, scenario)
  backend = S::LiveBackend.new(store, outbound, ready, surface: Gori::FlowSource::Surface::Cli)
  S.execute(store, ready, backend, **options, surface: Gori::FlowSource::Surface::Cli, gap: Time::Span.zero)
end

# `step status` per send of one variant, with what it changed.
private def told(cells : Array(Gori::Store::StepsCell), variant : Int64) : Array(String)
  cells.select(&.variant_id.==(variant)).map do |c|
    "#{c.step} #{c.status || c.outcome.label}#{c.changes.map { |ch| " [#{ch.summary}]" }.join}"
  end
end

describe Gori::Steps::Engine do
  it "sends the normal flow twice, then each variant, and says what each changed" do
    with_checkout do |origin, store, scenario, steps|
      no_pay, thrice, late = store.add_steps_variants(scenario, [
        {"", [S::Edit.skip(steps["pay"])]},
        {"", [S::Edit.repeat(steps["coupon"], 3)]},
        {"paid first", [S::Edit.move(steps["coupon"], 4)]},
      ])
      result, cells = run(store, scenario)

      result.note.should be_nil
      result.requests.should eq(10 + 4 + 7 + 5)
      origin.seen.size.should eq(result.requests)
      told(cells, 0_i64).should eq(["login 200", "cart 200", "coupon 200", "pay 200", "confirm 200"])
      # The order id moves on every run, so only what the variant did is told.
      told(cells, no_pay).should eq(["login 200", "cart 200", "coupon 200", "confirm 200 [paid: true → false]", "pay skipped"])
      told(cells, thrice).last.should eq("confirm 200 [total: 90 → 70]")
      told(cells, thrice)[2..4].should eq(["coupon 200", "coupon 200 [total: 90 → 80]", "coupon 200 [total: 90 → 70]"])
      told(cells, late).should eq(["login 200", "cart 200", "pay 200 [paid: 90 → 100]", "coupon 200", "confirm 200"])
      cells.find! { |c| c.variant_id == no_pay && c.step == "confirm" }.unsteady.should eq(["order"])
      cells.first.binds.should eq(["SID"])
      cells.map(&.variant).uniq!.should eq(["base", "no pay", "coupon ×3", "paid first"])
    end
  end

  it "records every send in History as steps and keeps the run" do
    with_checkout do |_, store, scenario, steps|
      store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}])
      result, cells = run(store, scenario)
      kept = store.steps_runs(scenario)
      kept.map(&.id).should eq([result.id])
      store.steps_cells(result.id).should eq(cells)
      sent = cells.select(&.outcome.sent?)
      sent.all?(&.flow_id).should be_true
      row = store.@db.query_one("SELECT source, source_ref FROM flows WHERE id = ?", sent.last.flow_id, as: {String, String?})
      row.should eq({"steps", "scenario checkout · no pay · step 5"})
    end
  end

  # A variant that skips the login must not go out with the session the pass before it logged in.
  it "starts every pass without the values the flow sets itself" do
    with_checkout do |origin, store, scenario, steps|
      bindings = Gori::Env.layer.as(Gori::Bindings)
      no_login = store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["login"])]}]).first
      _, cells = run(store, scenario)
      told(cells, no_login).first.should start_with("cart 401")
      cells.find!(&.variant_id.==(no_login)).detail.to_s.should start_with("sent as text: $BIND.SID (nothing has bound it yet)")
      origin.seen.last(4).all?(&.ends_with?(" -")).should be_true
      # And the project's own table is what it was: nothing the run did reaches another tab.
      bindings.values.should be_empty
    end
  end

  it "sends one step as another session slot, and the steps around it as the run's own" do
    with_checkout do |origin, store, scenario, steps|
      bindings = Gori::Env.layer.as(Gori::Bindings)
      bindings.slots.not_nil!.add(Gori::SessionSlot.new("bob", [{"Cookie", "sid=#{origin.session_for("bob")}"}]))
      as_bob = store.add_steps_variants(scenario, [{"", [S::Edit.send_as(steps["pay"], "bob")]}]).first
      _, cells = run(store, scenario)
      origin.seen.last(3).should eq(["POST /coupon alice", "POST /pay bob", "POST /confirm alice"])
      cells.select(&.variant_id.==(as_bob)).map(&.slot).should eq([nil, nil, nil, "bob", nil])
      cells.find!(&.variant_id.==(as_bob)).variant.should eq("pay as bob")
      bindings.active_slot_name.should be_nil
    end
  end

  it "sends no variant when the normal run is refused, unless told to go on" do
    with_checkout do |origin, store, scenario, steps|
      origin.login_status = 403
      variant = store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}]).first
      result, cells = run(store, scenario)
      result.note.should eq("the normal run answered 403 at login, so no variant was sent")
      origin.seen.should eq(["POST /login -"])
      cells.count(&.outcome.not_sent?).should eq(4)
      _, cells = run(store, scenario, keep_going: true)
      cells.count(&.variant_id.==(variant)).should eq(5)
    end
  end

  it "ends when gori refuses a send, and says which" do
    with_checkout do |origin, store, scenario, _|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "host", "127.0.0.1").should be_true
      result, _ = run(store, scenario, Gori::Outbound.waived(scope, Gori::Outbound::Reason::Interactive))
      result.requests.should eq(0)
      result.note.to_s.should start_with("gori refused to send login")
      origin.seen.should be_empty
    end
  end

  it "stops between two sends" do
    with_checkout do |origin, store, scenario, _|
      result, cells = run(store, scenario, stop: -> { origin.seen.size >= 2 })
      result.note.should eq("stopped")
      origin.seen.size.should eq(2)
      cells.count(&.outcome.not_sent?).should eq(3)
    end
  end

  it "stops sending variants once the target is gone" do
    with_checkout do |origin, store, scenario, steps|
      store.add_steps_variants(scenario, S.skip_each(plan(store, scenario).steps, [] of Gori::Store::StepsVariant))
      result, cells = run(store, scenario, on_cell: ->(c : Gori::Store::StepsCell) { origin.close if c.variant_id == -1 && c.step == "confirm" })
      next pending!("the port was taken again") if origin.seen.size > 10
      result.note.should eq("stopped after 2 variants in a row got no answer")
      cells.count(&.outcome.error?).should eq(2)
      steps.size.should eq(5)
    end
  end
end

describe Gori::Steps::Grid do
  it "shows each variant's newest run, and says when the steps changed after it" do
    with_checkout do |_, store, scenario, steps|
      no_pay, thrice = store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}, {"", [S::Edit.repeat(steps["coupon"], 3)]}])
      first, _ = run(store, scenario)
      only = S::Plan.build(store, store.get_steps_scenario(scenario).not_nil!, [] of String, [no_pay])
      second, _ = S.execute(store, only, S::LiveBackend.new(store, ungated_outbound, only, surface: Gori::FlowSource::Surface::Cli),
        surface: Gori::FlowSource::Surface::Cli, gap: Time::Span.zero)
      grid = S::Grid.load(store, store.get_steps_scenario(scenario).not_nil!, [] of String)
      grid.columns.map { |c| {c.id, c.run.not_nil!.id} }.should eq([{0_i64, second.id}, {no_pay, second.id}, {thrice, first.id}])
      grid.plan.steps.map { |s| grid.columns.map { |c| grid.mark(c, s.id).to_s } }.should eq([
        ["200", "200", "200"], ["200", "200", "200"], ["200", "200", "200 ×3 ≠"], ["200", "skip", "200 ≠"], ["200", "200 ≠", "200 ≠"],
      ])
      grid.sets(steps["cart"]).should eq(["CART"])
      grid.ignored(steps["confirm"]).should eq(["order"])
      grid.columns.any? { |c| grid.stale?(c) }.should be_false
      store.move_steps_item(steps["coupon"], 5)
      moved = S::Grid.load(store, store.get_steps_scenario(scenario).not_nil!, [] of String)
      moved.stale?(moved.columns.last).should be_true

      text = Gori::CLI::Run.steps_grid_text(grid)
      text.lines[2..7].map(&.split(/\s{2,}/)).should eq([
        ["#", "STEP", "REQUEST", "SETS", "base", "no pay", "coupon ×3"],
        ["1", "login", "POST /login", "SID", "200", "200", "200"],
        ["2", "cart", "POST /cart", "CART", "200", "200", "200"],
        ["3", "coupon", "POST /coupon", "200", "200", "200 ×3 ≠"],
        ["4", "pay", "POST /pay", "200", "skip", "200 ≠"],
        ["5", "confirm", "POST /confirm", "200", "200 ≠", "200 ≠"],
      ])
      text.should contain("  - paid: true\n  + paid: false\n")
      text.should contain("not compared: cart: cart; confirm: order")
    end
  end

  it "hides what the project's redaction names, by the name of the value" do
    cell = Gori::Store::StepsCell.new(1_i64, "v", 1_i64, "login", "POST", "https://a.test/", nil, 1, 1, S::Outcome::Sent, 200, nil, 0_i64,
      [S::Change.new("data[0].access_token", %("s3cret-one"), %("s3cret-two")), S::Change.new("paid", "true", "false")], 2,
      [] of String, [] of String, nil, nil)
    before, Gori::Redact.salt = Gori::Redact.salt, "steps-spec"
    profile = Gori::Redact::Policy.profiles(nil).first
    hidden = S.redact(cell, Gori::Redact::Matcher.new(profile))
    hidden.changes.first.summary.should_not contain("s3cret")
    hidden.changes.last.should eq(cell.changes.last)
  ensure
    Gori::Redact.salt = before || ""
  end
end

describe Gori::Steps::Finding do
  it "files a difference as an Issue whose retest fails until the target refuses" do
    with_checkout do |_, store, scenario, steps|
      bindings = Gori::Env.layer.as(Gori::Bindings)
      bindings.slots.not_nil!.add(Gori::SessionSlot.new("bob", [{"Cookie", "sid=none"}]))
      no_pay, thrice, bob = store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]},
                                                                {"", [S::Edit.repeat(steps["coupon"], 2)]}, {"", [S::Edit.send_as(steps["confirm"], "bob")]}])
      run(store, scenario)
      grid = S::Grid.load(store, store.get_steps_scenario(scenario).not_nil!, ["bob"])
      filed = S::Finding.file(store, grid, no_pay, steps["confirm"]).as(S::Finding::Filed)
      filed.title.should eq(%(checkout: confirm differs with "no pay"))
      {filed.expect, filed.steps, filed.problem}.should eq({"status:4xx", 4, nil})
      store.retest_steps(filed.issue).map { |s| {s.role.label, s.assertion} }.should eq([{"setup", ""}, {"setup", ""}, {"setup", ""}, {"variant", "status:4xx"}])
      issue = store.get_issue(filed.issue).not_nil!
      issue.host.should eq("127.0.0.1")
      issue.flow_id.should eq(grid.columns[1].cells(steps["confirm"]).last.flow_id)

      # A step sent too often should leave what the normal run leaves.
      S::Finding.file(store, grid, thrice, steps["confirm"]).as(S::Finding::Filed).expect.should eq("json:total=90")
      S::Finding.file(store, grid, bob, steps["confirm"]).to_s.should contain("confirm goes out as bob")
      S::Finding.file(store, grid, no_pay, steps["cart"]).should eq("cart answered as in the normal run")
      S::Finding.file(store, grid, no_pay, steps["confirm"], expect: "nonsense").should be_a(String)
    end
  end
end

describe "Gori::Steps typed input" do
  it "reads a variant's changes by step position, and names the one it cannot" do
    with_checkout do |_, store, scenario, steps|
      items = store.steps_items(scenario)
      S.read_variant(["skip:4", "repeat:3:2", "move:2:1", "as:5:bob"], items, ["bob"]).should eq([
        S::Edit.skip(steps["pay"]), S::Edit.repeat(steps["coupon"], 2), S::Edit.move(steps["cart"], 1), S::Edit.send_as(steps["confirm"], "bob"),
      ])
      {"skip:9", "skip:0", "skip:4:1", "repeat:3", "repeat:3:1", "repeat:3:21", "move:2:2", "move:2:6", "as:5", "drop:1", ""}.each do |text|
        S.read_edit(text, items).should be_a(String)
      end
      S.read_variant(["as:5:eve"], items, ["bob"]).should eq(%(no session slot named "eve" (the project has bob)))
      S.read_variant((1..5).map { |n| "skip:#{n}" }, items, [] of String).should eq("it leaves nothing to send")
    end
  end

  it "makes one Repeater session per captured request" do
    with_store do |store|
      flow = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "app.test", port: 443,
        method: "POST", target: "/pay", http_version: "HTTP/1.1", head: "POST /pay HTTP/1.1\r\nHost: app.test\r\nContent-Length: 2\r\n\r\n".to_slice,
        body: "{}".to_slice, source: Gori::FlowSource::Kind::Proxy))
      ids = S.sessions_from(store, [flow, flow]).as(Array(Int64))
      ids.uniq.size.should eq(2)
      rec = store.get_repeater(ids.first).not_nil!
      {rec.target, rec.flow_id, String.new(rec.request).ends_with?("\r\n\r\n{}")}.should eq({"https://app.test", flow, true})
      S.sessions_from(store, [flow, 99_i64]).should eq("no flow with id 99")
      store.repeaters.size.should eq(2)
    end
  end
end

describe Gori::Steps::Plan do
  it "counts what a run sends and what of it changes state" do
    with_checkout do |_, store, scenario, steps|
      store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}, {"", [S::Edit.repeat(steps["coupon"], 3)]}])
      ready = plan(store, scenario)
      ready.problem.should be_nil
      ready.confirm_note.should eq("21 requests: the normal run twice, then 2 variants. All of them change state.")
    end
  end

  it "refuses a scenario whose session was closed, by name" do
    with_checkout do |_, store, scenario, _|
      pay = store.steps_items(scenario)[3]
      store.delete_repeater(pay.repeater_id)
      plan(store, scenario).problem.should eq("step 4 (repeater ##{pay.repeater_id}) cannot be sent: Repeater session ##{pay.repeater_id} no longer exists")
    end
  end

  it "keeps a variant that lost its step, and does not run it" do
    with_checkout do |_, store, scenario, steps|
      store.add_steps_variants(scenario, [{"no pay", [S::Edit.skip(steps["pay"])]}, {"", [S::Edit.send_as(steps["pay"], "bob")]}])
      store.remove_steps_item(steps["pay"]).ok?.should be_true
      ready = plan(store, scenario)
      ready.passes.map(&.problem).should eq(["it changes a step that was removed"] * 2)
      ready.runnable.should be_empty
      ready.steps.map(&.item.position).should eq([1, 2, 3, 4])
    end
  end

  it "makes one skip variant per step, once" do
    with_checkout do |_, store, scenario, steps|
      store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}])
      all = plan(store, scenario).steps
      made = S.skip_each(all, store.steps_variants(scenario))
      made.map { |(_, edits)| S.describe(edits, all) }.should eq(["no login", "no cart", "no coupon", "no confirm"])
    end
  end
end

describe Gori::Steps::Edit do
  it "refuses a stored list it cannot read whole" do
    edits = [S::Edit.skip(3_i64), S::Edit.repeat(4_i64, 3), S::Edit.move(5_i64, 1), S::Edit.send_as(6_i64, "bob")]
    S::Edit.parse_list(edits.to_json).should eq(edits)
    S::Edit.parse_list(%([{"kind":"skip","step":3},{"kind":"race","step":4}])).should be_nil
    S::Edit.parse_list(%([{"kind":"repeat","step":3,"count":4000}])).should be_nil
    S::Edit.parse_list("nope").should be_nil
  end
end
