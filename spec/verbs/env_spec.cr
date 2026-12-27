require "../spec_helper"
require "../support/fake_context"

# src/gori/verbs/env.cr — the Project tab's ENVIRONMENT pane. Its own scope, so a/e/d
# act on the env-var list and never on the SCOPE rules or HOST OVERRIDES stacked above it.
describe "Gori::Verbs.register_env" do
  r = Gori::Verb::Registry.new
  before_all { r = Gori::Verbs.registry }

  it "keeps a/e/d in the Env scope, distinct from the panes above it" do
    {"env.add-var" => "a", "env.edit-var" => "e", "env.delete-var" => "d"}.each do |id, key|
      r[id].scope.should eq(Gori::Verb::Scope::Env)
      r[id].chords.should eq([typed_chord(key)])
      # The same letters in the sibling panes belong to DIFFERENT verbs in DIFFERENT
      # scopes; sharing a scope would make one set silently shadow the other.
      r[id].scope.should_not eq(Gori::Verb::Scope::Project)
      r[id].scope.should_not eq(Gori::Verb::Scope::HostOverrides)
    end
  end

  it "gates edit and delete on a selected var, leaving add always available" do
    ctx = FakeExecContext.new
    r["env.add-var"].available?(ctx).should be_true
    r["env.edit-var"].available?(ctx).should be_false
    r["env.delete-var"].available?(ctx).should be_false
    ctx.env_has_var = true
    r["env.edit-var"].available?(ctx).should be_true
    r["env.delete-var"].available?(ctx).should be_true
  end

  it "opens the global prefix through Settings with the original command ID" do
    # It does not apply per project — a direct chord next to add/edit would read as another
    # per-project field, and it is a once-a-session setting, so the palette lists it (#1282).
    verb = r["env.edit-prefix"]
    verb.chords.should be_empty
    verb.category.should eq(Gori::Verb::Category::Settings)
    verb.scope.should eq(Gori::Verb::Scope::Global)
    verb.menu_key.should be_nil
    verb.available?(FakeExecContext.new).should be_true
  end

  # The token GRAMMAR is not reachable from this pane at all. Switching it has to RE-SPELL the
  # tokens already stored in project DBs, in the global rules, in drafts and in slot headers; a
  # verb here could only write the setting and leave those bytes mis-spelled, which is why
  # `gori settings env-syntax` (which migrates them) is the only switch.
  it "registers no grammar switch — that is the CLI's, because it migrates stored bytes" do
    r["env.syntax"]?.should be_nil
    ctx = FakeExecContext.new
    ctx.current_tab = :project
    menu = Gori::Tui::SpaceMenu.new(r)
    menu.open(Gori::Verb::Scope::Env, :common, ctx)
    menu.entries.map(&.id).should_not contain("env.syntax")
    menu.entry_for('s').try(&.verb).should be_nil
  end

  it "routes each action to its own intent" do
    {"env.add-var"     => :env_add_var,
     "env.edit-var"    => :env_edit_var,
     "env.delete-var"  => :env_delete_var,
     "env.edit-prefix" => :open_settings,
    }.each { |id, intent| verb_intents(r, id).should eq([intent]) }
  end
end
