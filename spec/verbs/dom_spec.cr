require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/dom.cr
describe "Gori::Verbs.register_dom" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "routes each action to its own intent" do
    {"dom.hooks"       => :dom_hooks,
     "dom.open-page"   => :dom_open_page,
     "dom.open-script" => :dom_open_script,
     "dom.filter"      => :dom_filter,
     "dom.show-all"    => :dom_show_all,
     "dom.copy"        => :read_copy,
     "dom.issue"       => :dom_issue,
     "dom.delete"      => :dom_delete,
     "dom.clear"       => :dom_clear,
    }.each { |id, intent| verb_intents(r, id).should eq([intent]) }
  end

  it "offers a jump only while its flow is in History, and the unmatched writes on Events only" do
    ctx = FakeExecContext.new
    ctx.dom_script_flow = true
    ctx.dom_events_shown = false
    r["dom.open-page"].available?(ctx).should be_false
    r["dom.open-script"].available?(ctx).should be_true
    r["dom.show-all"].available?(ctx).should be_false
    r["dom.issue"].available?(ctx).should be_false
  end
end
