require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/steps.cr
describe "Gori::Verbs.register_steps" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "routes each action to its own intent" do
    {"history.steps"       => :steps_selected,
     "repeater.steps"      => :steps_from_repeater,
     "steps.new"           => :steps_new,
     "steps.rename-subtab" => :steps_rename_subtab,
     "steps.close-subtab"  => :steps_close_subtab,
     "steps.run"           => :steps_run_all,
     "steps.run-variant"   => :steps_run_variant,
     "steps.stop"          => :steps_stop,
     "steps.add-variant"   => :steps_add_variant,
     "steps.add-step"      => :steps_add_step,
     "steps.request"       => :steps_request,
     "steps.delete"        => :steps_delete,
     "steps.open"          => :steps_open,
     "steps.runs"          => :steps_runs,
     "steps.issue"         => :steps_issue,
     "steps.copy"          => :read_copy,
    }.each { |id, intent| verb_intents(r, id).should eq([intent]) }
    verb_intents(r, "detail.steps").should eq([:steps_selected])
  end

  it "offers an action only where the cursor has something for it" do
    ctx = FakeExecContext.new
    {"steps.run", "steps.run-variant", "steps.stop", "steps.open", "steps.issue", "steps.runs", "steps.delete"}.each do |id|
      r[id].available?(ctx).should be_false, id
    end
    ctx.steps_step = true
    r["steps.run"].available?(ctx).should be_true
    r["steps.add-variant"].available?(ctx).should be_true
    r["steps.run-variant"].available?(ctx).should be_false
    ctx.steps_answered = true
    r["steps.issue"].available?(ctx).should be_true
  end
end
