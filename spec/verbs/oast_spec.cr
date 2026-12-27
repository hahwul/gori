require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/oast.cr — the OAST tab's two sub-tabs (Callbacks / Providers) and the
# cross-tab "insert a fresh payload" actions.
describe "Gori::Verbs.register_oast" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "splits Callbacks and Providers into distinct scopes" do
    # a/e/t/d on the Providers list must never reach the Callbacks list (and vice versa);
    # the scope split is what keeps them apart, not an available? predicate.
    %w[oast.listen oast.stop oast.generate oast.copy oast.filter oast.sessions oast.issue].each do |id|
      r[id].scope.should eq(Gori::Verb::Scope::OastCallbacks)
    end
    %w[oast.add-provider oast.edit-provider oast.toggle-provider oast.delete-provider].each do |id|
      r[id].scope.should eq(Gori::Verb::Scope::OastProviders)
    end
  end

  it "routes each sub-tab action to its own intent" do
    {"oast.listen"          => :oast_listen,
     "oast.stop"            => :oast_stop,
     "oast.generate"        => :oast_generate,
     "oast.copy"            => :oast_copy,
     "oast.filter"          => :oast_filter,
     "oast.sessions"        => :oast_sessions,
     "oast.issue"           => :oast_issue_create,
     "oast.add-provider"    => :oast_add_provider,
     "oast.edit-provider"   => :oast_edit_provider,
     "oast.toggle-provider" => :oast_toggle_provider,
     "oast.delete-provider" => :oast_delete_provider,
    }.each { |id, intent| verb_intents(r, id).should eq([intent]) }
  end

  # Escape belongs to the CONTROLLER on both sub-tabs (`handle_callbacks_key` /
  # `handle_providers_key` claim it and return true), so a verb registration for it can never
  # run. Two used to sit here saying `focus_pane(:menu)` while the live handler goes to
  # `:subtabs` — a spec that asserted the dead path and passed, over a hint (`esc tabs`) that
  # described the dead path too. What is worth pinning is that nothing re-registers it.
  it "registers no escape verb on either sub-tab — the controller owns that key" do
    [Gori::Verb::Scope::OastCallbacks, Gori::Verb::Scope::OastProviders].each do |scope|
      escapes = [] of String
      r.each do |v|
        next unless v.scope == scope
        escapes << v.id if v.chords.any? { |c| c.key == "escape" }
      end
      escapes.should be_empty
    end
  end

  # Resume is the action that makes a persisted session mean anything, so it must be reachable
  # by reflex, not only from the space menu — but NOT on a plain `r`, which is "send this to
  # the Repeater" in the five scopes that have a flow to send (key audit, F6). ^R/^X stay the
  # pair for start/stop, and the shift is the honest place for a once-a-sitting action.
  it "puts resume on ⇧R, beside the ^R/^X pair" do
    r["oast.sessions"].chords.should eq([shift_chord('R')])
    # The menu spells it `R`, its chord's letter; menu `r` is listen, `r` = run as on every tab.
    r["oast.sessions"].menu_key.should eq('R')
    r["oast.listen"].menu_key.should eq('r')
    # …and bare `r` is bound nowhere in this scope now.
    Gori::Verb::Keymap.build(r).lookup(typed_chord("r"), Gori::Verb::Scope::OastCallbacks).should be_nil
  end

  # ⇧F is History's `issue.create` chord: "file what I'm looking at" is one gesture across the
  # app, and Keymap#lookup is per-scope so the two never resolve together.
  it "files a callback as an issue on ⇧F, gated on a selected callback" do
    r["oast.issue"].chords.should eq([typed_chord("f", shift: true)])
    r["oast.issue"].menu_key.should eq('a')
    r["issue.create"].chords.should eq(r["oast.issue"].chords)

    ctx = FakeExecContext.new
    ctx.oast_callback_selected = false
    r["oast.issue"].available?(ctx).should be_false
    ctx.oast_callback_selected = true
    r["oast.issue"].available?(ctx).should be_true
  end

  it "gates the cross-tab payload verbs on BOTH the host tab and an active listener" do
    # Without a listener there is no payload to insert, so the verb would be a dead entry
    # that toasts; without the tab check, Repeater's insert would show up in the Fuzzer.
    {"repeater.oast-insert" => {:repeater, :oast_insert_payload},
     "fuzzer.oast-insert"   => {:fuzzer, :oast_insert_payload},
     "history.oast-copy"    => {:history, :oast_copy_payload},
    }.each do |id, (tab, intent)|
      ctx = FakeExecContext.new
      ctx.current_tab = tab
      ctx.oast_payload_available = false
      r[id].available?(ctx).should be_false # right tab, no listener
      ctx.oast_payload_available = true
      r[id].available?(ctx).should be_true
      ctx.current_tab = :issues
      r[id].available?(ctx).should be_false # listener, wrong tab
      r[id].menu_key.should eq('O')
      verb_intents(r, id).should eq([intent])
    end
  end
end
