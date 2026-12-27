require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/discover.cr — the Discover sub-tab (under Target) run controls.
describe "Gori::Verbs.register_discover" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "controls the current run from the Discover scope" do
    {"discover.run"   => :discover_run,
     "discover.new"   => :discover_new,
     "discover.stop"  => :discover_stop,
     "discover.pause" => :discover_toggle_pause,
    }.each do |id, intent|
      r[id].scope.should eq(Gori::Verb::Scope::Discover)
      verb_intents(r, id).should eq([intent])
    end
  end

  # `discover.run` stays: with no run it answers with where to start one, and a gated ^R
  # would be a silent key on the tab whose footer names it.
  it "offers only the two starts and the strip escape while the RUNS list is empty" do
    ctx = FakeExecContext.new
    ctx.discover_has_run = false
    live = r.select { |v| v.scope == Gori::Verb::Scope::Discover && v.available?(ctx) }.map(&.id)
    live.sort.should eq(["discover.new", "discover.run", "discover.to-menu"])
    ctx.discover_has_run = true
    r["discover.stop"].available?(ctx).should be_true
  end

  it "keeps pause off ctrl-p, which belongs to the command palette" do
    # Plain `p` is handled by the controller body; the verb exists for the space menu.
    # Plain `p` is the chord (it was a raw arm in the controller, invisible to the hotkey
    # editor); the CTRL form stays the palette's.
    r["discover.pause"].chords.should eq([Gori::Verb::Chord.new("p")])
    r["discover.pause"].chords.none?(&.ctrl).should be_true
    r["discover.pause"].menu_key.should eq('p')
    r["app.palette"].chords.should eq([typed_chord("p", ctrl: true)])
    r["discover.run"].chords.should eq([typed_chord("r", ctrl: true)])
    r["discover.stop"].chords.should eq([typed_chord("x", ctrl: true)])
  end

  # ^R re-runs the selected row, so a finished run used to hide the typed URL until dismissed.
  it "starts a new URL on `n`, whatever the RUNS list holds" do
    r["discover.new"].chords.should eq([typed_chord("n")])
    r["discover.new"].menu_key.should eq('n')
    ctx = FakeExecContext.new
    [true, false].each do |listed|
      ctx.discover_has_run = listed
      r["discover.new"].available?(ctx).should be_true
    end
  end

  it "escapes back to the Sitemap/Discover strip, not the tab bar" do
    ctx = FakeExecContext.new
    r["discover.to-menu"].call(ctx)
    ctx.args_for(:focus_pane).should eq(["subtabs"])
    r["discover.to-menu"].hidden?.should be_true
  end
end
