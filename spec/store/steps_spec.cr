require "../support/store"
require "../../src/gori/store/steps"

describe "Gori::Store Steps scenarios" do
  it "keeps the order it is given and closes the gap a removed step leaves" do
    with_store do |store|
      id = store.create_steps_scenario("flow", [7_i64, 8_i64, 9_i64])
      items = store.steps_items(id)
      items.map(&.repeater_id).should eq([7, 8, 9])
      before = store.get_steps_scenario(id).not_nil!.changed_at
      store.move_steps_item(items[2].id, 1).ok?.should be_true
      store.steps_items(id).map(&.repeater_id).should eq([9, 7, 8])
      store.remove_steps_item(items[0].id).ok?.should be_true
      store.steps_items(id).map { |i| {i.position, i.repeater_id} }.should eq([{1, 9_i64}, {2, 8_i64}])
      store.add_steps_items(id, [7_i64]).ok?.should be_true
      store.steps_items(id).map(&.position).should eq([1, 2, 3])
      store.get_steps_scenario(id).not_nil!.changed_at.should be > before
      store.move_steps_item(9999_i64, 1).gone?.should be_true
      store.add_steps_items(9999_i64, [7_i64]).gone?.should be_true
    end
  end

  it "deletes a scenario with everything under it and leaves the others" do
    with_store do |store|
      gone = store.create_steps_scenario("gone", [1_i64])
      kept = store.create_steps_scenario("kept", [1_i64])
      [gone, kept].each do |id|
        store.add_steps_variants(id, [{"v", [Gori::Steps::Edit.skip(1_i64)]}]).size.should eq(1)
        store.record_steps_run(Gori::Store::StepsRun.new(0_i64, id, 1_i64, 2_i64, "cli", 3, nil), [] of Gori::Store::StepsCell).should be > 0
      end
      store.delete_steps_scenario(gone).should be_true
      store.steps_scenarios.map(&.name).should eq(["kept"])
      {store.steps_items(gone).size, store.steps_variants(gone).size, store.steps_runs(gone).size}.should eq({0, 0, 0})
      {store.steps_items(kept).size, store.steps_variants(kept).size, store.steps_runs(kept).size}.should eq({1, 1, 1})
      # A run that finishes after its scenario was deleted has nowhere to go.
      store.record_steps_run(Gori::Store::StepsRun.new(0_i64, gone, 1_i64, 2_i64, "cli", 3, nil), [] of Gori::Store::StepsCell).should eq(0)
    end
  end

  it "keeps the newest runs of each scenario" do
    with_store do |store|
      id = store.create_steps_scenario("flow", [1_i64])
      runs = (1..Gori::Store::STEPS_RUNS_KEPT + 3).map do |n|
        store.record_steps_run(Gori::Store::StepsRun.new(0_i64, id, n.to_i64, n.to_i64, nil, n, nil), [] of Gori::Store::StepsCell)
      end
      store.steps_runs(id).map(&.id).should eq(runs.last(Gori::Store::STEPS_RUNS_KEPT).reverse)
    end
  end
end
