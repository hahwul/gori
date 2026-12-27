require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/params.cr — the Params sub-tab (under Target), plus the Sitemap's `p` into it.
describe "Gori::Verbs.register_params" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "routes the Params verbs to their own intents" do
    {"params.run"          => :params_run,
     "params.all-headers"  => :params_toggle_headers,
     "params.clear-target" => :params_clear_target,
     "params.filter"       => :params_filter,
     "params.open-flow"    => :params_open_flow,
     "params.copy-names"   => :params_copy_names,
     "params.export"       => :params_export,
     "params.mine"         => :params_mine,
     "sitemap.params"      => :sitemap_params,
    }.each { |id, intent| verb_intents(r, id).should eq([intent]) }
  end

  # `esc` peels one layer: the Sitemap-node filter first, then focus up to the strip.
  it "clears a node filter on esc before leaving for the sub-tab strip" do
    ctx = FakeExecContext.new
    ctx.params_targeted = true
    r["params.to-menu"].call(ctx)
    ctx.call_names.should eq([:params_clear_target])
    verb_intents(r, "params.to-menu").should eq([:focus_pane])
  end

  # #1295: Mine parameters is a Send flow to… member and the headers lens a Display… one; both
  # keep the bare key they had, so only the menu path moved.
  it "lists Mine parameters under Send flow to… and All headers under Display…" do
    r.menu_keys("params.mine").should eq(['>', 'm'])
    r["params.mine"].chords.should eq([typed_chord("m")])
    r.menu_keys("params.all-headers").should eq(['Z', 'a'])
    r["params.all-headers"].chords.should eq([typed_chord("a")])
  end

  it "binds `p` on the Sitemap and ⇧Y / ^R on Params" do
    r["sitemap.params"].chords.should eq([typed_chord("p")])
    r["params.copy-names"].chords.should eq([typed_chord("y", shift: true)])
    r["params.run"].chords.should eq([typed_chord("r", ctrl: true)])
    r["params.filter"].chords.should eq([typed_chord("/")])
  end
end
