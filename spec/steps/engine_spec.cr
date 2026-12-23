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

describe Gori::Steps::Plan do
  it "counts what a run sends and what of it changes state" do
    with_checkout do |_, store, scenario, steps|
      store.add_steps_variants(scenario, [{"", [S::Edit.skip(steps["pay"])]}, {"", [S::Edit.repeat(steps["coupon"], 3)]}])
      ready = plan(store, scenario)
      ready.problem.should be_nil
      ready.confirm_note.should eq("21 requests: the normal run twice, then 2 variants. 21 of them change state.")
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
